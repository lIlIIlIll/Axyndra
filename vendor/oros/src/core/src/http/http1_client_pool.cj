package oros.http

import oros.concurrent.{CancellationSource, CancellationToken, TaskScope}
import oros.io.{DirectResource, IOErrorKind, IOException, IOOptions}
import oros.net.{NetworkConnectionPoolSnapshot, Resolver}
import oros.time.{Clock, MonotonicInstant}
import std.collection.ArrayList
import std.sync.{AtomicBool, Monitor}

enum Http1PoolAcquisition {
    | Reuse(Http1PoolLease)
    | Dial(Http1PoolEntry)
}


private enum Http1PoolReturn {
    | Reusable
    | Retire(Bool)
    | Discarded
}

/* One ledger covers hard-bound configured pools and the default path's
 * one retained connection plus one charged, transactional replacement. */
class Http1ClientPool {
    private let clock: Clock
    private let baseRoute: HttpRoute
    private let configurations: Http1Configurations
    private prop resolverEpochs: HttpResolverEpochs { get() { configurations.resolvers } }
    private prop tlsEpochs: ?HttpClientTlsEpochs { get() { configurations.tls } }
    private let limits: HttpLimits
    private let readSize: Int64
    private let policy: ?Http1PoolPolicy
    /* D-037: one logical request ledger per client, never shared with the
     * physical connection slots below. Absent unless the policy opted in. */
    let requests: ?HttpRequestLedger
    private let admission: ?HttpAdmissionQueue<Http1PoolWaiter, Http1PoolAcquisition>
    private let entries = ArrayList<Http1PoolEntry>(2)
    private let gate = Monitor()
    private let scheduling: ?Http1PoolScheduling
    private let reclaimer: Http1PoolReclaimer
    private let lifetime = CancellationSource()
    let revoked = AtomicBool(false)
    private var generationReceipt: ?HttpPoolRetirement = None
    private var generationRetired = false
    private var notifying: ?Thread = None
    private var closed = false
    private var retiring = false
    private var rosterVersion: Int64 = 0
    private var closeDone = false
    private var closeError: ?() -> Nothing = None
    private var closeEpoch: Int64 = 0
    private var admissionEpoch: Int64 = 0

    init(route: HttpRoute, limits: HttpLimits, readSize: Int64, policy: ?Http1PoolPolicy,
        security!: ?HttpClientSecurityBinding = None) {
        if (let Some(physical) <- policy && let Some(group) <- physical.group && group.metered) {
            checkResourceRoute(route, group, physical.requests)
        }
        this.clock = route.clock
        baseRoute = route
        configurations = Http1Configurations(route, gate, security)
        this.limits = limits
        this.readSize = readSize
        this.policy = policy
        requests = if (let Some(physical) <- policy && let Some(config) <- physical.requests) {
            Some(HttpRequestLedger(config, gate, clock, group: physical.group))
        } else { None<HttpRequestLedger> }
        admission = if (policy.isSome()) { Some(HttpAdmissionQueue<Http1PoolWaiter, Http1PoolAcquisition>()) }
            else { None }
        reclaimer = Http1PoolReclaimer(entries, policy.map { physical => physical.maximumConnections } ?? 0)
        scheduling = if (let Some(config) <- policy) {
            Some(Http1PoolScheduling(entries, config, admission.getOrThrow(), reclaimer))
        } else { None<Http1PoolScheduling> }
        reclaimer.install(
            { entry => claimRetiringLocked(entry) },
            { entry, options => retireConnection(entry, options, aborting: true) },
            { => signalAdmissionLocked() })
        if (let Some(physical) <- policy && let Some(group) <- physical.group && group.metered) {
            requests.getOrThrow().bindResources(route, claimIdleForRequest, physical.maximumConnections)
        }
    }

    func checkRequestRoute(origin: HttpOrigin): Unit {
        if (!origin.isSecure || tlsEpochs.isSome()) { return }
        let route = synchronized(gate) { resolverEpochs.forOrigin(origin).openingRoute }
        if (route.selection(origin) == HttpRouteSelection.Refused) { route.refuse(origin) }
    }

    func withResolverEpoch<T>(origin: HttpOrigin, body: (HttpRequestEpoch) -> T, rawProxy!: Bool = false): T {
        let thread = Thread.currentThread.id
        let epoch = synchronized(gate) {
            let dns = resolverEpochs.forOrigin(origin)
            let security = if (let Some(ledger) <- tlsEpochs && origin.isSecure &&
                !(rawProxy && dns.isOn(HttpDnsRoute.Proxy))) {
                requireAccepting()
                ledger.current
            } else { None<HttpClientTlsEpoch> }
            let pair = HttpRequestEpoch(dns, security)
            beginPlanningLocked(pair, thread)
            pair
        }
        try { body(epoch) }
        finally {
            synchronized(gate) { endPlanningLocked(epoch, thread) }
            if (epoch.tls.isSome()) { releaseReadyTls() }
        }
    }

    func withResponseRelease<T>(entry: Http1PoolEntry, generation: Int64, body: () -> T): T {
        let thread = Thread.currentThread.id
        let registered = synchronized(gate) {
            if (entry.phase == Http1PoolPhase.Active && entry.generation == generation) {
                beginPlanningLocked(entry.epoch, thread)
                true
            } else { false }
        }
        try { body() }
        finally {
            if (registered) {
                synchronized(gate) { endPlanningLocked(entry.epoch, thread) }
                if (entry.epoch.tls.isSome()) { releaseReadyTls() }
            }
        }
    }

    func canRetry(epoch: HttpRequestEpoch): Bool {
        synchronized(gate) { !closed && !retiring && !epoch.sealed }
    }

    func fenceFor(epoch: HttpRequestEpoch, opening!: Bool = false): HttpConfigurationFence {
        let tlsToken: ?CancellationToken = if (let Some(security) <- epoch.tls) { Some(security.cohort.token) } else { None }
        let closing = if (opening) { tlsEpochs.map { ledger => ledger.closing } } else { None<AtomicBool> }
        HttpConfigurationFence(Some(revoked), Some(epoch.dns.cohort.token), tls: tlsToken, closing: closing)
    }

    private func beginPlanningLocked(epoch: HttpRequestEpoch, thread: Int64): Unit {
        epoch.dns.beginPlanning(thread)
        try {
            if (let Some(security) <- epoch.tls) { security.beginPlanning(thread) }
        } catch (failure: Error) { resolverEpochs.endPlanning(epoch.dns, thread); throw failure }
    }

    private func endPlanningLocked(epoch: HttpRequestEpoch, thread: Int64): Unit {
        resolverEpochs.endPlanning(epoch.dns, thread)
        if (let Some(security) <- epoch.tls) { security.endPlanning(thread) }
        if (epoch.sealed) { signalAdmissionLocked() }
    }

