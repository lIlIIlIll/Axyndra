/* Origin rotation adapted from Wirestack d496a242 src/internal/http1/pool_admission.cj (Apache-2.0).
 * The client gate owns the roster, waiter order and every physical selection.
 * Selection never probes another caller's stop token or mutates their accounting. */
package oros.http

import std.collection.ArrayList
import oros.io.{IOErrorKind, IOException, IOOptions}
import oros.time.MonotonicInstant

class Http2PoolRoster {
    private let policy: Http2PoolPolicy
    private let entries: ArrayList<PooledHttp2>
    private let admission: HttpAdmissionQueue<Http2PoolWaiter, Http2PoolPlan>
    private let reclaims = ArrayList<Http2ResourceReclamation>()
    private var yielding: ?(Http2PoolWaiter, PooledHttp2) = None

    init(policy: Http2PoolPolicy, entries: ArrayList<PooledHttp2>,
        admission: HttpAdmissionQueue<Http2PoolWaiter, Http2PoolPlan>) {
        this.policy = policy
        this.entries = entries
        this.admission = admission
    }

    func clearYield(affected: (Http2PoolWaiter) -> Bool): Unit {
        if (let Some((owner, entry)) <- yielding && affected(owner)) {
            entry.yielding = false
            yielding = None
        }
    }

    func ownsTurn(origin: HttpOrigin, queued: ?Http2PoolWaiter, now: MonotonicInstant): Bool {
        let first = admission.firstEligible({ pending =>
            plan(pending.origin, pending.epoch, pending.fresh, now).isSome() })
        if (let Some(next) <- first) {
            return queued.map { waiter => refEq(next, waiter) } ?? false
        }
        queued.isNone() && !admission.hasQueuedOrigin(origin)
    }

    /* Reuse, reclaim and opening eligibility compare the object identity of
     * both captured authorities, never their generation numbers alone. */
    func plan(origin: HttpOrigin, epoch: HttpRequestEpoch, fresh: Bool, now: MonotonicInstant):
        ?Http2PoolChoice {
        if (reclaims.any({ batch => batch.replacement.origin.sameOrigin(origin) })) { return None }
        var count: Int64 = 0
        var opening = false
        var crossOriginIdle: ?PooledHttp2 = None
        var sameOriginStale: ?PooledHttp2 = None
        var sameOriginFresh: ?PooledHttp2 = None
        for (entry in entries) {
            let same = entry.origin.sameOrigin(origin)
            let sameEpoch = entry.epoch.matches(epoch)
            if (same) { count++ }
            if (let Some(replacement) <- entry.replacement && replacement.origin.sameOrigin(origin)) {
                if (!same) { count++ }
                if (replacement.epoch.matches(epoch)) { opening = true }
            }
            match (entry.phase) {
                case Http2PoolPhase.Opening => if (same && sameEpoch) { opening = true }
                case Http2PoolPhase.Serving =>
                    if (entry.claimant.isSome()) { continue }
                    if (entry.yielding && !yieldedTo(entry, origin)) { continue }
                    let available = entry.streamSlots
                    if (same) {
                        if (!sameEpoch || !entry.reusable || entry.expired(now, policy) || available.isNone()) {
                            if (entry.leases == 0 && sameOriginStale.isNone()) { sameOriginStale = Some(entry) }
                        } else if (fresh) {
                            if (entry.leases == 0 && sameOriginFresh.isNone()) { sameOriginFresh = Some(entry) }
                        } else if (available.getOrThrow() > 0) { return Some(Http2PoolChoice.Open(entry)) }
                    } else if (entry.leases == 0 && crossOriginIdle.isNone()) { crossOriginIdle = Some(entry) }
                case _ => ()
            }
        }
        if (opening) { return None<Http2PoolChoice> }
        if (let Some(entry) <- sameOriginStale) { return Some(Http2PoolChoice.Reclaim(entry)) }
        if (entries.size < policy.maximumConnections && count < policy.maximumConnectionsPerOrigin) {
            return Some(Http2PoolChoice.Dial)
        }
        if (let Some(entry) <- sameOriginFresh) { return Some(Http2PoolChoice.Reclaim(entry)) }
        if (count >= policy.maximumConnectionsPerOrigin) { return None<Http2PoolChoice> }
        if (let Some(entry) <- crossOriginIdle) { return Some(Http2PoolChoice.Reclaim(entry)) }
        None<Http2PoolChoice>
    }

    func updateYield(now: MonotonicInstant): Unit {
        // Keep a starving origin's claim even as the selected physical slot
        // becomes idle. Clear it only when that waiter detaches.
        if (yielding.isSome()) { return }
        if (entries.size < policy.maximumConnections) { return }
        let blocked = admission.firstEligible({ pending =>
            if (plan(pending.origin, pending.epoch, pending.fresh, now).isSome()) { return false }
            var same: Int64 = 0
            for (entry in entries) {
                if (entry.origin.sameOrigin(pending.origin)) {
                    same++
                    match (entry.phase) { case Http2PoolPhase.Opening => return false; case _ => () }
                } else if (let Some(next) <- entry.replacement && next.origin.sameOrigin(pending.origin)) {
                    return false
                }
            }
            same < policy.maximumConnectionsPerOrigin
        })
        if (let Some(waiter) <- blocked) {
            for (entry in entries) {
                match (entry.phase) {
                    case Http2PoolPhase.Serving =>
                        if (!entry.origin.sameOrigin(waiter.origin)) {
                            entry.yielding = true
                            yielding = Some((waiter, entry))
                            return
                        }
                    case _ => ()
                }
            }
        }
    }

