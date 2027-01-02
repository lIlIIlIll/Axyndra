package oros.http

import oros.concurrent.{CancellationPublication, TaskScope, spawnScoped}
import oros.io.IOOptions
import oros.net.Resolver
import oros.time.Clock
import std.collection.ArrayList
import std.sync.Monitor

// A prepared cutover owns the original stop publication. The pool records its
// notification owner alongside the physical claims, then delivers outside its gate.
class Http1ConfigurationRevocation {
    let cohort: HttpConfigurationCohort
    let ticket: CancellationPublication
    let boundary: String
    let finishLocked: () -> Unit

    init(cohort: HttpConfigurationCohort, boundary: String, finishLocked!: () -> Unit = { => () }) {
        this.cohort = cohort
        ticket = cohort.preparePublication()
        this.boundary = boundary
        this.finishLocked = finishLocked
    }
}

class Http1ConfigurationCutover {
    let selects: (Http1PoolEntry) -> Bool
    let seals: (Http1PoolWaiter) -> Bool
    let install: () -> Unit
    let revocation: ?Http1ConfigurationRevocation
    let targets = ArrayList<Http1PoolEntry>()

    init(selects: (Http1PoolEntry) -> Bool, seals: (Http1PoolWaiter) -> Bool, install: () -> Unit,
        revocation: ?Http1ConfigurationRevocation) {
        this.selects = selects
        this.seals = seals
        this.install = install
        this.revocation = revocation
    }
}

// Configuration state and result receipts are separate from the physical
// roster, but use its gate: committing a candidate and retiring entries never
// requires a second lock or a second pool.
class Http1Configurations {
    let resolvers: HttpResolverEpochs
    let tls: ?HttpClientTlsEpochs
    private let gate: Monitor
    private let clock: Clock

    init(route: HttpRoute, gate: Monitor, security: ?HttpClientSecurityBinding) {
        this.gate = gate
        clock = route.clock
        resolvers = HttpResolverEpochs(route, guardDial: true)
        tls = security.map { binding => HttpClientTlsEpochs.prepared(binding, role: HttpClientSecurityRole.Http1) }
    }

    func rotateResolver(pool: Http1ClientPool, resolver: Resolver, side: HttpDnsRoute, mode: HttpPoolRetirementMode,
        options: IOOptions): HttpResolverPublication {
        inPublicationScope(pool, mode, options, { entry => entry.resolverEpoch.isOn(side) }, { =>
            let reservation = synchronized(gate) { pool.requireAccepting(); resolvers.reserve(side) }
            try { publishResolver(pool, reservation, resolver, mode, options) }
            finally { synchronized(gate) { resolvers.cancelReservation(reservation); pool.signalAdmissionLocked() } }
        })
    }

    private func publishResolver(pool: Http1ClientPool, reservation: HttpResolverReservation, resolver: Resolver,
        mode: HttpPoolRetirementMode, options: IOOptions): HttpResolverPublication {
        let previous = reservation.current
        let route = previous.route.withResolver(resolver, side: reservation.side).resolverLeg(reservation.side)
        let security = mode == HttpPoolRetirementMode.SecurityReplacement
        let candidate = resolvers.candidate(reservation, route, security: security)
        let affected = { epoch: HttpResolverEpoch =>
            if (security) { epoch.predates(candidate) } else { refEq(epoch, previous) }
        }
        let selected = { entry: Http1PoolEntry => affected(entry.resolverEpoch) }
        let done = { => !resolvers.anyRetired(affected) }
        let own = { => resolvers.anyRetired({ epoch => affected(epoch) && epoch.hasParticipant(Thread.currentThread.id) }) }
        let receipt = HttpPoolRetirement({ => synchronized(gate) { done() } }, { wait =>
            pool.awaitSelectedConfiguration(selected, own, done, wait)
        })
        let publication = HttpResolverPublication(candidate.generation, receipt)
        let thread = Thread.currentThread.id
        let revocation = if (security) {
            Some(Http1ConfigurationRevocation(previous.cohort, "resolver-revoke",
                finishLocked: { => resolvers.endPlanning(previous, thread) }))
        } else { None<Http1ConfigurationRevocation> }
        let install = { =>
            if (security) { previous.beginPlanning(thread) }
            resolvers.publish(reservation, candidate)
            resolvers.cancelReservation(reservation)
        }
        let cutover = Http1ConfigurationCutover(selected, { waiter => affected(waiter.resolverEpoch) }, install, revocation)
        pool.commitConfiguration(cutover, options)
        publication.recordCleanup(pool.finishConfiguration(cutover, options))
        publication
    }

