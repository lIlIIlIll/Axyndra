package oros.io

import oros.concurrent.*
import oros.time.WakeToken
import std.collection.ArrayList

/** 标识宿主准入的一次请求；提供方发布完成和报告退役时须交回同一对象，不能仅凭相同序号替换身份。 */
public class Admission {
    private var sequenceValue: Int64
    private var ownerValue: Int64
    private var terminalIdentityInitialized: Bool
    /**
     * 区分同一引擎中的不同准入。
     *
     * @return 宿主分配的请求序号。
     */
    public prop sequence: Int64 { get() { sequenceValue } }
    /**
     * 识别请求创建方。
     *
     * @return 调用作用域标识；引擎自行发起终结时为零。
     */
    public prop owner: Int64 { get() { ownerValue } }
    let resource: FileState
    let deliver: (Completion) -> Unit
    let stopNotifier = StopNotifier()
    var stops: Int32 = 0
    var winningDeadline: ?DeadlineWitness = None
    /* The caller's suspendability verdict, captured where the call was made. */
    var suspendable = false
    var termination: Option<TerminationMode> = None
    var admitting = true
    var settling = false
    var published = false
    var authority: Option<RequestAuthority> = None
    var delegated = false
    var shuttingRead = false
    var invalidReadRecord = false
    var readOutcome: ?TcpReadShutdownOutcome = None
    var decided: Option<Completion> = None
    /* Intrusive, allocation-free ProviderEngine shutdown work queue. */
    var shutdownNext: Option<Admission> = None
    /*
     * A delegated request's result, sealed by `publish` and committed by
     * `authorityRetired` in the same step that returns its resources (§3.9).
     * A terminal request also seals here until its binding worker detaches.
     */
    var sealed: Option<Completion> = None
    var tokenRegistration: Option<CancellationRegistration> = None
    var clockFrame: ?CallbackWaitFrame = None
    var scopeRegistration: Option<RetirementRegistration> = None
    var parentStop: Option<StopContext> = None
    var parentRegistration: Option<RegistrationToken> = None
    var closingParents: Option<ArrayList<(StopContext, RegistrationToken)>> = None
    var parentOffer: Option<(ManagedStopOffers, InheritedStopOffer)> = None
    var earlyStop = false
    var wake: Option<WakeToken> = None
    let terminal: Bool
    let payloadLimit: Int64
    let isWrite: Bool

    init(sequence: Int64, owner: Int64, resource: FileState, deliver: (Completion) -> Unit,
        terminal!: Bool = false, payloadLimit!: Int64 = 0, isWrite!: Bool = false) {
        this.sequenceValue = sequence
        this.ownerValue = owner
        this.terminalIdentityInitialized = !terminal
        this.resource = resource
        this.deliver = deliver
        this.terminal = terminal
        this.payloadLimit = payloadLimit
        this.isWrite = isWrite
    }

    func initializeTerminalIdentity(sequence: Int64, owner: Int64): Unit {
        if (!terminal || terminalIdentityInitialized) {
            throw IllegalStateException("Terminal admission identity already initialized")
        }
        sequenceValue = sequence
        ownerValue = owner
        terminalIdentityInitialized = true
    }
}
