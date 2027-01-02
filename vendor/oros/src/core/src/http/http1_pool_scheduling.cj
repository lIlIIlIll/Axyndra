package oros.http

import oros.io.{IOErrorKind, IOException, IOOptions}
import oros.time.MonotonicInstant
import std.collection.ArrayList

enum Http1PoolStep {
    | Claim(Http1PoolAcquisition)
    | Reclaim(Http1PoolEntry)
    | ReclaimBatch(HttpIdleBatch)
    | Register(Http1PoolWaiter)
    | Recheck
    | Sleep(Int64, ?UInt64)
}


enum Http1PoolPlan {
    | Recheck
    | Reuse(Http1PoolEntry)
    | Dial(?HttpResourceCharge)
    | Batch(HttpIdleBatch)
    | Reclaim(Http1PoolEntry)
    | Wait
}

// The pool gate covers selection and the immediately following checkout. Only
// the pool publishes entries or leases; this planner owns no transport.
class Http1PoolScheduling {
    Http1PoolScheduling(private let entries: ArrayList<Http1PoolEntry>, private let config: Http1PoolPolicy,
        private let queue: HttpAdmissionQueue<Http1PoolWaiter, Http1PoolAcquisition>,
        private let reclaimer: Http1PoolReclaimer) {}

    func deferCheckout(owner: Http1PoolReclaimOwner, options: IOOptions,
        admissionEpoch: Int64, signal: () -> Unit): Http1PoolStep {
        owner.rechecking = false
        reclaimer.release(Some(owner))
        if (owner.waiter.isSome()) {
            return Http1PoolStep.Sleep(admissionEpoch, config.group.map { group => group.version() })
        }
        if (queue.watchedCount() >= config.maximumWaiters) {
            throw HttpAssemblyException(HttpAssemblyErrorCode.MessageFailed, "HTTP/1 connection pool waiter limit reached")
        }
        let waiter = Http1PoolWaiter(owner.origin, owner.epoch, owner.requireFresh)
        queue.watch(waiter, config.group, options)
        owner.waiter = Some(waiter)
        signal()
        Http1PoolStep.Register(waiter)
    }

    private func eligible(current: ?Http1PoolReclaimOwner, now: MonotonicInstant): ?Http1PoolWaiter {
        queue.firstEligible({ first =>
            if (reclaimer.blocks(first, current)) { return false }
            match (localPlan(first.origin, first.epoch, first.requireFresh, now)) {
                case Http1PoolPlan.Wait => false
                case _ => true
            }
        })
    }

    func choose(owner: Http1PoolReclaimOwner, options: IOOptions, now: MonotonicInstant): Http1PoolPlan {
        checkPoolAdmission(config.group, options)
        if (!reclaimer.ownsSlot(owner)) { return Http1PoolPlan.Wait }
        match ((eligible(Some(owner), now), owner.waiter)) {
            case (Some(first), Some(current)) => if (!refEq(first, current)) { return Http1PoolPlan.Wait }
            case (None, None) => ()
            case _ => return Http1PoolPlan.Wait
        }
        if (let Some(group) <- config.group && group.metered) {
            return metered(owner, options, group, now)
        }
        localPlan(owner.origin, owner.epoch, owner.requireFresh, now)
    }

    func claimForRequest(origin: HttpOrigin, key: HttpResourceKey, options: IOOptions,
        now: MonotonicInstant): ?HttpIdleBatch {
        if (eligible(None, now).isSome()) { return None }
        reclaimer.requestBatch(config.group.getOrThrow(), key, options, now, config,
            reclaimer.localConstraint(origin, config))
    }