    func releaseReadyTls(): Unit {
        let ledger = match (tlsEpochs) {
            case Some(value) => value
            case None => return
        }
        let thread = Thread.currentThread.id
        while (true) {
            let next = synchronized(gate) { ledger.claimReady(thread) }
            if (let Some(epoch) <- next) {
                let failure = captureHttpRetirementFailure(epoch.binding.retire)
                synchronized(gate) { ledger.settle(epoch, failure); signalAdmissionLocked() }
            } else { return }
        }
    }

    func acquire(origin: HttpOrigin, epoch: HttpRequestEpoch, options: IOOptions, evidence: ?Http1AttemptEvidence,
        proxyPlan: ?Http1ProxyRequest, fresh!: Bool = false): Http1PoolLease {
        let requireFresh = fresh || !(proxyPlan.map { plan => plan.allowReuse } ?? true)
        let acquisition = if (policy.isSome()) { configuredAcquire(origin, epoch, options, requireFresh) }
            else { reserve(origin, epoch, requireFresh) }
        match (acquisition) {
            case Http1PoolAcquisition.Reuse(lease) => startReused(lease, epoch, options)
            case Http1PoolAcquisition.Dial(entry) => assemble(entry, options, evidence, proxyPlan)
        }
    }

    private func startReused(lease: Http1PoolLease, epoch: HttpRequestEpoch, options: IOOptions): Http1PoolLease {
        var started = false
        try {
            options.checkActive(clock)
            synchronized(gate) { requireAccepting(); requireUnsealed(epoch) }
            started = true
            lease
        } finally {
            if (!started) {
                try { lease.returnAfterFailure(options) } finally { lease.leaveCheckout() }
            }
        }
    }

    private func reserve(origin: HttpOrigin, epoch: HttpRequestEpoch, requireFresh: Bool): Http1PoolAcquisition {
        synchronized(gate) {
            requireAccepting()
            requireUnsealed(epoch)
            if (entries.size != 0) {
                let existing = entries[0]
                if (entries.size != 1 || existing.phase != Http1PoolPhase.Idle) {
                    throw HttpAssemblyException(HttpAssemblyErrorCode.MessageFailed,
                        "HTTP/1 client already has an in-flight or unretired connection")
                }
                if (existing.origin.sameOrigin(origin) && existing.epoch.matches(epoch) && !requireFresh) {
                    return Http1PoolAcquisition.Reuse(checkoutLocked(existing))
                }
            }
            let entry = Http1PoolEntry(origin, epoch, !requireFresh)
            let request = Http1PoolAcquisition.Dial(entry)
            entries.add(entry)
            epoch.pin()
            rosterVersion++
            signalAdmissionLocked()
            request
        }
    }

    private func assemble(entry: Http1PoolEntry, options: IOOptions, evidence: ?Http1AttemptEvidence,
        proxyPlan: ?Http1ProxyRequest): Http1PoolLease {
        var settled = false
        try {
            let duplex = options.withAdditionalCancellation(lifetime.token, { root =>
                fenceFor(entry.epoch).withWake(root, { child => openReservedWire(entry, child, evidence, proxyPlan) })
            })
            let born = if (policy.isSome()) { Some(clock.now()) } else { None<MonotonicInstant> }
            let connection = HttpClientConnection(entry.origin, duplex, limits: limits, readSize: readSize)
            let previous = synchronized(gate) {
                requireReservationLocked(entry)
                entry.epoch.requireUnrevoked()
                if (policy.isSome() || entries.size == 1 || entries[0].phase != Http1PoolPhase.Idle) { None<Http1PoolEntry> }
                else {
                    let old = entries[0]
                    claimRetiringLocked(old)
                    Some(old)
                }
            }
            if (let Some(old) <- previous) { retireConnection(old, options, aborting: true) }
            beforeBoundary("checkout")
            options.checkActive(clock)
            let result = synchronized(gate) {
                requireReservationLocked(entry)
                entry.epoch.requireUnrevoked()
                if (options.token.isCancellationRequested) { throw IOException(IOErrorKind.Cancelled, 0) }
                entry.bornAt = born
                checkoutLocked(entry, assembled: Some(connection))
            }
            settled = true
            result
        } catch (failure: Exception) {
            if (!settled && entry.epoch.tls.isSome()) {
                settled = true
                if (let Some(raise) <- settleReservation(entry, evidence)) {
                    throw Http1ExchangeRetirementFailure(failure, raise)
                }
            }
            throw failure
        } finally {
            if (!settled) { let _ = settleReservation(entry, evidence) }
            if (entry.epoch.tls.isSome()) { releaseReadyTls() }
        }
    }

    private func settleReservation(entry: Http1PoolEntry, evidence: ?Http1AttemptEvidence): ?() -> Nothing {
        let (retired, diagnostic) = abandonReservation(entry)
        if (retired && diagnostic.isNone() && let Some(record) <- evidence) { record.confirmAssemblyRetirement() }
        diagnostic
    }

    private func openReservedWire(entry: Http1PoolEntry, child: IOOptions, evidence: ?Http1AttemptEvidence,
        plan: ?Http1ProxyRequest): HttpDuplex {
        child.checkActive(clock)
        synchronized(gate) { requireAccepting(); requireUnsealed(entry.epoch); requireReservationLocked(entry) }
        let route = entry.epoch.openingRoute
        let wired = try {
            let metered = policy.map { config => config.group.map { group => group.metered } ?? false } ?? false
            let receipt = if (metered || entry.epoch.tls.isSome() ||
                route.needsHttp1OpeningReceipt(entry.origin, plan)) {
                let ownership = HttpAssemblyRetirement(trackOpeningAbort: true, trackTcp: true,
                    trackRetiredDiagnostic: entry.epoch.tls.isSome())
                synchronized(gate) { entry.intermediate = Some(ownership) }
                Some(ownership)
            } else { None<HttpAssemblyRetirement> }
            let wire = if (let Some(security) <- entry.epoch.tls) {
                let opening = HttpPreparedTlsOpening(security, receipt.getOrThrow(), fenceFor(entry.epoch, opening: true))
                route.assemblePreparedHttp1(entry.origin, child, plan, opening, limits, readSize)
            } else { route.assembleForRequest(entry.origin, child, plan, limits: limits, readSize: readSize, charged: receipt) }
            if (let Some(owner) <- receipt) { owner.finishOpening() }
            wire
        } catch (failure: Exception) {
            if (let Some(record) <- evidence) { record.record(Http1RequestFailureStage.Assembly, failure) }
            throw failure
        }
        // A late success must become the original owner's cleanup before it is refused.
        synchronized(gate) {
            entry.resource = Some(wired.resource)
            if (let Some(charge) <- entry.resourceCharge) { charge.activate() }
            entry.intermediate = None
            entry.epoch.requireUnrevoked()
            requireServing()
        }
        child.checkActive(clock)
        wired
    }

