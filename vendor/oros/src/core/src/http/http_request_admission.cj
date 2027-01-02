/* Request admission adapted from Wirestack src/internal/http_resource_budget.cj
 * at d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0). Oros keeps the
 * physical pool, DATA and complete-request lifetimes distinct. */
package oros.http

import oros.concurrent.TaskScope
import oros.io.{IOErrorKind, IOException, IOOptions}
import oros.net.NetworkObserver
import oros.text.asciiLower
import oros.time.{Clock, MonotonicInstant}
import std.collection.HashMap
import std.sync.Monitor

/**
 * 每客户端独立的完整请求额度；重定向仍计入初始源站，直到最终响应释放。
 */
public class HttpRequestPolicy {
    /**
     * 记录同时占用额度的逻辑请求数上限。
     * @return 同时占用额度的逻辑请求数上限。
     */
    public let maximumRequests: Int64
    /**
     * 记录每个初始源站的请求数上限。
     * @return 每个初始源站的请求数上限。
     */
    public let maximumRequestsPerOrigin: Int64
    /**
     * 记录同时有活动请求的不同源站数上限。
     * @return 同时有活动请求的不同源站数上限。
     */
    public let maximumOwners: Int64
    /**
     * 记录排队请求数上限，零表示不能立即接纳时报 Busy(0)。
     * @return 排队请求数上限，零表示不能立即接纳时报 Busy(0)。
     */
    public let maximumWaiters: Int64
    let observer: ?NetworkObserver

    /**
     * 配置逻辑请求接纳及可选事件观察。
     * @param maximumRequests 总数上限，默认 128。
     * @param maximumRequestsPerOrigin 单源站上限，默认 16。
     * @param maximumOwners 活跃源站数上限，默认 128。
     * @param maximumWaiters 排队容量，默认 256，可为零。
     * @param observer 不得阻碍网络进度的观察者，默认无。
     * @throws IllegalArgumentException 正额度不在 1 至 65536、单源站超过总数或等待数不在零至 65536。
     */
    public init(maximumRequests!: Int64 = 128, maximumRequestsPerOrigin!: Int64 = 16,
        maximumOwners!: Int64 = 128, maximumWaiters!: Int64 = 256, observer!: ?NetworkObserver = None) {
        if (maximumRequests < 1 || maximumRequests > 65536 || maximumRequestsPerOrigin < 1 ||
            maximumRequestsPerOrigin > maximumRequests || maximumOwners < 1 || maximumOwners > 65536 ||
            maximumWaiters < 0 || maximumWaiters > 65536) {
            throw IllegalArgumentException("Invalid HTTP logical request limits")
        }
        this.maximumRequests = maximumRequests
        this.maximumRequestsPerOrigin = maximumRequestsPerOrigin
        this.maximumOwners = maximumOwners
        this.maximumWaiters = maximumWaiters
        this.observer = observer
    }
}

/**
 * 单个客户端的逻辑请求原子统计，不将排队者计入活跃源站。
 */
public struct HttpRequestSnapshot {
    /**
     * 记录当前占用额度的请求数。
     * @return 当前占用额度的请求数。
     */
    public let activeRequests: Int64
    /**
     * 记录有活动请求的不同源站数。
     * @return 有活动请求的不同源站数。
     */
    public let owners: Int64
    /**
     * 记录等待接纳的请求数。
     * @return 等待接纳的请求数。
     */
    public let queuedRequests: Int64
    /**
     * 记录活动请求数的历史峰值。
     * @return 活动请求数的历史峰值。
     */
    public let highWaterRequests: Int64
    /**
     * 记录仅因容量不足被拒绝的次数，在 Int64.Max 饱和。
     * @return 仅因容量不足被拒绝的次数，在 Int64.Max 饱和。
     */
    public let rejectedRequests: Int64
    /**
     * 记录是否已停止接纳新请求。
     * @return 是否已停止接纳新请求。
     */
    public let isSealed: Bool

