package oros.io

import oros.concurrent.{CancellationRegistration, RetirementRegistration, TaskScope}
import oros.time.{Clock, WakeToken}
import std.collection.ArrayList
import std.sync.Monitor

/* Managed stop publication must follow the offer to any live native claim. */
class InheritedStopOffer {
    private let action: (Int32, ?DeadlineWitness) -> Unit
    init(action: (Int32, ?DeadlineWitness) -> Unit) { this.action = action }
    func offer(kind: Int32, deadline!: ?DeadlineWitness = None): Unit { action(kind, deadline) }
}

/* A composition owns this latch. Its child observes it but cannot write it. */
class CompositeCall <: StopContext & ManagedStopOffers {
    private let gate = Monitor()
    private let notifier = StopNotifier()
    private var joining: Option<ArrayList<StopContext>> = None
    private var offers: Option<ArrayList<InheritedStopOffer>> = None
    private let original: IOOptions
    private let clock: Clock
    private let closing: Bool
    private var sealed = false
    private var owner: Option<RetirementRegistration> = None
    private var token: Option<CancellationRegistration> = None
    private var parent: Option<(StopContext, RegistrationToken)> = None
    private var wake: Option<WakeToken> = None
    private var upgradeChild: Option<() -> (() -> Unit)> = None
    private var awaitAbort: Option<() -> Unit> = None
    private var aborting = false
    private var abortPending = false
    private var upgradedChild = false
    private var abortFailure: Option<Exception> = None
    private var abortError: Option<Error> = None
    private var closeFailureSeen = false
    private var abortFailedFirst = false
    private var drainWon = false

    init(clock: Clock, options: IOOptions, closing!: Bool = false, aborting!: Bool = false) {
        this.clock = clock
        this.original = options
        this.closing = closing
        this.aborting = aborting
        if (closing) {
            notifier.configure(if (aborting) { TerminationMode.Abort } else { TerminationMode.Close }, aborting)
        }
    }

    prop options: IOOptions { get() { original.withParentStop(this) } }

    public func state(): StopState { decision().state }

    public func decision(): StopDecision {
        let local = notifier.decision()
        let inherited = parentDecision()
        let winner = if (local.state.kind.isSome()) { local } else { inherited }
        let mode = if (let Some(TerminationMode.Abort) <- inherited.state.termination) {
            inherited.state.termination
        } else { local.state.termination }
        StopDecision(StopState(winner.state.kind, local.state.forbidsDrain || inherited.state.forbidsDrain, mode),
            deadline: winner.deadline)
    }

    private func parentState(): StopState { parentDecision().state }

    private func parentDecision(): StopDecision {
        var forbidden = false
        var kind: Option<IOErrorKind> = None
        var mode: Option<TerminationMode> = None
        var deadline: ?DeadlineWitness = None
        if (let Some(context) <- original.inheritedStop()) {
            let source = stopDecision(context)
            kind = source.state.kind
            deadline = source.deadline
            forbidden = source.state.forbidsDrain
            mode = source.state.termination
        }
        if (!closing) { return StopDecision(StopState(kind, forbidden, mode), deadline: deadline) }
        synchronized(gate) {
            if (let Some(contexts) <- joining) {
                for (context in contexts) {
                    let source = stopDecision(context)
                    if (kind.isNone()) {
                        kind = source.state.kind
                        deadline = source.deadline
                    }
                    if (let Some(TerminationMode.Abort) <- source.state.termination) { mode = source.state.termination }
                    forbidden = forbidden || source.state.forbidsDrain
                }
            }
            StopDecision(StopState(kind, forbidden, mode), deadline: deadline)
        }
    }

    func retainJoiningParent(parent: StopContext): Unit {
        synchronized(gate) {
            if (joining.isNone()) { joining = Some(ArrayList<StopContext>()) }
            joining.getOrThrow().add(parent)
            if (let Some(owner) <- (parent as ManagedStopOffers)) {
                if (let Some(list) <- offers) {
                    for (offer in list) { owner.addOffer(offer) }
                }
            }
        }
    }

    private func currentStop(): StopDecision {
        let local = notifier.decision()
        if (local.state.kind.isSome()) { return local }
        parentDecision()
    }
    public func register(onStop: () -> Unit): RegistrationToken { notifier.register(onStop) }
    public func unregister(token: RegistrationToken): Unit { token.fire() }