    private func requireReservationLocked(entry: Http1PoolEntry): Unit {
        requireServing()
        if (entry.phase != Http1PoolPhase.Reserved) {
            throw IllegalStateException("HTTP/1 assembly lost its reservation")
        }
    }

    private func checkoutLocked(entry: Http1PoolEntry, assembled!: ?HttpClientConnection = None): Http1PoolLease {
        let generation = entry.generation + 1
        let thread = Thread.currentThread
        let connection = if (let Some(newConnection) <- assembled) { newConnection } else { entry.connection.getOrThrow() }
        let lease = Http1ConnectionCheckout(this, entry, generation, connection)
        // Until checkout wins, only the raw terminal is recorded: an
        // unpublished wrapper must not block recovery of a refused abort.
        if (assembled.isSome()) {
            entry.connection = assembled
            entry.resource = None
        }
        entry.phase = Http1PoolPhase.Active
        entry.generation = generation
        entry.owner = Some(thread)
        rosterVersion++
        signalAdmissionLocked()
        lease
    }

    func leaveCheckout(entry: Http1PoolEntry, generation: Int64): Unit {
        synchronized(gate) {
            if (entry.phase == Http1PoolPhase.Active && entry.generation == generation) {
                entry.owner = None
            }
        }
    }

    func authorizeDelivery(entry: Http1PoolEntry, generation: Int64, options: IOOptions): Unit {
        beforeBoundary("deliver")
        authorizePublication(options, { =>
            entry.epoch.requireUnrevoked()
            if (entry.phase != Http1PoolPhase.Active || entry.generation != generation) {
                throw HttpAssemblyException(HttpAssemblyErrorCode.MessageFailed, "HTTP/1 response lost its connection lease")
            }
        })
    }

    @When[!test]
    private func beforeBoundary(_: String): Unit { () }
    @When[test]
    var boundary: (String) -> Unit = { _ => () }
    @When[test]
    private func beforeBoundary(at: String): Unit { boundary(at) }

    /*
     * The only way a 101 leaves this ledger. `authorize` runs under the pool
     * gate exactly like `authorizeDelivery`, moving the already-charged entry
     * Active -> Transferred; the same generation must still be valid, so a
     * concurrent retire or close wins by invalidating it first.
     */
    func transferHandle(entry: Http1PoolEntry, generation: Int64,
        connection: HttpClientConnection): ?Http1UpgradeTransfer {
        Http1PoolUpgradeTransfer(this, entry, generation, connection)
    }

    func authorizeTransfer(entry: Http1PoolEntry, generation: Int64,
        connection: HttpClientConnection, tunnel: HttpUpgradedDuplex, options: IOOptions): Unit {
        beforeBoundary("transfer")
        authorizePublication(options, { =>
            entry.epoch.requireUnrevoked()
            if (entry.phase != Http1PoolPhase.Active || entry.generation != generation ||
                !refEq(entry.connection.getOrThrow(), connection)) {
                throw HttpAssemblyException(HttpAssemblyErrorCode.MessageFailed,
                    "HTTP/1 protocol switch lost its connection lease")
            }
            entry.phase = Http1PoolPhase.Transferred
            entry.owner = None
            entry.transferred = Some(tunnel)
            rosterVersion++
            signalAdmissionLocked()
        })
    }

    private func authorizePublication(options: IOOptions, commit: () -> Unit): Unit {
        let timed = options.deadline.isSome()
        while (true) {
            let version = if (timed) { synchronized(gate) { admissionEpoch } } else { 0 }
            // Clock methods can reenter the pool. The sampled deadline only
            // grants authority against the admission state it actually saw.
            options.checkActive(clock)
            synchronized(gate) {
                if (timed && version != admissionEpoch) { continue }
                if (options.token.isCancellationRequested) { throw IOException(IOErrorKind.Cancelled, 0) }
                requireServing()
                commit()
                return
            }
        }
    }

    /* Exactly one settlement per transferred entry: confirm or hold. */
    func settleTransfer(entry: Http1PoolEntry, fate: Http1TransportEnd): Unit {
        synchronized(gate) {
            match (fate) {
                case Http1TransportEnd.Retired =>
                    removeLocked(entry)
                case Http1TransportEnd.Unconfirmed(failure) =>
                    if (!closed) {
                        entry.phase = Http1PoolPhase.Quarantined
                        entry.owner = None
                        entry.failure = failure
                        signalAdmissionLocked()
                    }
                case _ =>
                    if (!closed) {
                        entry.phase = Http1PoolPhase.Quarantined
                        entry.owner = None
                        entry.failure = Some({ => throw HttpAssemblyException(HttpAssemblyErrorCode.MessageFailed,
                            "HTTP/1 transferred transport retirement is unconfirmed") })
                        signalAdmissionLocked()
                    }
            }
            rosterVersion++
            signalAdmissionLocked()
        }
        if (entry.epoch.tls.isSome()) { releaseReadyTls() }
    }

    func returnLease(entry: Http1PoolEntry, generation: Int64, connection: HttpClientConnection, options: IOOptions): Bool {
        synchronized(gate) {
            if (entry.phase != Http1PoolPhase.Active || entry.generation != generation) { return false }
            entry.owner = Some(Thread.currentThread)
        }
        try { finishLeaseReturn(entry, generation, connection, options) }
        finally {
            leaveCheckout(entry, generation)
            if (entry.epoch.tls.isSome()) { releaseReadyTls() }
        }
    }

    private func finishLeaseReturn(entry: Http1PoolEntry, generation: Int64, connection: HttpClientConnection,
        options: IOOptions): Bool {
        beforeBoundary("return")
        let (reusable, fate) = connection.poolReturnEvidence()
        var clockFailure: ?() -> Nothing = None
        let now: ?MonotonicInstant = try {
            if (reusable && entry.permitsReuse && policy.isSome()) {
                let sample = clock.now()
                if (!refEq(sample.domain, entry.bornAt.getOrThrow().domain)) {
                    throw IllegalArgumentException("HTTP/1 pool clock changed domains during checkout")
                }
                Some(sample)
            } else { None<MonotonicInstant> }
        } catch (failure: Exception) {
            clockFailure = Some({ => throw failure })
            None<MonotonicInstant>
        } catch (failure: Error) {
            clockFailure = Some({ => throw failure })
            None<MonotonicInstant>
        }
        let result = synchronized(gate) {
            if (entry.phase != Http1PoolPhase.Active || entry.generation != generation) {
                Http1PoolReturn.Discarded
            } else {
                settleActiveLeaseLocked(entry, reusable, fate, now)
            }
        }
        match (result) {
            case Http1PoolReturn.Reusable => true
            case Http1PoolReturn.Discarded => false
            case Http1PoolReturn.Retire(aborting) =>
                if (let Some(raise) <- clockFailure) {
                    try { retireConnection(entry, options, aborting: true) } catch (_: Exception) {} catch (_: Error) {}
                    raise()
                }
                retireConnection(entry, options, aborting: aborting)
                false
        }
    }