    private func yieldedTo(entry: PooledHttp2, origin: HttpOrigin): Bool {
        if (let Some((owner, target)) <- yielding) { refEq(entry, target) && owner.origin.sameOrigin(origin) }
        else { false }
    }

    private func candidates(now: MonotonicInstant, target: HttpOrigin): Array<HttpIdleCandidate> {
        let candidates = ArrayList<HttpIdleCandidate>()
        for (index in 0..entries.size) {
            let entry = entries[index]
            let serving = match (entry.phase) {
                case Http2PoolPhase.Serving => true
                case _ => false
            }
            if (!serving || entry.leases != 0 || entry.claimant.isSome() || (entry.yielding && !yieldedTo(entry, target)) ||
                entry.replacement.isSome() || entry.securitySelected) { continue }
            if (let Some(charge) <- entry.resourceCharge && let Some(since) <- entry.idleSince) {
                let safe = match (entry.transport) {
                    case PooledHttpTransport.Http2(connection) => connection.permitsIdleReclaim()
                    case PooledHttpTransport.Http1(_) => true
                    case _ => false
                }
                if (!safe) { continue }
                let stale = !entry.reusable || entry.expired(now, policy) || entry.epoch.sealed ||
                    entry.streamSlots.isNone()
                candidates.add(HttpIdleCandidate(index, charge, since, stale))
            }
        }
        candidates.toArray()
    }

    private func constraint(origin: HttpOrigin): HttpIdleConstraint {
        var same = 0
        for (entry in entries) { if (entry.origin.sameOrigin(origin)) { same++ } }
        if (same >= policy.maximumConnectionsPerOrigin) { return HttpIdleConstraint.OriginFull }
        if (entries.size >= policy.maximumConnections) { return HttpIdleConstraint.PoolFull }
        HttpIdleConstraint.AnySlot
    }

    func requestVictims(origin: HttpOrigin, key: HttpResourceKey, now: MonotonicInstant,
        options: IOOptions): ?Array<PooledHttp2> {
        if (!ownsTurn(origin, None, now) || reclaims.any({ batch => batch.replacement.origin.sameOrigin(origin) })) {
            return None
        }
        let group = policy.group.getOrThrow()
        let selected = group.selectIdle(key, HttpResourceKind.Request, options, candidates(now, origin),
            local: constraint(origin))
        selected.map { indexes => Array<PooledHttp2>(indexes.size, { i => entries[indexes[i]] }) }
    }

    // Called only after a local dial/reclaim decision. If the group itself is
    // exhausted, never park on a local condition waiting for another pool.
    func prepare(entry: PooledHttp2, options: IOOptions, ticket: ?HttpAdmissionTicket): ?Http2ResourceReclamation {
        let group = policy.group.getOrThrow()
        let key = HttpResourceKey(entry.origin, entry.epoch.openingRoute)
        let limit = constraint(entry.origin)
        if (limit == HttpIdleConstraint.AnySlot) {
            entry.resourceCharge = group.reserveResource(key, HttpResourceKind.Connection, options, ticket: ticket)
            if (entry.resourceCharge.isSome()) { return None }
        }
        let idle = candidates(entry.born, entry.origin)
        let selected = group.selectIdle(key, HttpResourceKind.Connection, options, idle, local: limit)
            .getOrThrow({ => throw IOException(IOErrorKind.Busy, 0) })
        if (selected.isEmpty()) {
            chargeReplacement(entry, options, ticket)
            return None
        }
        if (reclaims.size >= policy.maximumConnections) { throw IOException(IOErrorKind.Busy, 0) }
        let victims = Array<PooledHttp2>(selected.size, { i => entries[selected[i]] })
        let batch = Http2ResourceReclamation(victims, entry, ticket)
        reclaims.add(batch)
        return Some(batch)
    }

    func chargeReplacement(entry: PooledHttp2, options: IOOptions, ticket: ?HttpAdmissionTicket): Unit {
        let key = HttpResourceKey(entry.origin, entry.epoch.openingRoute)
        let group = policy.group.getOrThrow()
        if (constraint(entry.origin) != HttpIdleConstraint.AnySlot) { throw IOException(IOErrorKind.Busy, 0) }
        entry.resourceCharge = group.reserveResource(key, HttpResourceKind.Connection, options, ticket: ticket)
        if (entry.resourceCharge.isNone()) { throw IOException(IOErrorKind.Busy, 0) }
    }

    func seal(): Unit {
        admission.seal()
        withdraw({ _ => true })
    }

    // A detached waiter may still own a group ticket during physical disposal.
    func withdraw(affected: (HttpRequestEpoch) -> Bool): Unit {
        for (batch in reclaims) {
            if (let Some(ticket) <- batch.ticket && affected(batch.replacement.epoch)) { ticket.leave() }
        }
    }

    func endReclaim(batch: Http2ResourceReclamation): Unit {
        if (let Some(ticket) <- batch.ticket) { ticket.leave() }
        for (index in 0..reclaims.size) {
            if (refEq(reclaims[index], batch)) { reclaims.remove(at: index); return }
        }
    }
}
