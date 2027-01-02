package oros.http

import oros.io.{IOErrorKind, IOException}
import std.collection.ArrayList
import std.sync.AtomicBool

/**
 * 新 TLS 代际已生效的凭据，不要求旧代已完成退役。
 */
public class HttpTlsPublication {
    /**
     * 记录已发布的 TLS 代号。
     * @return 已发布的 TLS 代号。
     */
    public let generation: UInt64
    /**
     * 记录已发布安全上下文的版本。
     * @return 已发布安全上下文的版本。
     */
    public let contextVersion: UInt64
    /**
     * 记录被替代 TLS 代的物理退役凭据。
     * @return 被替代 TLS 代的物理退役凭据。
     */
    public let previous: HttpPoolRetirement
    private var cleanup: ?() -> Nothing = None

    init(generation: UInt64, contextVersion: UInt64, previous: HttpPoolRetirement) {
        this.generation = generation
        this.contextVersion = contextVersion
        this.previous = previous
    }

    func recordCleanup(failure: ?() -> Nothing): Unit { cleanup = failure }

    /**
     * 检查发布后首次同步清理诊断，不撤销已完成的发布。
     * @throws Exception 重抛保存的清理异常。
     */
    public func checkCleanup(): Unit { if (let Some(raise) <- cleanup) { raise() } }
}

// Guarded by the owning HTTP pool, including retirement claims.
class HttpClientTlsEpoch {
    let generation: UInt64
    let binding: HttpClientSecurityBinding
    let cohort: HttpConfigurationCohort
    var sealed = false
    var cleanupOwner: ?Int64 = None
    var cleanupFailure: ?() -> Nothing = None
    private var pins: Int64 = 0
    private let participants = ArrayList<Int64>()

    init(generation: UInt64, binding: HttpClientSecurityBinding, cohort: HttpConfigurationCohort) {
        this.generation = generation
        this.binding = binding
        this.cohort = cohort
    }

    prop revoked: Bool { get() { cohort.token.isCancellationRequested } }
    prop hasPins: Bool { get() { pins != 0 } }
    prop ready: Bool {
        get() {
            sealed && pins == 0 && cohort.notificationOwner.isNone() && cleanupOwner.isNone() && cleanupFailure.isNone()
        }
    }
    func pin(): Unit { pins++ }
    func unpin(): Unit { pins-- }
    func beginPlanning(thread: Int64): Unit { participants.add(thread); pin() }
    func endPlanning(thread: Int64): Unit {
        var index = participants.size
        while (index > 0) {
            index--
            if (participants[index] == thread) {
                let _ = participants.remove(at: index)
                unpin()
                return
            }
        }
    }
    func hasParticipant(thread: Int64): Bool {
        participants.contains(thread) || cleanupOwner == Some(thread) || cohort.notificationOwner == Some(thread)
    }
}

class HttpClientTlsEpochs {
    private static let RetainedLimit: Int64 = 64
    let closing = AtomicBool(false)
    var current: ?HttpClientTlsEpoch = None
    // Only pools explicitly initialized for prepared TLS allocate this ledger.
    private let retained = ArrayList<HttpClientTlsEpoch>(RetainedLimit)
    private var reserved = false

    static func prepared(binding: HttpClientSecurityBinding, role!: HttpClientSecurityRole): HttpClientTlsEpochs {
        let ledger = HttpClientTlsEpochs()
        binding.claim()
        var installed = false
        try {
            requireRole(binding, role)
            ledger.install(binding)
            installed = true
            ledger
        } finally { if (!installed) { let _ = captureHttpRetirementFailure(binding.retire) } }
    }

    static func requireRole(binding: HttpClientSecurityBinding, role: HttpClientSecurityRole): Unit {
        if (binding.role != role) {
            throw IllegalArgumentException("The prepared TLS binding does not match this HTTP client's protocol role")
        }
    }