    private func settleActiveLeaseLocked(entry: Http1PoolEntry, reusable: Bool, fate: Http1TransportEnd,
        now: ?MonotonicInstant): Http1PoolReturn {
        if (!closed && !retiring && !entry.epoch.sealed && reusable && entry.permitsReuse &&
            canKeepIdleLocked(entry, now)) {
            entry.phase = Http1PoolPhase.Idle
            entry.owner = None
            entry.idleSince = now
            rosterVersion++
            signalAdmissionLocked()
            return Http1PoolReturn.Reusable
        }
        if (!closed && let Http1TransportEnd.Open <- fate) {
            claimRetiringLocked(entry)
            return Http1PoolReturn.Retire(!reusable || revoked.load() || entry.epoch.revoked)
        }
        recordTransportLocked(entry, fate)
        signalAdmissionLocked()
        Http1PoolReturn.Discarded
    }

    private func canKeepIdleLocked(entry: Http1PoolEntry, at: ?MonotonicInstant): Bool {
        if (let Some(config) <- policy) {
            if (let Some(now) <- at) {
                if (now - entry.bornAt.getOrThrow() >= Http1MaximumReuseAge) { return false }
                var idle: Int64 = 0
                for (other in entries) { if (other.phase == Http1PoolPhase.Idle) { idle++ } }
                return idle < config.maximumIdleConnections
            }
            return false
        }
        true
    }

    func observationSnapshot(): NetworkConnectionPoolSnapshot {
        while (true) {
            let epoch = synchronized(gate) { admissionEpoch }
            let at = clock.now()
            let sample: ?NetworkConnectionPoolSnapshot = synchronized(gate) {
                if (epoch != admissionEpoch) { None<NetworkConnectionPoolSnapshot> }
                else {
                    let queued = admission.map { queue => queue.queuedCount() } ?? 0
                    Some(reclaimer.snapshot(at, policy, retiring || closed, queued))
                }
            }
            if (let Some(ready) <- sample) { return ready }
        }
        throw IllegalStateException("Unreachable HTTP/1 observation state")
    }

    func rotateResolver(resolver: Resolver, side: HttpDnsRoute, mode: HttpPoolRetirementMode,
        options: IOOptions): HttpResolverPublication {
        configurations.rotateResolver(this, resolver, side, mode, options)
    }

    func rotateTls(binding: HttpClientSecurityBinding, mode: HttpPoolRetirementMode, options: IOOptions): HttpTlsPublication {
        configurations.rotateTls(this, binding, mode, options)
    }

    func checkConfigurationReentry(selected: (Http1PoolEntry) -> Bool): Unit {
        let _ = checkedRoster(checkTransferred: false,
            selected: Some({ entry: Http1PoolEntry => entry.phase == Http1PoolPhase.Active && selected(entry) }))
    }

    func commitConfiguration(change: Http1ConfigurationCutover, options: IOOptions): Unit {
        let security = change.revocation.isSome()
        let requiresJoin = { entry: Http1PoolEntry => entry.phase == Http1PoolPhase.Active && change.selects(entry) }
        while (true) {
            options.checkActive(clock)
            // A reserved dial owns its own termination. Check for reentry
            // only on active entries this call would synchronously retire.
            let checked = if (security) { checkedRoster(checkTransferred: false, selected: Some(requiresJoin)) } else { 0 }
            synchronized(gate) {
                if (security && checked != rosterVersion) { continue }
                requireAccepting()
                if (options.token.isCancellationRequested ||
                    (TaskScope.current().map { scope => scope.isCancellationRequested } ?? false)) {
                    throw IOException(IOErrorKind.Cancelled, 0)
                }
                for (entry in entries) {
                    if (change.selects(entry) && (entry.phase == Http1PoolPhase.Idle ||
                        (security && entry.phase == Http1PoolPhase.Active))) { change.targets.add(entry) }
                }
                change.install()
                if (let Some(wave) <- change.revocation) {
                    wave.cohort.notificationOwner = Some(Thread.currentThread.id)
                    let _ = wave.ticket.publish()
                }
                if (let Some(queue) <- admission) { queue.sealMatching(change.seals) }
                for (entry in change.targets) { claimRetiringLocked(entry) }
                signalAdmissionLocked()
                return
            }
        }
    }

    func finishConfiguration(change: Http1ConfigurationCutover, options: IOOptions): ?() -> Nothing {
        var failure: ?() -> Nothing = None
        try {
            if (let Some(wave) <- change.revocation) {
                beforeBoundary(wave.boundary)
                failure = captureHttpRetirementFailure(wave.ticket.deliver)
            }
            for (entry in change.targets) {
                let diagnostic = captureHttpRetirementFailure({ =>
                    retireConnection(entry, options, aborting: revoked.load() || entry.epoch.revoked)
                })
                if (failure.isNone()) { failure = diagnostic }
            }
            failure
        } finally {
            if (let Some(wave) <- change.revocation) {
                synchronized(gate) {
                    wave.cohort.notificationOwner = None
                    wave.finishLocked()
                    signalAdmissionLocked()
                }
            }
        }
    }

    func awaitSelectedConfiguration(selected: (Http1PoolEntry) -> Bool, own: () -> Bool, done: () -> Bool,
        options: IOOptions): Unit {
        if (synchronized(gate) { own() }) {
            throw IllegalStateException("HTTP/1 route participant cannot wait for its own retirement")
        }
        options.checkClock(clock)
        let retired = synchronized(gate) {
            if (done()) { true } else {
                if (notificationOwnedByCallerLocked()) {
                    throw IllegalStateException("HTTP/1 pool stop callback cannot wait for configuration retirement")
                }
                false
            }
        }
        if (retired) { return }
        let _ = checkedRoster(checkTransferred: true, selected: Some(selected))
        options.withStopNotifications<Unit>(clock, { => synchronized(gate) { signalAdmissionLocked() } }, { =>
            while (true) {
                let version = synchronized(gate) {
                    if (done()) { return }
                    admissionEpoch
                }
                options.checkActive(clock)
                synchronized(gate) { if (version == admissionEpoch) { gate.wait() } }
            }
        })
    }

