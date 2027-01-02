package oros_linux.net

import oros.concurrent.{CancellationRegistration, CancellationToken, RetirementRegistration, TaskScope}
import oros.io.{IOErrorKind, IOException, IOOptions, InheritedStopRegistration, StreamViews}
import oros.net.UnixEndpoint
import oros.time.{Clock, MonotonicInstant, WakeToken}
import std.deriving.Derive
import std.net.IPSocketAddress
import std.sync.{AtomicBool, Monitor}

/*
 * One decided acquisition, before the caller's layer interprets it.
 *
 * `fd` is filled in after the irreversible native take, so this whole object
 * (and every failure object beside it) is allocated before a descriptor leaves
 * the record and nothing allocation-bearing happens afterwards.
 */
class NetworkOutcome {
    let count: Int64
    let value: Int64
    var fd: Int32
    let local: ?IPSocketAddress
    let peer: ?IPSocketAddress
    let unix: ?UnixNetworkAddresses

    init(count: Int64, value: Int64, fd: Int32, local: ?IPSocketAddress, peer: ?IPSocketAddress,
        unix!: ?UnixNetworkAddresses = None) {
        this.count = count
        this.value = value
        this.fd = fd
        this.local = local
        this.peer = peer
        this.unix = unix
    }

    func unixConnectionAddresses(): (UnixEndpoint, UnixEndpoint) {
        if (let Some(UnixNetworkAddresses.Connection(local, remote)) <- unix) { return (local, remote) }
        throw IOException(IOErrorKind.Faulted, count,
            causes: [IllegalStateException("Unix stream result has no address pair")])
    }

    func unixPeerAddress(): UnixEndpoint {
        if (let Some(UnixNetworkAddresses.Peer(source)) <- unix) { return source }
        throw IOException(IOErrorKind.Faulted, count,
            causes: [IllegalStateException("Unix datagram result has no recorded peer")])
    }
}

enum UnixNetworkAddresses {
    | Connection(UnixEndpoint, UnixEndpoint)
    | Peer(UnixEndpoint)
}

/* Copy prefixes even when stop won; address output belongs only to a successful result. */
func readNetworkOutcome(grant: NetworkGrant, record: CPointer<Unit>, status: Int32, count: Int64,
    value: Int64): ?NetworkOutcome {
    if (status == NetResult.NotDecided || count < 0) {
        throw IllegalStateException("Invalid decided network status or count")
    }
    if (NetOp.isReceive(grant.opcode) && count > 0) {
        if (let Some(destination) <- grant.destination) {
            readNetworkPayload(record, destination, count)
        } else { throw IllegalStateException("Datagram receive has no buffer") }
    }
    if (status != 0) { return None }
    if (NetOp.isUnixStream(grant.opcode)) {
        let local = requireRecordedUnixAddress(record, NetAddressSelector.Local)
        let peer = requireRecordedUnixAddress(record, NetAddressSelector.Peer)
        return Some(NetworkOutcome(count, value, -1, None, None, unix: Some(UnixNetworkAddresses.Connection(local, peer))))
    }
    if (grant.opcode == NetOp.UnixPeer || grant.opcode == NetOp.UnixReceiveFrom) {
        let peer = requireRecordedUnixAddress(record, NetAddressSelector.Peer)
        return Some(NetworkOutcome(count, value, -1, None, None, unix: Some(UnixNetworkAddresses.Peer(peer))))
    }
    let local: ?IPSocketAddress = if (grant.needsDescriptor()) {
        readNetworkAddress(record, NetAddressSelector.Local)
    } else { None }
    let peer: ?IPSocketAddress = if (grant.needsDescriptor() || grant.opcode == NetOp.ReceiveFrom) {
        readNetworkAddress(record, NetAddressSelector.Peer)
    } else { None }
    Some(NetworkOutcome(count, value, -1, local, peer))
}

private func requireRecordedUnixAddress(record: CPointer<Unit>, which: Int32): UnixEndpoint {
    if (let Some(address) <- readNetworkUnixAddress(record, which)) { return address }
    throw IllegalStateException("Decided Unix request has no recorded address")
}

/* One adopted connection that has not been handed to its caller yet. */
class PreparedConnection<Endpoint> {
    let local: Endpoint
    let remote: Endpoint
    let views: StreamViews

    init(local: Endpoint, remote: Endpoint, views: StreamViews) {
        this.local = local
        this.remote = remote
        this.views = views
    }
}

/*
 * A one-shot acquisition result.
 *
 * Stop and submission share this monitor: `submit` refuses when a stop has
 * already latched, and `latchStop` performs the native stop under the same
 * monitor it just used to observe. A stop that wins before submission therefore
 * cannot race a system call, and one that wins after it is published as a stop
 * class with the real amount.
 */
