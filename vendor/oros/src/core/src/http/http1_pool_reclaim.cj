package oros.http

import oros.io.IOOptions
import oros.net.NetworkConnectionPoolSnapshot
import oros.time.MonotonicInstant
import std.collection.ArrayList

class Http1PoolReclaimOwner {
    let origin: HttpOrigin
    let epoch: HttpRequestEpoch
    let requireFresh: Bool
    var waiter: ?Http1PoolWaiter = None
    var rechecking = false
    var reclaimed = false
    var slotActive = false

    init(origin: HttpOrigin, epoch: HttpRequestEpoch, requireFresh: Bool) {
        this.origin = origin
        this.epoch = epoch
        this.requireFresh = requireFresh
    }
}

enum Http1PoolReclaimDecision {
    | NoCandidate
    | NoNeed
    | SlotBusy
    | Batch(HttpIdleBatch)
}

/* Called under the owning pool's monitor; retirement batches run only after it is released. */
class Http1PoolReclaimer {
    private let entries: ArrayList<Http1PoolEntry>
    private let maximumSlots: Int64
    private var claimAction: ?(Http1PoolEntry) -> Unit = None
    private var retireAction: ?(Http1PoolEntry, IOOptions) -> Unit = None
    private var changeAction: ?() -> Unit = None
    private let slots = ArrayList<Http1PoolReclaimOwner>()

    init(entries: ArrayList<Http1PoolEntry>, maximumSlots: Int64) {
        this.entries = entries
        this.maximumSlots = maximumSlots
    }

    func install(claim: (Http1PoolEntry) -> Unit, retire: (Http1PoolEntry, IOOptions) -> Unit,
        changed: () -> Unit): Unit {
        claimAction = Some(claim)
        retireAction = Some(retire)
        changeAction = Some(changed)
    }

    func reusable(origin: HttpOrigin, epoch: HttpRequestEpoch, now: MonotonicInstant,
        config: Http1PoolPolicy, requireFresh: Bool): ?Http1PoolEntry {
        if (requireFresh) { return None }
        for (entry in entries) {
            if (entry.origin.sameOrigin(origin) && entry.phase == Http1PoolPhase.Idle &&
                entry.epoch.matches(epoch) && !isStale(entry, now, config)) { return Some(entry) }
        }
        None
    }

    func localConstraint(origin: HttpOrigin, config: Http1PoolPolicy): HttpIdleConstraint {
        var sameOrigin: Int64 = 0
        for (entry in entries) {
            if (entry.origin.sameOrigin(origin)) { sameOrigin++ }
        }
        if (sameOrigin >= config.maximumConnectionsPerOrigin) { HttpIdleConstraint.OriginFull }
        else if (entries.size >= config.maximumConnections) { HttpIdleConstraint.PoolFull }
        else { HttpIdleConstraint.AnySlot }
    }

    func hasStaleIdle(now: MonotonicInstant, config: Http1PoolPolicy): Bool {
        for (entry in entries) {
            if (entry.phase == Http1PoolPhase.Idle && entry.resourceCharge.isSome() && isStale(entry, now, config)) {
                return true
            }
        }
        false
    }

    func select(group: HttpAdmissionGroup, key: HttpResourceKey, options: IOOptions,
        owner: ?Http1PoolReclaimOwner, local: HttpIdleConstraint,
        candidates: Array<HttpIdleCandidate>): Http1PoolReclaimDecision {
        let kind = if (owner.isSome()) { HttpResourceKind.Connection } else { HttpResourceKind.Request }
        let staleTurn = kind == HttpResourceKind.Connection && local == HttpIdleConstraint.AnySlot &&
            (owner.map { turn => !turn.reclaimed } ?? false) && candidates.any({ candidate => candidate.stale })
        let constraint = if (staleTurn) { HttpIdleConstraint.PoolFull } else { local }
        match (group.selectIdle(key, kind, options, candidates, local: constraint)) {
            case None => Http1PoolReclaimDecision.NoCandidate
            case Some(indices) =>
                if (indices.isEmpty()) { return Http1PoolReclaimDecision.NoNeed }
                if (kind == HttpResourceKind.Connection) {
                    if (owner.isNone() || !claimSlot(owner.getOrThrow())) { return Http1PoolReclaimDecision.SlotBusy }
                }
                try {
                    Http1PoolReclaimDecision.Batch(claimBatch(indices, options))
                } catch (failure: Exception) {
                    if (kind == HttpResourceKind.Connection) { release(owner) }
                    throw failure
                } catch (failure: Error) {
                    if (kind == HttpResourceKind.Connection) { release(owner) }
                    throw failure
                }
        }
    }

    func requestBatch(group: HttpAdmissionGroup, key: HttpResourceKey, options: IOOptions,
        now: MonotonicInstant, config: Http1PoolPolicy, local: HttpIdleConstraint): ?HttpIdleBatch {
        match (select(group, key, options, None, local, idleCandidates(now, config))) {
            case Http1PoolReclaimDecision.NoCandidate | Http1PoolReclaimDecision.SlotBusy => None
            case Http1PoolReclaimDecision.NoNeed => Some(HttpIdleBatch([]))
            case Http1PoolReclaimDecision.Batch(batch) => Some(batch)
        }
    }