    func retire(options: IOOptions): Unit {
        options.checkActive(clock)
        synchronized(gate) { sealGenerationLocked() }
        try { retireIdle(options) }
        finally { releaseReadyTls() }
    }

    private func sealGenerationLocked(): Unit {
        if (!retiring) {
            retiring = true
            if (let Some(queue) <- admission) { queue.seal() }
            if (let Some(ledger) <- tlsEpochs) { ledger.seal() }
            /* A sealed pool grants no new logical request quota; queued
             * waiters are woken and responses already held stay held. */
            if (let Some(ledger) <- requests) { ledger.sealLocked() }
            signalAdmissionLocked()
        }
    }

    private func retireIdle(options: IOOptions): Unit {
        var primary: ?() -> Nothing = None
        while (true) {
            let next: ?(Http1PoolEntry, Bool) = synchronized(gate) {
                var candidate: ?(Http1PoolEntry, Bool) = None
                if (!closed) {
                    for (entry in entries) {
                        if (entry.phase == Http1PoolPhase.Idle) {
                            claimRetiringLocked(entry)
                            candidate = Some((entry, revoked.load()))
                            break
                        }
                    }
                }
                candidate
            }
            if (let Some((entry, aborting)) <- next) {
                try { retireConnection(entry, options, aborting: aborting) }
                catch (failure: Exception) { if (primary.isNone()) { primary = Some({ => throw failure }) } }
                catch (failure: Error) { if (primary.isNone()) { primary = Some({ => throw failure }) } }
            } else { break }
        }
        if (let Some(raise) <- primary) { raise() }
    }

    func retireGeneration(mode: HttpPoolRetirementMode, options: IOOptions): HttpPoolRetirement {
        options.checkActive(clock)
        if (mode == HttpPoolRetirementMode.Graceful) { retire(options) }
        else if (beginPoolStop(security: true)) { revokeGeneration(options) }
        synchronized(gate) {
            if (let Some(receipt) <- generationReceipt) { return receipt }
            let receipt = HttpPoolRetirement({ => synchronized(gate) { generationRetiredLocked() } },
                { wait => awaitGeneration(wait) })
            generationReceipt = Some(receipt)
            receipt
        }
    }

    private func revokeGeneration(options: IOOptions): Unit {
        try {
            beforeBoundary("revoke")
            var failure = captureHttpRetirementFailure(lifetime.cancel)
            while (true) {
                let next: ?Http1PoolEntry = synchronized(gate) {
                    var candidate: ?Http1PoolEntry = None
                    for (entry in entries) {
                        if (entry.phase == Http1PoolPhase.Idle || entry.phase == Http1PoolPhase.Active) {
                            claimRetiringLocked(entry)
                            candidate = Some(entry)
                            break
                        }
                    }
                    candidate
                }
                if (let Some(entry) <- next) {
                    let result = captureHttpRetirementFailure({ => retireConnection(entry, options, aborting: true) })
                    if (failure.isNone()) { failure = result }
                } else { break }
            }
            if (let Some(raise) <- failure) { raise() }
        } finally {
            synchronized(gate) { notifying = None; signalAdmissionLocked() }
            releaseReadyTls()
        }
    }

    private func generationRetiredLocked(): Bool {
        if (generationRetired) { return true }
        if (!retiring || entries.size != 0 || notifying.isSome() ||
            resolverEpochs.anyRetired({ epoch => epoch.cohort.notificationOwner.isSome() }) || (closed && !closeDone)) {
            return false
        }
        if (let Some(queue) <- admission && queue.watchedCount() != 0) { return false }
        if (let Some(ledger) <- tlsEpochs && ledger.any({ _ => true })) { return false }
        generationRetired = true
        true
    }

    private func awaitGeneration(options: IOOptions): Unit {
        options.checkClock(clock)
        if (synchronized(gate) { generationRetiredLocked() }) { return }
        options.withStopNotifications<Unit>(clock, { => synchronized(gate) { wakeCloseLocked() } }, { =>
            let _ = checkedRoster(checkTransferred: true)
            while (true) {
                let epoch = synchronized(gate) {
                    if (generationRetiredLocked()) { return }
                    checkPoolWaitAllowedLocked()
                    admissionEpoch
                }
                options.checkActive(clock)
                synchronized(gate) { if (epoch == admissionEpoch) { gate.wait() } }
            }
        })
    }

    func close(options: IOOptions): Unit {
        options.checkClock(clock)
        if (!beginPoolStop(security: false)) {
            let recoveryFault = if (synchronized(gate) { closeDone }) {
                let result = captureHttpRetirementFailure(recoverQuarantinedOpenings)
                releaseReadyTls()
                result
            } else { None<() -> Nothing> }
            joinClose(options)
            if (let Some(raise) <- recoveryFault) { raise() }
            return
        }
        var primary: ?() -> Nothing = None
        if (synchronized(gate) { notificationOwnedByCallerLocked() }) {
            try { beforeBoundary("close"); lifetime.cancel() }
            catch (failure: Exception) { primary = Some({ => throw failure }) }
            catch (failure: Error) { primary = Some({ => throw failure }) }
            finally { synchronized(gate) { notifying = None; signalAdmissionLocked() } }
        }
        while (true) {
            let choice: ?Http1PoolEntry = synchronized(gate) {
                var candidate: ?Http1PoolEntry = None
                while (candidate.isNone()) {
                    var waiting = notifying.isSome() ||
                        resolverEpochs.anyRetired({ epoch => epoch.cohort.notificationOwner.isSome() })
                    if (let Some(ledger) <- tlsEpochs) {
                        waiting = waiting || ledger.any({ epoch =>
                            epoch.cohort.notificationOwner.isSome() || epoch.cleanupOwner.isSome()
                        })
                    }
                    if (let Some(queue) <- admission) { waiting = waiting || queue.watchedCount() != 0 }
                    for (entry in entries) {
                        if (entry.phase == Http1PoolPhase.Quarantined) { continue }
                        /* Never revoke or await a duplex another protocol owns;
                         * it settles itself and is removed by that owner. */
                        if (entry.phase == Http1PoolPhase.Transferred) { continue }
                        if (entry.phase == Http1PoolPhase.Idle || entry.phase == Http1PoolPhase.Active) {
                            claimRetiringLocked(entry)
                            candidate = Some(entry)
                            break
                        }
                        waiting = true
                    }
                    if (candidate.isSome() || !waiting) { break }
                    gate.wait()
                }
                candidate
            }
            if (let Some(entry) <- choice) {
                try { retireConnection(entry, options, aborting: revoked.load()) }
                catch (failure: Exception) { if (primary.isNone()) { primary = Some({ => throw failure }) } }
                catch (failure: Error) { if (primary.isNone()) { primary = Some({ => throw failure }) } }
            } else { break }
        }
        let recoveryFault = captureHttpRetirementFailure(recoverQuarantinedOpenings)
        if (primary.isNone()) { primary = recoveryFault }
        releaseReadyTls()
        if (primary.isNone()) {
            primary = synchronized(gate) { tlsEpochs.flatMap { ledger => ledger.firstFailure({ _ => true }) } }
        }
        let failure = synchronized(gate) {
            /* A transferred entry is deliberately still charged here; it is
             * not this close's retirement to confirm. */
            var retained: ?Http1PoolEntry = None
            for (entry in entries) {
                if (entry.phase != Http1PoolPhase.Transferred) { retained = Some(entry); break }
            }
            let finalError = if (primary.isSome()) { primary }
                else if (let None <- retained) { None<() -> Nothing> }
                else if (retained.getOrThrow().failure.isSome()) { retained.getOrThrow().failure }
                else { Some({ => throw IllegalStateException("HTTP/1 transport retirement is unconfirmed") }) }
            closeError = finalError
            closeDone = true
            wakeCloseLocked()
            signalAdmissionLocked()
            finalError
        }
        if (let Some(raise) <- failure) { raise() }
    }