    public func addOffer(offer: InheritedStopOffer): Unit {
        synchronized(gate) {
            if (sealed) { return }
            let inherited = decision()
            let kind = inherited.kindCode()
            if (kind != 0) { offer.offer(kind, deadline: inherited.deadline); return }
            if (offers.isNone()) { offers = Some(ArrayList<InheritedStopOffer>()) }
            offers.getOrThrow().add(offer)
            if (let Some(parent) <- original.inheritedStop()) {
                if (let Some(owner) <- (parent as ManagedStopOffers)) { owner.addOffer(offer) }
            }
            if (let Some(parents) <- joining) {
                for (parent in parents) {
                    if (let Some(owner) <- (parent as ManagedStopOffers)) { owner.addOffer(offer) }
                }
            }
        }
    }

    public func removeOffer(offer: InheritedStopOffer): Unit {
        synchronized(gate) {
            if (let Some(list) <- offers) {
                for (index in 0..list.size) {
                    if (refEq(list[index], offer)) {
                        list.remove(at: index)
                        if (let Some(parent) <- original.inheritedStop()) {
                            if (let Some(owner) <- (parent as ManagedStopOffers)) { owner.removeOffer(offer) }
                        }
                        if (let Some(parents) <- joining) {
                            for (parent in parents) {
                                if (let Some(owner) <- (parent as ManagedStopOffers)) { owner.removeOffer(offer) }
                            }
                        }
                        break
                    }
                }
            }
        }
    }

    private func commitStop(kind: Int32, abort!: Bool = false, deadline!: ?DeadlineWitness = None): StopDelivery {
        if (notifier.stopKind() == 0) {
            if (let Some(list) <- offers) {
                for (offer in list) { offer.offer(kind, deadline: deadline) }
            }
        }
        notifier.commit(kind, abort: abort, witness: deadline)
    }

    private func prohibitDrain(): Option<StopDelivery> {
        if (!notifier.snapshot().forbidsDrain) {
            if (let Some(list) <- offers) {
                for (offer in list) { offer.offer(IOErrorKind.Closed.statusCode) }
            }
        }
        notifier.prohibitDrain()
    }

    func attach(scope: TaskScope, unstoppable!: Bool = false): Unit {
        try {
            owner = Some(scope.registerIORetirement({ => if (!unstoppable) { stop(IOErrorKind.Cancelled.statusCode) } }))
            if (!unstoppable) {
                if (let Some(context) <- original.inheritedStop()) {
                    parent = Some((context, context.register({ => inherit(context) })))
                }
            }
            if (!unstoppable) {
                token = Some(original.token.subscribe({ => stop(IOErrorKind.Cancelled.statusCode) }))
                if (let Some(deadline) <- original.deadline) {
                    let due = { => stop(IOErrorKind.TimedOut.statusCode, deadline: original.deadlineWitness) }
                    if (deadline - clock.now() <= Duration.Zero) { due() }
                    else { wake = Some(clock.scheduleWake(deadline, due)) }
                }
            }
        } catch (error: Exception) {
            if (!closing) { try { detachAfterFailure() } finally { retire() } }
            throw error
        } catch (error: Error) {
            if (!closing) { try { detachAfterFailure() } finally { retire() } }
            throw error
        }
    }

    /* Only the first terminal's entry reads this, before dispatch. */
    func hasOwner(): Bool { owner.isSome() }

    func detachSignals(): Unit {
        if (let Some((context, registration)) <- parent) { context.unregister(registration); parent = None }
        if (let Some(registration) <- token) { registration.unsubscribe(); token = None }
        if (let Some(registration) <- wake) {
            wake = None
            registration.cancelWake()
        }
    }

    /* A cleanup error is primary only if the operation itself succeeded. */
    func detachAfterFailure(): Unit {
        try { detachSignals() } catch (_: Exception) {} catch (_: Error) {}
    }

    func withSignals<T>(body: () -> T): T {
        let value = try { body() }
            catch (error: Exception) { detachAfterFailure(); throw error }
            catch (error: Error) { detachAfterFailure(); throw error }
        detachSignals()
        value
    }

    func retire(): Unit {
        if (let Some(registration) <- owner) { registration.retired(); owner = None }
    }