class NetworkObservation {
    private let gate = Monitor()
    private var handle: ?CPointer<Unit> = None
    private var openingEndpoint = false
    private var outcome: ?NetworkOutcome = None
    private var failure: ?IOException = None
    private var fatal: ?Error = None
    private var nativePeerChanged = false
    private var stopCode: Int32 = 0
    private var deadlineProof: ?IOException = None
    private var wakePending = false
    // A native decision is authoritative, but a successful connection still
    // has a managed hand-off. Its first stop stays live until delivery commits.
    private let deliveryArbitrated: Bool
    private var published = false
    private let engineFence: ?AtomicBool
    private var submitted = false

    init(deliveryArbitrated: Bool, engineFence!: ?AtomicBool = None) {
        this.deliveryArbitrated = deliveryArbitrated
        this.engineFence = engineFence
    }

    func attach(request: CPointer<Unit>): Unit {
        synchronized(gate) { handle = Some(request) }
    }

    /* The opening endpoint remains pinned until detach, including a late VFS result. */
    func submitEndpoint(start: () -> (Int64, CPointer<Unit>), sampled: ?IOException): ?Int64 {
        submit({ =>
            let (id, endpoint) = start()
            handle = Some(endpoint)
            openingEndpoint = true
            id
        }, sampled)
    }

    /* Withdraws the handle so no later callback can reach a freed pointer. */
    func detach(): Unit {
        synchronized(gate) { handle = None; wakePending = false }
    }

    /* The caller samples expiry outside this monitor. A registered stop
     * competes with native submission under the same monitor. */
    func submit<T>(action: () -> T, stopped: ?IOException): ?T {
        synchronized(gate) {
            if (stopCode != 0) { return None }
            if (let Some(failure) <- stopped) {
                if (let Some(fence) <- engineFence && fence.load()) { throw IOException(IOErrorKind.Closed, 0) }
                throw failure
            }
            let result = action()
            submitted = true
            Some(result)
        }
    }

    func succeed(result: NetworkOutcome): Unit {
        synchronized(gate) {
            if (!decidedLocked()) { outcome = Some(result) }
            gate.notifyAll()
        }
    }

    // The actual peer may have changed even when a concurrent stop won.
    func notePeerChange(): Unit { synchronized(gate) { nativePeerChanged = true } }

    func peerChanged(): Bool { synchronized(gate) { nativePeerChanged } }

    func fail(error: IOException): Unit {
        synchronized(gate) {
            if (!decidedLocked()) { failure = Some(error) }
            gate.notifyAll()
        }
    }

    func failFatal(error: Error): Unit {
        synchronized(gate) {
            if (!decidedLocked()) { fatal = Some(error) }
            gate.notifyAll()
        }
    }

    // A stop can lose at the reactor but still win the hand-off of a successful
    // connection. Keep the first stop even when the handle is already detached.
    // Failures and datagrams continue to resolve from their sealed record.
    private func rememberStop(code: Int32): Bool {
        if (stopCode != 0 || published) { return false }
        if (decidedLocked() && (!deliveryArbitrated || outcome.isNone())) { return false }
        // Before submission the atomic sample is the race against the managed
        // engine fence. It does not nest the engine gate under parent callbacks.
        stopCode = if (!submitted && let Some(fence) <- engineFence && fence.load()) {
            IOErrorKind.Closed.statusCode
        } else { code }
        gate.notifyAll()
        true
    }

    /* Parent arbitration can hold its own lock: update the original native
     * claim without touching a channel or emitting a diagnostic. The same
     * monitor prevents detach/free until the native call returns. */
    func offerStop(code: Int32): Unit {
        synchronized(gate) {
            if (!rememberStop(code)) { return }
            if (let Some(authority) <- handle) {
                wakePending = if (openingEndpoint) {
                    unsafe { ol_net_endpoint_offer_close(authority, stopCode) } == 0
                } else { unsafe { ol_net_offer_stop(authority, stopCode) } == 1 }
            }
        }
    }

    func latchStop(code: Int32, deadline!: ?IOException = None): Unit {
        synchronized(gate) {
            let remembered = rememberStop(code)
            if (!remembered && !wakePending) { return }
            if (remembered && stopCode == IOErrorKind.TimedOut.statusCode) { deadlineProof = deadline }
            wakePending = false
            if (let Some(authority) <- handle) {
                // An earlier synchronous offer fixed the class, not reactor progress.
                unsafe {
                    if (openingEndpoint) {
                        ol_net_endpoint_offer_close(authority, stopCode)
                        ol_net_endpoint_close(authority)
                    } else { ol_net_request_stop(authority, stopCode) }
                    ()
                }
            }
        }
    }

