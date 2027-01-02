package oros.http

import oros.io.IOOptions

/* One handle per checkout. `authorize` is the ledger flip; `observe` is the
 * only route to the real terminal, and its settlement wakes parkers. */
class Http1PoolUpgradeTransfer <: Http1UpgradeTransfer {
    private let pool: Http1ClientPool
    private let entry: Http1PoolEntry
    private let generation: Int64
    private let connection: HttpClientConnection

    init(pool: Http1ClientPool, entry: Http1PoolEntry, generation: Int64,
        connection: HttpClientConnection) {
        this.pool = pool
        this.entry = entry
        this.generation = generation
        this.connection = connection
    }

    public func authorize(tunnel: HttpUpgradedDuplex, options: IOOptions): Unit {
        pool.authorizeTransfer(entry, generation, connection, tunnel, options)
    }

    /* Runs synchronously inside the owner's confirmed close/abort, so a parked
     * waiter is admitted by that same return rather than by any polling. */
    public func settle(fate: Http1TransportEnd): Unit { pool.settleTransfer(entry, fate) }
}

class Http1ConnectionCheckout <: Http1PoolLease {
    private let pool: Http1ClientPool
    private let entry: Http1PoolEntry
    private let generation: Int64

    init(pool: Http1ClientPool, entry: Http1PoolEntry, generation: Int64, connection: HttpClientConnection) {
        super(connection)
        this.pool = pool
        this.entry = entry
        this.generation = generation
    }

    public func authorizeDelivery(options: IOOptions): Unit { pool.authorizeDelivery(entry, generation, options) }
    public override func revocationFence(): ?HttpConfigurationFence {
        Some(pool.fenceFor(entry.epoch))
    }
    public func returnToPool(options: IOOptions): Bool { pool.returnLease(entry, generation, connection, options) }
    public func leaveCheckout(): Unit { pool.leaveCheckout(entry, generation) }
    public override func withResponseRelease<T>(body: () -> T): T {
        pool.withResponseRelease(entry, generation, body)
    }
    public func transferUpgraded(): ?Http1UpgradeTransfer {
        pool.transferHandle(entry, generation, connection)
    }
}
