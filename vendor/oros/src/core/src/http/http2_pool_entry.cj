package oros.http

import oros.io.DirectResource
import oros.time.MonotonicInstant

enum Http2PoolPhase {
    | Opening
    | Serving
    | Disposing
    | Quarantined
}

enum PooledHttpTransport {
    | Unbound
    | Http1(HttpClientConnection)
    | Http2(Http2Connection)
}

class PooledHttp2 {
    let origin: HttpOrigin
    let epoch: HttpRequestEpoch
    let born: MonotonicInstant
    var reusable: Bool
    var phase = Http2PoolPhase.Opening
    var claimant: ?Thread = Some(Thread.currentThread)
    var wire: ?DirectResource = None
    var intermediate: ?HttpAssemblyRetirement = None
    // The opening owns this view across every notification-detach boundary.
    var openingView: ?Http2Stream = None
    var transport = PooledHttpTransport.Unbound
    var refreshGeneration: UInt64 = 0
    var streamSlots: ?Int64 = None
    var replacement: ?PooledHttp2 = None
    var resourceCharge: ?HttpResourceCharge = None
    var leases: Int64 = 1
    var idleSince: ?MonotonicInstant = None
    var yielding = false
    // Only the owner that claims dispatch can enqueue the pool drain. The
    // connection, not this claim, records whether its writer accepted it.
    var drainDispatched = false
    var firstHeadersCommitted = false
    var abortDispatched = false
    // A security publication selected this physical slot. The marker, not the
    // pool-wide generation latch, is what a deferred worker samples, so a
    // TLS/DNS replacement reaches a worker already inside disposal.
    var securitySelected = false
    var pinsReturned = false

    prop resolverEpoch: HttpResolverEpoch { get() { epoch.dns } }

    init(origin: HttpOrigin, epoch: HttpRequestEpoch, born: MonotonicInstant, reusable: Bool) {
        this.origin = origin
        this.epoch = epoch
        this.born = born
        this.reusable = reusable
    }

    func http2(): Http2Connection {
        if (let PooledHttpTransport.Http2(connection) <- transport) { return connection }
        throw IllegalStateException("physical HTTP slot does not own HTTP/2")
    }

    func expired(now: MonotonicInstant, policy: Http2PoolPolicy): Bool {
        if (now - born >= policy.connectionLifetime) { return true }
        if (let Some(idle) <- idleSince && leases == 0) { now - idle >= policy.idleTimeout } else { false }
    }
}