    init(active: Int64, owners: Int64, queued: Int64, peak: Int64, refused: Int64, sealed: Bool) {
        activeRequests = active
        this.owners = owners
        queuedRequests = queued
        highWaterRequests = peak
        rejectedRequests = refused
        isSealed = sealed
    }
}

private class HttpRequestWaiter <: HttpPoolWaiter<HttpRequestLease> {
    let key: HttpOriginKey
    var recovering = false
    var triedRecovery = false
    var watched = false
    var holdsPosition = false
    init(origin: HttpOrigin, key: HttpOriginKey) {
        super(origin)
        this.key = key
    }
}

// A deadline can call an application clock even before a request ID exists.
func checkHttpRequestEntry(ledger: ?HttpRequestLedger, options: IOOptions, clock: Clock): Unit {
    if (let Some(active) <- ledger) {
        active.requireOutsideCall()
        active.duringCallback({ => options.checkActive(clock) })
    } else { options.checkActive(clock) }
}

// Seal, eligibility and owner counts use the physical pool's monitor. No
// clock, sink or stop-registration callback is invoked while holding it.
class HttpRequestLedger {
    private let policy: HttpRequestPolicy
    private let group: ?HttpAdmissionGroup
    private let gate: Monitor
    private let clock: Clock
    private let queue = HttpAdmissionQueue<HttpRequestWaiter, HttpRequestLease>()
    private let owners = HashMap<HttpOriginKey, Int64>()
    private var accounting: ?HttpRequestReclaim = None
    private var active = 0
    private var peak = 0
    private var refused = 0
    private var sealed = false
    private var revision = 0u64
    private let executing = ThreadLocal<Bool>()

    init(policy: HttpRequestPolicy, gate: Monitor, clock: Clock, group!: ?HttpAdmissionGroup = None) {
        this.group = group
        this.policy = policy
        this.gate = gate
        this.clock = clock
    }

    // Configured once, before the pool escapes its constructor.
    func bindResources(route: HttpRoute, claim: (HttpOrigin, IOOptions, MonotonicInstant) -> ?HttpIdleBatch,
        maximum: Int64): Unit {
        accounting = Some(HttpRequestReclaim(route, claim, maximum))
    }

    func snapshot(): HttpRequestSnapshot {
        synchronized(gate) { HttpRequestSnapshot(active, owners.size, queue.queuedCount(), peak, refused, sealed) }
    }

    func sealLocked(): Unit {
        sealed = true
        queue.seal()
        signalLocked()
    }

    private func signalLocked(): Unit {
        revision++
        gate.notifyAll()
        if (let Some(bound) <- group) { bound.signal() }
    }

    // The synchronous caller may enter a proxy, body producer or observer
    // before handing off its response. Waiting on that same call cannot progress.
    func requireOutsideCall(): Unit {
        if (executing.get().isSome()) {
            throw IllegalStateException("HTTP request cannot reenter the same client's admission")
        }
    }

    func begin(origin: HttpOrigin, options: IOOptions): HttpRequestLease {
        requireOutsideCall()
        executing.set(Some(true))
        var admitted = false
        try {
            let lease = acquire(origin, options)
            admitted = true
            lease
        } finally { if (!admitted) { endCall() } }
    }

    func endCall(): Unit { executing.set(None<Bool>) }

    // Closing another response inside a sink can deliver a nested body event.
    // Never clear the outer callback's guard, or block an unrelated client.
    func duringCallback(emit: () -> Unit): Unit {
        let previous = executing.get()
        executing.set(Some(true))
        try { emit() } finally { executing.set(previous) }
    }

    func acquire(origin: HttpOrigin, options: IOOptions): HttpRequestLease {
        options.checkClock(clock)
        let key = HttpOriginKey(asciiLower(origin.host), origin.port, origin.isSecure)
        let lease = HttpRequestLease(this, key, policy.observer, clock)
        var granted = false
        try {
            let resource = accounting.map { meter => HttpResourceKey(origin, meter.route) }
            if (let Some(waiter) <- enter(origin, lease, options, resource)) {
                awaitTurn(waiter, lease, options, resource)
            }
            // Cancellation published during detach must not start an attempt.
            options.checkActive(clock)
            granted = true
            lease
        } finally { if (!granted) { lease.fail() } }
    }

