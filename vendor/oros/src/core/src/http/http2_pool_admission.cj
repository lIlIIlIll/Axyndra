/* Internal ownership records shared by strict and adaptive HTTP/2 pool admission. */
package oros.http

import std.collection.ArrayList
import std.deriving.Derive
import oros.concurrent.CancellationPublication
import oros.io.IOOptions
import oros.time.{Clock, MonotonicInstant}
import std.sync.AtomicBool

/* Wake forwarding only serves existing waits; admission reads the original
 * authorities at the commit. Graceful seals still permit earlier delivery. */
func epochFence(epoch: HttpRequestEpoch, pool!: ?AtomicBool = None): HttpConfigurationFence {
    HttpConfigurationFence(pool, Some(epoch.dns.cohort.token),
        tls: epoch.tls.map { security => security.cohort.token })
}

func requireEpochAdmission(epoch: HttpRequestEpoch): Unit {
    if (epoch.dns.sealed) { throw HttpResolverLegSealed() }
    if (let Some(security) <- epoch.tls) {
        if (security.sealed) { throw HttpResolverLegSealed() }
    }
}

func requireEpochDelivery(epoch: HttpRequestEpoch): Unit { epoch.requireUnrevoked() }

struct Http2PoolIntent {
    Http2PoolIntent(let origin: HttpOrigin, let epoch: HttpRequestEpoch, let fresh: Bool, let now: MonotonicInstant) {}

    func opening(): PooledHttp2 { PooledHttp2(origin, epoch, now, !fresh) }
}

enum Http2PoolPlan {
    | Dial(PooledHttp2)
    | Open(PooledHttp2)
    | Reclaim(PooledHttp2, PooledHttp2)
    | ResourceReclaim(Http2ResourceReclamation)
}

class Http2ResourceReclamation {
    let victims: Array<PooledHttp2>
    let replacement: PooledHttp2
    var started = false

    let ticket: ?HttpAdmissionTicket

    init(victims: Array<PooledHttp2>, replacement: PooledHttp2, ticket: ?HttpAdmissionTicket) {
        this.ticket = ticket
        this.victims = victims
        this.replacement = replacement
    }

    func run(actions: HttpIdleBatch, clock: Clock, options: IOOptions): Unit {
        if (let Some(waiting) <- ticket) {
            options.withStopNotifications(clock, waiting.leave, { =>
                started = true
                var completed = false
                try {
                    actions.run()
                    completed = true
                } finally { if (!completed) { waiting.leave() } }
            })
        } else {
            started = true
            actions.run()
        }
    }
}

enum Http2PoolChoice {
    | Dial
    | Open(PooledHttp2)
    | Reclaim(PooledHttp2)
}

class Http2PoolWaiter <: HttpPoolWaiter<Http2PoolPlan> {
    let fresh: Bool
    let epoch: HttpRequestEpoch
    prop resolverEpoch: HttpResolverEpoch { get() { epoch.dns } }
    // A grant can move the ticket into a batch before the old wake detaches.
    func withdrawReclaimTicket(): Unit {
        if (let Some(Http2PoolPlan.ResourceReclaim(batch)) <- granted &&
            let Some(ticket) <- batch.ticket) { ticket.leave() }
    }

    init(origin: HttpOrigin, epoch: HttpRequestEpoch, fresh: Bool) {
        super(origin)
        this.epoch = epoch
        this.fresh = fresh
    }
}

/* Accepting admits new starts; Draining refuses starts but delivers work that
 * already won one; Revoking additionally denies delivery. Escalation is one
 * way, and the latch changes eligibility, never physical accounting. */
@Derive[Equatable]
enum Http2Generation { | Accepting | Draining | Revoking }

enum Http2GenerationAction { | NoAction | Drain | Revoke }

/* One selective configuration cutover over the existing roster. Targets are
 * claimed under the pool gate; their retirement and stop delivery run outside. */
class Http2ConfigurationRevocation {
    let cohort: HttpConfigurationCohort
    let ticket: CancellationPublication
    let boundary: String
    let finishLocked: () -> Unit

    init(cohort: HttpConfigurationCohort, boundary: String, finishLocked!: () -> Unit = { => () }) {
        this.cohort = cohort
        this.ticket = cohort.preparePublication()
        this.boundary = boundary
        this.finishLocked = finishLocked
    }
}

enum Http2SelectionAction { | Claim | Escalate | Skip }

class Http2ConfigurationCutover {
    let selects: (HttpRequestEpoch) -> Bool
    let seals: (Http2PoolWaiter) -> Bool
    let install: () -> Unit
    let revocation: ?Http2ConfigurationRevocation
    let security: Bool
    let targets = ArrayList<PooledHttp2>()

    init(selects: (HttpRequestEpoch) -> Bool, seals: (Http2PoolWaiter) -> Bool, install: () -> Unit,
        revocation: ?Http2ConfigurationRevocation, security: Bool) {
        this.selects = selects
        this.seals = seals
        this.install = install
        this.revocation = revocation
        this.security = security
    }
}

// Pool gate publishes completion only after the terminal worker's scope drains.
class Http2DnsDisposal {
    var retired = false
    var finished = false
    var failure: ?() -> Nothing = None
}

class Http2DisposalAttempt {
    var beforeTerminal = false
    func beginTerminal(): Unit { beforeTerminal = false }
}

/* One settled application view of the current generation. The record outlives
 * the connection's stream-registry entry, so a fully received unread body
 * stays reachable for revocation after wire detachment. */
class Http2PooledView {
    let stream: Http2Stream
    let epoch: HttpRequestEpoch
    var published = false

    init(stream: Http2Stream, epoch: HttpRequestEpoch) {
        this.stream = stream
        this.epoch = epoch
    }
}
