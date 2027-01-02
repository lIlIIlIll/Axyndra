package oros.http

import oros.io.{DirectResource, IOOptions}
import oros.time.MonotonicInstant
import std.deriving.Derive

@Derive[Equatable]
enum Http1PoolPhase {
    | Reserved
    | Active
    | Idle
    | Retiring
    | Quarantined
    /* A 101 handed the duplex to a new protocol owner. The charge stays until
     * that owner confirms physical retirement; the pool never reuses, retires
     * or waits on it. */
    | Transferred
}

/*
 * One admitted connection whose protocol handoff keeps its charge. `authorize`
 * flips the ledger entry under the pool gate, `observe` binds the single real
 * owner to the settlement that returns the charge. The pool holds the only
 * implementation; the HTTP/1 connection composes it without parsing again.
 */
abstract class Http1UpgradeTransfer {
    public func authorize(tunnel: HttpUpgradedDuplex, options: IOOptions): Unit
    public func settle(fate: Http1TransportEnd): Unit
}

class Http1PoolEntry {
    let origin: HttpOrigin
    let permitsReuse: Bool
    let epoch: HttpRequestEpoch
    prop resolverEpoch: HttpResolverEpoch { get() { epoch.dns } }
    var phase = Http1PoolPhase.Reserved
    var owner: ?Thread = Some(Thread.currentThread)
    var generation: Int64 = 1
    var connection: ?HttpClientConnection = None
    var transferred: ?HttpUpgradedDuplex = None
    var resource: ?DirectResource = None
    var resourceCharge: ?HttpResourceCharge = None
    var intermediate: ?HttpAssemblyRetirement = None
    var failure: ?() -> Nothing = None
    var bornAt: ?MonotonicInstant = None
    var idleSince: ?MonotonicInstant = None

    init(origin: HttpOrigin, epoch: HttpRequestEpoch, permitsReuse: Bool) {
        this.origin = origin
        this.epoch = epoch
        this.permitsReuse = permitsReuse
    }
}