    private func enter(origin: HttpOrigin, lease: HttpRequestLease, options: IOOptions,
        resource: ?HttpResourceKey): ?HttpRequestWaiter {
        while (true) {
            let sampled = synchronized(gate) { revision }
            options.checkActive(clock)
            synchronized(gate) {
                if (revision != sampled) { continue }
                checkLocked(options)
                let ready = eligible(lease.key) && firstReady().isNone() && !queue.hasQueuedOrigin(origin)
                if (ready && tryCharge(lease, options, resource, None)) { return None }
                let waiter = HttpRequestWaiter(origin, lease.key)
                if (ready) {
                    // Keep the head while disposing. This is synchronous work, not a wait.
                    takePosition(waiter)
                    var positioned = false
                    try {
                        queue.enqueue(waiter)
                        positioned = true
                    } finally { if (!positioned) { releasePosition(waiter) } }
                } else {
                    register(waiter, options, false)
                }
                signalLocked()
                return Some(waiter)
            }
        }
        throw IllegalStateException("Unreachable request admission")
    }

    private func refuse(): Nothing {
        if (refused < Int64.Max) { refused++ }
        throw IOException(IOErrorKind.Busy, 0)
    }

    private func register(waiter: HttpRequestWaiter, options: IOOptions, positioned: Bool): Unit {
        if (queue.watchedCount() >= policy.maximumWaiters) { refuse() }
        try {
            if (positioned) { queue.beginWatch(waiter, group, options) }
            else { queue.watch(waiter, group, options) }
        } catch (error: IOException) {
            if (error.kind == IOErrorKind.Busy && refused < Int64.Max) { refused++ }
            throw error
        }
        waiter.watched = true
    }

    private func takePosition(waiter: HttpRequestWaiter): Unit {
        if (waiter.triedRecovery || !accounting.getOrThrow().takePosition()) { refuse() }
        waiter.holdsPosition = true
        waiter.recovering = true
    }

    private func releasePosition(waiter: HttpRequestWaiter): Unit {
        if (waiter.holdsPosition) {
            accounting.getOrThrow().finish()
            waiter.holdsPosition = false
        }
    }

    // Cancellation may be delivered while the old timer is still detaching.
    // Claim no new resources from a notification; the caller rechecks its options.
    private func wakeRequest(waiter: HttpRequestWaiter): Unit {
        synchronized(gate) {
            if (waiter.recovering) { waiter.leaveGroup() }
            signalLocked()
        }
    }

    private func awaitTurn(waiter: HttpRequestWaiter, lease: HttpRequestLease, options: IOOptions,
        resource: ?HttpResourceKey): Unit {
        try {
            while (true) {
                if (waiter.recovering) {
                    let granted = if (waiter.watched) {
                        options.withStopNotifications(clock, { => wakeRequest(waiter) }, { =>
                            var settled = false
                            try {
                                let result = recover(waiter, lease, options, resource)
                                settled = true
                                result
                            } finally {
                                // A failed claim no longer waits, even if clock detach blocks.
                                if (!settled) { synchronized(gate) { waiter.leaveGroup() } }
                            }
                        })
                    } else { recover(waiter, lease, options, resource) }
                    if (granted) { return }
                }
                options.withStopNotifications(clock, { => wakeRequest(waiter) }, { =>
                    try { waitForGrant(waiter, lease, options, resource) }
                    finally {
                        if (group.isSome()) {
                            synchronized(gate) { if (!waiter.recovering) { waiter.leaveGroup() } }
                        }
                    }
                })
                if (!waiter.recovering) { return }
            }
        } finally {
            synchronized(gate) {
                releasePosition(waiter)
                queue.detach(waiter)
                signalLocked()
            }
        }
    }