    private func metered(owner: Http1PoolReclaimOwner, options: IOOptions, group: HttpAdmissionGroup,
        now: MonotonicInstant): Http1PoolPlan {
        let origin = owner.origin
        if (let Some(entry) <- reclaimer.reusable(origin, owner.epoch, now, config, owner.requireFresh)) {
            return Http1PoolPlan.Reuse(entry)
        }
        let local = reclaimer.localConstraint(origin, config)
        let key = HttpResourceKey(origin, owner.epoch.openingRoute)
        let ticket = owner.waiter.flatMap { waiter => waiter.groupTicket }
        if (local == HttpIdleConstraint.AnySlot && (owner.reclaimed || !reclaimer.hasStaleIdle(now, config))) {
            let charge = group.reserveResource(key, HttpResourceKind.Connection, options, ticket: ticket)
            if (charge.isSome()) { return Http1PoolPlan.Dial(charge) }
            if (owner.reclaimed) { throw IOException(IOErrorKind.Busy, 0) }
        }
        if (owner.reclaimed) { return Http1PoolPlan.Wait }
        // Detach the original park registration before claiming victims. A
        // failed detach then has no transport cleanup to abandon.
        if (owner.waiter.isSome() && !owner.rechecking) {
            owner.rechecking = true
            return Http1PoolPlan.Recheck
        }
        match (reclaimer.select(group, key, options, Some(owner), local, reclaimer.idleCandidates(now, config))) {
            case Http1PoolReclaimDecision.Batch(batch) =>
                owner.reclaimed = true
                Http1PoolPlan.Batch(batch)
            case Http1PoolReclaimDecision.NoNeed =>
                let charge = group.reserveResource(key, HttpResourceKind.Connection, options, ticket: ticket)
                if (charge.isNone()) { throw IOException(IOErrorKind.Busy, 0) }
                Http1PoolPlan.Dial(charge)
            case Http1PoolReclaimDecision.NoCandidate | Http1PoolReclaimDecision.SlotBusy =>
                if (local == HttpIdleConstraint.AnySlot) { throw IOException(IOErrorKind.Busy, 0) }
                Http1PoolPlan.Wait
        }
    }

    private func localPlan(origin: HttpOrigin, epoch: HttpRequestEpoch,
        requireFresh: Bool, now: MonotonicInstant): Http1PoolPlan {
        var cached: ?Http1PoolEntry = None
        var other: ?Http1PoolEntry = None
        for (entry in entries) {
            if (entry.phase == Http1PoolPhase.Idle &&
                (entry.epoch.sealed || reclaimer.isStale(entry, now, config))) {
                return Http1PoolPlan.Reclaim(entry)
            }
            if (entry.origin.sameOrigin(origin)) {
                if (entry.phase == Http1PoolPhase.Idle && entry.epoch.matches(epoch)) {
                    cached = Some(entry)
                }
            } else if (entry.phase == Http1PoolPhase.Idle) {
                if (other.isNone() || entry.idleSince.getOrThrow() < other.getOrThrow().idleSince.getOrThrow()) {
                    other = Some(entry)
                }
            }
        }
        let local = reclaimer.localConstraint(origin, config)
        if (let Some(live) <- cached) {
            if (!requireFresh) { return Http1PoolPlan.Reuse(live) }
            if (local != HttpIdleConstraint.AnySlot) { return Http1PoolPlan.Reclaim(live) }
        }
        if (local == HttpIdleConstraint.OriginFull) { return Http1PoolPlan.Wait }
        if (local == HttpIdleConstraint.AnySlot) { return Http1PoolPlan.Dial(None) }
        if (let Some(victim) <- other) { return Http1PoolPlan.Reclaim(victim) }
        Http1PoolPlan.Wait
    }

    func awaitTurn(step: () -> Http1PoolStep, retire: (Http1PoolEntry) -> Unit,
        park: (Int64) -> Unit, beforePark: () -> Unit): ?Http1PoolAcquisition {
        while (true) {
            match (step()) {
                case Http1PoolStep.Claim(value) => return Some(value)
                case Http1PoolStep.Recheck => return None
                case Http1PoolStep.Reclaim(entry) => retire(entry)
                case Http1PoolStep.ReclaimBatch(batch) => batch.run()
                case Http1PoolStep.Sleep(epoch, groupVersion) =>
                    beforePark()
                    if (let Some(version) <- groupVersion && let Some(group) <- config.group) {
                        group.waitForChange(version)
                    } else { park(epoch) }
                case Http1PoolStep.Register(_) => throw IllegalStateException("Already registered HTTP/1 waiter")
            }
        }
        throw IllegalStateException("Unreachable HTTP/1 pool wait state")
    }
}
