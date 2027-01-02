package oros.http

import std.sync.{AtomicBool, Monitor}
import oros.io.IOOptions

/* The adaptive-selected HTTP/1 leg stays an ordinary response, not a physical
 * transfer. Its head writer, exchange wake, body reads and return path read the
 * same combined fence the H2 views use. */
class HttpAdaptiveH1Checkout <: Http1PoolLease {
    private let authorize: (IOOptions) -> Unit
    private let retirement: HttpAdaptiveH1Retirement
    private let leave: () -> Unit
    private let drain: () -> Unit
    private let fence: HttpConfigurationFence
    private let returned = AtomicBool(false)
    var unpublished: ?Http1Response = None

    init(connection: HttpClientConnection, authorize: (IOOptions) -> Unit, retirement: HttpAdaptiveH1Retirement,
        leave: () -> Unit, drain: () -> Unit, fence: HttpConfigurationFence) {
        super(connection)
        this.authorize = authorize
        this.retirement = retirement
        this.leave = leave
        this.drain = drain
        this.fence = fence
    }

    public func authorizeDelivery(options: IOOptions): Unit { authorize(options) }
    public override func revocationFence(): ?HttpConfigurationFence { Some(fence) }
    public func returnToPool(options: IOOptions): Bool {
        if (returned.swap(true)) { false } else { retirement.settle(options) }
    }
    public override func withResponseRelease<T>(body: () -> T): T { retirement.owner.run(body) }
    public func leaveCheckout(): Unit { leave() }
    public func markDraining(): Unit { drain() }
}

struct HttpAdaptiveH1Retirement {
    HttpAdaptiveH1Retirement(let settle: (IOOptions) -> Bool, let owner: Http2EpochRelease) {}
}

/* A held application response keeps both captured authorities pinned, so a
 * configuration receipt cannot turn retired while that body is still owned. */
class Http2EpochRelease {
    Http2EpochRelease(let gate: Monitor, let epochs: HttpResolverEpochs, let epoch: HttpRequestEpoch,
        let releaseBindings: () -> Unit) {}

    func run<T>(body: () -> T): T {
        let thread = Thread.currentThread.id
        let held: Bool = synchronized(gate) {
            let alreadyReturned = epoch.tls.map { security => security.sealed && !security.hasPins } ?? false
            if (alreadyReturned || epoch.dns.retired()) { false } else {
                epoch.dns.beginPlanning(thread)
                if (let Some(security) <- epoch.tls) { security.beginPlanning(thread) }
                true
            }
        }
        if (!held) { return body() }
        try { body() }
        finally {
            synchronized(gate) {
                epochs.endPlanning(epoch.dns, thread)
                if (let Some(security) <- epoch.tls) { security.endPlanning(thread) }
                gate.notifyAll()
            }
            // The last application owner just released its pin. A sealed
            // generation becomes retirable here, never by a receipt observer.
            if (epoch.tls.isSome()) { releaseBindings() }
        }
    }
}