    private func waitForGrant(waiter: HttpRequestWaiter, lease: HttpRequestLease, options: IOOptions,
        resource: ?HttpResourceKey): Unit {
        while (true) {
            let sampled = synchronized(gate) { revision }
            options.checkActive(clock)
            let version = synchronized(gate) {
                if (revision != sampled) { continue }
                checkLocked(options)
                if (let Some(first) <- firstReady() && refEq(first, waiter)) {
                    if (tryCharge(lease, options, resource, waiter.groupTicket)) {
                        queue.grant(waiter, lease)
                    } else {
                        takePosition(waiter)
                    }
                    signalLocked()
                    return
                }
                if (let Some(bound) <- group) { bound.version() } else { gate.wait(); continue }
            }
            if (let Some(bound) <- group) { bound.waitForChange(version) }
        }
    }

    // The previous notification scope has detached. A failed detach cannot strand
    // a victim: claim the batch only after this point, not during the wait.
    private func recover(waiter: HttpRequestWaiter, lease: HttpRequestLease, options: IOOptions,
        resource: ?HttpResourceKey): Bool {
        let meter = accounting.getOrThrow()
        while (true) {
            let sampled = synchronized(gate) { revision }
            let now = clock.now()
            options.checkActive(clock)
            let batch = synchronized(gate) {
                if (sampled != revision) { continue }
                checkLocked(options)
                waiter.recovering = false
                let next = firstReady()
                if (!(next.map { head => refEq(head, waiter) } ?? false)) {
                    if (!waiter.watched) { register(waiter, options, true) }
                    releasePosition(waiter)
                    signalLocked()
                    return false
                }
                if (tryCharge(lease, options, resource, waiter.groupTicket)) {
                    queue.grant(waiter, lease)
                    signalLocked()
                    return true
                }
                if (waiter.triedRecovery) { refuse() }
                waiter.recovering = true
                waiter.triedRecovery = true
                meter.begin(waiter.origin, options, now).getOrThrow({ => refuse() })
            }
            batch.run()
        }
        throw IllegalStateException("Unreachable HTTP resource recovery")
    }

    private func checkLocked(options: IOOptions): Unit {
        if (options.token.isCancellationRequested || (TaskScope.current().map { s => s.isCancellationRequested } ?? false)) {
            throw IOException(IOErrorKind.Cancelled, 0)
        }
        if (sealed) { throw IOException(IOErrorKind.Closed, 0) }
        if (let Some(bound) <- group) { bound.check(options) }
    }

    private func firstReady(): ?HttpRequestWaiter {
        if (active >= policy.maximumRequests) { return None }
        queue.firstEligible({ waiter => !waiter.recovering && eligible(waiter.key) })
    }

    private func eligible(key: HttpOriginKey): Bool {
        if (active >= policy.maximumRequests) { return false }
        if (let Some(count) <- owners.get(key)) { return count < policy.maximumRequestsPerOrigin }
        owners.size < policy.maximumOwners
    }

    private func tryCharge(lease: HttpRequestLease, options: IOOptions, resource: ?HttpResourceKey,
        ticket: ?HttpAdmissionTicket): Bool {
        if (let Some(key) <- resource) {
            let charge = group.getOrThrow().reserveResource(key, HttpResourceKind.Request, options, ticket: ticket)
            if (charge.isNone()) { return false }
            lease.resource = charge
        } else if (let Some(activeTicket) <- ticket) { activeTicket.claim(options) }
        try {
            owners[lease.key] = (owners.get(lease.key) ?? 0) + 1
            lease.charged = true
        } finally { if (!lease.charged) { lease.releaseResource() } }
        active++
        peak = max(peak, active)
        revision++
        true
    }

    func release(lease: HttpRequestLease): Bool {
        synchronized(gate) {
            if (!lease.charged) { return false }
            let count = owners[lease.key]
            if (count == 1) { let _ = owners.remove(lease.key) } else { owners[lease.key] = count - 1 }
            active--
            lease.charged = false
            lease.releaseResource()
            signalLocked()
            true
        }
    }
}
