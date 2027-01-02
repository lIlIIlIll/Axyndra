package oros.http

import oros.concurrent.{CancellationPublication, CancellationSource, CancellationToken}
import oros.io.{IOErrorKind, IOException}
import std.collection.ArrayList

/**
 * 一侧 DNS 配置的已提交代际与旧配置退役凭据。
 */
public class HttpResolverPublication {
    /**
     * 记录已经生效的解析器代号。
     * @return 已经生效的解析器代号。
     */
    public let generation: UInt64
    /**
     * 记录所替换解析路径的物理退役凭据。
     * @return 所替换解析路径的物理退役凭据。
     */
    public let previous: HttpPoolRetirement
    private var cleanupFailure: ?() -> Nothing = None

    init(generation: UInt64, previous: HttpPoolRetirement) {
        this.generation = generation
        this.previous = previous
    }

    func recordCleanup(failure: ?() -> Nothing): Unit { cleanupFailure = failure }

    /**
     * 检查发布后的退役诊断，出现异常不表示新配置发布失败。
     * @throws Exception 重抛保存的退役异常。
     */
    public func checkCleanup(): Unit {
        if (let Some(raise) <- cleanupFailure) { raise() }
    }
}

// Distinguishes the leg seal from a transport Closed for retry arbitration.
class HttpResolverLegSealed <: IOException {
    init() { super(IOErrorKind.Closed, 0) }
}

// Graceful successors share the original stop and its notifier. Both fields
// belong to the client pool's existing gate; delivery runs outside that gate.
class HttpConfigurationCohort {
    private let source = CancellationSource()
    var notificationOwner: ?Int64 = None
    prop token: CancellationToken { get() { source.token } }
    func preparePublication(): CancellationPublication { source.preparePublication() }
}

/* All mutable fields belong to the client pool's existing admission monitor.
 * A claim pins a route through planning and queue detachment; a charged entry
 * pins it independently until its actual terminal, including a transfer. */
class HttpResolverEpoch {
    let generation: UInt64
    let side: HttpDnsRoute
    let cohort: HttpConfigurationCohort
    private var opening: ?HttpRoute
    private var configuration: ?HttpRoute
    private let participants = ArrayList<Int64>()
    private var sealedValue = false
    private var references: Int64 = 0

    init(generation: UInt64, route: HttpRoute, side: HttpDnsRoute, cohort: HttpConfigurationCohort, guardDial: Bool) {
        this.generation = generation
        this.side = side
        this.cohort = cohort
        configuration = Some(route)
        opening = if (guardDial) { Some(route.guardSelectedDial(cohort.token)) } else { None<HttpRoute> }
    }

    prop openingRoute: HttpRoute {
        get() { if (let Some(guarded) <- opening) { guarded } else { route } }
    }
    prop revoked: Bool { get() { cohort.token.isCancellationRequested } }

    func isOn(leg: HttpDnsRoute): Bool {
        match ((side, leg)) {
            case (HttpDnsRoute.Origin, HttpDnsRoute.Origin) | (HttpDnsRoute.Proxy, HttpDnsRoute.Proxy) => true
            case _ => false
        }
    }

    func predates(next: HttpResolverEpoch): Bool { isOn(next.side) && generation < next.generation }

    func requireUnrevoked(): Unit {
        if (revoked) { throw IOException(IOErrorKind.Closed, 0) }
    }

    private func discardConfigurationIfRetired(): Unit {
        if (retired()) { configuration = None; opening = None }
    }

    prop route: HttpRoute { get() { configuration.getOrThrow() } }
    prop sealed: Bool { get() { sealedValue } }
    prop hasPins: Bool { get() { references != 0 } }

    func beginPlanning(thread: Int64): Unit { enterParticipant(thread); pin() }
    func endPlanning(thread: Int64): Unit { leaveParticipant(thread); release() }
    func enterParticipant(thread: Int64): Unit { participants.add(thread) }

    func leaveParticipant(thread: Int64): Unit {
        var index = participants.size
        while (index > 0) {
            index--
            if (participants[index] == thread) {
                let _ = participants.remove(at: index)
                return
            }
        }
    }

    func hasParticipant(thread: Int64): Bool {
        participants.contains(thread) || cohort.notificationOwner == Some(thread)
    }

    func seal(): Unit {
        sealedValue = true
        discardConfigurationIfRetired()
    }

    func pin(): Unit { references++ }
    func release(): Unit {
        references--
        discardConfigurationIfRetired()
    }
    func retired(): Bool { sealed && references == 0 }
}