    func stop(kind: Int32, deadline!: ?DeadlineWitness = None): Unit {
        let delivery = synchronized(gate) {
            if (sealed || aborting || drainWon || notifier.stopKind() != 0) { return }
            let inherited = parentDecision()
            let prior = inherited.kindCode(ignoreNoDrain: closing)
            if (prior == 0) { commitStop(kind, deadline: deadline) }
            else { commitStop(prior, deadline: inherited.deadline) }
        }
        notifier.deliver(delivery)
    }

    func stopKind(): Int32 { currentStop().kindCode(ignoreNoDrain: closing) }

    func isAborting(): Bool {
        synchronized(gate) {
            if (aborting) { return true }
            if (closing) {
                if (let Some(TerminationMode.Abort) <- parentState().termination) { return true }
            }
            false
        }
    }

    func check(transferred!: Int64 = 0): Unit {
        let decision = currentStop()
        let kind = decision.kindCode(ignoreNoDrain: closing)
        if (kind != 0) { throw decision.failure(kind, transferred) }
    }

    func step<T>(body: () -> T): T {
        synchronized(gate) {
            check()
            body()
        }
    }

    func commit<T>(body: () -> T): T {
        synchronized(gate) {
            check()
            let value = body()
            sealed = true
            value
        }
    }

    func seal(): Unit { synchronized(gate) { sealed = true } }

    func failure(error: IOException, transferred: Int64): IOException {
        let decision = synchronized(gate) {
            let winner = currentStop()
            sealed = true
            winner
        }
        let status = decision.kindCode(ignoreNoDrain: closing)
        let kind = if (status == 0) { error.kind } else { IOErrorKind.fromStatusCode(status) }
        if (kind == error.kind) {
            return if (transferred == error.transferred) { error } else { error.rebasedTransfer(transferred) }
        }
        IOException(kind, transferred, causes: [error])
    }

    func settledChildFailure(error: IOException, transferred: Int64): IOException {
        // The child admitted with this stop context already settled its own
        // stop versus completion. Observing it after our wake is not a re-vote.
        seal()
        if (transferred == error.transferred) { error } else { error.rebasedTransfer(transferred) }
    }

    func canDrain(): Bool {
        if (isAborting()) { return false }
        if (notifier.snapshot().forbidsDrain) { return false }
        !parentState().forbidsDrain
    }

    func inherit(context: StopContext): Unit {
        let state = context.state()
        if (let Some(kind) <- state.kind) { stop(kind.statusCode) }
        else if (state.forbidsDrain) {
            if (closing) { forbidDrain() } else { stop(IOErrorKind.Closed.statusCode) }
        }
    }

    func forbidDrain(): Unit {
        let actions = synchronized(gate) { prohibitDrain() }
        if (let Some(delivery) <- actions) { notifier.deliver(delivery) }
    }

    func failedDrain(): Unit {
        let delivery = synchronized(gate) {
            if (!isAborting() && stopKind() == 0) { drainWon = true }
            prohibitDrain()
        }
        if (let Some(actions) <- delivery) { notifier.deliver(actions) }
    }

    func closeStop(): Int32 {
        synchronized(gate) {
            while (abortPending) { gate.wait() }
            let reason = stopKind()
            let kind = if (drainWon) { Int32(0) } else if (reason != 0) { reason }
                else if (isAborting()) { IOErrorKind.Cancelled.statusCode } else { Int32(0) }
            sealed = true
            kind
        }
    }

    func escalate(): Unit {
        let (action, stopped) = synchronized(gate) {
            if (sealed || aborting) { return }
            aborting = true
            let inherited = parentDecision()
            let prior = inherited.kindCode(ignoreNoDrain: true)
            let first = if (prior == 0) { IOErrorKind.Cancelled.statusCode } else { prior }
            abortPending = true
            upgradedChild = upgradeChild.isSome()
            let delivery = if (drainWon) { notifier.escalate() }
                else { commitStop(first, abort: true, deadline: inherited.deadline) }
            (upgradeChild, delivery)
        }
        try {
            /* Stop data drain at arbitration, not after the child releases. */
            try { notifier.deliver(stopped) }
            catch (error: Exception) { recordAbortFailure(error) }
            catch (error: Error) { recordAbortFailure(error) }
            if (let Some(abort) <- action) {
                try {
                    let wait = abort()
                    synchronized(gate) { awaitAbort = Some(wait) }
                } catch (error: Exception) { recordAbortFailure(error) }
                  catch (error: Error) { recordAbortFailure(error) }
            }
        } finally {
            synchronized(gate) { abortPending = false; gate.notifyAll() }
        }
    }

