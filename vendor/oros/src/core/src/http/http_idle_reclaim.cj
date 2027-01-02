package oros.http

import oros.time.MonotonicInstant
import std.collection.{ArrayList, HashMap}
import std.deriving.Derive

@Derive[Equatable]
enum HttpIdleConstraint { | AnySlot | PoolFull | OriginFull }

struct HttpIdleCandidate {
    HttpIdleCandidate(let index: Int64, let charge: HttpResourceCharge, let since: MonotonicInstant, let stale: Bool) {}
}

// A single owner row is evictable only if every charge on that row is accounted
// for by this pool's idle set. The most recently idled member dates the row.
private class IdleRoute {
    let indexes = ArrayList<Int64>()
    let first: Int64
    var since: MonotonicInstant
    var stale: Bool

    init(candidate: HttpIdleCandidate) {
        first = candidate.index
        since = candidate.since
        stale = candidate.stale
    }

    func add(candidate: HttpIdleCandidate): Unit {
        indexes.add(candidate.index)
        if (candidate.since > since) { since = candidate.since }
        stale = stale && candidate.stale
    }

    func precedes(other: IdleRoute): Bool {
        if (stale != other.stale) { return stale }
        if (since == other.since) { return first < other.first }
        since < other.since
    }
}

// Build the temporary route index only on the eviction path. All candidates
// stay owned by the local roster until the selected indices are claimed.
class HttpIdleSelection {
    private let candidates: Array<HttpIdleCandidate>
    private let rows = HashMap<HttpResourceKey, IdleRoute>()

    init(candidates: Array<HttpIdleCandidate>) {
        this.candidates = candidates
        for (candidate in candidates) {
            let key = candidate.charge.key
            if (let Some(row) <- rows.get(key)) { row.add(candidate) }
            else {
                let row = IdleRoute(candidate)
                row.add(candidate)
                rows[key] = row
            }
        }
    }

    func select(ledger: HttpResourceLedger, key: HttpResourceKey, kind: HttpResourceKind,
        local: HttpIdleConstraint): ?Array<Int64> {
        let limits = ledger.policy.caps(kind)
        let route = ledger.routes.get(key)
        let origin = ledger.origins.get(key.origin)
        let fullRoute = route.map { row => row.count(kind) >= limits.perRoute } ?? false
        let fullOrigin = origin.map { row => row.count(kind) >= limits.perOrigin } ?? false
        let full = ledger.total.count(kind) >= limits.total
        if (kind != HttpResourceKind.Connection && (full || fullOrigin || fullRoute)) { return None }
        let sameOrigin = fullOrigin || local == HttpIdleConstraint.OriginFull
        if (route.isNone() && ledger.routes.size >= ledger.policy.maximumOwners) {
            return wholeRoute(ledger, key, sameOrigin)
        }
        if (!fullRoute && !sameOrigin && !full && local == HttpIdleConstraint.AnySlot) {
            return Some(Array<Int64>())
        }
        return oneSlot(key, fullRoute, sameOrigin)
    }

    private func wholeRoute(ledger: HttpResourceLedger, key: HttpResourceKey, sameOrigin: Bool): ?Array<Int64> {
        var best: ?IdleRoute = None
        for ((owner, idle) in rows) {
            if (sameOrigin && owner.origin != key.origin) { continue }
            let row = ledger.routes[owner]
            if (row.requests != 0 || row.streams != 0 || row.connections != idle.indexes.size ||
                row.liveConnections != row.connections) { continue }
            if (let Some(current) <- best && !idle.precedes(current)) { continue }
            best = Some(idle)
        }
        best.map { selected => selected.indexes.toArray() }
    }

    private func oneSlot(key: HttpResourceKey, sameRoute: Bool, sameOrigin: Bool): ?Array<Int64> {
        var best: ?HttpIdleCandidate = None
        for (candidate in candidates) {
            let owner = candidate.charge.key
            if (sameRoute && owner != key || sameOrigin && owner.origin != key.origin) { continue }
            if (let Some(current) <- best) {
                if (current.stale && !candidate.stale) { continue }
                if (current.stale == candidate.stale && current.since <= candidate.since) { continue }
            }
            best = Some(candidate)
        }
        best.map { selected => [selected.index] }
    }
}

// All entries have already been claimed. No early return, including on Error.
class HttpIdleBatch {
    private let actions: Array<() -> Unit>
    init(actions: Array<() -> Unit>) { this.actions = actions }

    func run(): Unit {
        var first: ?Exception = None
        var program: ?Error = None
        for (action in actions) {
            try { action() }
            catch (failure: Exception) { if (first.isNone()) { first = Some(failure) } }
            catch (failure: Error) { if (program.isNone()) { program = Some(failure) } }
        }
        if (let Some(failure) <- program) { throw failure }
        if (let Some(failure) <- first) { throw failure }
    }
}
