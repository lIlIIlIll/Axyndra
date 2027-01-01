package oros.io

/* One admission's stop view, backed by the notifier above. */
class AdmissionStopContext <: StopContext {
    private let notifier: StopNotifier

    init(notifier: StopNotifier) { this.notifier = notifier }

    public func state(): StopState { notifier.snapshot() }

    public func register(onStop: () -> Unit): RegistrationToken { notifier.register(onStop) }

    public func unregister(token: RegistrationToken): Unit { token.fire() }
}

class BindingHost <: ProviderHost & ProviderStreamRetirement & ProviderTcpReadShutdown {
    private let state: FileState

    init(state: FileState) { this.state = state }

    private func check(admission: Admission): Unit {
        if (!refEq(admission.resource, state)) { throw IllegalStateException("Wrong resource completion port") }
    }

    public func delegate(admission: Admission, authority: RequestAuthority): Unit {
        check(admission)
        state.engine.delegate(admission, authority)
    }

    public func decideBeforeDelegation(admission: Admission, candidate: Completion): Completion {
        check(admission)
        state.engine.decideBeforeDelegation(admission, candidate)
    }

    public func publish(admission: Admission, completion: Completion, retired: Bool): Unit {
        check(admission)
        state.engine.publish(admission, completion, retired)
    }

    public func publishReadShutdown(admission: Admission, completion: Completion, outcome: TcpReadShutdownOutcome): Unit {
        check(admission)
        state.engine.publish(admission, completion, true, readOutcome: Some(outcome))
    }

    public func authorityRetired(admission: Admission): Unit {
        check(admission)
        state.engine.authorityRetired(admission)
    }

    public func confirmStreamEndpointReleased(): Unit { state.engine.confirmStreamEndpointReleased(state) }
}