class HttpResolverReservation {
    let side: HttpDnsRoute
    let current: HttpResolverEpoch
    let generation: UInt64

    init(side: HttpDnsRoute, current: HttpResolverEpoch, generation: UInt64) {
        this.side = side
        this.current = current
        this.generation = generation
    }
}

class HttpResolverEpochs {
    private static let RetainedLimit: Int64 = 64
    private static let FirstGeneration: UInt64 = 1
    private let policy: ?HttpProxyConfig
    private let retired = ArrayList<HttpResolverEpoch>(RetainedLimit)
    private var origin: HttpResolverEpoch
    private var proxy: ?HttpResolverEpoch
    private var last = FirstGeneration
    private var reserved: ?HttpResolverReservation = None
    private let guardDial: Bool

    init(route: HttpRoute, guardDial!: Bool = false) {
        let configured = route.proxyPolicy
        policy = configured
        this.guardDial = guardDial
        origin = HttpResolverEpoch(FirstGeneration, route.resolverLeg(HttpDnsRoute.Origin),
            HttpDnsRoute.Origin, HttpConfigurationCohort(), guardDial)
        proxy = configured.map { _ => HttpResolverEpoch(FirstGeneration, route.resolverLeg(HttpDnsRoute.Proxy),
            HttpDnsRoute.Proxy, HttpConfigurationCohort(), guardDial) }
    }

    func hasParticipant(thread: Int64): Bool {
        if (origin.hasParticipant(thread)) { return true }
        if (let Some(epoch) <- proxy && epoch.hasParticipant(thread)) { return true }
        retired.any({ epoch => epoch.hasParticipant(thread) })
    }

    func hasPins(): Bool {
        if (origin.hasPins || !retired.isEmpty()) { return true }
        if (let Some(epoch) <- proxy) { return epoch.hasPins }
        false
    }

    func forOrigin(target: HttpOrigin): HttpResolverEpoch {
        if (HttpRoute.matchingProxy(policy, target).isSome()) { proxy.getOrThrow() } else { origin }
    }

    func reserve(side: HttpDnsRoute): HttpResolverReservation {
        collect()
        if (reserved.isSome()) { throw IOException(IOErrorKind.Busy, 0) }
        let active = if (proxy.isSome()) { 2 } else { 1 }
        if (retired.size >= RetainedLimit - active || last == UInt64.Max) {
            throw IOException(IOErrorKind.LimitExceeded, 0)
        }
        let current = match (side) {
            case HttpDnsRoute.Origin => origin
            case HttpDnsRoute.Proxy => proxy.getOrThrow({ => IllegalStateException("The HTTP route has no proxy") })
        }
        let reservation = HttpResolverReservation(side, current, last + 1)
        reserved = Some(reservation)
        reservation
    }

    func candidate(reservation: HttpResolverReservation, route: HttpRoute, security!: Bool = false): HttpResolverEpoch {
        let cohort = if (security) { HttpConfigurationCohort() } else { reservation.current.cohort }
        HttpResolverEpoch(reservation.generation, route, reservation.side, cohort, guardDial)
    }

    func anyRetired(whereMatches: (HttpResolverEpoch) -> Bool): Bool { retired.any(whereMatches) }

    func publish(reservation: HttpResolverReservation, candidate: HttpResolverEpoch): Unit {
        if (let Some(owner) <- reserved && refEq(owner, reservation)) { () }
        else { throw IllegalStateException("Missing HTTP resolver replacement reservation") }
        retired.add(reservation.current)
        reservation.current.seal()

        match (reservation.side) {
            case HttpDnsRoute.Origin => origin = candidate
            case HttpDnsRoute.Proxy => proxy = Some(candidate)
        }
        last = candidate.generation
        collect()
    }

    func cancelReservation(reservation: HttpResolverReservation): Unit {
        if (let Some(owner) <- reserved && refEq(owner, reservation)) { reserved = None }
    }

    func unpin(epoch: HttpResolverEpoch): Unit {
        epoch.release()
        collectEpoch(epoch)
    }

    func endPlanning(epoch: HttpResolverEpoch, thread: Int64): Unit {
        epoch.endPlanning(thread)
        collectEpoch(epoch)
    }

    private func collectEpoch(epoch: HttpResolverEpoch): Unit {
        if (!epoch.retired()) { return }
        for (index in 0..retired.size) {
            if (refEq(retired[index], epoch)) { let _ = retired.remove(at: index); return }
        }
    }

    private func collect(): Unit {
        var index = retired.size
        while (index > 0) {
            index--
            if (retired[index].retired()) { let _ = retired.remove(at: index) }
        }
    }
}