    func rotateTls(pool: Http1ClientPool, binding: HttpClientSecurityBinding, mode: HttpPoolRetirementMode,
        options: IOOptions): HttpTlsPublication {
        inPublicationScope(pool, mode, options, { entry => entry.epoch.tls.isSome() },
            { => rotateTlsOwned(pool, binding, mode, options) })
    }

    private func rotateTlsOwned(pool: Http1ClientPool, binding: HttpClientSecurityBinding, mode: HttpPoolRetirementMode,
        options: IOOptions): HttpTlsPublication {
        binding.claim()
        var reserved = false
        var committed = false
        try {
            HttpClientTlsEpochs.requireRole(binding, HttpClientSecurityRole.Http1)
            let ledger = tls.getOrThrow({ => IllegalStateException("The client has no prepared TLS binding") })
            let previous = synchronized(gate) { pool.requireAccepting(); ledger.reserve() }
            reserved = true
            let (cutover, publication, failure) = planTls(pool, ledger, previous, binding, mode)
            pool.commitConfiguration(cutover, options)
            committed = true
            let diagnostic = try { pool.finishConfiguration(cutover, options) }
                finally { pool.releaseReadyTls() }
            publication.recordCleanup(if (diagnostic.isSome()) { diagnostic } else { synchronized(gate) { failure() } })
            publication
        } finally {
            if (!committed) {
                if (reserved && let Some(ledger) <- tls) {
                    synchronized(gate) { ledger.cancelReservation(); pool.signalAdmissionLocked() }
                }
                let _ = captureHttpRetirementFailure(binding.retire)
            }
        }
    }

    private func planTls(pool: Http1ClientPool, ledger: HttpClientTlsEpochs, previous: HttpClientTlsEpoch,
        binding: HttpClientSecurityBinding, mode: HttpPoolRetirementMode):
        (Http1ConfigurationCutover, HttpTlsPublication, () -> ?() -> Nothing) {
        if (binding.contextVersion <= previous.binding.contextVersion) {
            throw IllegalArgumentException("Prepare a newer TLS context before replacing the client binding")
        }
        let security = mode == HttpPoolRetirementMode.SecurityReplacement
        let source = if (security) { HttpConfigurationCohort() } else { previous.cohort }
        let candidate = HttpClientTlsEpoch(previous.generation + 1, binding, source)
        let affected = { epoch: HttpClientTlsEpoch =>
            if (security) { epoch.generation < candidate.generation } else { refEq(epoch, previous) }
        }
        let selected = { entry: Http1PoolEntry =>
            if (let Some(epoch) <- entry.epoch.tls) { affected(epoch) } else { false }
        }
        let seals = { waiter: Http1PoolWaiter =>
            if (let Some(epoch) <- waiter.epoch.tls) { epoch.generation < candidate.generation } else { false }
        }
        let done = { => !ledger.any(affected) }
        let own = { => ledger.any({ epoch => affected(epoch) && epoch.hasParticipant(Thread.currentThread.id) }) }
        let failure = { => ledger.firstFailure(affected) }
        let settled = { =>
            if (let Some(raise) <- failure()) { raise() }
            done()
        }
        let receipt = HttpPoolRetirement({ => synchronized(gate) { done() } }, { wait =>
            pool.awaitSelectedConfiguration(selected, own, settled, wait)
        })
        let publication = HttpTlsPublication(candidate.generation, binding.contextVersion, receipt)
        let revocation = if (security) { Some(Http1ConfigurationRevocation(previous.cohort, "tls-revoke")) }
            else { None<Http1ConfigurationRevocation> }
        (Http1ConfigurationCutover(selected, seals, { => ledger.publish(candidate) }, revocation), publication, failure)
    }

    private func inPublicationScope<T>(pool: Http1ClientPool, mode: HttpPoolRetirementMode, options: IOOptions,
        selected: (Http1PoolEntry) -> Bool, work: () -> T): T {
        options.checkActive(clock)
        if (TaskScope.current().isSome()) { return work() }
        if (mode == HttpPoolRetirementMode.SecurityReplacement) { pool.checkConfigurationReentry(selected) }
        spawnScoped(work).await()
    }
}