    /* Retry only unpublished openings. A completed close keeps its original
     * diagnostic even if the separately observed physical receipt advances. */
    private func recoverQuarantinedOpenings(): Unit {
        var refused: ?ArrayList<Http1PoolEntry> = None
        var releasedWithError: ?() -> Nothing = None
        while (true) {
            let next: ?Http1PoolEntry = synchronized(gate) {
                var claim: ?Http1PoolEntry = None
                for (entry in entries) {
                    if (entry.phase != Http1PoolPhase.Quarantined || entry.connection.isSome()) { continue }
                    if (let Some(skipped) <- refused && skipped.any({ previous => refEq(entry, previous) })) { continue }
                    if (entry.intermediate.isSome() || entry.resource.isSome()) {
                        claimRetiringLocked(entry)
                        claim = Some(entry)
                        break
                    }
                }
                claim
            }
            let entry = match (next) {
                case Some(owner) => owner
                case None =>
                    if (let Some(raise) <- releasedWithError) { raise() }
                    return
            }
            let (fate, failure) = recoverUnpublishedOpening(entry)
            synchronized(gate) { recordTransportLocked(entry, fate) }
            if (fate.isRetired()) {
                if (releasedWithError.isNone()) { releasedWithError = failure }
            } else {
                if (refused.isNone()) { refused = Some(ArrayList<Http1PoolEntry>()) }
                refused.getOrThrow().add(entry)
            }
        }
    }

    private func recoverUnpublishedOpening(entry: Http1PoolEntry): (Http1TransportEnd, ?() -> Nothing) {
        if (let Some(opening) <- entry.intermediate) {
            return opening.settleOpening()
        }
        let resource = entry.resource.getOrThrow()
        if (let Some(recovery) <- (resource as HttpPhysicalRetirementRecovery)) {
            let failure = captureHttpRetirementFailure({ =>
                if (!recovery.retryPhysicalRetirement() && let Some(raise) <- entry.failure) { raise() }
            })
            return (http1RetirementAfterTerminal(resource, failure), failure)
        }
        abortHttp1Transport(resource)
    }

    private func joinClose(options: IOOptions): Unit {
        if (!synchronized(gate) { closeDone }) {
            options.withStopNotifications<Unit>(clock, { => synchronized(gate) { wakeCloseLocked() } }, { =>
                while (true) {
                    let epoch = synchronized(gate) {
                        if (closeDone) { return }
                        closeEpoch
                    }
                    options.checkActive(clock)
                    synchronized(gate) { if (closeEpoch == epoch) { gate.wait() } }
                }
            })
        }
        if (let Some(raise) <- synchronized(gate) { closeError }) { raise() }
    }

    private func wakeCloseLocked(): Unit {
        closeEpoch++
        gate.notifyAll()
    }

    /* Check low-level callback ownership without nesting its locks under
     * the pool gate. A new/different connection invalidates the walk. */
    private func beginPoolStop(security!: Bool): Bool {
        let thread = Thread.currentThread
        while (true) {
            let checked = checkedRoster(checkTransferred: false)
            synchronized(gate) {
                if (checked != rosterVersion) { continue }
                checkPoolWaitAllowedLocked()
                if (security) {
                    if (revoked.load()) { return false }
                    revoked.store(true)
                    sealGenerationLocked()
                    if (closed) { return false }
                } else {
                    if (closed) { return false }
                    closed = true
                    if (let Some(ledger) <- tlsEpochs) { ledger.closing.store(true); ledger.seal() }
                    if (let Some(queue) <- admission) { queue.seal() }
                    if (let Some(ledger) <- requests) { ledger.sealLocked() }
                }
                if (notifying.isNone()) { notifying = Some(thread) }
                signalAdmissionLocked()
                return true
            }
        }
        throw IllegalStateException("Unreachable HTTP/1 close state")
    }

    private func checkedRoster(checkTransferred!: Bool, selected!: ?(Http1PoolEntry) -> Bool = None): Int64 {
        let thread = Thread.currentThread
        var seen: Int64 = -1
        var index: Int64 = 0
        while (true) {
            let (connection, tunnel) = synchronized(gate) {
                if (selected.isNone()) { checkPoolWaitAllowedLocked() }
                if (seen != rosterVersion) {
                    seen = rosterVersion
                    index = 0
                }
                if (index == entries.size) { return seen }
                let entry = entries[index]
                index++
                if (let Some(matches) <- selected && !matches(entry)) { continue }
                if (selected.isSome() && entry.epoch.isNotifying(thread.id)) {
                    throw IllegalStateException("HTTP/1 configuration callback cannot join its own opening")
                }
                if (let Some(owner) <- entry.owner && owner.id == thread.id) {
                    throw IllegalStateException("HTTP/1 client callback cannot join its own pool work")
                }
                if (let Some(opening) <- entry.intermediate && let Some(dial) <- opening.tcpDial &&
                    dial.isCurrentDialWorker()) {
                    throw IllegalStateException("HTTP/1 dial worker cannot join its own opening")
                }
                (entry.connection, if (checkTransferred) { entry.transferred } else { None<HttpUpgradedDuplex> })
            }
            if (let Some(transport) <- tunnel) { transport.checkPoolRetirementWait() }
            else if (let Some(client) <- connection) { client.checkPoolCloseReentry() }
        }
        throw IllegalStateException("Unreachable HTTP/1 ownership check")
    }