    private func install(binding: HttpClientSecurityBinding): Unit {
        let initial = HttpClientTlsEpoch(1u64, binding, HttpConfigurationCohort())
        binding.activate()
        current = Some(initial)
    }

    func reserve(): HttpClientTlsEpoch {
        if (reserved) { throw IOException(IOErrorKind.Busy, 0) }
        let previous = current.getOrThrow({ => IllegalStateException("The HTTP client has no prepared TLS binding") })
        if (previous.generation == UInt64.Max || retained.size >= RetainedLimit - 1) {
            throw IOException(IOErrorKind.LimitExceeded, 0)
        }
        reserved = true
        previous
    }

    func cancelReservation(): Unit { reserved = false }

    func publish(candidate: HttpClientTlsEpoch): Unit {
        let previous = current.getOrThrow()
        candidate.binding.activate()
        previous.sealed = true
        retained.add(previous)
        current = Some(candidate)
        reserved = false
    }

    // Whole-pool graceful drain stops new plans first. Do not seal the
    // deployed pin while an already-authorized opening still needs it.
    func sealUnpinnedCurrent(): Unit {
        if (let Some(epoch) <- current && !epoch.hasPins) { seal() }
    }

    func seal(): Unit {
        if (let Some(last) <- current) {
            last.sealed = true
            retained.add(last)
            current = None
        }
    }

    func any(matches: (HttpClientTlsEpoch) -> Bool): Bool { retained.any(matches) }
    func firstFailure(matches: (HttpClientTlsEpoch) -> Bool): ?() -> Nothing {
        for (epoch in retained) {
            if (epoch.cleanupFailure.isSome() && matches(epoch)) { return epoch.cleanupFailure }
        }
        None
    }

    func claimReady(thread: Int64): ?HttpClientTlsEpoch {
        for (epoch in retained) {
            if (epoch.ready) { epoch.cleanupOwner = Some(thread); return Some(epoch) }
        }
        None
    }

    func settle(epoch: HttpClientTlsEpoch, failure: ?() -> Nothing): Unit {
        epoch.cleanupOwner = None
        epoch.cleanupFailure = failure
        if (failure.isNone()) {
            for (index in 0..retained.size) {
                if (refEq(retained[index], epoch)) { let _ = retained.remove(at: index); return }
            }
        }
    }
}

struct HttpRequestEpoch {
    let dns: HttpResolverEpoch
    let tls: ?HttpClientTlsEpoch

    init(dns: HttpResolverEpoch, tls: ?HttpClientTlsEpoch) {
        this.dns = dns
        this.tls = tls
    }

    prop openingRoute: HttpRoute { get() { dns.openingRoute } }
    prop sealed: Bool {
        get() {
            if (dns.sealed) { return true }
            if (let Some(security) <- tls) { return security.sealed }
            false
        }
    }
    prop revoked: Bool {
        get() {
            if (dns.revoked) { return true }
            if (let Some(security) <- tls) { return security.revoked }
            false
        }
    }

    func requireUnrevoked(): Unit {
        if (revoked) { throw IOException(IOErrorKind.Closed, 0) }
    }

    func isNotifying(thread: Int64): Bool {
        if (dns.cohort.notificationOwner == Some(thread)) { return true }
        if (let Some(security) <- tls) { return security.cohort.notificationOwner == Some(thread) }
        false
    }

    func matches(next: HttpRequestEpoch): Bool {
        if (!refEq(dns, next.dns)) { return false }
        match ((tls, next.tls)) {
            case (None, None) => true
            case (Some(left), Some(right)) => refEq(left, right)
            case _ => false
        }
    }

    func pin(): Unit {
        dns.pin()
        if (let Some(epoch) <- tls) { epoch.pin() }
    }
}

struct HttpPreparedTlsOpening {
    HttpPreparedTlsOpening(let epoch: HttpClientTlsEpoch, let retirement: HttpAssemblyRetirement,
        let authority: HttpConfigurationFence) {}
}
