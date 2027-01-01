package oros.io

import oros.concurrent.{CancellationRegistration, RetirementRegistration, TaskScope}
import oros.time.{Clock, WakeToken}

/* All registrations are installed on the calling task, outside the waiter's
 * monitor. Notification is only a reason to recheck its predicate. Neither
 * delivery nor cancellation of a wake is evidence that the operation retired. */
class ProtocolWaitSignals {
    private var owner: Option<RetirementRegistration> = None
    private var inherited: Option<(StopContext, RegistrationToken)> = None
    private var token: Option<CancellationRegistration> = None
    private var timer: Option<WakeToken> = None

    func attach(options: IOOptions, clock: Clock, notify: () -> Unit): Unit {
        if (let Some(scope) <- TaskScope.current()) {
            owner = Some(scope.registerIORetirement(notify))
        }
        if (let Some(parent) <- options.inheritedStop()) { inherited = Some((parent, parent.register(notify))) }
        token = Some(options.token.subscribe(notify))
        if (let Some(due) <- options.deadline) {
            if (due <= clock.now()) { notify() }
            else { timer = Some(clock.scheduleWake(due, notify)) }
        }
    }

    func detach(): Unit {
        try {
            try {
                try { if (let Some(alarm) <- timer) { alarm.cancelWake() } }
                finally { if (let Some(sub) <- token) { sub.unsubscribe() } }
            } finally { if (let Some((parent, sub)) <- inherited) { parent.unregister(sub) } }
        } finally { if (let Some(lease) <- owner) { lease.retired() } }
    }
}

// The witness is module-local and travels with the decision, not with a
// subsequent clock sample or merely a matching status code.
struct StopDecision {
    let state: StopState
    let deadline: ?DeadlineWitness

    init(state: StopState, deadline!: ?DeadlineWitness = None) {
        this.state = state
        this.deadline = deadline
    }

    func kindCode(ignoreNoDrain!: Bool = false): Int32 {
        if (let Some(kind) <- state.kind) { return kind.statusCode }
        if (!ignoreNoDrain && state.forbidsDrain) { return IOErrorKind.Closed.statusCode }
        0
    }

    func failure(kind: Int32, transferred: Int64, causes!: Array<Exception> = []): IOException {
        if (kind == IOErrorKind.TimedOut.statusCode && let Some(witness) <- deadline) {
            return DeadlineExpired(witness, transferred, 0, causes)
        }
        IOException(IOErrorKind.fromStatusCode(kind), transferred, causes: causes)
    }
}

func stopDecision(parent: StopContext): StopDecision {
    if (let Some(owner) <- (parent as ManagedStopOffers)) { return owner.decision() }
    StopDecision(parent.state())
}

// Providers that delegate an authority need the parent's winning kind before
// ordinary stop notification is delivered. A join delegates; it never offers
// an independently chosen result or owns another cancellation source.
interface ManagedStopOffers {
    func decision(): StopDecision
    func addOffer(offer: InheritedStopOffer): Unit
    func removeOffer(offer: InheritedStopOffer): Unit
}

/** 供文件等资源获取过程使用的单一所有者继承停止登记。 */
public class InheritedStopRegistration {
    private let parent: StopContext
    private var fast: ?(ManagedStopOffers, InheritedStopOffer)
    private var ordinary: ?RegistrationToken = None

    private init(parent: StopContext, offer: (IOErrorKind) -> Unit) {
        this.parent = parent
        fast = (parent as ManagedStopOffers).map { source =>
            (source, InheritedStopOffer({ code, _ => offer(IOErrorKind.fromStatusCode(code)) }))
        }
    }

    static func attach(parent: StopContext, offer: (IOErrorKind) -> Unit,
        notify: (IOErrorKind) -> Unit): InheritedStopRegistration {
        let registration = InheritedStopRegistration(parent, offer)
        let deliver = { =>
            let kind = inheritedStopKind(parent)
            if (kind != 0) { notify(IOErrorKind.fromStatusCode(kind)) }
        }
        var installed = false
        try {
            // Record the cleanup before linking: a joined parent can have
            // installed only the first branch when a later branch refuses.
            if (let Some((source, entry)) <- registration.fast) { source.addOffer(entry) }
            registration.ordinary = Some(parent.register(deliver))
            // A more distant parent can already have won before this parent's
            // ordinary notifier has received that stop.
            deliver()
            installed = true
            registration
        } finally {
            if (!installed) { try { registration.unregister() } catch (_: Exception) {} catch (_: Error) {} }
        }
    }

    /** 移除两路通知并等已进入的回调退出。须在提供方锁和两个回调之外调用，重复注销无操作。 */
    public func unregister(): Unit {
        try {
            if (let Some(entry) <- ordinary) { ordinary = None; parent.unregister(entry) }
        } finally {
            if (let Some((source, entry)) <- fast) { fast = None; source.removeOffer(entry) }
        }
    }
}

func joinedStopParents(caller: ?StopContext, attachment: ?StopContext): ?StopContext {
    if (let Some(first) <- caller && let Some(second) <- attachment) {
        if (let Some(a) <- (first as Object) && let Some(b) <- (second as Object) && refEq(a, b)) { return caller }
        return Some(JoinedStopParents(first, second))
    }
    if (caller.isSome()) { caller } else { attachment }
}

private class JoinedStopParents <: StopContext & ManagedStopOffers {
    private let caller: StopContext
    private let attachment: StopContext

    init(caller: StopContext, attachment: StopContext) {
        this.caller = caller
        this.attachment = attachment
    }

    public func state(): StopState { decision().state }

    public func decision(): StopDecision {
        let a = stopDecision(caller)
        let b = stopDecision(attachment)
        let first = a.state
        let second = b.state
        let winner = if (first.kind.isSome()) { a } else { b }
        let termination = if (let Some(TerminationMode.Abort) <- second.termination) {
            second.termination
        } else if (first.termination.isSome()) { first.termination } else { second.termination }
        StopDecision(StopState(winner.state.kind, first.forbidsDrain || second.forbidsDrain, termination),
            deadline: winner.deadline)
    }

    public func register(onStop: () -> Unit): RegistrationToken {
        let first = caller.register(onStop)
        var second: ?RegistrationToken = None
        try {
            let joined = attachment.register(onStop)
            second = Some(joined)
            RegistrationToken({ =>
                try { attachment.unregister(joined) } finally { caller.unregister(first) }
            })
        } catch (failure: Exception) {
            discardRegistrations(first, second)
            throw failure
        } catch (failure: Error) {
            discardRegistrations(first, second)
            throw failure
        }
    }

    private func discardRegistrations(first: RegistrationToken, second: ?RegistrationToken): Unit {
        try {
            try { if (let Some(joined) <- second) { attachment.unregister(joined) } }
            finally { caller.unregister(first) }
        } catch (_: Exception) {} catch (_: Error) {}
    }

    public func unregister(token: RegistrationToken): Unit { token.fire() }

    public func addOffer(offer: InheritedStopOffer): Unit {
        let current = decision()
        let initial = current.kindCode()
        if (initial != 0) { offer.offer(initial, deadline: current.deadline); return }
        if (let Some(owner) <- (caller as ManagedStopOffers)) { owner.addOffer(offer) }
        if (let Some(owner) <- (attachment as ManagedStopOffers)) { owner.addOffer(offer) }
    }

    public func removeOffer(offer: InheritedStopOffer): Unit {
        if (let Some(owner) <- (caller as ManagedStopOffers)) { owner.removeOffer(offer) }
        if (let Some(owner) <- (attachment as ManagedStopOffers)) { owner.removeOffer(offer) }
    }
}