    // Only the successful connection path consults this before adopting its fd.
    func deliveryStop(): Int32 { synchronized(gate) { stopCode } }

    /*
     * Commits the managed publication. A stop latched before this point wins and
     * is returned; afterwards the success is sealed and nothing cancels it.
     */
    func commitDelivery(through!: ?((() -> Int32) -> Int32) = None, sampled!: ?IOException = None): Int32 {
        synchronized(gate) {
            if (stopCode != 0) { return stopCode }
            if (let Some(failure) <- sampled) { throw failure }
            let seal = { =>
                published = true
                gate.notifyAll()
                0i32
            }
            if (let Some(arbitrate) <- through) { arbitrate(seal) } else { seal() }
        }
    }

    /* The stop class this acquisition latched, or 0 when none did. */
    func latchedKind(): Int32 { synchronized(gate) { stopCode } }

    func stoppedFailure(code: Int32): IOException {
        synchronized(gate) {
            if (code == stopCode && let Some(proof) <- deadlineProof) { return proof }
            IOException(IOErrorKind.fromStatusCode(code), 0)
        }
    }

    func projectDecidedFailure(options: IOOptions, status: Int32, error: IOException): IOException {
        if (status != IOErrorKind.TimedOut.statusCode) { return error }
        if (let Some(proof) <- synchronized(gate) { deadlineProof }) {
            return options.projectDeadlineFailure(proof, error)
        }
        error
    }

    private func decidedLocked(): Bool { outcome.isSome() || failure.isSome() || fatal.isSome() }

    // Clock and context sampling can invoke external code; never sample under either gate.
    func sampleActive(options: IOOptions, clock: Clock): ?IOException {
        if (latchedKind() != 0) { return None }
        try { options.checkActive(clock); None<IOException> } catch (failure: IOException) { Some(failure) }
    }

    /* Waits for the decided record; every stop source was installed earlier. */
    func awaitDecided(): NetworkOutcome {
        synchronized(gate) {
            while (!decidedLocked()) { gate.wait() }
            resolve()
        }
    }

    /* All callers hold gate. */
    private func resolve(): NetworkOutcome {
        if (let Some(error) <- failure) { throw error }
        if (let Some(error) <- fatal) { throw error }
        match (outcome) {
            case Some(result) => result
            case None => throw IllegalStateException("Network acquisition settled without a result")
        }
    }
}

/* Installed stop sources for one acquisition; released exactly once. */
class NetworkStopSources {
    private var retirement: ?RetirementRegistration = None
    private var subscription: ?CancellationRegistration = None
    private var wake: ?WakeToken = None
    private var inherited: ?InheritedStopRegistration = None
    private var released = false

    func hasClockWake(): Bool { wake.isSome() }

    func install(token: CancellationToken, at: ?MonotonicInstant, clock: Clock,
        onStop: (Int32) -> Unit): Unit {
        subscription = Some(token.subscribe({ => onStop(IOErrorKind.Cancelled.statusCode) }))
        match (at) {
            case Some(due) => wake = Some(clock.scheduleWake(due, { => onStop(IOErrorKind.TimedOut.statusCode) }))
            case None => ()
        }
    }

    func installAcquisition(options: IOOptions, clock: Clock, observation: NetworkObservation): Unit {
        subscription = Some(options.token.subscribe({ => observation.latchStop(IOErrorKind.Cancelled.statusCode) }))
        wake = options.scheduleProviderDeadline(clock,
            { proof => observation.latchStop(IOErrorKind.TimedOut.statusCode, deadline: proof) })
    }

    func installScope(scope: TaskScope, options: IOOptions, observation: NetworkObservation): Unit {
        retirement = Some(scope.registerRetirement({ => observation.latchStop(IOErrorKind.Cancelled.statusCode) }))
        inherited = options.registerInheritedStop(
            { kind => observation.offerStop(kind.statusCode) },
            { kind => observation.latchStop(kind.statusCode) })
    }

