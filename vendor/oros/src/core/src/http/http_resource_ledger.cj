package oros.http

import oros.text.asciiLower
import oros.time.SystemClock
import std.collection.{ArrayList, HashMap}
import std.deriving.Derive

@Derive[Equatable]
enum HttpResourceKind { | Connection | Request | Stream }

// Network identity, not a pool reuse key. Never retain the URL or proxy credentials.
struct HttpResourceKey <: Equatable<HttpResourceKey> & Hashable {
    let origin: HttpOriginKey
    let proxy: ?String

    init(target: HttpOrigin, route: HttpRoute) {
        origin = HttpOriginKey(asciiLower(target.host), target.port, target.isSecure)
        proxy = route.selectProxy(target).map { selected => selected.endpoint.identity }
    }

    public operator func ==(other: HttpResourceKey): Bool {
        origin == other.origin && proxy == other.proxy
    }

    public func hashCode(): Int64 {
        var hash = DefaultHasher()
        hash.write(origin.hashCode())
        if (let Some(endpoint) <- proxy) { hash.write(endpoint) }
        hash.finish()
    }
}

// All slots, including not-yet-active ones, count against the limits.
class HttpResourceRow {
    var connections = 0
    var requests = 0
    var streams = 0
    var liveConnections = 0
    var liveStreams = 0
    var peakConnections = 0
    var peakRequests = 0
    var peakStreams = 0

    func count(kind: HttpResourceKind): Int64 {
        match (kind) {
            case Connection => connections
            case HttpResourceKind.Request => requests
            case Stream => streams
        }
    }

    func reserve(kind: HttpResourceKind): Unit {
        match (kind) {
            case Connection =>
                connections++
                peakConnections = max(peakConnections, connections)
            case HttpResourceKind.Request =>
                requests++
                peakRequests = max(peakRequests, requests)
            case Stream =>
                streams++
                peakStreams = max(peakStreams, streams)
        }
    }

    func activate(kind: HttpResourceKind): Unit {
        match (kind) {
            case Connection => liveConnections++
            case Stream => liveStreams++
            case HttpResourceKind.Request => ()
        }
    }

    func release(kind: HttpResourceKind, live: Bool): Unit {
        match (kind) {
            case Connection =>
                connections--
                if (live) { liveConnections-- }
            case Stream =>
                streams--
                if (live) { liveStreams-- }
            case HttpResourceKind.Request => requests--
        }
    }

    func empty(): Bool { connections == 0 && requests == 0 && streams == 0 }
}

// One owner; retries of the same terminal operation do not return a second slot.
class HttpResourceCharge <: Http2StreamActivation {
    let key: HttpResourceKey
    let kind: HttpResourceKind
    let group: HttpAdmissionGroup
    var live: Bool
    var returned = false

    init(group: HttpAdmissionGroup, key: HttpResourceKey, kind: HttpResourceKind) {
        this.group = group
        this.key = key
        this.kind = kind
        live = kind == HttpResourceKind.Request
    }

    public func activate(): Unit { group.activateResource(this) }
    func release(): Unit { group.releaseResource(this) }
}

// Only the owning admission group's monitor may enter this ledger. No callback,
// user clock, or local pool lock is needed to read or change an accounting row.
class HttpResourceLedger {
    let policy: HttpResourcePolicy
    let total = HttpResourceRow()
    let origins = HashMap<HttpOriginKey, HttpResourceRow>()
    let routes = HashMap<HttpResourceKey, HttpResourceRow>()
    private let clock = SystemClock()

    init(policy: HttpResourcePolicy) { this.policy = policy }

    func hasCapacity(key: HttpResourceKey, kind: HttpResourceKind): Bool {
        let limits = policy.caps(kind)
        if (total.count(kind) >= limits.total) { return false }
        if (let Some(origin) <- origins.get(key.origin) && origin.count(kind) >= limits.perOrigin) { return false }
        if (let Some(route) <- routes.get(key)) { return route.count(kind) < limits.perRoute }
        routes.size < policy.maximumOwners
    }

    func reserve(group: HttpAdmissionGroup, key: HttpResourceKey, kind: HttpResourceKind): ?HttpResourceCharge {
        if (!hasCapacity(key, kind)) { return None }
        let charge = HttpResourceCharge(group, key, kind)
        let prior = origins.get(key.origin)
        let existing = routes.get(key)
        let origin = prior.getOrDefault({ => HttpResourceRow() })
        let route = existing.getOrDefault({ => HttpResourceRow() })
        var installed = false
        try {
            if (prior.isNone()) { origins[key.origin] = origin }
            if (existing.isNone()) {
                beforeRouteInsert(group)
                routes[key] = route
            }
            installed = true
        } finally {
            if (!installed) {
                if (existing.isNone()) { let _ = routes.remove(key) }
                if (prior.isNone()) { let _ = origins.remove(key.origin) }
            }
        }
        total.reserve(kind)
        origin.reserve(kind)
        route.reserve(kind)
        Some(charge)
    }

    @When[test]
    private func beforeRouteInsert(group: HttpAdmissionGroup): Unit {
        if (let Some(error) <- group.failNextResourceInsert) {
            group.failNextResourceInsert = None
            throw error
        }
    }

    @When[!test]
    private func beforeRouteInsert(_: HttpAdmissionGroup): Unit {}

    func activate(charge: HttpResourceCharge): Unit {
        if (charge.live || charge.returned) { return }
        charge.live = true
        total.activate(charge.kind)
        origins[charge.key.origin].activate(charge.kind)
        routes[charge.key].activate(charge.kind)
    }

    func release(charge: HttpResourceCharge): Unit {
        if (charge.returned) { return }
        charge.returned = true
        let key = charge.key
        let origin = origins[key.origin]
        let route = routes[key]
        total.release(charge.kind, charge.live)
        origin.release(charge.kind, charge.live)
        route.release(charge.kind, charge.live)
        if (route.empty()) { let _ = routes.remove(key) }
        if (origin.empty()) { let _ = origins.remove(key.origin) }
    }

    func snapshot(state: HttpAdmissionSnapshot): HttpResourceSnapshot {
        let at = clock.now()
        let byOrigin = ArrayList<HttpOriginUsage>(origins.size)
        let byRoute = ArrayList<HttpRouteUsage>(routes.size)
        for ((key, row) in origins) { byOrigin.add(HttpOriginUsage(key, row)) }
        for ((key, row) in routes) { byRoute.add(HttpRouteUsage(key, row)) }
        HttpResourceSnapshot(at, state, HttpResourceCounts(total), byOrigin.toArray(), byRoute.toArray())
    }
}