    private func checkPoolWaitAllowedLocked(): Unit {
        let thread = Thread.currentThread
        if (let Some(sender) <- notifying && sender.id == thread.id) {
            throw IllegalStateException("HTTP/1 pool stop callback cannot wait for its own notification")
        }
        if (resolverEpochs.anyRetired({ epoch => epoch.cohort.notificationOwner == Some(thread.id) })) {
            throw IllegalStateException("HTTP/1 resolver callback cannot wait for its own notification")
        }
        if (let Some(ledger) <- tlsEpochs && ledger.any({ epoch =>
            epoch.cohort.notificationOwner == Some(thread.id) || epoch.cleanupOwner == Some(thread.id)
        })) { throw IllegalStateException("HTTP/1 TLS callback cannot wait for its own retirement") }
        if (let Some(queue) <- admission && queue.currentThreadWaits(thread)) {
            throw IllegalStateException("HTTP/1 pool waiter cannot join its own notification scope")
        }
    }

    private func notificationOwnedByCallerLocked(): Bool {
        if (let Some(owner) <- notifying) { return owner.id == Thread.currentThread.id }
        false
    }

    private func configuredAcquire(origin: HttpOrigin, epoch: HttpRequestEpoch, options: IOOptions,
        requireFresh: Bool): Http1PoolAcquisition {
        let owner = Http1PoolReclaimOwner(origin, epoch, requireFresh)
        try {
            while (true) {
                match (configuredStep(options, owner)) {
                    case Http1PoolStep.Claim(value) => return value
                    case Http1PoolStep.Reclaim(entry) =>
                        retireConnection(entry, options, aborting: true)
                    case Http1PoolStep.ReclaimBatch(batch) =>
                        batch.run()
                    case Http1PoolStep.Register(_) => return awaitConfigured(owner, options)
                    case Http1PoolStep.Sleep(_, _) | Http1PoolStep.Recheck =>
                        throw IllegalStateException("Unregistered HTTP/1 pool waiter")
                }
            }
            throw IllegalStateException("Unreachable HTTP/1 pool acquire state")
        } finally {
            synchronized(gate) { reclaimer.release(Some(owner)) }
        }
    }

    private func awaitConfigured(owner: Http1PoolReclaimOwner, options: IOOptions): Http1PoolAcquisition {
        let waiter = owner.waiter.getOrThrow()
        var transferred = false
        try {
            beforeBoundary("register")
            while (true) {
                let value = options.withStopNotifications(clock, { =>
                    synchronized(gate) {
                        if (owner.rechecking) { waiter.leaveGroup() }
                        signalAdmissionLocked()
                    }
                }, { =>
                    var retrying = false
                    try {
                        let result = scheduling.getOrThrow().awaitTurn({ => configuredStep(options, owner) },
                            { entry => retireConnection(entry, options, aborting: true) },
                            { epoch => synchronized(gate) { if (admissionEpoch == epoch) { gate.wait() } } },
                            { => beforeBoundary("park") })
                        retrying = result.isNone()
                        result
                    } finally { if (!retrying) { synchronized(gate) { waiter.leaveGroup() } } }
                })
                if (let Some(claim) <- value) { transferred = true; return claim }
            }
            throw IllegalStateException("Unreachable HTTP/1 waiter")
        } finally {
            /* A failed detach can follow a grant. That object still belongs
             * to this caller and must be returned/retired, not abandoned. */
            try {
                if (!transferred && let Some(value) <- waiter.granted) {
                    match (value) {
                        case Http1PoolAcquisition.Reuse(lease) =>
                            try { lease.returnAfterFailure(options) } finally { lease.leaveCheckout() }
                        case Http1PoolAcquisition.Dial(entry) => let _ = abandonReservation(entry)
                    }
                }
            } finally {
                synchronized(gate) {
                    waiter.leaveGroup()
                    admission.getOrThrow().detach(waiter)
                    owner.waiter = None
                    signalAdmissionLocked()
                }
            }
        }
    }

    private func configuredStep(options: IOOptions, owner: Http1PoolReclaimOwner): Http1PoolStep {
        while (true) {
            let version = synchronized(gate) { admissionEpoch }
            let now = clock.now()
            options.checkActive(clock)
            let step: ?Http1PoolStep = synchronized(gate) {
                if (admissionEpoch != version) { None<Http1PoolStep> }
                else {
                    if (options.token.isCancellationRequested ||
                        (TaskScope.current().map { scope => scope.isCancellationRequested } ?? false)) {
                        throw IOException(IOErrorKind.Cancelled, 0)
                    }
                    requireAccepting()
                    requireUnsealed(owner.epoch)
                    Some(chooseConfiguredLocked(owner, options, now))
                }
            }
            if (let Some(value) <- step) { return value }
        }
        throw IllegalStateException("Unreachable HTTP/1 admission decision")
    }

    private func chooseConfiguredLocked(owner: Http1PoolReclaimOwner,
        options: IOOptions, now: MonotonicInstant): Http1PoolStep {
        let origin = owner.origin
        let requireFresh = owner.requireFresh
        let waiter = owner.waiter
        let queue = admission.getOrThrow()
        let plan = scheduling.getOrThrow().choose(owner, options, now)
        match (plan) {
            case Http1PoolPlan.Wait =>
                return scheduling.getOrThrow().deferCheckout(owner, options, admissionEpoch, signalAdmissionLocked)
            case Http1PoolPlan.Recheck => return Http1PoolStep.Recheck
            case Http1PoolPlan.Batch(batch) => return Http1PoolStep.ReclaimBatch(batch)
            case Http1PoolPlan.Reclaim(entry) =>
                claimRetiringLocked(entry)
                return Http1PoolStep.Reclaim(entry)
            case Http1PoolPlan.Dial(Some(charge)) =>
                return admitMeteredDialLocked(origin, requireFresh, charge, owner, queue)
            case _ => ()
        }
        if (let Some(current) <- waiter && let Some(ticket) <- current.groupTicket) { ticket.claim(options) }
        let action = match (plan) {
            case Http1PoolPlan.Reuse(entry) => Http1PoolAcquisition.Reuse(checkoutLocked(entry))
            case Http1PoolPlan.Dial(None) =>
                let entry = Http1PoolEntry(origin, owner.epoch, !requireFresh)
                entries.add(entry)
                owner.epoch.pin()
                rosterVersion++
                signalAdmissionLocked()
                Http1PoolAcquisition.Dial(entry)
            case _ => throw IllegalStateException("Invalid HTTP/1 checkout plan")
        }
        if (let Some(current) <- waiter) { queue.grant(current, action) }
        reclaimer.release(Some(owner))
        Http1PoolStep.Claim(action)
    }