    /*
     * Attempt every cleanup and preserve the first failure. A failed caller
     * wake cancellation cannot keep a parent route or scope credit live.
     */
    func release(preserve!: Bool = false): Unit {
        if (released) { return }
        released = true
        var failure: ?Exception = None
        var fatal: ?Error = None
        if (let Some(active) <- subscription) {
            subscription = None
            try {
                active.unsubscribe()
            } catch (error: Exception) {
                failure = Some(error)
            } catch (error: Error) {
                fatal = Some(error)
            }
        }
        if (let Some(active) <- wake) {
            wake = None
            try {
                active.cancelWake()
            } catch (error: Exception) {
                if (failure.isNone() && fatal.isNone()) { failure = Some(error) }
            } catch (error: Error) {
                if (failure.isNone() && fatal.isNone()) { fatal = Some(error) }
            }
        }
        if (let Some(active) <- inherited) {
            inherited = None
            try {
                active.unregister()
            } catch (error: Exception) {
                if (failure.isNone() && fatal.isNone()) { failure = Some(error) }
            } catch (error: Error) {
                if (failure.isNone() && fatal.isNone()) { fatal = Some(error) }
            }
        }
        if (let Some(active) <- retirement) {
            retirement = None
            try { active.retired() }
            catch (error: Exception) {
                if (failure.isNone() && fatal.isNone()) { failure = Some(error) }
            } catch (error: Error) {
                if (failure.isNone() && fatal.isNone()) { fatal = Some(error) }
            }
        }
        if (preserve) { return }
        if (let Some(error) <- fatal) { throw error }
        if (let Some(error) <- failure) { throw error }
    }
}

/*
 * One acquisition from staging until its managed outcome is finished.
 *
 * The scope registration and the caller's stop sources live in the grant, so
 * every path - a native failure, a stop, an adoption failure, or a successful
 * adoption - retires them exactly once, after the original record was
 * acknowledged and the managed outcome was delivered.
 */
class NetworkGrant {
    private let gate = Monitor()
    let observation: NetworkObservation
    let opcode: Int32
    let endpointId: Int64
    /* Receive buffer supplied by the caller; only the dispatcher writes it. */
    let destination: ?Array<Byte>
    let options: IOOptions
    private let stopSources = NetworkStopSources()
    private var finished = false
    var submitted = false
    // Intrusive links used only under the engine gate; never another request ledger.
    var clockCall: ?(Int64, NetworkClockPhase) = None
    var nextClockCall: ?NetworkGrant = None

    init(opcode: Int32, endpointId: Int64, destination: ?Array<Byte>,
        observation: NetworkObservation, options: IOOptions) {
        this.opcode = opcode
        this.endpointId = endpointId
        this.destination = destination
        this.observation = observation
        this.options = options
    }

    func installScope(scope: TaskScope, options: IOOptions): Unit {
        stopSources.installScope(scope, options, observation)
    }

    func installSources(clock: Clock): Unit {
        stopSources.installAcquisition(options, clock, observation)
    }

    func hasClockWake(): Bool { stopSources.hasClockWake() }

    /* A connect or accept record carries the socket it produced. */
    func needsDescriptor(): Bool { NetOp.needsDescriptor(opcode) }

    /*
     * Claims the once-only retirement. The caller that wins this owns the
     * lease bookkeeping (endpoint pin and admission credit) for the grant.
     */
    func claimRetirement(): Bool {
        synchronized(gate) {
            if (finished) { false } else { finished = true; true }
        }
    }

    /*
     * Retires the stop sources and then the scope registration.
     *
     * The registration is released even when a caller-supplied stop source
     * faults: a scope that never hears `retired()` would keep this acquisition
     * alive and refuse the next one. The original fault is rethrown afterwards.
     */
    func release(preserve!: Bool = false): Unit { stopSources.release(preserve: preserve) }
}

@Derive[Equatable]
enum NetworkClockPhase { | Staging | Retiring }

/* During staging the caller owns a pin and credit; during wake cleanup only the credit remains. */
class NetworkClockCalls {
    private var active: ?NetworkGrant = None

    func enter(grant: NetworkGrant, phase: NetworkClockPhase): Unit {
        grant.clockCall = Some((Thread.currentThread.id, phase))
        grant.nextClockCall = active
        active = Some(grant)
    }

    func leave(grant: NetworkGrant): Unit {
        var previous: ?NetworkGrant = None
        var position = active
        while (let Some(current) <- position) {
            if (refEq(current, grant)) {
                if (let Some(before) <- previous) { before.nextClockCall = current.nextClockCall }
                else { active = current.nextClockCall }
                grant.clockCall = None
                grant.nextClockCall = None
                return
            }
            previous = position
            position = current.nextClockCall
        }
    }

    func rejectSelfWait(endpoint: ?Int64): Unit {
        if (active.isNone()) { return }
        let me = Thread.currentThread.id
        var position = active
        while (let Some(current) <- position) {
            if (let Some((owner, phase)) <- current.clockCall && owner == me) {
                if (endpoint.isNone() || (phase == NetworkClockPhase.Staging && endpoint == Some(current.endpointId))) {
                    throw IllegalStateException("Network clock callback cannot join its own acquisition")
                }
            }
            position = current.nextClockCall
        }
    }
}