    func blocks(waiter: Http1PoolWaiter, current: ?Http1PoolReclaimOwner): Bool {
        for (owner in slots) {
            if (owner.origin.sameOrigin(waiter.origin)) {
                let isCurrent = current.map { turn => refEq(owner, turn) } ?? false
                let isTrigger = owner.waiter.map { trigger => refEq(trigger, waiter) } ?? false
                if (isCurrent && isTrigger) { continue }
                return true
            }
        }
        false
    }

    func ownsSlot(owner: Http1PoolReclaimOwner): Bool {
        for (active in slots) {
            if (active.origin.sameOrigin(owner.origin)) { return refEq(active, owner) }
        }
        true
    }

    func snapshot(at: MonotonicInstant, policy: ?Http1PoolPolicy, stopped: Bool,
        queued: Int64): NetworkConnectionPoolSnapshot {
        var leased: Int64 = 0
        var idle: Int64 = 0
        var connecting: Int64 = 0
        var draining: Int64 = 0
        for (entry in entries) {
            let sealed = stopped || entry.epoch.sealed
            match (entry.phase) {
                case Http1PoolPhase.Reserved => connecting++; if (sealed) { draining++ }
                case Http1PoolPhase.Active => leased++; if (sealed) { draining++ }
                case Http1PoolPhase.Idle =>
                    if (sealed || (policy.map { config => isStale(entry, at, config) } ?? false)) { draining++ } else { idle++ }
                case Http1PoolPhase.Retiring | Http1PoolPhase.Quarantined => draining++
                /* Held by a new protocol owner: never leased, never idle. */
                case Http1PoolPhase.Transferred => draining++
            }
        }
        NetworkConnectionPoolSnapshot(at, leasedConnections: leased, idleConnections: idle,
            connectingConnections: connecting, queuedRequests: queued, drainingConnections: draining)
    }

    func release(owner: ?Http1PoolReclaimOwner): Unit {
        if (let Some(active) <- owner && active.slotActive) {
            active.slotActive = false
            for (index in 0..slots.size) {
                if (refEq(slots[index], active)) {
                    slots.remove(at: index)
                    notifyChanged()
                    return
                }
            }
        }
    }

    private func claimSlot(owner: Http1PoolReclaimOwner): Bool {
        if (owner.slotActive || slots.size >= maximumSlots) { return false }
        for (active in slots) {
            if (active.origin.sameOrigin(owner.origin)) { return false }
        }
        slots.add(owner)
        owner.slotActive = true
        true
    }

    func idleCandidates(now: MonotonicInstant, config: Http1PoolPolicy): Array<HttpIdleCandidate> {
        let candidates = ArrayList<HttpIdleCandidate>()
        var index: Int64 = 0
        for (entry in entries) {
            if (entry.phase == Http1PoolPhase.Idle && entry.owner.isNone() && entry.connection.isSome() &&
                entry.transferred.isNone() && entry.resource.isNone() && entry.intermediate.isNone() &&
                entry.resourceCharge.isSome()) {
                candidates.add(HttpIdleCandidate(index, entry.resourceCharge.getOrThrow(),
                    entry.idleSince.getOrThrow(), isStale(entry, now, config)))
            }
            index++
        }
        candidates.toArray()
    }

    private func claimBatch(indices: Array<Int64>, options: IOOptions): HttpIdleBatch {
        let victims = ArrayList<Http1PoolEntry>(indices.size)
        for (index in indices) {
            if (index < 0 || index >= entries.size) {
                throw IllegalStateException("HTTP/1 idle selection returned an invalid entry")
            }
            let entry = entries[index]
            if (entry.phase != Http1PoolPhase.Idle || entry.owner.isSome() || entry.connection.isNone() ||
                entry.transferred.isSome() || entry.resource.isSome() || entry.intermediate.isSome() ||
                entry.resourceCharge.isNone()) {
                throw IllegalStateException("HTTP/1 idle selection changed before it was claimed")
            }
            victims.add(entry)
        }
        let actions = Array<() -> Unit>(victims.size, { index =>
            let victim = victims[index]
            { =>
                retireConnection(victim, options)
                if (victim.resourceCharge.isSome()) {
                    throw IllegalStateException("HTTP/1 idle connection retirement is unconfirmed")
                }
            }
        })
        let batch = HttpIdleBatch(actions)
        for (victim in victims) { markRetiring(victim) }
        batch
    }

    private func markRetiring(entry: Http1PoolEntry): Unit {
        let action = claimAction.getOrThrow()
        action(entry)
    }

    private func retireConnection(entry: Http1PoolEntry, options: IOOptions): Unit {
        let action = retireAction.getOrThrow()
        action(entry, options)
    }

    private func notifyChanged(): Unit {
        let action = changeAction.getOrThrow()
        action()
    }

    func isStale(entry: Http1PoolEntry, now: MonotonicInstant, config: Http1PoolPolicy): Bool {
        if (!refEq(now.domain, entry.bornAt.getOrThrow().domain)) { return true }
        now - entry.bornAt.getOrThrow() >= Http1MaximumReuseAge ||
            now - entry.idleSince.getOrThrow() >= config.idleTimeout
    }
}