    /* Child close owns its own abort policy and never waits while this gate is held. */
    private func ownedClose(close: (IOOptions) -> Unit, abort: () -> (() -> Unit)): Unit {
        let upgraded = synchronized(gate) {
            if (aborting) {
                true
            } else {
                upgradeChild = Some(abort)
                false
            }
        }
        if (upgraded) { abort()(); return }
        var exception: Option<Exception> = None
        var fatal: Option<Error> = None
        try { close(options) }
        catch (error: Exception) { recordCloseFailure(error is IOException); exception = Some(error) }
        catch (error: Error) { recordCloseFailure(false); fatal = Some(error) }
        let waitAbort = synchronized(gate) {
            upgradeChild = None
            while (abortPending) { gate.wait() }
            awaitAbort
        }
        if (let Some(wait) <- waitAbort) {
            try { wait() }
            catch (error: Exception) { recordAbortFailure(error) }
            catch (error: Error) { recordAbortFailure(error) }
        }
        if (let Some(error) <- fatal) { throw error }
        if (let Some(error) <- exception) { throw error }
    }

    private func recordCloseFailure(io: Bool): Unit {
        synchronized(gate) {
            closeFailureSeen = true
            if (io && !isAborting() && stopKind() == 0) { drainWon = true }
        }
    }

    private func recordAbortFailure(error: Exception): Unit {
        synchronized(gate) {
            abortFailedFirst = !closeFailureSeen
            abortFailure = Some(error)
        }
    }

    private func recordAbortFailure(error: Error): Unit {
        synchronized(gate) {
            abortFailedFirst = !closeFailureSeen
            abortError = Some(error)
        }
    }

    private func observeAbortFailure(): Unit {
        synchronized(gate) {
            if (let Some(error) <- abortError) { throw error }
            if (let Some(error) <- abortFailure) { throw error }
        }
    }

    func abortResult(fallback: () -> Unit): Unit {
        if (synchronized(gate) { upgradedChild }) { observeAbortFailure() }
        else { fallback() }
    }

    func upgradedOwnedChild(): Bool { synchronized(gate) { upgradedChild } }
    func abortFailureWasFirst(): Bool { synchronized(gate) { abortFailedFirst } }

    func closeChildAsync(resource: AsyncResource): Unit {
        ownedClose({ options => resource.close(options: options).await() }, { =>
            let op = resource.abort()
            { => op.await() }
        })
    }

    func closeChildDirect(resource: DirectResource): Unit {
        ownedClose({ options => resource.close(options: options) }, { =>
            resource.abort()
            { => () }
        })
    }
}

func runComposite<T>(call: CompositeCall, body: (CompositeCall) -> T, checkEntry!: Bool = true): T {
    try {
        if (checkEntry) { call.check() }
        body(call)
    } finally { call.seal() }
}

func dispatchComposite<T>(scope: TaskScope, call: CompositeCall, body: (CompositeCall) -> T,
    after: () -> Unit, checkEntry!: Bool = true): Operation<T> {
    let op = Operation<T>.reserveCarried(Some({ kind => call.stop(kind) }), None, None, None)
    scope.continueIO({ =>
        try {
            let value = try {
                call.withSignals({ => runComposite(call, body, checkEntry: checkEntry) })
            } finally { after() }
            op.finishValue(value)
        } catch (error: Exception) { op.finishFailure(error) }
          catch (error: Error) { op.finishError(error) }
        finally { call.retire() }
    })
    op
}

func composeAsync<T>(clock: Clock, options: IOOptions, body: (CompositeCall) -> T,
    checkEntry!: Bool = true): Operation<T> {
    options.checkClock(clock)
    let scope = requireIOScope()
    let call = CompositeCall(clock, options)
    call.attach(scope)
    try { dispatchComposite(scope, call, body, { => () }, checkEntry: checkEntry) }
    catch (error: Exception) { try { call.detachAfterFailure() } finally { call.retire() }; throw error }
    catch (error: Error) { try { call.detachAfterFailure() } finally { call.retire() }; throw error }
}

func composeDirect<T>(clock: Clock, options: IOOptions, body: (CompositeCall) -> T, checkEntry!: Bool = true): T {
    options.checkClock(clock)
    let scope = requireIOScope()
    let call = CompositeCall(clock, options)
    call.attach(scope)
    try { call.withSignals({ => runComposite(call, body, checkEntry: checkEntry) }) }
    finally { call.retire() }
}