    private func admitMeteredDialLocked(origin: HttpOrigin, requireFresh: Bool, charge: HttpResourceCharge,
        owner: Http1PoolReclaimOwner,
        queue: HttpAdmissionQueue<Http1PoolWaiter, Http1PoolAcquisition>): Http1PoolStep {
        let entry = Http1PoolEntry(origin, owner.epoch, !requireFresh)
        entry.resourceCharge = Some(charge)
        var pinned = false
        var inserted = false
        try {
            owner.epoch.pin()
            pinned = true
            entries.add(entry)
            inserted = true
            let action = Http1PoolAcquisition.Dial(entry)
            rosterVersion++
            if (let Some(current) <- owner.waiter) { queue.grant(current, action) }
            reclaimer.release(Some(owner))
            signalAdmissionLocked()
            return Http1PoolStep.Claim(action)
        } catch (failure: Exception) {
            rollbackMeteredDialLocked(entry, pinned, inserted)
            charge.release()
            throw failure
        } catch (failure: Error) {
            rollbackMeteredDialLocked(entry, pinned, inserted)
            charge.release()
            throw failure
        }
    }

    private func rollbackMeteredDialLocked(entry: Http1PoolEntry, pinned: Bool, inserted: Bool): Unit {
        if (inserted) {
            for (index in 0..entries.size) {
                if (refEq(entries[index], entry)) { entries.remove(at: index); break }
            }
        }
        if (pinned) {
            resolverEpochs.unpin(entry.resolverEpoch)
            if (let Some(security) <- entry.epoch.tls) { security.unpin() }
        }
        rosterVersion++
        signalAdmissionLocked()
    }

    func claimIdleForRequest(origin: HttpOrigin, options: IOOptions, now: MonotonicInstant): ?HttpIdleBatch {
        let config = policy.getOrThrow()
        let group = config.group.getOrThrow()
        if (!group.metered || closed || retiring || revoked.load()) { return None<HttpIdleBatch> }
        scheduling.getOrThrow().claimForRequest(origin, HttpResourceKey(origin, baseRoute), options, now)
    }

    func signalAdmissionLocked(): Unit {
        admissionEpoch++
        gate.notifyAll()
        if (let Some(config) <- policy && let Some(group) <- config.group) { group.signal() }
    }

    private func requireOpen(): Unit {
        if (closed) { throw HttpAssemblyException(HttpAssemblyErrorCode.MessageFailed, "HTTP/1 client is closed") }
    }

    private func requireServing(): Unit {
        requireOpen()
        if (revoked.load()) {
            throw HttpAssemblyException(HttpAssemblyErrorCode.MessageFailed, "HTTP/1 route generation was revoked")
        }
    }

    func requireAccepting(): Unit {
        requireOpen()
        if (retiring) { throw HttpAssemblyException(HttpAssemblyErrorCode.MessageFailed, "HTTP/1 client is retiring") }
    }

    private static func requireUnsealed(epoch: HttpRequestEpoch): Unit {
        if (epoch.sealed) { throw HttpResolverLegSealed() }
    }

    private func claimRetiringLocked(entry: Http1PoolEntry): Unit {
        entry.phase = Http1PoolPhase.Retiring
        entry.owner = Some(Thread.currentThread)
        rosterVersion++
        signalAdmissionLocked()
    }

    private func retireConnection(entry: Http1PoolEntry, options: IOOptions, aborting!: Bool): Unit {
        let connection = entry.connection.getOrThrow()
        try {
            if (aborting) { connection.discard(options: options) }
            else {
                fenceFor(entry.epoch).withWake(options, { active => connection.close(options: active) })
            }
        } catch (error: Exception) {
            abortIfStillOpen(connection)
            throw error
        } catch (error: Error) {
            abortIfStillOpen(connection)
            throw error
        } finally {
            let fate = try { connection.awaitPoolTransportFate() }
            catch (failure: Exception) { Http1TransportEnd.Unconfirmed(Some({ => throw failure })) }
            catch (failure: Error) { Http1TransportEnd.Unconfirmed(Some({ => throw failure })) }
            synchronized(gate) {
                if (let Http1TransportEnd.Open <- fate) {
                    recordTransportLocked(entry, Http1TransportEnd.Unconfirmed(None))
                } else { recordTransportLocked(entry, fate) }
                gate.notifyAll()
            }
            if (entry.epoch.tls.isSome()) { let _ = releaseReadyTls() }
        }
    }

    private func abortIfStillOpen(connection: HttpClientConnection): Unit {
        if (let Http1TransportEnd.Open <- connection.transportRetirement) {
            try { connection.discard() } catch (_: Exception) {} catch (_: Error) {}
        }
    }

    private func abandonReservation(entry: Http1PoolEntry): (Bool, ?() -> Nothing) {
        try {
            if (let Some(resource) <- entry.resource) {
                let (fate, failure) = abortHttp1Transport(resource)
                synchronized(gate) { recordTransportLocked(entry, fate) }
                return (fate.isRetired(), failure)
            }
            if (let Some(intermediate) <- entry.intermediate) {
                let (fate, failure) = try { intermediate.settleOpening() } finally { intermediate.finishOpening() }
                synchronized(gate) { recordTransportLocked(entry, fate) }
                return (fate.isRetired(), failure)
            }
            synchronized(gate) { removeLocked(entry) }
            (true, None<() -> Nothing>)
        } catch (error: Exception) { captureReservationFailure(entry, { => throw error }) }
          catch (error: Error) { captureReservationFailure(entry, { => throw error }) }
    }

    private func captureReservationFailure(entry: Http1PoolEntry, failure: () -> Nothing): (Bool, ?() -> Nothing) {
        synchronized(gate) {
            if (entry.connection.isNone()) {
                entry.phase = Http1PoolPhase.Quarantined
                entry.owner = None
                rosterVersion++
                entry.failure = Some(failure)
                signalAdmissionLocked()
            }
        }
        (false, Some(failure))
    }

    private func recordTransportLocked(entry: Http1PoolEntry, fate: Http1TransportEnd): Unit {
        match (fate) {
            case Http1TransportEnd.Retired => removeLocked(entry)
            case Http1TransportEnd.Unconfirmed(failure) =>
                entry.phase = Http1PoolPhase.Quarantined
                entry.owner = None
                entry.failure = failure
                rosterVersion++
                signalAdmissionLocked()
            case _ => ()
        }
    }

    private func removeLocked(entry: Http1PoolEntry): Unit {
        for (index in 0..entries.size) {
            if (refEq(entries[index], entry)) {
                entries.remove(at: index)
                if (let Some(charge) <- entry.resourceCharge) {
                    entry.resourceCharge = None
                    charge.release()
                }
                resolverEpochs.unpin(entry.resolverEpoch)
                if (let Some(security) <- entry.epoch.tls) { security.unpin() }
                rosterVersion++
                signalAdmissionLocked()
                return
            }
        }
    }
}
