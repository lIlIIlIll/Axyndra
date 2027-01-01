package agent_core_contract

import json_support.*

import oros.json.*

import agent_core.*
import agent_domain.*
import agent_ports.*
import agent_runtime.*
import agent_store.*
import persistence_runtime.*
import std.collection.*
import std.convert.*
import std.fs.*
import std.sync.*
import std.time.*
import std.env.*
import tool_runtime.*
func preparedToolCall(prepared: PreparedToolInvocation): ToolCall {
    ToolCall(
        prepared.call.callId,
        prepared.call.name,
        prepared.operationPlan.canonicalArguments
    )
}

main(): Int64 {
    if (getCommandLine().contains("--scoped-core-hook-context-contract")) {
        scopedCoreHookContextContract240(); return 0
    }
    if (getCommandLine().contains("--controlled-internal-model-contract")) {
        controlledInternalModelCallContract()
        return 0
    }
    if(getCommandLine().contains("--tool-read-sequence-contract")){
        coreToolReadSequenceContract();return 0
    }
    if (getCommandLine().contains("--cancel-publication-failure-contract")) {
        coreCancellationPublicationFailureContract()
        return 0
    }
    for (mode in ["approve", "reject", "cancel_wait", "cancel_wait_retry", "budget", "cancel_read", "hook_freeze", "revoke_parent", "fact_changed"]) {
        if (getCommandLine().contains("--context-read-continuation-mode-" + mode)) {
            coreContextReadContinuationContract(selected: mode)
            return 0
        }
    }
    if (getCommandLine().contains("--context-read-continuation-contract")) {
        coreContextReadContinuationContract()
        coreCancellationPublicationFailureContract()
        return 0
    }
    match (maybeRunContextCutRecoveryWorker()) {
        case Some(code) => return code
        case None => ()
    }
    match (maybeRunDurableCoreTraceWorker()) {
        case Some(code) => return code
        case None => ()
    }
    scopedCoreHookContextContract240()
    coreStartRestrictionContract111()
    coreStartNotificationContract111()
    let conversations = MemoryConversations()
    let runs = MemoryRuns()
    let operations = MemoryOperations()
    let ids = FixtureIds()
    let audit = MemoryAudit()
    let catalog = ToolCatalog()
    let echoTool = EchoTool(observer: Some(conversations))
    expect(catalog.register(
        ToolDescriptor(
            ModelToolDefinition(
                "echo",
                "echo text",
                objectValue([])
            ),
            Capability(CapabilityKind.WorkspaceRead)
        ),
        echoTool
    ).isOk(), "tool registration")
    let pipeline = ToolPipeline(
        catalog,
        operations,
        audit,
        ids
    )
    let model = TwoStepModel()
    let threadRuntimes = InMemoryThreadRuntimeRegistry(
        ContextProjector("core-contract", ConservativeThreadTokenEstimator()),
        { => agentUtcMillis() }
    )
    let core = AgentCore(
        model,
        runs,
        pipeline,
        catalog,
        threadRuntimes: Some(threadRuntimes)
    )
    let request = AgentRunRequest(
        RunId("run-1"),
        SessionId("session-1"),
        "fixture",
        "echo hello",
        capabilities: CapabilitySet(values: [Capability(CapabilityKind.WorkspaceRead)]),
        parallelToolCalls: true
    )
    let outcome = core.start(request)
    expect(outcome.isOk(), "agent core completes a tool loop")
    expect(match (outcome.value().getOrThrow()) {
        case AgentRunOutcome.Completed(snapshot) => isCompleted(snapshot.status)
        case _ => false
    }, "run completes")
    expect(model.calls == 2, "one execute primitive drives both model turns")
    modelProtocolCapabilityBoundaryContract(model)
    runFrozenToolSnapshotContract()
    coreCatalogSafeCutContracts()
    coreContextSnapshotCutContracts()
    coreContextBoundaryBudgetJsonReopenContract107()
    coreContextReadUpdateContract()
    threadScopedCoreCatalogContracts()
    incompleteToolSnapshotBlocksRecoveryContract()
    controlledInternalModelCallContract()
    internalTotalBudgetContract()
    standaloneInternalBudgetContract()
    stubbornModelOwnershipContract()
    let canonical = threadRuntimes.acquire(
        ThreadId(request.sessionId.value), "agent-core"
    ).value().getOrThrow().threadSnapshot()
    expect(canonical.items.size == 4,
        "canonical Thread contains user, assistant call, result, and answer")
    expect(
        match (canonical.items[2].content) {
            case ThreadItemContent.ToolResult(callId, _, _, _, _) =>
                callId.value == "call-1"
            case _ => false
        },
        "canonical ToolResult retains its call id"
    )
    expect(
        echoTool.persistedResults == 1,
        "post-persist hook runs after canonical ToolResult commit"
    )
    expect(runs.eventLog.size >= 2, "bounded event source receives core events")
    expect(
        hasEvent(runs.eventLog, "tool.execution_started") && hasEvent(runs.eventLog, "tool.execution_completed"),
        "tool execution emits structured start and result events"
    )
    typedLifecycleContract(runs.eventLog, request.runId)
    activeSkillStackContract()
    invalidSkillContextCannotCreateRunContract()
    toolBudgetPreparationFailureContract()
    planBatchAdmissionFailureContract()
    conflictingToolDependencyContract()
    parallelToolWaveContract()
    orderedConflictWaveContract()
    partialToolWaveFailureContract()
    partialWaveHandoffFailureContract()
    malformedToolResultProtocolContract()
    approvalBatchBarrierContract()
    approvalNestedSlotContract()
    coreContextReadContinuationContract()
    coreToolReadSequenceContract()
    coreCancellationPublicationFailureContract()
    toolContextApprovalResumeContract()
    modifiedToolArgumentsAreRevalidatedAndApprovalBoundContract()
    modifiedPlanArgumentsPublicationContract()
    approvalResumeContract()
    nonPendingDecisionDoesNotPersistContract()
    // Legacy semantic append fault fixtures remain out of scope; durable model
    // dispatch, receipt replay, and unknown-effect traces run below.
    // Corrupt legacy ModelMessage histories are no longer imported into the
    // canonical Thread. Tool-pair rejection/repair now belongs to the
    // ContextProjector and recovery-planner contracts.
    queueModeContract()
    attemptDeadlineContextContract()
    deadlineRetryExactReplayContract()
    toolEvidenceBlocksRetryContract()
    malformedToolArgumentsRetryContract()
    providerTerminalMissingRetryContract()
    providerTerminalBarrierPersistsDuringCallbackContract()
    cancellationAndRunDeadlineBarriersContract()
    durableDecisionSuppressesRetryRaceContract()
    modelResumeCrashWindowMatrixContract()
    typedTerminalFailureContract()
    outputLimitedBeforeDecisionRecoveryContract()
    outputLimitedRecoveryExhaustionContract()
    modelIdleTimeoutContract()
    idleRetryRecoversContract()
    liveStreamingBeforeProviderReturnContract()
    retryBackoffControlContract()
    partialToolCallNeverEscapesContract()
    completedBlockIsNotDecisionContract()
    attemptPolicyAppliedContract()
    failedAttemptDoesNotPolluteTranscriptContract()
    telemetryPersistenceFailureIsolationContract()
    rejectedReplyUsageContract()
    durableOutputLimitRecoveryContract()
    terminalDecisionPersistenceFailureContract()
    durableDecisionRecoveryDoesNotInvokeProviderContract()
    invalidArgumentContinuesRunContract()
    invalidNetworkPolicyResultBoundaryContract()
    permissionDeniedToolContinuesBatchContract()
    capabilityDenialLoopContract()
    // Failure and cancellation are Run state/events, never fabricated
    // canonical assistant transcript Items.
    // Interrupted legacy ModelMessage repair is replaced by durable Operation
    // recovery before a Thread is resumed.
    singleRequestInputBudgetContract()
    cumulativeInputTripsExecutionBudgetContract()
    unboundedDefaultWorkBudgetExceeds1000TurnsContract()
    finiteWorkTurnBudgetSuspendsWithoutDrainContract()
    explicitSuspendResumeSameRunPreservesUsageContract()
    budgetPressureSignalsOnceOnFiniteBudgetOnlyContract()
    runDeadlineStopsWithoutExtraModelRequestContract()
    costBoundarySuspendsWithoutExtraModelRequestContract()
    childBudgetPoolSettlesUsageContract()
    childBudgetPoolSchedulingGatesContract()
    budgetModeOrthogonalToApprovalContract()
    usageAccountingContract()
    rejectedReplyUsageContract()
    failedAttemptUsageObeysRequestBudgetContract()
    timeoutAttemptUsageIsSettledContract()

    zeroUsageFailureThenPricedSuccessContract()
    contextCompactionContract()
    contextBoundaryContract()
    continuationCoreContracts()
    durableCoreTrajectoriesContract()
    durableOutputLimitRecoveryContract()
    println("agent_core contract passed")
    0
}

func attemptDeadlineContextContract(): Unit {
    let policy = ModelAttemptRecoveryPolicy(
        attemptTimeoutMillis: 120000,
        hardTimeoutMillis: 150000,
        streamIdleMillis: 30000,
        recentProgressMillis: 1000
    )

    let activeClock = ManualAttemptMonotonicClock()
    let active = AttemptDeadlineContext(policy, activeClock)
    activeClock.advance(29999)
    active.record(ModelEvent.ReasoningDelta("thinking-1"))
    activeClock.advance(29999)
    active.record(ModelEvent.ReasoningDelta("thinking-2"))
    activeClock.advance(29999)
    active.record(ModelEvent.ReasoningDelta("thinking-3"))
    activeClock.advance(29999)
    active.record(ModelEvent.ReasoningDelta("thinking-4"))
    activeClock.advance(29999)
    active.record(ModelEvent.ReasoningDelta("thinking-5"))
    activeClock.advance(29999)
    active.record(ModelEvent.TextDelta("answer"))
    expect(active.evaluate() == AttemptDeadlineAction.Continue &&
        active.diagnostics().elapsedMillis > 150000 &&
        active.diagnostics().softDeadlineMillis == 0 &&
        active.diagnostics().hardDeadlineMillis == 0,
        "T1 continuous reasoning remains active beyond the former 120s/150s deadlines")

    let idleClock = ManualAttemptMonotonicClock()
    let idle = AttemptDeadlineContext(policy, idleClock)
    idleClock.advance(30000)
    expect(idle.evaluate() == AttemptDeadlineAction.StreamIdle,
        "T2 absence of meaningful progress is a typed stream idle timeout")

    let heartbeatClock = ManualAttemptMonotonicClock()
    let heartbeat = AttemptDeadlineContext(policy, heartbeatClock)
    heartbeatClock.advance(29999)
    heartbeat.record(ModelEvent.ProviderProgress(ProviderStreamEvent.UsageDelta(1, 1)))
    heartbeatClock.advance(1)
    expect(heartbeat.evaluate() == AttemptDeadlineAction.StreamIdle,
        "T3 usage telemetry does not mask a stream with no semantic progress")

}

func deadlineRetryExactReplayContract(): Unit {
    let decisions = RecordingModelDecisionPort()
    let model = DeadlineThenAnswerModel()
    let catalog = ToolCatalog()
    let runs = MemoryRuns()
    let result = AgentCore(
        model, runs,
        ToolPipeline(catalog, MemoryOperations(), MemoryAudit(), FixtureIds()),
        catalog, modelDecisionRuntime: Some(decisions)
    ).start(AgentRunRequest(
        RunId("deadline-escalation-run"),
        SessionId("deadline-escalation-session"),
        "fixture", "retry with the same semantic input",
        thinking: ThinkingLevel.High,
        modelCapabilitiesSnapshot: Some(ModelExecutionCapabilitiesSnapshot(
            "fixture",
            ThinkingCapabilities(
                ThinkingControlMode.Budget,
                supportedLevels: canonicalNonOffThinkingLevels()
            ),
            10000
        )),
        budget: ResourceBudget(maxOutputTokens: 10000)
    ))
    expect(result.isOk() && model.requests.size == 2 &&
        decisions.createdAttempts.size == 2,
        "T6 a retry uses a new durable Attempt")
    let first = decisions.createdAttempts[0]
    let second = decisions.createdAttempts[1]
    expect(first.semanticRequestId.value == second.semanticRequestId.value &&
        first.id.value != second.id.value &&
        second.parentAttemptId.getOrThrow().value == first.id.value &&
        first.attemptNo == 1 && second.attemptNo == 2 &&
        first.semanticRequestDigest == second.semanticRequestDigest &&
        first.wirePolicyDigest == second.wirePolicyDigest &&
        first.providerRequestId == model.requests[0].requestId &&
        second.providerRequestId == model.requests[1].requestId &&
        model.requests[1].requestId == model.requests[0].requestId + "-retry-1",
        "T6 retries preserve semantic and wire identity, provider binding, and parent Attempt")
    expect(model.requests[0].thinking == ThinkingLevel.Medium &&
        model.requests[1].thinking == ThinkingLevel.Medium,
        "T7 idle recovery retries the same effective thinking policy")
    expect(
        match ((model.requests[0].toolChoice, model.requests[1].toolChoice)) {
            case (ModelToolChoice.Auto, ModelToolChoice.Auto) => true
            case (ModelToolChoice.NoTools, ModelToolChoice.NoTools) => true
            case (ModelToolChoice.Required, ModelToolChoice.Required) => true
            case _ => false
        } && model.requests[1].maxOutputTokens == model.requests[0].maxOutputTokens,
        "T7 RecoveryV1 retry preserves tool choice and completion headroom")
    expect(
        second.policyReason == "retry" &&
        second.policy.field("thinking").getOrThrow().text == "medium" &&
        second.policy.field("soft_deadline_ms").getOrThrow().asNumberText() == "0" &&
        second.policy.field("hard_deadline_ms").getOrThrow().asNumberText() == "0",
        "T7 durable AttemptPolicy records an idle-only same-policy retry")
    var scopedDeltas: Int64 = 0
    var starts: Int64 = 0
    var aborted: Int64 = 0
    var committed: Int64 = 0
    for (event in runs.eventLog) {
        match (event.meta.attemptId) {
            case Some(_) => match (event.payload) {
                case AgentEventPayload.Extension(_, detail) =>
                    let code = match (detail.field("code")) {
                        case Some(value) => if (value.unifiedKind == ValueKind.Text) { value.text } else { "" }
                        case None => ""
                    }
                    if (code == "model.tool_started" || code == "model.tool_arguments") {
                        if (event.meta.semanticRequestId.isSome()) { scopedDeltas++ }
                    }
                    if (code == "model.attempt_started") { starts++ }
                    if (code == "model.attempt_aborted") { aborted++ }
                    if (code == "model.decision_committed") { committed++ }
                case AgentEventPayload.TextDelta(_) | AgentEventPayload.ReasoningDelta(_) =>
                    if (event.meta.semanticRequestId.isSome()) { scopedDeltas++ }
                case _ => ()
            }
            case None => ()
        }
    }
    expect(scopedDeltas == 2 && starts == 2 && aborted == 1 && committed == 1,
        "U1/U2/U3 provisional and lifecycle events retain durable Attempt identity")
    let a1Policy = eventIndexForAttempt(runs.eventLog,
        "model.attempt_policy_applied", first.id)
    let a1Dispatch = eventIndexForAttempt(runs.eventLog,
        "model.attempt_dispatch_claimed", first.id)
    let a1Started = eventIndexForAttempt(runs.eventLog,
        "model.attempt_started", first.id)
    let a1Completed = requestAttemptIndex(runs.eventLog, 1,
        ModelRequestOutcome.Failed)
    let a1Aborted = eventIndexForAttempt(runs.eventLog,
        "model.attempt_aborted", first.id)
    let retryScheduled = eventIndexForAttempt(runs.eventLog,
        "model.attempt_retry_scheduled", first.id)
    let a2Policy = eventIndexForAttempt(runs.eventLog,
        "model.attempt_policy_applied", second.id)
    let a2Dispatch = eventIndexForAttempt(runs.eventLog,
        "model.attempt_dispatch_claimed", second.id)
    let a2Started = eventIndexForAttempt(runs.eventLog,
        "model.attempt_started", second.id)
    let a2Completed = requestAttemptIndex(runs.eventLog, 2,
        ModelRequestOutcome.Succeeded)
    let a2Barrier = eventIndexForAttempt(runs.eventLog,
        "model.attempt_replay_barrier", second.id)
    let decisionPersisted = eventIndexForAttempt(runs.eventLog,
        "model.decision_persisted", second.id)
    let decisionCommitted = eventIndexForAttempt(runs.eventLog,
        "model.decision_committed", second.id)
    let runCompleted = eventIndex(runs.eventLog, "run.completed")
    let (succeeded, failed, cancelled) = requestOutcomeCounts(runs.eventLog)
    expect(
        a1Policy >= 0 && a1Dispatch >= 0 && a1Started >= 0 &&
            a1Completed >= 0 && a1Aborted >= 0 && retryScheduled >= 0 &&
            a2Policy >= 0 && a2Dispatch >= 0 && a2Started >= 0 &&
            a2Completed >= 0 && a2Barrier >= 0 && decisionPersisted >= 0 &&
            decisionCommitted >= 0 && runCompleted >= 0,
        "T8 retry trace contains every required Attempt and commit event"
    )
    expect(
        a1Policy < a1Dispatch && a1Dispatch < a1Started &&
            a1Started < a1Completed && a1Completed < a1Aborted &&
            a1Aborted < retryScheduled && retryScheduled < a2Policy &&
            a2Policy < a2Dispatch && a2Dispatch < a2Started &&
            a2Started < a2Completed && a2Completed < a2Barrier &&
            a2Barrier < decisionPersisted && decisionPersisted < decisionCommitted &&
            decisionCommitted < runCompleted,
        "T8 retry trace preserves the required cross-attempt event order"
    )
    expect(
        eventCount(runs.eventLog, "model.attempt_started") == 2 &&
            eventCount(runs.eventLog, "model.attempt_replay_barrier") == 1 &&
            eventCount(runs.eventLog, "model.request_attempt_completed") == 2 &&
            succeeded == 1 && failed == 1 && cancelled == 0,
        "T8 retry trace emits two starts, one provider barrier, and typed failed/succeeded outcomes"
    )
}

class DeadlineThenAnswerModel <: ModelPort {
    let requests = ArrayList<ModelRequest>()
    public func execute(request: ModelRequest, events: ModelEventSink): Result<ModelReply> {
        requests.add(request)
        if (requests.size == 1) {
            events(ModelEvent.ReasoningDelta("partial"))
            return Result.Err(AgentError(
                AgentErrorKind.Timeout,
                "fixture.stream_idle",
                "fixture stream idle",
                retryable: true,
                attemptFailure: Some(AttemptFailure(
                    AttemptFailureKind.StreamIdleTimeout,
                    diagnostics: AttemptFailureDiagnostics(
                        elapsedMillis: 120000,
                        lastProgressKind: AttemptProgressKind.ToolArgumentProgress,
                        lastProgressAgeMillis: 120000,
                        toolCallsStarted: 1
                    )
                ))
            ))
        }
        events(ModelEvent.TextDelta("recovered output"))
        events(ModelEvent.Completed)
        Result.Ok(contractModelReply(
            [ModelBlock(ModelBlockKind.Text, text: "recovered")],
            stopReason: "end_turn", responseId: "deadline-retry-success"
        ))
    }
}

func toolEvidenceBlocksRetryContract(): Unit {
    let decisions = RecordingModelDecisionPort()
    let model = ToolEvidenceTimeoutModel()
    let runs = MemoryRuns()
    let catalog = ToolCatalog()
    let result = AgentCore(
        model, runs,
        ToolPipeline(catalog, MemoryOperations(), MemoryAudit(), FixtureIds()),
        catalog, modelDecisionRuntime: Some(decisions)
    ).start(AgentRunRequest(
        RunId("tool-evidence-no-retry-run"),
        SessionId("tool-evidence-no-retry-session"),
        "fixture", "do not replay provisional tool evidence"
    ))
    expect(result.isError() && model.calls == 1 && decisions.createdAttempts.size == 1 &&
        runs.modelAttempts[0].replayBarrier == ModelAttemptReplayBarrier.ToolEvidence,
        "T6b provisional ToolCall evidence durably prevents A2")
}

func malformedToolArgumentsRetryContract(): Unit {
    let model = MalformedToolArgumentsThenSuccessModel()
    let decisions = RecordingModelDecisionPort()
    let catalog = ToolCatalog()
    let runs = MemoryRuns()
    let threads = InMemoryThreadRuntimeRegistry(
        ContextProjector("malformed-tool-retry-contract", ConservativeThreadTokenEstimator()),
        { => agentUtcMillis() }
    )
    let result = AgentCore(
        model, runs,
        ToolPipeline(catalog, MemoryOperations(), MemoryAudit(), FixtureIds()),
        catalog,
        threadRuntimes: Some(threads),
        modelDecisionRuntime: Some(decisions),
        modelAttemptRecovery: ModelAttemptRecoveryPolicy(
            mode: ModelAttemptRecoveryMode.RecoveryV1,
            attemptTimeoutMillis: 5000,
            maxRecoveryRetries: 1
        )
    ).start(AgentRunRequest(
        RunId("malformed-tool-retry-run"),
        SessionId("malformed-tool-retry-session"),
        "fixture", "retry malformed terminal tool arguments"
    ))
    let snapshot = threads.acquire(
        ThreadId("malformed-tool-retry-session"), "agent-core"
    ).value().getOrThrow().threadSnapshot()
    var toolItems: Int64 = 0
    for (item in snapshot.items) {
        if (item.kind == ItemKind.ToolCall || item.kind == ItemKind.ToolResult) {
            toolItems += 1
        }
    }
    let finalSnapshot = runs.find(RunId("malformed-tool-retry-run")).value().getOrThrow()
    var observedFailedUsage = false
    for (event in runs.eventLog) {
        match (event.payload) {
            case AgentEventPayload.ModelRequestAttemptCompleted(value) =>
                if (value.attempt == 1) {
                    observedFailedUsage = match (value.usage) {
                        case Some(usage) => usage.inputTokens == 500 &&
                            usage.outputTokens == 100
                        case None => false
                    }
                }
            case _ => ()
        }
    }
    expect(
        finalSnapshot.usage.inputTokens == 500 && finalSnapshot.usage.outputTokens == 100 &&
        observedFailedUsage && result.isOk() && model.calls == 2 &&
        decisions.attempts == 2 &&
        decisions.decisions == 1 && runs.modelAttempts.size == 2 &&
        runs.modelAttempts[0].replayBarrier == ModelAttemptReplayBarrier.ToolEvidence &&
        decisions.terminalizedIds.size == 1 &&
        decisions.terminalizedIds[0].value == runs.modelAttempts[0].id.value &&
        decisions.terminalizedLifecycles[0] == ModelAttemptLifecycle.Abandoned &&
        snapshot.items.size == 2 && toolItems == 0,
        "malformed terminal tool JSON retries after ToolEvidence without canonical tool items"
    )
}

func providerTerminalMissingRetryContract(): Unit {
    let model = ProviderTerminalMissingThenSuccessModel()
    let decisions = RecordingModelDecisionPort()
    let catalog = ToolCatalog()
    let runs = MemoryRuns()
    let threads = InMemoryThreadRuntimeRegistry(
        ContextProjector("provider-terminal-retry-contract", ConservativeThreadTokenEstimator()),
        { => agentUtcMillis() }
    )
    let result = AgentCore(
        model, runs,
        ToolPipeline(catalog, MemoryOperations(), MemoryAudit(), FixtureIds()),
        catalog, threadRuntimes: Some(threads),
        modelDecisionRuntime: Some(decisions),
        modelAttemptRecovery: ModelAttemptRecoveryPolicy(
            mode: ModelAttemptRecoveryMode.RecoveryV1,
            attemptTimeoutMillis: 5000,
            maxRecoveryRetries: 1
        )
    ).start(AgentRunRequest(
        RunId("provider-terminal-retry-run"),
        SessionId("provider-terminal-retry-session"),
        "fixture", "retry provider EOF before terminal"
    ))
    let snapshot = threads.acquire(
        ThreadId("provider-terminal-retry-session"), "agent-core"
    ).value().getOrThrow().threadSnapshot()
    var toolItems: Int64 = 0
    for (item in snapshot.items) {
        if (item.kind == ItemKind.ToolCall || item.kind == ItemKind.ToolResult) {
            toolItems += 1
        }
    }
    var visibleDeltas: Int64 = 0
    var staleVisible = false
    var recoveredVisible = false
    for (event in runs.eventLog) {
        match (event.payload) {
            case AgentEventPayload.TextDelta(value) =>
                visibleDeltas += 1
                if (value == "stale partial") { staleVisible = true }
                if (value == "recovered partial") { recoveredVisible = true }
            case _ => ()
        }
    }
    expect(
        result.isOk() && model.calls == 2 && decisions.attempts == 2 &&
        decisions.decisions == 1 && runs.modelAttempts.size == 2 &&
        runs.modelAttempts[0].replayBarrier == ModelAttemptReplayBarrier.ToolEvidence &&
        decisions.terminalizedIds.size == 1 &&
        decisions.terminalizedIds[0].value == runs.modelAttempts[0].id.value &&
        decisions.terminalizedLifecycles[0] == ModelAttemptLifecycle.Abandoned &&
        snapshot.items.size == 2 && toolItems == 0 && visibleDeltas == 2 &&
        staleVisible && recoveredVisible &&
        hasEvent(runs.eventLog, "model.attempt_aborted"),
        "provider EOF retries after ToolEvidence while live deltas remain attempt-scoped"
    )
}

func providerTerminalBarrierPersistsDuringCallbackContract(): Unit {
    let runs = MemoryRuns()
    let model = ProviderTerminalBarrierProbeModel(runs)
    let decisions = RecordingModelDecisionPort()
    let catalog = ToolCatalog()
    let result = AgentCore(
        model, runs,
        ToolPipeline(catalog, MemoryOperations(), MemoryAudit(), FixtureIds()),
        catalog, modelDecisionRuntime: Some(decisions)
    ).start(AgentRunRequest(
        RunId("provider-terminal-barrier-run"),
        SessionId("provider-terminal-barrier-session"),
        "fixture", "persist provider terminal before return"
    ))
    expect(
        result.isOk() && model.observedDurableBarrier &&
        runs.modelAttempts.size == 1 &&
        runs.modelAttempts[0].replayBarrier == ModelAttemptReplayBarrier.ProviderTerminal,
        "provider terminal barrier is durable before execute returns"
    )
}

func cancellationAndRunDeadlineBarriersContract(): Unit {
    let admissionRuns = MemoryRuns(blockInitialSave: true)
    let admissionModel = CancellationBarrierModel()
    let admissionCatalog = ToolCatalog()
    let admissionCore = AgentCore(
        admissionModel, admissionRuns,
        ToolPipeline(admissionCatalog, MemoryOperations(), MemoryAudit(), FixtureIds()),
        admissionCatalog
    )
    let admissionRunId = RunId("cancellation-admission-window-run")
    let admissionFuture = spawn {
        admissionCore.start(AgentRunRequest(
            admissionRunId, SessionId("cancellation-admission-window-session"),
            "fixture", "cancel before the compatibility snapshot is visible"
        ))
    }
    while (!admissionRuns.initialSaveStarted()) {
        sleep(Duration.millisecond)
    }
    let admissionCancel = spawn { admissionCore.cancel(admissionRunId) }
    while (!admissionModel.cancellationRequested()) {
        sleep(Duration.millisecond)
    }
    admissionRuns.releaseInitialSave()
    expect(admissionCancel.get().isOk() && admissionFuture.get().isError() &&
        admissionModel.calls == 0,
        "cancellation uses the active owner before the compatibility snapshot is visible")

    let cancellationRuns = MemoryRuns()
    let cancellationModel = CancellationBarrierModel()
    let cancellationCatalog = ToolCatalog()
    let cancellationCore = AgentCore(
        cancellationModel, cancellationRuns,
        ToolPipeline(
            cancellationCatalog, MemoryOperations(), MemoryAudit(), FixtureIds()
        ),
        cancellationCatalog
    )
    let cancellationRunId = RunId("cancellation-barrier-run")
    let cancellationFuture = spawn {
        cancellationCore.start(AgentRunRequest(
            cancellationRunId, SessionId("cancellation-barrier-session"),
            "fixture", "cancel after dispatch",
            budget: ResourceBudget(maxWallMillis: 60000, maxIdleMillis: 60000)
        ))
    }
    while (!cancellationModel.hasStarted()) {
        sleep(Duration.millisecond * 5)
    }
    expect(cancellationCore.cancel(cancellationRunId).isOk(),
        "user cancellation reaches the active model Attempt")
    let cancelled = cancellationFuture.get()
    expect(cancelled.isError() && cancellationModel.calls == 1 &&
        cancellationRuns.modelAttempts.size == 1 &&
        cancellationRuns.modelAttempts[0].replayBarrier ==
            ModelAttemptReplayBarrier.Cancelled,
        "first cancellation observation durably blocks model replay")

    let deadlineRuns = MemoryRuns()
    let deadlineModel = CancellationBarrierModel()
    let deadlineCatalog = ToolCatalog()
    let deadlineCore = AgentCore(
        deadlineModel, deadlineRuns,
        ToolPipeline(deadlineCatalog, MemoryOperations(), MemoryAudit(), FixtureIds()),
        deadlineCatalog
    )
    let deadlineRunId = RunId("run-deadline-barrier-run")
    // Separate admission/dispatch from expiry. A 20 ms wall budget could
    // expire during admission on a loaded full-workspace gate, so it did not
    // deterministically exercise the post-dispatch replay barrier.
    let deadlineFuture = spawn {
        deadlineCore.start(AgentRunRequest(
            deadlineRunId,
            SessionId("run-deadline-barrier-session"),
            "fixture", "expire after dispatch",
            budget: ResourceBudget(maxWallMillis: 5000, maxIdleMillis: 60000)
        ))
    }
    while (!deadlineModel.hasStarted()) {
        sleep(Duration.millisecond * 5)
    }
    let deadline = deadlineFuture.get()
    expect(deadline.isError() && deadlineModel.calls == 1 &&
        deadlineRuns.modelAttempts.size == 1 &&
        deadlineRuns.modelAttempts[0].replayBarrier ==
            ModelAttemptReplayBarrier.RunDeadline,
        "first Run deadline observation durably blocks model replay")
}

class CancellationBarrierModel <: ModelPort {
    private let lock = Mutex()
    var calls: Int64 = 0
    private var started = false
    private var cancelled = false

    public func execute(request: ModelRequest, events: ModelEventSink): Result<ModelReply> {
        let _ = request.requestId
        let _ = events
        lock.lock()
        try {
            calls += 1
            started = true
        } finally { lock.unlock() }
        while (!isCancelled()) {
            sleep(Duration.millisecond * 5)
        }
        Result.Err(AgentError(
            AgentErrorKind.Cancelled, "fixture.cancelled", "fixture model cancelled"
        ))
    }

    public func cancel(requestId: String): Result<Unit> {
        let _ = requestId
        lock.lock()
        try { cancelled = true } finally { lock.unlock() }
        Result.Ok(())
    }

    func hasStarted(): Bool {
        lock.lock()
        try { started } finally { lock.unlock() }
    }
    func cancellationRequested(): Bool {
        lock.lock()
        try { cancelled } finally { lock.unlock() }
    }

    private func isCancelled(): Bool {
        lock.lock()
        try { cancelled } finally { lock.unlock() }
    }
}

class ToolEvidenceTimeoutModel <: ModelPort {
    var calls: Int64 = 0
    public func execute(request: ModelRequest, events: ModelEventSink): Result<ModelReply> {
        let _ = request.requestId
        calls += 1
        events(ModelEvent.ToolCallStarted("partial", "write"))
        events(ModelEvent.ToolArgumentsDelta("partial", "{\"path\":"))
        Result.Err(AgentError(
            AgentErrorKind.Timeout,
            "fixture.tool_evidence_timeout",
            "tool evidence raced timeout",
            retryable: true,
            attemptFailure: Some(AttemptFailure(AttemptFailureKind.StreamIdleTimeout))
        ))
    }
}

func durableDecisionSuppressesRetryRaceContract(): Unit {
    let model = DeadlineRaceModel()
    let decisions = TimeoutRaceDecisionPort()
    let catalog = ToolCatalog()
    let result = AgentCore(
        model, MemoryRuns(),
        ToolPipeline(catalog, MemoryOperations(), MemoryAudit(), FixtureIds()),
        catalog, modelDecisionRuntime: Some(decisions)
    ).start(AgentRunRequest(
        RunId("deadline-decision-race-run"),
        SessionId("deadline-decision-race-session"),
        "fixture", "race durable decision"
    ))
    expect(result.isOk() && model.calls == 1 && decisions.attempts == 1 &&
        decisions.projected,
        "T8 a durable Decision observed on the timeout path is projected without A2")
}

class DeadlineRaceModel <: ModelPort {
    var calls: Int64 = 0
    public func execute(request: ModelRequest, events: ModelEventSink): Result<ModelReply> {
        let _ = request.requestId
        calls += 1
        events(ModelEvent.ReasoningDelta("partial"))
        Result.Err(AgentError(
            AgentErrorKind.Timeout, "fixture.timeout_race", "timeout raced persistence",
            retryable: true,
            attemptFailure: Some(AttemptFailure(
                AttemptFailureKind.AttemptHardDeadlineExceeded
            ))
        ))
    }
}

class TimeoutRaceDecisionPort <: ModelDecisionRuntimePort {
    var lookups: Int64 = 0
    var attempts: Int64 = 0
    var projected = false
    private var activeAttemptId = ModelAttemptId("timeout-race-unbound")
    private var activeSemanticRequestId = SemanticModelRequestId("timeout-race-unbound")
    public func abandonOpenAttempts(runId: RunId, abandonedAtMillis: Int64): Result<Unit> {
        let _ = runId.value
        let _ = abandonedAtMillis
        Result.Ok(())
    }
    public func createAttempt(value: DurableModelAttempt): Result<Unit> {
        activeAttemptId = value.id
        activeSemanticRequestId = value.semanticRequestId
        attempts += 1
        Result.Ok(())
    }
    public func terminalizeAttempt(
        attemptId: ModelAttemptId, lifecycle: ModelAttemptLifecycle,
        failureKind: String, completedAtMillis: Int64
    ): Result<Unit> {
        let _ = attemptId.value
        let _ = lifecycle
        let _ = failureKind
        let _ = completedAtMillis
        Result.Ok(())
    }
    public func persistValidatedDecision(value: ModelDecision): Result<Unit> {
        let _ = value.id.value
        Result.Ok(())
    }
    public func finalizeUsage(
        decisionId: ModelDecisionId, usage: ModelUsage, finalizedAtMillis: Int64
    ): Result<Unit> {
        let _ = decisionId.value
        let _ = usage.outputTokens
        let _ = finalizedAtMillis
        Result.Ok(())
    }
    public func uncommittedDecision(runId: RunId): Result<?ModelDecision> {
        let _ = runId.value
        lookups += 1
        Result.Ok(if (lookups == 1 || projected) { None } else { Some(ModelDecision(
            ModelDecisionId("timeout-race-decision"),
            activeAttemptId,
            activeSemanticRequestId,
            [DurableDecisionBlock(
                DecisionBlockId("timeout-race-block"), 0,
                ModelBlock(ModelBlockKind.Text, text: "durable winner")
            )],
            TerminalEvidence(
                "fixture", "message_stop", messageTerminalObserved: true,
                streamEofObserved: true, adapterVersion: "race-v1"
            ),
            DecisionValidationStatus.Validated,
            CompletionDisposition.Complete,
            DecisionOutcome.Response,
            "race-content", "race-replay", 1,
            providerId: "fixture", providerResponseId: "race-response",
            createdAtMillis: 1
        )) })
    }
    public func recordCanonicalProjection(
        decisionId: ModelDecisionId, sources: Array<CommittedToolCallSource>
    ): Result<Unit> {
        let _ = decisionId.value
        let _ = sources.size
        projected = true
        Result.Ok(())
    }
    public func committedToolCallSources(
        runId: RunId
    ): Result<Array<CommittedToolCallSource>> {
        let _ = runId.value
        Result.Ok([])
    }
}

func modelResumeCrashWindowMatrixContract(): Unit {
    preparedAttemptResumeContract()
    claimedAttemptRestartContract()
    claimedA2NeverCreatesA3Contract()
    frozenTranscriptMismatchBlocksRecoveryContract()
    missingTranscriptBlocksRecoveryContract()
    durableDecisionResumeStartsNoProviderContract()
}

func preparedAttemptResumeContract(): Unit {
    let runs = MemoryRuns(failClaimBeforeCommitAt: 1)
    let decisions = RecordingModelDecisionPort()
    let model = ResumeAnswerModel()
    let catalog = ToolCatalog()
    let request = AgentRunRequest(
        RunId("prepared-resume-run"), SessionId("prepared-resume-session"),
        "fixture", "resume prepared attempt"
    )
    let core = AgentCore(
        model, runs,
        ToolPipeline(catalog, MemoryOperations(), MemoryAudit(), FixtureIds()),
        catalog, threadRuntimes: Some(resumeThreadRegistry("prepared-resume")),
        modelDecisionRuntime: Some(decisions)
    )
    let first = core.start(request)
    expect(first.isError() && model.calls == 0 && runs.modelAttempts.size == 1 &&
        runs.modelAttempts[0].dispatchState == ModelAttemptDispatchState.Prepared,
        "R1 crash before dispatch leaves A1 Prepared")
    runs.failClaimBeforeCommitAt = 0
    let resumed = core.resume(request)
    match (resumed) {
        case Result.Ok(_) => ()
        case Result.Err(error) => throw IllegalStateException(
            "R1 resume failed: " + error.code + ": " + error.message
        )
    }
    let r1Snapshot = runs.find(request.runId).value().getOrThrow()
    expect(
        resumed.isOk() && model.calls == 1 && runs.modelAttempts.size == 1 &&
            r1Snapshot.status == RunState.Completed &&
            r1Snapshot.modelRequests == 1 && runs.savedContinuation.isNone(),
        "R1 Prepared A1 resumes once, completes, and clears its continuation"
    )
    expect(
        eventCount(runs.eventLog, "model.restart_retry_possible_duplicate") == 0 &&
            eventIndexForAttempt(runs.eventLog, "model.attempt_started",
                runs.modelAttempts[0].id) >= 0,
        "R1 reuses A1 without a duplicate warning and emits provider start"
    )
}

func frozenTranscriptMismatchBlocksRecoveryContract(): Unit {
    let runs = MemoryRuns(failClaimBeforeCommitAt: 1)
    let model = ResumeAnswerModel()
    let catalog = ToolCatalog()
    let request = AgentRunRequest(
        RunId("frozen-transcript-mismatch-run"),
        SessionId("frozen-transcript-mismatch-session"),
        "fixture", "reject changed adapter projection"
    )
    let threadRegistry = resumeThreadRegistry("frozen-transcript-mismatch")
    let first = AgentCore(
        model, runs,
        ToolPipeline(catalog, MemoryOperations(), MemoryAudit(), FixtureIds()),
        catalog,
        threadRuntimes: Some(threadRegistry),
        modelDecisionRuntime: Some(RecordingModelDecisionPort())
    ).start(request)
    expect(first.isError() && model.calls == 0 &&
        runs.modelAttempts[0].transcriptSnapshot == "resume-transcript-v1",
        "R1 persists the exact adapter transcript before dispatch")
    runs.failClaimBeforeCommitAt = 0
    model.transcriptVersion = "v2"
    let resumed = AgentCore(
        model, runs,
        ToolPipeline(catalog, MemoryOperations(), MemoryAudit(), FixtureIds()),
        catalog,
        threadRuntimes: Some(threadRegistry),
        modelDecisionRuntime: Some(RecordingModelDecisionPort())
    ).resume(request)
    expect(resumed.isError() && match (resumed.error()) {
        case Some(error) => error.code == "model.attempt_replay_binding_invalid"
        case None => false
    } && model.calls == 0,
        "R1 rejects recovery when the active adapter cannot reproduce the frozen transcript")
}

func missingTranscriptBlocksRecoveryContract(): Unit {
    let runs = MemoryRuns(failClaimBeforeCommitAt: 1)
    let model = ResumeAnswerModel()
    let catalog = ToolCatalog()
    let request = AgentRunRequest(
        RunId("missing-transcript-run"),
        SessionId("missing-transcript-session"),
        "fixture", "reject an unbound legacy attempt"
    )
    let threadRegistry = resumeThreadRegistry("missing-transcript")
    let first = AgentCore(
        model, runs,
        ToolPipeline(catalog, MemoryOperations(), MemoryAudit(), FixtureIds()),
        catalog,
        threadRuntimes: Some(threadRegistry),
        modelDecisionRuntime: Some(RecordingModelDecisionPort())
    ).start(request)
    expect(first.isError() && model.calls == 0,
        "R1 fixture stops before dispatching its prepared Attempt")
    // An Attempt that crashed before freezing a transcript has nothing to
    // restore, so recovery rebuilds the request from the frozen checkpoint
    // instead of refusing it. The binding error must NOT be produced.
    runs.modelAttempts[0] = fixtureAttemptWithTranscriptSnapshot(
        runs.modelAttempts[0], ""
    )
    runs.failClaimBeforeCommitAt = 0
    let resumed = AgentCore(
        model, runs,
        ToolPipeline(catalog, MemoryOperations(), MemoryAudit(), FixtureIds()),
        catalog,
        threadRuntimes: Some(threadRegistry),
        modelDecisionRuntime: Some(RecordingModelDecisionPort())
    ).resume(request)
    expect(model.calls == 1 && match (resumed) {
        case Result.Err(error) => error.code != "model.attempt_replay_binding_invalid"
        case Result.Ok(_) => true
    }, "R1 recovers an Attempt without a frozen transcript snapshot")

    // A snapshot that IS present must still validate: an unparseable one is a
    // real binding failure and must be rejected before any provider dispatch.
    let brokenRuns = MemoryRuns(failClaimBeforeCommitAt: 1)
    let brokenModel = ResumeAnswerModel()
    let brokenRegistry = resumeThreadRegistry("broken-transcript")
    let brokenFirst = AgentCore(
        brokenModel, brokenRuns,
        ToolPipeline(catalog, MemoryOperations(), MemoryAudit(), FixtureIds()),
        catalog,
        threadRuntimes: Some(brokenRegistry),
        modelDecisionRuntime: Some(RecordingModelDecisionPort())
    ).start(AgentRunRequest(
        RunId("broken-transcript-run"),
        SessionId("broken-transcript-session"),
        "fixture", "reject a mismatched transcript snapshot"
    ))
    expect(brokenFirst.isError() && brokenModel.calls == 0,
        "mismatched transcript fixture stops before dispatching its prepared Attempt")
    brokenRuns.modelAttempts[0] = fixtureAttemptWithTranscriptSnapshot(
        brokenRuns.modelAttempts[0], "not-a-resume-transcript"
    )
    brokenRuns.failClaimBeforeCommitAt = 0
    let brokenResumed = AgentCore(
        brokenModel, brokenRuns,
        ToolPipeline(catalog, MemoryOperations(), MemoryAudit(), FixtureIds()),
        catalog,
        threadRuntimes: Some(brokenRegistry),
        modelDecisionRuntime: Some(RecordingModelDecisionPort())
    ).resume(AgentRunRequest(
        RunId("broken-transcript-run"),
        SessionId("broken-transcript-session"),
        "fixture", "reject a mismatched transcript snapshot"
    ))
    expect(brokenResumed.isError() && match (brokenResumed.error()) {
        case Some(error) => error.code == "model.attempt_replay_binding_invalid"
        case None => false
    } && brokenModel.calls == 0,
        "R1 rejects an Attempt whose frozen transcript snapshot cannot be restored")
}

func claimedAttemptRestartContract(): Unit {
    let runs = MemoryRuns(failClaimAfterCommitAt: 1)
    let decisions = RecordingModelDecisionPort()
    let model = ResumeAnswerModel()
    let catalog = ToolCatalog()
    let threadRegistry = resumeThreadRegistry("claimed-resume")
    let request = AgentRunRequest(
        RunId("claimed-resume-run"), SessionId("claimed-resume-session"),
        "fixture", "resume claimed attempt"
    )
    let first = AgentCore(
        model, runs,
        ToolPipeline(catalog, MemoryOperations(), MemoryAudit(), FixtureIds()),
        catalog, threadRuntimes: Some(threadRegistry),
        modelDecisionRuntime: Some(decisions)
    ).start(request)
    expect(first.isError() && model.calls == 0 &&
        runs.modelAttempts[0].dispatchState == ModelAttemptDispatchState.DispatchClaimed,
        "R2 crash after A1 dispatch freezes a claimed parent")
    runs.failClaimAfterCommitAt = 0
    let resumed = AgentCore(
        model, runs,
        ToolPipeline(catalog, MemoryOperations(), MemoryAudit(), FixtureIds()),
        catalog, threadRuntimes: Some(threadRegistry),
        modelDecisionRuntime: Some(decisions)
    ).resume(request)
    let r2Attempt = runs.modelAttempts[1]
    let r2Policy = eventIndexForAttempt(runs.eventLog,
        "model.attempt_policy_applied", r2Attempt.id)
    let r2Duplicate = eventIndexForAttempt(runs.eventLog,
        "model.restart_retry_possible_duplicate", r2Attempt.id)
    let r2Dispatch = eventIndexForAttempt(runs.eventLog,
        "model.attempt_dispatch_claimed", r2Attempt.id)
    let r2Started = eventIndexForAttempt(runs.eventLog,
        "model.attempt_started", r2Attempt.id)
    let r2Completed = requestAttemptIndex(runs.eventLog, 2,
        ModelRequestOutcome.Succeeded)
    let r2Snapshot = runs.find(request.runId).value().getOrThrow()
    expect(
        resumed.isOk() && model.calls == 1 && runs.modelAttempts.size == 2 &&
            runs.modelAttempts[0].lifecycle == ModelAttemptLifecycle.Abandoned &&
            r2Attempt.attemptNo == 2 && r2Snapshot.status == RunState.Completed &&
            r2Snapshot.modelRequests == 1 && runs.savedContinuation.isNone() &&
            r2Policy >= 0 && r2Duplicate >= 0 && r2Dispatch >= 0 &&
            r2Started >= 0 && r2Completed >= 0,
        "R2 A1 to A2 restart boundary commits, dispatches, and completes once"
    )
    expect(
        r2Policy < r2Duplicate && r2Duplicate < r2Dispatch &&
            r2Dispatch < r2Started && r2Started < r2Completed,
        "R2 restart trace orders policy, duplicate warning, claim, start, and completion"
    )
}

func claimedA2NeverCreatesA3Contract(): Unit {
    let runs = MemoryRuns(failClaimAfterCommitAt: 1)
    let decisions = RecordingModelDecisionPort()
    let model = ResumeAnswerModel()
    let catalog = ToolCatalog()
    let threadRegistry = resumeThreadRegistry("claimed-a2")
    let request = AgentRunRequest(
        RunId("claimed-a2-run"), SessionId("claimed-a2-session"),
        "fixture", "never create A3"
    )
    let firstCore = AgentCore(
        model, runs,
        ToolPipeline(catalog, MemoryOperations(), MemoryAudit(), FixtureIds()),
        catalog, threadRuntimes: Some(threadRegistry),
        modelDecisionRuntime: Some(decisions)
    )
    expect(firstCore.start(request).isError(), "R3 A1 claim crash is injected")
    runs.failClaimAfterCommitAt = 2
    let secondCore = AgentCore(
        model, runs,
        ToolPipeline(catalog, MemoryOperations(), MemoryAudit(), FixtureIds()),
        catalog, threadRuntimes: Some(threadRegistry),
        modelDecisionRuntime: Some(decisions)
    )
    expect(secondCore.resume(request).isError() && runs.modelAttempts.size == 2 &&
        runs.modelAttempts[1].dispatchState == ModelAttemptDispatchState.DispatchClaimed,
        "R3 A2 claim crash is durable")
    runs.failClaimAfterCommitAt = 0
    let thirdCore = AgentCore(
        model, runs,
        ToolPipeline(catalog, MemoryOperations(), MemoryAudit(), FixtureIds()),
        catalog, threadRuntimes: Some(threadRegistry),
        modelDecisionRuntime: Some(decisions)
    )
    let eventsBeforeReject = runs.eventLog.size
    let rejected = thirdCore.resume(request)
    let continuationKeepsA2 = match (runs.savedContinuation) {
        case Some(value) => match (value.modelCheckpoint()) {
            case Some(checkpoint) => checkpoint.activeAttemptId.value ==
                runs.modelAttempts[1].id.value
            case None => false
        }
        case None => false
    }
    expect(
        rejected.isError() && match (rejected.error()) {
            case Some(error) => error.code == "model.restart_retry_not_allowed"
            case None => false
        } && model.calls == 0 && runs.modelAttempts.size == 2 &&
            runs.eventLog.size == eventsBeforeReject && continuationKeepsA2,
        "R3 claimed A2 rejects replay without A3, provider I/O, or new events"
    )
}

func durableDecisionResumeStartsNoProviderContract(): Unit {
    let runs = MemoryRuns(failClaimAfterCommitAt: 1)
    let decisions = RecordingModelDecisionPort()
    let model = ResumeAnswerModel()
    let catalog = ToolCatalog()
    let threadRegistry = resumeThreadRegistry("durable-resume")
    let request = AgentRunRequest(
        RunId("durable-resume-run"), SessionId("durable-resume-session"),
        "fixture", "reuse durable decision"
    )
    let firstCore = AgentCore(
        model, runs,
        ToolPipeline(catalog, MemoryOperations(), MemoryAudit(), FixtureIds()),
        catalog, threadRuntimes: Some(threadRegistry),
        modelDecisionRuntime: Some(decisions)
    )
    expect(firstCore.start(request).isError(), "R4 dispatch crash is injected")
    let attempt = runs.modelAttempts[0]
    decisions.recoveredDecision = Some(ModelDecision(
        ModelDecisionId("durable-resume-decision"),
        attempt.id, attempt.semanticRequestId,
        [DurableDecisionBlock(
            DecisionBlockId("durable-resume-block"), 0,
            ModelBlock(ModelBlockKind.Text, text: "durable response")
        )],
        TerminalEvidence(
            "fixture", "message_stop", messageTerminalObserved: true,
            streamEofObserved: true, adapterVersion: "resume-v1"
        ),
        DecisionValidationStatus.Validated,
        CompletionDisposition.Complete,
        DecisionOutcome.Response,
        "durable-content", "durable-replay", 1,
        providerId: "fixture", providerResponseId: "durable-response",
        createdAtMillis: 1
    ))
    runs.failClaimAfterCommitAt = 0
    let resumed = AgentCore(
        model, runs,
        ToolPipeline(catalog, MemoryOperations(), MemoryAudit(), FixtureIds()),
        catalog, threadRuntimes: Some(threadRegistry),
        modelDecisionRuntime: Some(decisions)
    ).resume(request)
    let r4Snapshot = runs.find(request.runId).value().getOrThrow()
    expect(
        resumed.isOk() && model.calls == 0 && runs.modelAttempts.size == 1 &&
            r4Snapshot.status == RunState.Completed &&
            r4Snapshot.modelRequests == 1 && runs.savedContinuation.isNone() &&
            decisions.projected &&
            eventCount(runs.eventLog, "model.restart_retry_possible_duplicate") == 0 &&
            eventCount(runs.eventLog, "model.attempt_started") == 0,
        "R4 durable Decision commits directly with zero provider starts or A2"
    )
}

func resumeThreadRegistry(name: String): ThreadRuntimeRegistry {
    InMemoryThreadRuntimeRegistry(
        ContextProjector(name, ConservativeThreadTokenEstimator()),
        { => agentUtcMillis() }
    )
}

class ResumeAnswerModel <: ModelPort {
    var transcriptVersion = "v1"
    var calls: Int64 = 0
    public func transcriptSnapshot(request: ModelRequest): ?String {
        let _ = request.requestId
        Some("resume-transcript-" + transcriptVersion)
    }

    public func validateTranscriptSnapshot(snapshot: String): Bool {
        snapshot.startsWith("resume-transcript-")
    }
    public func execute(request: ModelRequest, events: ModelEventSink): Result<ModelReply> {
        let _ = request.requestId
        calls += 1
        events(ModelEvent.Completed)
        Result.Ok(contractModelReply(
            [ModelBlock(ModelBlockKind.Text, text: "resumed")],
            stopReason: "end_turn", responseId: "resume-answer"
        ))
    }
}

func typedTerminalFailureContract(): Unit {
    let limited = runTerminalFailureModel(
        OutputLimitedModel(), "output-limited-run", "output-limited-session"
    )
    expect(limited.isError() && match (limited.error()) {
        case Some(error) => match (error.attemptFailure) {
            case Some(value) => value.kind == AttemptFailureKind.OutputLimitedBeforeDecision
            case None => false
        }
        case None => false
    }, "T11 output-limited-before-decision is typed separately from transport timeout")
    let missing = runTerminalFailureModel(
        MissingTerminalModel(), "missing-terminal-run", "missing-terminal-session"
    )
    expect(missing.isError() && match (missing.error()) {
        case Some(error) => match (error.attemptFailure) {
            case Some(value) => value.kind == AttemptFailureKind.ProviderTerminalMissing
            case None => false
        }
        case None => false
    }, "T12 provider EOF without terminal evidence is ProviderTerminalMissing")
}

func runTerminalFailureModel(
    model: ModelPort,
    runId: String,
    sessionId: String
): Result<AgentRunOutcome> {
    let catalog = ToolCatalog()
    AgentCore(
        model, MemoryRuns(),
        ToolPipeline(catalog, MemoryOperations(), MemoryAudit(), FixtureIds()),
        catalog
    ).start(AgentRunRequest(RunId(runId), SessionId(sessionId), "fixture", "fail"))
}

class OutputLimitedModel <: ModelPort {
    public func execute(request: ModelRequest, events: ModelEventSink): Result<ModelReply> {
        let _ = request.requestId
        events(ModelEvent.ProviderProgress(
            ProviderStreamEvent.MessageTerminalObserved(TerminalEvidence(
                "fixture", "message_stop", rawStopReason: "max_tokens",
                messageTerminalObserved: true, streamEofObserved: true,
                adapterVersion: "terminal-failure-v1"
            ))
        ))
        Result.Ok(ModelReply(
            [ModelBlock(ModelBlockKind.Text, text: "partial")],
            stopReason: "max_tokens", acceptedOutput: false,
            providerId: "fixture", responseId: "limited",
            terminalEvidence: Some(TerminalEvidence(
                "fixture", "message_stop", rawStopReason: "max_tokens",
                messageTerminalObserved: true, streamEofObserved: true,
                adapterVersion: "terminal-failure-v1"
            )),
            completionDisposition: CompletionDisposition.OutputLimited,
            decisionOutcome: DecisionOutcome.Response,
            validationVersion: 1
        ))
    }
}

class MissingTerminalModel <: ModelPort {
    public func execute(request: ModelRequest, events: ModelEventSink): Result<ModelReply> {
        let _ = request.requestId
        events(ModelEvent.TextDelta("partial"))
        events(ModelEvent.ProviderProgress(ProviderStreamEvent.StreamTransportClosed))
        Result.Ok(ModelReply(
            [ModelBlock(ModelBlockKind.Text, text: "partial")],
            stopReason: "end_turn", acceptedOutput: true,
            providerId: "fixture", responseId: "missing-terminal",
            completionDisposition: CompletionDisposition.ProtocolIncomplete,
            decisionOutcome: DecisionOutcome.Response,
            validationVersion: 1
        ))
    }
}

func outputLimitedBeforeDecisionRecoveryContract(): Unit {
    let model = ReasoningStarvationModel()
    let decisions = RecordingModelDecisionPort()
    let runs = MemoryRuns()
    let catalog = ToolCatalog()
    let echo = EchoTool()
    expect(catalog.register(
        ToolDescriptor(
            ModelToolDefinition("echo", "echo", objectValue([])),
            Capability(CapabilityKind.WorkspaceRead)
        ),
        echo
    ).isOk(), "reasoning-starvation fixture tool registers")
    let result = AgentCore(
        model, runs,
        ToolPipeline(catalog, MemoryOperations(), MemoryAudit(), FixtureIds()),
        catalog,
        modelDecisionRuntime: Some(decisions),
        modelAttemptRecovery: ModelAttemptRecoveryPolicy(
            mode: ModelAttemptRecoveryMode.RecoveryV1,
            maxRecoveryRetries: 1
        )
    ).start(AgentRunRequest(
        RunId("reasoning-starvation-run"),
        SessionId("reasoning-starvation-session"),
        "deepseek/profile-model",
        "produce one complete tool decision",
        thinking: ThinkingLevel.High,
        userRequestedThinking: Some(ThinkingLevel.High),
        thinkingSource: ThinkingPreferenceSource.ExplicitUser,
        modelCapabilitiesSnapshot: Some(ModelExecutionCapabilitiesSnapshot(
            "deepseek/profile-model",
            ThinkingCapabilities(
                ThinkingControlMode.Effort,
                supportedLevels: [ThinkingLevel.Low, ThinkingLevel.High]
            ),
            4096
        )),
        capabilities: CapabilitySet(values: [Capability(CapabilityKind.WorkspaceRead)]),
        budget: ResourceBudget(maxOutputTokens: 4096)
    ))
    expect(result.isOk() && model.calls == 3 && model.thinkingLevels.size == 3 &&
        model.thinkingLevels[0] == ThinkingLevel.High &&
        model.thinkingLevels[1] == ThinkingLevel.Low &&
        model.thinkingLevels[2] == ThinkingLevel.High,
        "output-limited child attempt lowers only that semantic request and the next turn restores requested thinking")
    expect(decisions.createdAttempts.size == 3 &&
        decisions.createdAttempts[0].parentAttemptId.isNone() &&
        decisions.createdAttempts[1].parentAttemptId.isSome() &&
        decisions.createdAttempts[1].policyReason == "output_limit_recovery" &&
        decisions.createdAttempts[1].policy.field("thinking_source").getOrThrow().text == "explicit_user" &&
        echo.persistedResults == 1,
        "child Attempt is durable before I/O, retains requested-policy audit, and only the accepted retry tool executes")
}

class ReasoningStarvationModel <: ModelPort {
    var calls: Int64 = 0
    let thinkingLevels = ArrayList<ThinkingLevel>()

    public func execute(request: ModelRequest, events: ModelEventSink): Result<ModelReply> {
        calls += 1
        thinkingLevels.add(request.thinking)
        if (calls == 1) {
            events(ModelEvent.ReasoningDelta("long reasoning"))
            events(ModelEvent.ToolCallStarted("partial-call", "echo"))
            events(ModelEvent.ToolArgumentsDelta("partial-call", "{\"text\":"))
            let terminal = TerminalEvidence(
                "openai_chat_completions", "finish_reason",
                rawStopReason: "max_tokens", messageTerminalObserved: true,
                streamEofObserved: true, adapterVersion: "deepseek-regression-v1"
            )
            events(ModelEvent.ProviderProgress(
                ProviderStreamEvent.MessageTerminalObserved(terminal)
            ))
            return Result.Ok(ModelReply(
                [ModelBlock(ModelBlockKind.Reasoning, text: "long reasoning")],
                stopReason: "max_tokens", acceptedOutput: false,
                providerId: "deepseek-openai", responseId: "limited-1",
                usage: Some(ModelUsage(outputTokens: 100, reasoningTokens: 90)),
                terminalEvidence: Some(terminal),
                completionDisposition: CompletionDisposition.OutputLimited,
                decisionOutcome: DecisionOutcome.Unknown,
                validationVersion: 1
            ))
        }
        if (calls == 2) {
            events(ModelEvent.ToolCallStarted("accepted-call", "echo"))
            events(ModelEvent.ToolArgumentsDelta("accepted-call", "{}"))
            events(ModelEvent.ToolCallCompleted("accepted-call"))
            events(ModelEvent.Completed)
            return Result.Ok(contractModelReply(
                [ModelBlock(
                    ModelBlockKind.ToolCall,
                    callId: "accepted-call", name: "echo", arguments: objectValue([])
                )],
                stopReason: "tool_calls", providerId: "deepseek-openai",
                responseId: "accepted-2"
            ))
        }
        events(ModelEvent.Completed)
        Result.Ok(contractModelReply(
            [ModelBlock(ModelBlockKind.Text, text: "done")],
            stopReason: "stop", providerId: "deepseek-openai",
            responseId: "final-3"
        ))
    }
}

func outputLimitedRecoveryExhaustionContract(): Unit {
    let model = AlwaysOutputLimitedModel()
    let decisions = RecordingModelDecisionPort()
    let catalog = ToolCatalog()
    let result = AgentCore(
        model, MemoryRuns(),
        ToolPipeline(catalog, MemoryOperations(), MemoryAudit(), FixtureIds()),
        catalog,
        modelDecisionRuntime: Some(decisions),
        modelAttemptRecovery: ModelAttemptRecoveryPolicy(maxRecoveryRetries: 1)
    ).start(AgentRunRequest(
        RunId("reasoning-exhausted-run"), SessionId("reasoning-exhausted-session"),
        "deepseek/exhausted", "never reaches a decision",
        thinking: ThinkingLevel.High,
        modelCapabilitiesSnapshot: Some(ModelExecutionCapabilitiesSnapshot(
            "deepseek/exhausted",
            ThinkingCapabilities(
                ThinkingControlMode.Effort,
                supportedLevels: [ThinkingLevel.Low, ThinkingLevel.High]
            ),
            2048
        )),
        budget: ResourceBudget(maxOutputTokens: 2048)
    ))
    expect(result.isError() && model.calls == 2 && decisions.decisions == 0 &&
        match (result.error()) {
            case Some(error) => error.code == "model.output_limited_before_decision" &&
                error.field("recovery_attempts") == Some("1") &&
                error.field("reasoning_tokens") == Some("90") &&
                error.field("effective_wire_output_tokens") == Some("2048") &&
                error.field("effective_thinking_level") == Some("low") &&
                error.field("parent_attempt_id").isSome() &&
                error.field("reasoning_share").isSome() &&
                error.field("decision_boundary_accepted") == Some("false")
            case None => false
        },
        "output-limited recovery is bounded and reports the reasoning-starvation root cause")
}

class AlwaysOutputLimitedModel <: ModelPort {
    var calls: Int64 = 0
    public func execute(request: ModelRequest, events: ModelEventSink): Result<ModelReply> {
        calls += 1
        events(ModelEvent.ReasoningDelta("reasoning"))
        let terminal = TerminalEvidence(
            "openai_chat_completions", "finish_reason",
            rawStopReason: "max_tokens", messageTerminalObserved: true,
            streamEofObserved: true, adapterVersion: "deepseek-exhaustion-v1"
        )
        events(ModelEvent.ProviderProgress(
            ProviderStreamEvent.MessageTerminalObserved(terminal)
        ))
        Result.Ok(ModelReply(
            [ModelBlock(ModelBlockKind.Reasoning, text: "reasoning")],
            stopReason: "max_tokens", acceptedOutput: false,
            providerId: "deepseek-openai", responseId: "limited-" + calls.toString(),
            usage: Some(ModelUsage(outputTokens: 100, reasoningTokens: 90)),
            terminalEvidence: Some(terminal),
            completionDisposition: CompletionDisposition.OutputLimited,
            validationVersion: 1
        ))
    }
}

func activeSkillStackContract(): Unit {
    let model = SkillObservingModel()
    let core = AgentCore(
        model,
        MemoryRuns(),
        ToolPipeline(ToolCatalog(), MemoryOperations(), MemoryAudit(), FixtureIds()),
        ToolCatalog()
    )
    let result = core.start(AgentRunRequest(
        RunId("skill-run"),
        SessionId("skill-session"),
        "fixture",
        "review this",
        contextSnapshot: InvocationContextProjection(contributions: [InvocationContextContribution(
            "example.review", "review", "context://review", "Inspect correctness and cite evidence.",
            ContextContentTrust.UserSelected
        )])
    ))
    expect(result.isOk(), "active Skill Run completes")
    expect(
        model.system.contains("<run_context capabilities=\"none\">") &&
            model.system.contains("Inspect correctness and cite evidence."),
        "active Skill instructions enter the frozen model system prefix"
    )
}

func invalidSkillContextCannotCreateRunContract(): Unit {
    let model = SkillObservingModel()
    let runs = MemoryRuns()
    let catalog = ToolCatalog()
    let core = AgentCore(
        model, runs,
        ToolPipeline(catalog, MemoryOperations(), MemoryAudit(), FixtureIds()),
        catalog
    )
    let result = core.start(AgentRunRequest(
        RunId("invalid-context-run"), SessionId("invalid-context-session"), "fixture", "review",
        contextSnapshot: InvocationContextProjection(contributions: [InvocationContextContribution(
            "example.review", "review", "context://review",
            String.fromUtf8(Array<Byte>(RUN_CONTEXT_SNAPSHOT_MAX_BYTES + 1, repeat: 65)),
            ContextContentTrust.UserSelected
        )])
    ))
    expect(result.isError() && result.error().getOrThrow().code == "context.snapshot_invalid",
        "oversized context is rejected as structured input failure")
    expect(runs.snapshots.isEmpty() && runs.eventLog.isEmpty() &&
        runs.modelAttempts.isEmpty() && model.system == "",
        "context projection validates before durable Run admission or provider execution")
}

func internalModelTestCore(
    modelControl: ControlledModelPort,
    runs: RunRepository
): AgentCore {
    let catalog = ToolCatalog()
    AgentCore(
        modelControl,
        runs,
        ToolPipeline(catalog, MemoryOperations(), MemoryAudit(), FixtureIds()),
        catalog
    )
}

func controlledInternalModelCallContract(): Unit {
    let runs = MemoryRuns()
    let runId = RunId("internal-model-run")
    let sessionId = SessionId("internal-model-session")
    runs.save(RunSnapshot(
        runId,
        sessionId,
        RunState.WaitingApproval,
        modelRequests: 1,
        inputTokens: 10,
        outputTokens: 2,
        costMicros: Some(10)
    )).value().getOrThrow()
    let provider = DetailedUsageModel()
    let control = ControlledModelPort(provider, runs: Some(runs))
    let _ = internalModelTestCore(control, runs)
    let parent = AgentRunRequest(
        runId,
        sessionId,
        "fixture",
        "review pending tool",
        budget: ResourceBudget(
            maxInputTokens: 1000,
            maxOutputTokens: 100,
            maxModelRequests: 2,
            maxCostMicros: 1000
        ),
        pricing: Some(ModelPricing(
            inputMicrosPerMillion: Some(1000000),
            outputMicrosPerMillion: Some(2000000),
            cacheReadMicrosPerMillion: Some(500000),
            cacheWriteMicrosPerMillion: Some(1500000)
        ))
    )
    let request = ModelRequest(
        "fixture",
        [ModelMessage(ModelRole.User, [ModelBlock(ModelBlockKind.Text, text: "review")])],
        tools: [],
        maxOutputTokens: 100,
        streaming: false,
        parallelToolCalls: false,
        requestId: "internal-review-request",
        toolChoice: ModelToolChoice.NoTools
    )
    let first = control.executeInternal(
        request,
        InternalModelCallOptions(timeoutMillis: 1000, parent: Some(parent))
    )
    let charged = runs.find(runId).value().getOrThrow()
    let second = control.executeInternal(
        request,
        InternalModelCallOptions(timeoutMillis: 1000, parent: Some(parent))
    )
    let durableUsageEvent = runs.eventLog.size == 2 && match (runs.eventLog[0].payload) {
        case AgentEventPayload.ModelUsageUpdated(usage) =>
            usage.inputTokens == 100 && usage.outputTokens == 20 &&
            usage.reasoningTokens == 5 && usage.cacheReadTokens == 30 &&
            usage.cacheWriteTokens == 10 && usage.costMicros == Some(130) &&
            match (runs.eventLog[0].meta.requestId) {
                case Some(value) => value.value == "internal-review-request"
                case None => false
            }
        case _ => false
    }
    let durableAttemptEvent = runs.eventLog.size == 2 && match (runs.eventLog[1].payload) {
        case AgentEventPayload.ModelRequestAttemptCompleted(value) =>
            value.requestId.value == "internal-review-request" &&
            value.model == "fixture" && value.attempt == 1 &&
            value.outcome == ModelRequestOutcome.Succeeded &&
            match (value.usage) {
                case Some(usage) => usage.inputTokens == 100 &&
                    usage.outputTokens == 20 && usage.costMicros == Some(130)
                case None => false
            }
        case _ => false
    }
    match (first) {
        case Result.Err(error) => println("internal reviewer first actual error: " + error.describe())
        case Result.Ok(_) => println("internal reviewer first actual result: Ok")
    }
    match (second) {
        case Result.Err(error) => println("internal reviewer second actual error: " + error.describe())
        case Result.Ok(_) => println("internal reviewer second actual result: Ok")
    }
    println("internal reviewer actual counts: calls=" + provider.calls.toString() +
        " requests=" + charged.modelRequests.toString() + " sequence=" + charged.sequence.toString() +
        " events=" + runs.eventLog.size.toString() + " usage_event=" + durableUsageEvent.toString() +
        " attempt_event=" + durableAttemptEvent.toString() + " input=" + charged.inputTokens.toString() +
        " output=" + charged.outputTokens.toString() + " reasoning=" + charged.reasoningTokens.toString() +
        " cache_read=" + charged.cacheReadTokens.toString() + " cache_write=" + charged.cacheWriteTokens.toString() +
        " cost=" + (match (charged.costMicros) { case Some(value) => value.toString(); case None => "None" }))
    expect(
        first.isOk() && provider.calls == 1 && charged.modelRequests == 2 &&
            charged.sequence == 2 && durableUsageEvent && durableAttemptEvent &&
            charged.inputTokens == 110 && charged.outputTokens == 22 &&
            charged.reasoningTokens == 5 && charged.cacheReadTokens == 30 &&
            charged.cacheWriteTokens == 10 && charged.costMicros == Some(140) &&
            second.isError() && second.error().getOrThrow().kind == AgentErrorKind.BudgetExceeded,
        "internal reviewer calls share retry, timeout, durable usage, cost, and parent request budgets"
    )
    let timeoutRuns = MemoryRuns()
    let timeoutRunId = RunId("internal-model-timeout")
    timeoutRuns.save(RunSnapshot(
        timeoutRunId, sessionId, RunState.WaitingApproval
    )).value().getOrThrow()
    let timeoutProvider = TimeoutUsageModel()
    let timeoutControl = ControlledModelPort(
        timeoutProvider, runs: Some(timeoutRuns)
    )
    let _ = internalModelTestCore(timeoutControl, timeoutRuns)
    let timeoutParent = AgentRunRequest(
        timeoutRunId, sessionId, "fixture", "timeout parent",
        budget: ResourceBudget(
            maxInputTokens: Some(100), maxOutputTokens: Some(100)
        )
    )
    let timeoutRequest = ModelRequest(
        "fixture", [], tools: [], parallelToolCalls: false,
        requestId: "internal-billed-timeout",
        toolChoice: ModelToolChoice.NoTools
    )
    let timeout = timeoutControl.executeInternal(
        timeoutRequest,
        InternalModelCallOptions(
            timeoutMillis: 1000, parent: Some(timeoutParent)
        )
    )
    let timeoutSnapshot = timeoutRuns.find(timeoutRunId).value().getOrThrow()
    let timeoutUsageRecorded = timeoutRuns.eventLog.size == 2 &&
        match (timeoutRuns.eventLog[0].payload) {
            case AgentEventPayload.ModelUsageUpdated(usage) =>
                usage.inputTokens == 12 && usage.outputTokens == 5 &&
                    usage.reasoningTokens == 2 && usage.cacheReadTokens == 3 &&
                    usage.cacheWriteTokens == 1
            case _ => false
        } && match (timeoutRuns.eventLog[1].payload) {
            case AgentEventPayload.ModelRequestAttemptCompleted(value) =>
                value.outcome == ModelRequestOutcome.Failed &&
                    match (value.usage) {
                        case Some(usage) => usage.inputTokens == 12 &&
                            usage.outputTokens == 5 && usage.reasoningTokens == 2
                        case None => false
                    }
            case _ => false
        }
    expect(
        timeout.isError() && timeout.error().getOrThrow().code ==
            "fixture.billed_timeout" && timeoutProvider.calls == 1 &&
            timeoutSnapshot.inputTokens == 12 && timeoutSnapshot.outputTokens == 5 &&
            timeoutSnapshot.reasoningTokens == 2 &&
            timeoutSnapshot.cacheReadTokens == 3 &&
            timeoutSnapshot.cacheWriteTokens == 1 && timeoutUsageRecorded,
        "internal timeouts retain provider-reported usage in the Run ledger and attempt event"
    )
    let lateRuns = MemoryRuns()
    let lateRunId = RunId("internal-model-late-settlement")
    lateRuns.save(RunSnapshot(
        lateRunId, sessionId, RunState.WaitingApproval
    )).value().getOrThrow()
    let lateProvider = LateSettlementModel()
    let lateControl = ControlledModelPort(lateProvider, runs: Some(lateRuns))
    let _ = internalModelTestCore(lateControl, lateRuns)
    let lateParent = AgentRunRequest(
        lateRunId, sessionId, "fixture", "late settlement parent",
        budget: ResourceBudget(
            maxInputTokens: Some(100), maxOutputTokens: Some(100)
        )
    )
    try {
        let lateResult = lateControl.executeInternal(
            ModelRequest(
                "fixture", [], tools: [], parallelToolCalls: false,
                requestId: "internal-late-settlement",
                toolChoice: ModelToolChoice.NoTools
            ),
            InternalModelCallOptions(timeoutMillis: 20, parent: Some(lateParent))
        )
        let partial = lateRuns.find(lateRunId).value().getOrThrow()
        let partialEvents = lateRuns.events(lateRunId, 0).value().getOrThrow().events
        expect(
            lateResult.isError() && lateResult.error().getOrThrow().code ==
                "model.internal_timeout" && lateProvider.wasCancelled() &&
                !lateProvider.hasCompleted(),
            "timeout returns before the gated provider completes"
        )
        expect(
            partial.inputTokens == 10 && partial.outputTokens == 2 &&
                partial.reasoningTokens == 0 && partial.cacheReadTokens == 0 &&
                partial.cacheWriteTokens == 0 && partialEvents.size == 2,
            "timeout settles only the initial usage before completion is released"
        )
        expect(
            match (partialEvents[0].payload) {
                case AgentEventPayload.ModelUsageUpdated(usage) =>
                    usage.inputTokens == 10 && usage.outputTokens == 2 &&
                        usage.reasoningTokens == 0 && usage.cacheReadTokens == 0 &&
                        usage.cacheWriteTokens == 0
                case _ => false
            } && match (partialEvents[1].payload) {
                case AgentEventPayload.ModelRequestAttemptCompleted(value) =>
                    value.outcome == ModelRequestOutcome.Failed &&
                        value.errorCode == "model.internal_timeout" &&
                        match (value.usage) {
                            case Some(usage) => usage.inputTokens == 10 &&
                                usage.outputTokens == 2 && usage.reasoningTokens == 0 &&
                                usage.cacheReadTokens == 0 && usage.cacheWriteTokens == 0
                            case None => false
                        }
                case _ => false
            },
            "initial usage and timeout attempt are durable before terminal completion"
        )
        println("Late settlement before release: usage=10/2/0/0/0 events=2 timeout=model.internal_timeout")
        lateProvider.releaseCompletion()
        let deadline = MonoTime.now() + Duration.millisecond * 2000
        while ((lateRuns.find(lateRunId).value().getOrThrow().inputTokens < 40 ||
            lateRuns.events(lateRunId, 0).value().getOrThrow().events.size < 3) &&
            MonoTime.now() < deadline) {
            sleep(Duration.millisecond * 10)
        }
        let lateSnapshot = lateRuns.find(lateRunId).value().getOrThrow()
        let lateEvents = lateRuns.events(lateRunId, 0).value().getOrThrow().events
        let lateDeltaRecorded = lateEvents.size == 3 &&
            lateEvents[0].sequence == 1 && lateEvents[1].sequence == 2 &&
            lateEvents[2].sequence == 3 && match (lateEvents[2].payload) {
                case AgentEventPayload.ModelUsageUpdated(usage) =>
                    usage.inputTokens == 30 && usage.outputTokens == 6 &&
                        usage.reasoningTokens == 3 && usage.cacheReadTokens == 4 &&
                        usage.cacheWriteTokens == 5
                case _ => false
            }
        expect(
            lateResult.isError() && lateResult.error().getOrThrow().code ==
                "model.internal_timeout" && lateProvider.wasCancelled() &&
                lateProvider.hasCompleted(),
            "late provider completion does not replace the caller-visible timeout"
        )
        expect(
            lateSnapshot.inputTokens == 40 && lateSnapshot.outputTokens == 8 &&
                lateSnapshot.reasoningTokens == 3 && lateSnapshot.cacheReadTokens == 4 &&
                lateSnapshot.cacheWriteTokens == 5,
            "late provider completion settles full terminal usage into the Run ledger"
        )
        expect(lateDeltaRecorded,
            "late provider completion records only the previously uncharged usage delta")
        println("Late settlement after release: usage=40/8/3/4/5 events=3 delta=30/6/3/4/5 timeout=model.internal_timeout")
    } finally {
        lateProvider.releaseCompletion()
    }

    let cancelledRuns = MemoryRuns()
    let cancelledRunId = RunId("internal-model-cancelled")
    cancelledRuns.save(RunSnapshot(
        cancelledRunId,
        sessionId,
        RunState.Cancelled
    )).value().getOrThrow()
    let cancelledProvider = DetailedUsageModel()
    let cancelledControl = ControlledModelPort(
        cancelledProvider,
        runs: Some(cancelledRuns)
    )
    let _ = internalModelTestCore(cancelledControl, cancelledRuns)
    let cancelledParent = AgentRunRequest(
        cancelledRunId,
        sessionId,
        "fixture",
        "cancelled parent",
        budget: ResourceBudget(deadlineMillis: agentUtcMillis() + 60000)
    )
    let cancelled = cancelledControl.executeInternal(
        request,
        InternalModelCallOptions(
            timeoutMillis: 1000,
            parent: Some(cancelledParent)
        )
    )
    expect(
        cancelled.isError() &&
            cancelled.error().getOrThrow().kind == AgentErrorKind.Cancelled &&
            cancelledProvider.calls == 0,
        "internal model control rejects a cancelled parent before a wire request"
    )
    let expiredRuns = MemoryRuns()
    let expiredRunId = RunId("internal-model-expired")
    expiredRuns.save(RunSnapshot(
        expiredRunId,
        sessionId,
        RunState.Running
    )).value().getOrThrow()
    let expiredProvider = DetailedUsageModel()
    let expiredControl = ControlledModelPort(
        expiredProvider,
        runs: Some(expiredRuns)
    )
    let _ = internalModelTestCore(expiredControl, expiredRuns)
    let expired = expiredControl.executeInternal(
        request,
        InternalModelCallOptions(
            timeoutMillis: 1000,
            parent: Some(AgentRunRequest(
                expiredRunId,
                sessionId,
                "fixture",
                "expired parent",
                budget: ResourceBudget(deadlineMillis: agentUtcMillis() - 1)
            ))
        )
    )
    expect(
        expired.isError() && expired.error().getOrThrow().code ==
            "budget.deadline_exceeded" && expiredProvider.calls == 0,
        "internal model control enforces the absolute parent deadline before execution"
    )
}

func nonPendingDecisionDoesNotPersistContract(): Unit {
    let conversations = MemoryConversations()
    let runs = MemoryRuns()
    let catalog = ToolCatalog()
    let core = AgentCore(
        TerminalModel(),
        runs,
        ToolPipeline(
            catalog,
            MemoryOperations(),
            MemoryAudit(),
            FixtureIds()
        ),
        catalog
    )
    let request = AgentRunRequest(
        RunId("not-pending-run"),
        SessionId("not-pending-session"),
        "fixture",
        "must not decide"
    )
    runs.save(RunSnapshot(
        request.runId,
        request.sessionId,
        RunState.Failed
    )).value().getOrThrow()
    let approval = ApprovalRequest(
        OperationId("not-pending-operation"),
        "not-pending-call",
        "write_preview",
        Capability(CapabilityKind.WorkspaceWrite),
        sessionId: request.sessionId.value,
        argumentHash: "not-pending-hash"
    )
    match (core.decide(request, approval, ApprovalDecision.Approve)) {
        case Result.Err(error) => expect(
            error.code == "run.not_awaiting_approval" &&
                runs.savedDecision.isNone(),
            "a non-pending run cannot pollute the durable decision store"
        )
        case _ => throw IllegalStateException(
            "a non-pending run accepted an approval decision"
        )
    }
}

func malformedToolResultProtocolContract(): Unit {
    let messages = [
        ModelMessage(ModelRole.Assistant, [
            ModelBlock(
                ModelBlockKind.ToolCall,
                callId: "protocol-call",
                name: "echo",
                arguments: objectValue([])
            )
        ]),
        ModelMessage(ModelRole.User, [
            ModelBlock(
                ModelBlockKind.ToolResult,
                callId: "protocol-call",
                name: "echo",
                arguments: objectValue([])
            ),
            ModelBlock(
                ModelBlockKind.ToolResult,
                callId: "",
                name: "echo",
                arguments: objectValue([])
            )
        ])
    ]
    expect(!isToolProtocolComplete(messages),
        "a malformed empty tool-result id cannot be ignored during protocol validation")
}

func modelProtocolCapabilityBoundaryContract(model: TwoStepModel): Unit {
    expect(
        model.requests.size == 2 &&
            model.requests[0].parallelToolCalls &&
            model.requests[1].parallelToolCalls,
        "agent core preserves the host-negotiated parallel tool-call setting"
    )
    expect(
        requestContainsToolResult(model.requests[1], "call-1"),
        "the second captured request follows the persisted tool result"
    )
}

func requestContainsToolResult(request: ModelRequest, callId: String): Bool {
    for (message in request.messages) {
        for (block in message.blocks where
             block.kind == ModelBlockKind.ToolResult && block.callId == callId) {
            return true
        }
    }
    false
}

func typedLifecycleContract(events: ArrayList<AgentEvent>, runId: RunId): Unit {
    var sawStarted = false
    var sawRunning = false
    var sawAssistant = false
    var sawBudget = false
    var sawUsage = false
    var sawTurn = false
    var sawCompleted = false
    var sawCorrelatedTool = false
    for (event in events) {
        expect(
            event.meta.traceId.value == "trace-" + runId.value &&
                event.meta.runId.value == runId.value &&
                event.meta.occurredAtMillis > 0,
            "every active-run event carries stable typed correlation metadata"
        )
        match (event.payload) {
            case AgentEventPayload.RunStarted => sawStarted = true
            case AgentEventPayload.RunStateChanged(RunState.Created, RunState.Running, _) => sawRunning = true
            case AgentEventPayload.AssistantStarted(_) => sawAssistant = true
            case AgentEventPayload.BudgetUpdated(_) => sawBudget = true
            case AgentEventPayload.ModelUsageUpdated(_) => sawUsage = true
            case AgentEventPayload.TurnCompleted(_) => sawTurn = true
            case AgentEventPayload.RunCompleted => sawCompleted = true
            case AgentEventPayload.Extension(AgentEventKind.Tool, detail) =>
                match (detail.field("code")) {
                    case Some(code) => if (code.text == "tool.execution_started") {
                        sawCorrelatedTool = event.meta.toolBatchId.isSome() &&
                            event.meta.toolCallId.isSome()
                    }
                    case None => ()
                }
            case _ => ()
        }
    }
    expect(
        sawStarted && sawRunning && sawAssistant && sawBudget && sawUsage &&
            sawTurn && sawCompleted && sawCorrelatedTool,
        "runtime lifecycle, budgets, model usage, turns, and tool calls use typed events"
    )
}

func parallelToolWaveContract(): Unit {
    let conversations = MemoryConversations()
    let runs = MemoryRuns()
    let catalog = ToolCatalog()
    let probe = ToolWaveProbe()
    let sharedX = sharedToolConcurrency(accesses: [ToolResourceAccess(
        "workspace",
        "/x",
        ToolAccessMode.Write
    )])
    let sharedY = sharedToolConcurrency(accesses: [ToolResourceAccess(
        "workspace",
        "/y",
        ToolAccessMode.Write
    )])
    expect(catalog.register(
        ToolDescriptor(
            ModelToolDefinition("wave_a", "wave a", objectValue([])),
            Capability(CapabilityKind.WorkspaceRead),
            concurrency: sharedX
        ),
        WaveTool("wave_a", 45, probe)
    ).isOk(), "wave a registration")
    expect(catalog.register(
        ToolDescriptor(
            ModelToolDefinition("wave_b", "wave b", objectValue([])),
            Capability(CapabilityKind.WorkspaceRead),
            concurrency: sharedX
        ),
        WaveTool("wave_b", 1, probe)
    ).isOk(), "wave b registration")
    expect(catalog.register(
        ToolDescriptor(
            ModelToolDefinition("wave_c", "wave c", objectValue([])),
            Capability(CapabilityKind.WorkspaceRead),
            concurrency: sharedY
        ),
        WaveTool("wave_c", 45, probe)
    ).isOk(), "wave c registration")
    let model = ParallelBatchModel()
    let decisions = RecordingModelDecisionPort()
    let core = AgentCore(
        model,
        runs,
        ToolPipeline(catalog, MemoryOperations(), MemoryAudit(), FixtureIds()),
        catalog,
        modelDecisionRuntime: Some(decisions)
    )
    let result = core.start(AgentRunRequest(
        RunId("parallel-wave-run"),
        SessionId("parallel-wave-session"),
        "fixture",
        "run parallel wave",
        capabilities: CapabilitySet(values: [Capability(CapabilityKind.WorkspaceRead)]),
        budget: ResourceBudget(maxConcurrentTools: 2)
    ))
    if (result.isError()) {
        let error = result.error().getOrThrow()
        throw IllegalStateException(
            "contract failed: resource-planned parallel tool run completes: " +
                error.code + ": " + error.message
        )
    }
    expect(
        probe.maxActive == 2 && !probe.waveBStartedBeforeAFinished,
        "independent resources overlap while conflicting writes execute in a later wave"
    )
    let ids = transcriptToolResultIds(coreMessages(
        core, SessionId("parallel-wave-session")
    ))
    expect(
        ids.size == 3 && ids[0] == "wave-call-a" && ids[1] == "wave-call-b" &&
            ids[2] == "wave-call-c" && model.observedStableResultOrder,
        "parallel completion is joined back into model call order"
    )
    expect(
        decisions.persisted.size == 2 &&
            decisions.persisted[0].blocks.size == 3,
        "complete multi-tool response becomes one durable atomic Decision"
    )
}

func orderedConflictWaveContract(): Unit {
    let runs = MemoryRuns()
    let catalog = ToolCatalog()
    let probe = OrderedConflictProbe()
    let readX = sharedToolConcurrency(accesses: [ToolResourceAccess(
        "workspace", "/ordered-x", ToolAccessMode.Read
    )])
    expect(catalog.register(
        ToolDescriptor(
            ModelToolDefinition("ordered_a", "ordered read a", objectValue([])),
            Capability(CapabilityKind.WorkspaceRead),
            concurrency: readX
        ),
        OrderedConflictTool("ordered_a", 10, probe)
    ).isOk(), "ordered a registration")
    expect(catalog.register(
        ToolDescriptor(
            ModelToolDefinition("ordered_b", "ordered exclusive b", objectValue([])),
            Capability(CapabilityKind.WorkspaceRead),
            concurrency: exclusiveToolConcurrency()
        ),
        OrderedConflictTool("ordered_b", 35, probe)
    ).isOk(), "ordered b registration")
    expect(catalog.register(
        ToolDescriptor(
            ModelToolDefinition("ordered_c", "ordered read c", objectValue([])),
            Capability(CapabilityKind.WorkspaceRead),
            concurrency: readX
        ),
        OrderedConflictTool("ordered_c", 1, probe)
    ).isOk(), "ordered c registration")
    let model = OrderedConflictBatchModel()
    let core = AgentCore(
        model,
        runs,
        ToolPipeline(catalog, MemoryOperations(), MemoryAudit(), FixtureIds()),
        catalog
    )
    let result = core.start(AgentRunRequest(
        RunId("ordered-wave-run"),
        SessionId("ordered-wave-session"),
        "fixture",
        "run ordered conflict wave",
        capabilities: CapabilitySet(values: [Capability(CapabilityKind.WorkspaceRead)]),
        budget: ResourceBudget(maxConcurrentTools: 2)
    ))
    expect(result.isOk() && !probe.cStartedBeforeBFinished() && model.observedStableResultOrder,
        "a later non-conflicting read cannot overtake an earlier exclusive barrier")
}

func partialWaveHandoffFailureContract(): Unit {
    let runs = MemoryRuns()
    let catalog = ToolCatalog()
    let operations = FailingSecondExecutionRuntime()
    let started = DelayedHandoffTool(60)
    let skipped = EchoTool()
    expect(catalog.register(
        ToolDescriptor(
            ModelToolDefinition("handoff_a", "handoff fixture a", objectValue([])),
            Capability(CapabilityKind.WorkspaceRead),
            concurrency: sharedToolConcurrency()
        ),
        started
    ).isOk(), "handoff fixture registration a")
    expect(catalog.register(
        ToolDescriptor(
            ModelToolDefinition("handoff_b", "handoff fixture b", objectValue([])),
            Capability(CapabilityKind.WorkspaceRead),
            concurrency: sharedToolConcurrency()
        ),
        skipped
    ).isOk(), "handoff fixture registration b")
    let core = AgentCore(
        HandoffFailureBatchModel(),
        runs,
        ToolPipeline(catalog, operations, MemoryAudit(), FixtureIds()),
        catalog,
        operationRuntime: Some(operations)
    )
    let result = core.start(AgentRunRequest(
        RunId("handoff-failure-run"),
        SessionId("handoff-failure-session"),
        "fixture",
        "run partial handoff failure wave",
        capabilities: CapabilitySet(values: [Capability(CapabilityKind.WorkspaceRead)]),
        budget: ResourceBudget(maxConcurrentTools: 2)
    ))
    let results = transcriptToolResults(coreMessages(
        core, SessionId("handoff-failure-session")
    ))
    let snapshot = runs.find(RunId("handoff-failure-run")).value().getOrThrow()
    let createdRunning = stateTransitionIndex(runs.eventLog,
        RunState.Created, RunState.Running)
    let failed = stateTransitionIndexAfter(runs.eventLog,
        RunState.Running, RunState.Failed, createdRunning)
    expect(
        result.isError() && result.error().getOrThrow().code ==
            "fixture.execution_handoff_failed" &&
            started.executions.load() == 1 && skipped.executions == 0 &&
            operations.markExecutingCalls.load() == 2 &&
            operations.handoffCalls.load() == 1 && results.size == 2 &&
            results[0].callId == "handoff-call-a" && !results[0].isError &&
            results[1].callId == "handoff-call-b" && results[1].isError &&
            snapshot.status == RunState.Failed && snapshot.modelRequests == 1 &&
            snapshot.turns == 1 && snapshot.toolCalls == 2 &&
            eventCount(runs.eventLog, "tool.execution_completed") == 1,
        "handoff failure joins the started sibling and persists one success plus one error"
    )
    expect(
        createdRunning >= 0 && failed >= 0 && createdRunning < failed,
        "handoff failure leaves the run in the Created-to-Running-to-Failed lifecycle"
    )
}

func approvalBatchBarrierContract(): Unit {
    let conversations = MemoryConversations()
    let runs = MemoryRuns()
    let catalog = ToolCatalog()
    let safe = EchoTool()
    let write = EchoTool()
    expect(catalog.register(
        ToolDescriptor(
            ModelToolDefinition("batch_safe", "safe batch tool", objectValue([])),
            Capability(CapabilityKind.WorkspaceRead),
            concurrency: sharedToolConcurrency()
        ),
        safe
    ).isOk(), "approval batch safe registration")
    expect(catalog.register(
        ToolDescriptor(
            ModelToolDefinition("batch_write", "approved batch tool", objectValue([])),
            Capability(CapabilityKind.WorkspaceWrite),
            sideEffecting: true
        ),
        write
    ).isOk(), "approval batch write registration")
    let model = ApprovalBatchModel()
    let core = AgentCore(
        model,
        runs,
        ToolPipeline(catalog, MemoryOperations(), MemoryAudit(), FixtureIds()),
        catalog
    )
    let request = AgentRunRequest(
        RunId("approval-batch-run"),
        SessionId("approval-batch-session"),
        "fixture",
        "run approval batch",
        capabilities: CapabilitySet(values: [
            Capability(CapabilityKind.WorkspaceRead),
            Capability(CapabilityKind.WorkspaceWrite)
        ])
    )
    let pending = core.start(request).value().getOrThrow()
    let approval = match (pending) {
        case AgentRunOutcome.AwaitingApproval(_, value) => value
        case _ => throw IllegalStateException("approval batch did not pause")
    }
    let pendingSnapshot = match (pending) {
        case AgentRunOutcome.AwaitingApproval(snapshot, _) => snapshot
        case _ => throw IllegalStateException("approval batch snapshot missing")
    }
    let pendingIds = transcriptToolResultIds(coreMessages(
        core, SessionId("approval-batch-session")
    ))
    expect(
        approval.callId == "approval-call-b" && safe.executions == 1 &&
            write.executions == 0 && model.calls == 1 && pendingIds.size == 1 &&
            pendingIds[0] == "approval-call-a" &&
            pendingSnapshot.status == RunState.WaitingApproval &&
            pendingSnapshot.modelRequests == 1 && pendingSnapshot.turns == 1 &&
            pendingSnapshot.toolCalls == 2,
        "approval barrier admits A only and snapshots WaitingApproval before B"
    )
    let completed = core.decide(request, approval, ApprovalDecision.Approve)
    let completedSnapshot = completedSnapshotOrThrow(
        completed, "approval batch resumes and completes"
    )
    let ids = transcriptToolResultIds(coreMessages(
        core, SessionId("approval-batch-session")
    ))
    let aResult = eventIndex(runs.eventLog, "tool.execution_completed")
    let approvalRequested = eventIndex(runs.eventLog, "approval.requested")
    let waiting = stateTransitionIndex(runs.eventLog,
        RunState.Running, RunState.WaitingApproval)
    let resumedRunning = stateTransitionIndexAfter(
        runs.eventLog, RunState.WaitingApproval, RunState.Running, waiting)
    let approvalApproved = eventIndexAfter(runs.eventLog,
        "approval.approved", waiting)
    let bResult = eventIndexAfter(runs.eventLog,
        "tool.execution_completed", approvalApproved)
    let cStart = eventIndexAfter(runs.eventLog,
        "tool.execution_started", bResult)
    let cResult = eventIndexAfter(runs.eventLog,
        "tool.execution_completed", cStart)
    let completedState = stateTransitionIndexAfter(runs.eventLog,
        RunState.Running, RunState.Completed, cResult)
    let runCompleted = eventIndexAfter(runs.eventLog, "run.completed", cResult)
    expect(
        safe.executions == 2 && write.executions == 1 && model.calls == 2 &&
            ids.size == 3 && ids[0] == "approval-call-a" &&
            ids[1] == "approval-call-b" && ids[2] == "approval-call-c" &&
            model.observedStableResultOrder && completedSnapshot.status == RunState.Completed &&
            completedSnapshot.modelRequests == 2 && completedSnapshot.turns == 2 &&
            completedSnapshot.toolCalls == 3,
        "approval resume executes deferred calls once with cumulative snapshot budgets"
    )
    expect(
        aResult >= 0 && approvalRequested >= 0 && waiting >= 0 &&
            resumedRunning >= 0 && approvalApproved >= 0 && bResult >= 0 &&
            cStart >= 0 && cResult >= 0 && completedState >= 0 &&
            runCompleted >= 0 &&
            aResult < approvalRequested && approvalRequested < waiting &&
            waiting < resumedRunning && resumedRunning < approvalApproved &&
            approvalApproved < bResult && bResult < cStart && cStart < cResult &&
            cResult < completedState && completedState < runCompleted,
        "approval barrier preserves result, approval, state, and completion event order"
    )
}

func toolContextApprovalResumeContract(): Unit {
    let conversations = MemoryConversations()
    let runs = MemoryRuns()
    let catalog = ToolCatalog()
    let probe = ToolContextProbe("/workspace/context-contract")
    expect(catalog.register(
        ToolDescriptor(
            ModelToolDefinition("batch_safe", "safe context probe", objectValue([])),
            Capability(CapabilityKind.WorkspaceRead),
            concurrency: sharedToolConcurrency()
        ),
        probe
    ).isOk(), "context probe safe registration")
    expect(catalog.register(
        ToolDescriptor(
            ModelToolDefinition("batch_write", "approved context probe", objectValue([])),
            Capability(CapabilityKind.WorkspaceWrite),
            sideEffecting: true
        ),
        probe
    ).isOk(), "context probe write registration")
    let model = BlockingApprovalBatchModel()
    let core = AgentCore(
        model,
        runs,
        ToolPipeline(catalog, MemoryOperations(), MemoryAudit(), FixtureIds()),
        catalog
    )
    let request = AgentRunRequest(
        RunId("tool-context-resume-run"),
        SessionId("tool-context-resume-session"),
        "fixture",
        "probe tool context",
        capabilities: CapabilitySet(values: [
            Capability(CapabilityKind.WorkspaceRead),
            Capability(CapabilityKind.WorkspaceWrite)
        ]),
        toolContext: ToolContextDescriptor(
            workspaceRoot: "/workspace/context-contract",
            cwd: "/workspace/context-contract/src",
            environment: ToolEnvironmentView(entries: [
                ToolEnvironmentEntry("CONTEXT_VISIBLE", "explicit")
            ]),
            services: ToolServiceView(descriptors: [
                ToolServiceDescriptor(ToolServiceKind.Custom, "context-probe", version: "1")
            ])
        )
    )
    let approval = match (core.start(request).value().getOrThrow()) {
        case AgentRunOutcome.AwaitingApproval(_, value) => value
        case _ => throw IllegalStateException("tool context contract did not pause")
    }
    expect(
        probe.invocationCount() == 1 && probe.metadataMatches(),
        "start binds the explicit immutable ToolContextDescriptor"
    )
    let resumed = spawn {
        core.decide(request, approval, ApprovalDecision.Approve)
    }
    let deadline = MonoTime.now() + Duration.second * 2
    while ((!model.resumeModelStarted() || probe.invocationCount() < 3) && MonoTime.now() < deadline) {
        sleep(Duration.millisecond * 5)
    }
    expect(
        model.resumeModelStarted() && probe.invocationCount() == 3 && probe.metadataMatches(),
        "approval resume preserves tool context for every deferred invocation"
    )
    expect(core.cancel(request.runId).isOk(), "active resumed run can be cancelled")
    let resumedResult = resumed.get()
    let invocationIds = probe.invocationIds()
    let snapshot = runs.find(request.runId).value().getOrThrow()
    let (succeeded, failed, cancelled) = requestOutcomeCounts(runs.eventLog)
    let createdRunning = stateTransitionIndex(runs.eventLog,
        RunState.Created, RunState.Running)
    let waiting = stateTransitionIndex(runs.eventLog,
        RunState.Running, RunState.WaitingApproval)
    let resumedRunning = stateTransitionIndexAfter(runs.eventLog,
        RunState.WaitingApproval, RunState.Running, waiting)
    let cancelling = stateTransitionIndexAfter(runs.eventLog,
        RunState.Running, RunState.Cancelling, resumedRunning)
    let cancelledState = stateTransitionIndexAfter(runs.eventLog,
        RunState.Cancelling, RunState.Cancelled, cancelling)
    expect(
        resumedResult.isError() && probe.cancelledInvocationCount() == 3 &&
            invocationIds.size == 3 && invocationIds[0] == "approval-call-a" &&
            invocationIds[1] == "approval-call-b" && invocationIds[2] == "approval-call-c" &&
            model.callCount() == 2 && succeeded == 1 && failed == 0 && cancelled == 1 &&
            snapshot.status == RunState.Cancelled && snapshot.modelRequests == 2 &&
            snapshot.turns == 2 && snapshot.toolCalls == 3,
        "cancellation joins every deferred tool and records one cancelled model attempt"
    )
    expect(
        createdRunning >= 0 && waiting >= 0 && resumedRunning >= 0 &&
            cancelling >= 0 && cancelledState >= 0 &&
            createdRunning < waiting && waiting < resumedRunning &&
            resumedRunning < cancelling && cancelling < cancelledState &&
            eventCount(runs.eventLog, "run.completed") == 0,
        "cancellation preserves Created/Running/WaitingApproval/Running/Cancelling/Cancelled trace"
    )
}

func modifiedToolArgumentsAreRevalidatedAndApprovalBoundContract(): Unit {
    let originalArguments = objectValue([ValueField("text", textValue("hello"))])
    let modifiedArguments = objectValue([ValueField("text", textValue("modified"))])
    let schema = objectValue([
        ValueField("type", textValue("object")),
        ValueField("properties", objectValue([
            ValueField("text", objectValue([ValueField("type", textValue("string"))]))
        ])),
        ValueField("required", listValue([textValue("text")])),
        ValueField("additionalProperties", boolValue(false))
    ])
    let runs = MemoryRuns()
    let catalog = ToolCatalog()
    let tool = ModifiedArgumentsApprovalTool()
    expect(catalog.register(
        ToolDescriptor(
            ModelToolDefinition("write_preview", "approved hook fixture", schema),
            Capability(CapabilityKind.WorkspaceWrite),
            sideEffecting: true
        ),
        tool
    ).isOk(), "modified-arguments tool registration")
    let hooks = ContractModifyToolHook(modifiedArguments)
    let threadRuntimes = InMemoryThreadRuntimeRegistry(
        ContextProjector("tool-hook-approval-contract", ConservativeThreadTokenEstimator()),
        { => agentUtcMillis() }
    )
    let core = AgentCore(
        TwoStepModel(toolName: "write_preview"),
        runs,
        ToolPipeline(catalog, MemoryOperations(), MemoryAudit(), FixtureIds()),
        catalog,
        threadRuntimes: Some(threadRuntimes),
        toolHooks: hooks
    )
    let request = AgentRunRequest(
        RunId("tool-hook-approval-run"),
        SessionId("tool-hook-approval-session"),
        "fixture",
        "approve modified hook arguments",
        capabilities: CapabilitySet(values: [Capability(CapabilityKind.WorkspaceWrite)])
    )
    let approval = match (core.start(request).value().getOrThrow()) {
        case AgentRunOutcome.AwaitingApproval(_, value) => value
        case _ => throw IllegalStateException("modified side effect must pause for approval")
    }
    expect(
        canonicalAgentValue(approval.preview) == canonicalAgentValue(modifiedArguments) &&
            hooks.beforeCalls == 1 && tool.executions == 0,
        "approval previews the revalidated hook-modified arguments before execution"
    )
    let pendingThread = threadRuntimes.acquire(
        ThreadId(request.sessionId.value), "agent-core"
    ).value().getOrThrow().threadSnapshot()
    var preservedOriginalCall = false
    for (item in pendingThread.items) {
        match (item.content) {
            case ThreadItemContent.ToolCall(_, name, arguments) =>
                if (name == "write_preview") {
                    preservedOriginalCall = canonicalAgentValue(arguments) ==
                        canonicalAgentValue(originalArguments)
                }
            case _ => ()
        }
    }
    expect(preservedOriginalCall, "hook modification does not rewrite the committed model ToolCall")
    let completed = core.decide(request, approval, ApprovalDecision.Approve)
    expect(
        completed.isOk() && match (completed.value().getOrThrow()) {
            case AgentRunOutcome.Completed(snapshot) => isCompleted(snapshot.status)
            case _ => false
        },
        "approval resumes with the frozen modified operation plan"
    )
    expect(
        tool.executions == 1 && tool.executedArguments == canonicalAgentValue(modifiedArguments) &&
            hooks.beforeCalls == 1 && hooks.afterCalls == 1 &&
            hooks.afterArguments == canonicalAgentValue(modifiedArguments),
        "approval executes exactly once with the validated arguments observed by PostToolUse"
    )

    let invalidRuns = MemoryRuns()
    let invalidCatalog = ToolCatalog()
    let invalidTool = ModifiedArgumentsApprovalTool()
    expect(invalidCatalog.register(
        ToolDescriptor(
            ModelToolDefinition("write_preview", "approved hook fixture", schema),
            Capability(CapabilityKind.WorkspaceWrite),
            sideEffecting: true
        ),
        invalidTool
    ).isOk(), "invalid modified-arguments tool registration")
    let invalidHooks = ContractModifyToolHook(
        objectValue([ValueField("text", boolValue(true))])
    )
    let invalidThreads = InMemoryThreadRuntimeRegistry(
        ContextProjector("invalid-tool-hook-arguments-contract", ConservativeThreadTokenEstimator()),
        { => agentUtcMillis() }
    )
    let invalidCore = AgentCore(
        TwoStepModel(toolName: "write_preview"),
        invalidRuns,
        ToolPipeline(invalidCatalog, MemoryOperations(), MemoryAudit(), FixtureIds()),
        invalidCatalog,
        threadRuntimes: Some(invalidThreads),
        toolHooks: invalidHooks
    )
    let invalidRequest = AgentRunRequest(
        RunId("invalid-tool-hook-arguments-run"),
        SessionId("invalid-tool-hook-arguments-session"),
        "fixture",
        "reject invalid hook arguments",
        capabilities: CapabilitySet(values: [Capability(CapabilityKind.WorkspaceWrite)])
    )
    let invalidOutcome = invalidCore.start(invalidRequest)
    let invalidSnapshot = invalidThreads.acquire(
        ThreadId(invalidRequest.sessionId.value), "agent-core"
    ).value().getOrThrow().threadSnapshot()
    var rejectedAsToolResult = false
    for (item in invalidSnapshot.items) {
        match (item.content) {
            case ThreadItemContent.ToolResult(_, _, _, _, isError) =>
                rejectedAsToolResult = isError
            case _ => ()
        }
    }
    let invalidCompleted = invalidOutcome.isOk() && match (invalidOutcome.value().getOrThrow()) {
        case AgentRunOutcome.Completed(snapshot) => snapshot.turns == 2
        case _ => false
    }
    expect(invalidOutcome.isOk(), "schema-invalid modified arguments remain recoverable")
    expect(invalidCompleted, "run completes after a schema-invalid hook result")
    expect(invalidTool.executions == 0, "schema-invalid modified arguments do not execute")
    expect(invalidHooks.beforeCalls == 1, "invalid arguments were returned by the hook")
    expect(invalidHooks.afterCalls == 1, "PostToolUse runs once for the committed invalid-argument result")
    expect(rejectedAsToolResult, "schema-invalid modified arguments create an error ToolResult")
}

func modifiedPlanArgumentsPublicationContract(): Unit {
    let modifiedArguments = objectValue([
        ValueField("content", textValue("hook-approved plan"))
    ])
    let schema = objectValue([
        ValueField("type", textValue("object")),
        ValueField("properties", objectValue([
            ValueField("content", objectValue([ValueField("type", textValue("string"))]))
        ])),
        ValueField("required", listValue([textValue("content")])),
        ValueField("additionalProperties", boolValue(false))
    ])
    let runs = MemoryRuns()
    let catalog = ToolCatalog()
    let operations = MemoryOperations()
    expect(catalog.register(
        ToolDescriptor(
            ModelToolDefinition("plan_write", "plan fixture", schema),
            Capability(CapabilityKind.WorkspaceRead)
        ),
        EchoTool()
    ).isOk(), "plan publication tool registration")
    let outcome = AgentCore(
        TwoStepModel(toolName: "plan_write"),
        runs,
        ToolPipeline(catalog, operations, MemoryAudit(), FixtureIds()),
        catalog,
        threadRuntimes: Some(InMemoryThreadRuntimeRegistry(
            ContextProjector("modified-plan-publication", ConservativeThreadTokenEstimator()),
            { => agentUtcMillis() }
        )),
        toolHooks: ContractModifyToolHook(modifiedArguments)
    ).start(AgentRunRequest(
        RunId("modified-plan-publication-run"),
        SessionId("modified-plan-publication-session"),
        "fixture", "publish the effective plan",
        capabilities: CapabilitySet(values: [Capability(CapabilityKind.WorkspaceRead)])
    ))
    var published = false
    for (event in runs.eventLog) {
        match (event.payload) {
            case AgentEventPayload.Extension(_, detail) =>
                let codeMatches = match (detail.field("code")) {
                    case Some(value) => value.unifiedKind == UnifiedJsonKind.Text &&
                        value.text == "tool.execution_completed"
                    case None => false
                }
                let receiptId = match(detail.field("receipt_id")){
                    case Some(value)=>value.text;case None=>""}
                let bodyMatches = if(receiptId.startsWith("receipt-")){
                    match(operations.loadPlan(OperationId(receiptId.removePrefix("receipt-")),
                        RunId("modified-plan-publication-run"))){
                        case Result.Ok(plan)=>httpIntentText(plan.canonicalArguments,"content")=="hook-approved plan"
                        case Result.Err(_)=>false}
                }else{false}
                if (codeMatches && bodyMatches) {
                    published = true
                }
            case _ => ()
        }
    }
    expect(outcome.isOk() && published,
        "completed Tool Receipt retains the canonical hook-modified arguments")
}

func partialToolWaveFailureContract(): Unit {
    let conversations = MemoryConversations()
    let runs = MemoryRuns()
    let catalog = ToolCatalog()
    let successful = EchoTool()
    let fatal = FatalWaveTool()
    expect(catalog.register(
        ToolDescriptor(
            ModelToolDefinition("wave_fatal", "fatal wave tool", objectValue([])),
            Capability(CapabilityKind.WorkspaceRead),
            concurrency: sharedToolConcurrency()
        ),
        fatal
    ).isOk(), "fatal wave registration")
    expect(catalog.register(
        ToolDescriptor(
            ModelToolDefinition("wave_success", "successful wave tool", objectValue([])),
            Capability(CapabilityKind.WorkspaceRead),
            concurrency: sharedToolConcurrency()
        ),
        successful
    ).isOk(), "successful wave registration")
    let core = AgentCore(
        PartialFailureBatchModel(),
        runs,
        ToolPipeline(catalog, MemoryOperations(), MemoryAudit(), FixtureIds()),
        catalog
    )
    let result = core.start(AgentRunRequest(
        RunId("partial-wave-run"),
        SessionId("partial-wave-session"),
        "fixture",
        "run partial failure wave",
        capabilities: CapabilitySet(values: [Capability(CapabilityKind.WorkspaceRead)]),
        budget: ResourceBudget(maxConcurrentTools: 2)
    ))
    let results = transcriptToolResults(coreMessages(
        core, SessionId("partial-wave-session")
    ))
    let snapshot = runs.find(RunId("partial-wave-run")).value().getOrThrow()
    let createdRunning = stateTransitionIndex(runs.eventLog,
        RunState.Created, RunState.Running)
    let failed = stateTransitionIndexAfter(runs.eventLog,
        RunState.Running, RunState.Failed, createdRunning)
    expect(
        result.isError() && result.error().getOrThrow().code == "fixture.wave_fatal" &&
            fatal.executions.load() == 1 && successful.executions == 1,
        "a fatal sibling fails the joined wave after both tools execute"
    )
    expect(
        successful.persistedResults == 1 && results.size == 2 &&
            results[0].callId == "partial-call-fatal" && results[0].isError &&
            results[1].callId == "partial-call-success" && !results[1].isError,
        "a fatal sibling preserves both canonical terminal tool results"
    )
    expect(
        snapshot.status == RunState.Failed && snapshot.modelRequests == 1 &&
            snapshot.turns == 1 && snapshot.toolCalls == 2 &&
            eventCount(runs.eventLog, "tool.execution_completed") == 1,
        "a fatal sibling records one failed run and one completed tool event"
    )
    expect(
        createdRunning >= 0 && failed >= 0 && createdRunning < failed,
        "fatal wave leaves the run in the Created-to-Running-to-Failed lifecycle"
    )
}

func coreMessages(core: AgentCore, sessionId: SessionId): ArrayList<ModelMessage> {
    let values = ArrayList<ModelMessage>()
    for (message in modelMessagesFromCanonicalItems(
        core.threadSnapshot(sessionId).value().getOrThrow().items
    )) {
        values.add(message)
    }
    values
}

func transcriptToolResultIds(messages: ArrayList<ModelMessage>): Array<String> {
    let ids = ArrayList<String>()
    for (message in messages) {
        for (block in message.blocks where block.kind == ModelBlockKind.ToolResult) {
            ids.add(block.callId)
        }
    }
    ids.toArray()
}

func transcriptToolResults(messages: ArrayList<ModelMessage>): Array<ModelBlock> {
    let results = ArrayList<ModelBlock>()
    for (message in messages) {
        for (block in message.blocks where block.kind == ModelBlockKind.ToolResult) {
            results.add(block)
        }
    }
    results.toArray()
}

func partialToolCallNeverEscapesContract(): Unit {
    let conversations = MemoryConversations()
    let runs = MemoryRuns()
    let catalog = ToolCatalog()
    let model = PartialStreamFailureModel()
    let decisions = RecordingModelDecisionPort()
    let threads = InMemoryThreadRuntimeRegistry(
        ContextProjector("partial-decision-contract", ConservativeThreadTokenEstimator()),
        { => agentUtcMillis() }
    )
    let core = AgentCore(
        model,
        runs,
        ToolPipeline(
            catalog,
            MemoryOperations(),
            MemoryAudit(),
            FixtureIds()
        ),
        catalog,
        threadRuntimes: Some(threads),
        modelDecisionRuntime: Some(decisions)
    )
    let result = core.start(AgentRunRequest(
        RunId("partial-stream-run"),
        SessionId("partial-stream-session"),
        "fixture",
        "do not duplicate partial stream"
    ))
    let snapshot = runs.find(RunId("partial-stream-run")).value().getOrThrow()
    expect(
        result.isError() && model.calls == 1 && snapshot.modelRequests == 1 &&
            decisions.attempts == 1 && decisions.decisions == 0 &&
            match (result.error()) {
                case Some(error) =>
                    error.field("partial_stream") == Some("true")
                case None => false
            },
        "partial ToolCall is not replayed and creates no durable Decision"
    )
    let canonical = threads.acquire(
        ThreadId("partial-stream-session"), "agent-core"
    ).value().getOrThrow().threadSnapshot()
    expect(canonical.items.size == 1,
        "partial ToolCall creates no canonical assistant/tool Item")
}

class PartialStreamFailureModel <: ModelPort {
    var calls: Int64 = 0

    public func execute(
        request: ModelRequest,
        events: ModelEventSink
    ): Result<ModelReply> {
        let _ = request
        calls += 1
        events(ModelEvent.ToolCallStarted("partial-call", "write"))
        events(ModelEvent.ToolArgumentsDelta("partial-call", "{\"path\":\"/tmp"))
        Result.Err(
            AgentError(
                AgentErrorKind.Transport,
                "fixture.partial_stream_failed",
                "stream failed after a visible delta",
                retryable: true
            )
        )
    }
}

func completedBlockIsNotDecisionContract(): Unit {
    let runs = MemoryRuns()
    let catalog = ToolCatalog()
    let model = CompletedThenPartialModel()
    let decisions = RecordingModelDecisionPort()
    let threads = InMemoryThreadRuntimeRegistry(
        ContextProjector("multi-partial-contract", ConservativeThreadTokenEstimator()),
        { => agentUtcMillis() }
    )
    let core = AgentCore(
        model, runs,
        ToolPipeline(catalog, MemoryOperations(), MemoryAudit(), FixtureIds()),
        catalog, threadRuntimes: Some(threads),
        modelDecisionRuntime: Some(decisions)
    )
    let result = core.start(AgentRunRequest(
        RunId("multi-partial-run"), SessionId("multi-partial-session"),
        "fixture", "one complete block is not a decision"
    ))
    let canonical = threads.acquire(
        ThreadId("multi-partial-session"), "agent-core"
    ).value().getOrThrow().threadSnapshot()
    expect(result.isError() && decisions.decisions == 0 && canonical.items.size == 1,
        "completed Tool A plus partial Tool B produces no Decision or canonical ToolCall")
}

class CompletedThenPartialModel <: ModelPort {
    public func execute(
        request: ModelRequest,
        events: ModelEventSink
    ): Result<ModelReply> {
        let _ = request.requestId
        events(ModelEvent.ToolCallStarted("call-a", "read"))
        events(ModelEvent.ToolArgumentsDelta("call-a", "{}"))
        events(ModelEvent.ToolCallCompleted("call-a"))
        events(ModelEvent.ToolCallStarted("call-b", "write"))
        events(ModelEvent.ToolArgumentsDelta("call-b", "{\"path\":"))
        Result.Err(AgentError(
            AgentErrorKind.Transport, "fixture.multi_partial",
            "transport closed before provider terminal", retryable: true
        ))
    }
}

func attemptPolicyAppliedContract(): Unit {
    let model = PolicyCaptureModel()
    let decisions = RecordingModelDecisionPort()
    let catalog = ToolCatalog()
    let result = AgentCore(
        model, MemoryRuns(),
        ToolPipeline(catalog, MemoryOperations(), MemoryAudit(), FixtureIds()),
        catalog, modelDecisionRuntime: Some(decisions)
    ).start(AgentRunRequest(
        RunId("policy-runtime-run"), SessionId("policy-runtime-session"),
        "policy-model", "capture policy", thinking: ThinkingLevel.Low,
        budget: ResourceBudget(maxRequestOutputTokens: 4321)
    ))
    let policy = decisions.lastPolicy.getOrThrow()
    expect(result.isOk() && model.request.getOrThrow().thinking == ThinkingLevel.Low &&
        model.request.getOrThrow().maxOutputTokens == 4321 &&
        policy.field("thinking").getOrThrow().text == "low" &&
        policy.field("tool_choice").getOrThrow().text == "auto" &&
        policy.field("max_output_tokens").getOrThrow().asNumberText() == "4321",
        "durable AttemptPolicy exactly matches the effective adapter request")
}

class PolicyCaptureModel <: ModelPort {
    var request: ?ModelRequest = None
    public func execute(
        value: ModelRequest,
        events: ModelEventSink
    ): Result<ModelReply> {
        request = Some(value)
        events(ModelEvent.Completed)
        Result.Ok(contractModelReply(
            [ModelBlock(ModelBlockKind.Text, text: "done")],
            stopReason: "end_turn", providerId: "policy-contract",
            responseId: "policy-response"
        ))
    }
}

func failedAttemptDoesNotPolluteTranscriptContract(): Unit {
    let model = PartialThenSuccessModel()
    let decisions = RecordingModelDecisionPort()
    let catalog = ToolCatalog()
    let threads = InMemoryThreadRuntimeRegistry(
        ContextProjector("attempt-retry-contract", ConservativeThreadTokenEstimator()),
        { => agentUtcMillis() }
    )
    let result = AgentCore(
        model, MemoryRuns(),
        ToolPipeline(catalog, MemoryOperations(), MemoryAudit(), FixtureIds()),
        catalog, threadRuntimes: Some(threads),
        modelDecisionRuntime: Some(decisions),
        modelAttemptRecovery: ModelAttemptRecoveryPolicy(
            mode: ModelAttemptRecoveryMode.RecoveryV1,
            attemptTimeoutMillis: 5000,
            maxRecoveryRetries: 1
        )
    ).start(AgentRunRequest(
        RunId("attempt-retry-run"), SessionId("attempt-retry-session"),
        "fixture", "retry partial decision"
    ))
    let snapshot = threads.acquire(
        ThreadId("attempt-retry-session"), "agent-core"
    ).value().getOrThrow().threadSnapshot()
    var toolItems: Int64 = 0
    for (item in snapshot.items) {
        if (item.kind == ItemKind.ToolCall) { toolItems += 1 }
    }
    expect(result.isOk() && model.calls == 2 && decisions.attempts == 2 &&
        decisions.decisions == 1 && snapshot.items.size == 2 && toolItems == 0,
        "failed Attempt partial output never enters the canonical transcript")
}

class PartialThenSuccessModel <: ModelPort {
    var calls: Int64 = 0
    public func execute(
        request: ModelRequest,
        events: ModelEventSink
    ): Result<ModelReply> {
        let _ = request.requestId
        calls += 1
        if (calls == 1) {
            events(ModelEvent.ReasoningDelta("aborted partial reasoning"))
            return Result.Err(AgentError(
                AgentErrorKind.Timeout, "fixture.partial_timeout",
                "provider deadline reached before terminal", retryable: true
            ))
        }
        events(ModelEvent.Completed)
        Result.Ok(contractModelReply(
            [ModelBlock(ModelBlockKind.Text, text: "success")],
            stopReason: "end_turn", responseId: "retry-success"
        ))
    }
}

class MalformedToolArgumentsThenSuccessModel <: ModelPort {
    var calls: Int64 = 0
    public func execute(
        request: ModelRequest,
        events: ModelEventSink
    ): Result<ModelReply> {
        let _ = request.requestId
        calls += 1
        if (calls == 1) {
            events(ModelEvent.ToolCallStarted("malformed", "task"))
            events(ModelEvent.ToolArgumentsDelta("malformed", "{\"tasks\":["))
            return Result.Err(AgentError(
                AgentErrorKind.Protocol,
                "llm.tool_arguments_not_executable",
                "tool arguments are not a complete JSON object",
                retryable: true,
                attemptFailure: Some(AttemptFailure(
                    AttemptFailureKind.MalformedToolArguments
                )),
                fields: [
                    ErrorField("usage_input_tokens", "500"),
                    ErrorField("usage_output_tokens", "100")
                ]
            ))
        }
        events(ModelEvent.Completed)
        Result.Ok(contractModelReply(
            [ModelBlock(ModelBlockKind.Text, text: "recovered")],
            stopReason: "end_turn", responseId: "malformed-tool-retry-success"
        ))
    }
}

class ProviderTerminalMissingThenSuccessModel <: ModelPort {
    var calls: Int64 = 0
    public func execute(
        request: ModelRequest,
        events: ModelEventSink
    ): Result<ModelReply> {
        let _ = request.requestId
        calls += 1
        if (calls == 1) {
            events(ModelEvent.TextDelta("stale partial"))
            events(ModelEvent.ToolCallStarted("truncated", "task"))
            events(ModelEvent.ToolArgumentsDelta("truncated", "{\"tasks\":["))
            return Result.Err(AgentError(
                AgentErrorKind.Protocol,
                "llm.stream_terminal_missing",
                "stream ended without a protocol terminal",
                retryable: true,
                attemptFailure: Some(AttemptFailure(
                    AttemptFailureKind.ProviderTerminalMissing
                ))
            ))
        }
        events(ModelEvent.TextDelta("recovered partial"))
        events(ModelEvent.Completed)
        Result.Ok(contractModelReply(
            [ModelBlock(ModelBlockKind.Text, text: "recovered")],
            stopReason: "end_turn", responseId: "provider-terminal-retry-success"
        ))
    }
}

class ProviderTerminalBarrierProbeModel <: ModelPort {
    let runs: MemoryRuns
    var observedDurableBarrier = false

    public init(runs: MemoryRuns) {
        this.runs = runs
    }

    public func execute(
        request: ModelRequest,
        events: ModelEventSink
    ): Result<ModelReply> {
        let _ = request
        events(ModelEvent.ProviderProgress(
            ProviderStreamEvent.MessageTerminalObserved(TerminalEvidence(
                "fixture", "message_stop", rawStopReason: "end_turn",
                messageTerminalObserved: true, streamEofObserved: true,
                adapterVersion: "barrier-probe-v1"
            ))
        ))
        if (!runs.modelAttempts.isEmpty()) {
            observedDurableBarrier = runs.modelAttempts[0].replayBarrier ==
                ModelAttemptReplayBarrier.ProviderTerminal
        }
        events(ModelEvent.Completed)
        Result.Ok(contractModelReply(
            [ModelBlock(ModelBlockKind.Text, text: "barrier persisted")],
            stopReason: "end_turn", responseId: "barrier-probe-response"
        ))
    }
}

func telemetryPersistenceFailureIsolationContract(): Unit {
    let model = TelemetryThenCompleteModel()
    let decisions = RecordingModelDecisionPort()
    let catalog = ToolCatalog()
    let liveEvents = ArrayList<AgentEvent>()
    let runs = MemoryRuns(failStreamTelemetry: true)
    let threads = InMemoryThreadRuntimeRegistry(
        ContextProjector("telemetry-failure-contract", ConservativeThreadTokenEstimator()),
        { => agentUtcMillis() }
    )
    let result = AgentCore(
        model, runs,
        ToolPipeline(catalog, MemoryOperations(), MemoryAudit(), FixtureIds()),
        catalog, threadRuntimes: Some(threads), modelDecisionRuntime: Some(decisions)
    ).start(AgentRunRequest(
        RunId("telemetry-failure-run"), SessionId("telemetry-failure-session"),
        "fixture", "telemetry is not correctness"
    ), { event => liveEvents.add(event) })
    let snapshot = threads.acquire(
        ThreadId("telemetry-failure-session"), "agent-core"
    ).value().getOrThrow().threadSnapshot()
    var rawTextReachedLiveSink = false
    for (event in liveEvents) {
        match (event.payload) {
            case AgentEventPayload.TextDelta(_) => rawTextReachedLiveSink = true
            case _ => ()
        }
    }
    expect(result.isOk() && model.calls == 1 && decisions.decisions == 1 &&
        snapshot.items.size == 2 && !rawTextReachedLiveSink &&
        hasEvent(liveEvents, "model.stream_telemetry_dropped") &&
        hasEvent(runs.eventLog, "model.stream_telemetry_dropped"),
        "telemetry fallback exposes the persisted dropped diagnostic to live consumers")
}

class TelemetryThenCompleteModel <: ModelPort {
    var calls: Int64 = 0
    public func execute(request: ModelRequest, events: ModelEventSink): Result<ModelReply> {
        let _ = request
        calls += 1
        events(ModelEvent.TextDelta("provisional"))
        events(ModelEvent.Completed)
        Result.Ok(contractModelReply(
            [ModelBlock(ModelBlockKind.Text, text: "canonical")],
            stopReason: "end_turn", responseId: "telemetry-failure-response"
        ))
    }
}

func durableDecisionRecoveryDoesNotInvokeProviderContract(): Unit {
    let model = NeverInvokedRecoveryModel()
    let decisionPort = RecoverableDecisionPort()
    let catalog = ToolCatalog()
    let runs = MemoryRuns()
    let threads = InMemoryThreadRuntimeRegistry(
        ContextProjector("decision-recovery-contract", ConservativeThreadTokenEstimator()),
        { => agentUtcMillis() }
    )
    let result = AgentCore(
        model, runs,
        ToolPipeline(catalog, MemoryOperations(), MemoryAudit(), FixtureIds()),
        catalog, threadRuntimes: Some(threads),
        modelDecisionRuntime: Some(decisionPort)
    ).start(AgentRunRequest(
        RunId("decision-recovery-run"), SessionId("decision-recovery-session"),
        "fixture", "resume durable decision"
    ))
    let snapshot = threads.acquire(
        ThreadId("decision-recovery-session"), "agent-core"
    ).value().getOrThrow().threadSnapshot()
    let runSnapshot = runs.find(RunId("decision-recovery-run")).value().getOrThrow()
    let decisionCommitted = eventIndex(runs.eventLog, "model.decision_committed")
    let runCompleted = eventIndex(runs.eventLog, "run.completed")
    expect(
        result.isOk() && model.calls == 0 && decisionPort.projected &&
            runSnapshot.status == RunState.Completed &&
            runSnapshot.modelRequests == 0 && snapshot.items.size == 2 &&
            snapshot.items[1].id.value == "decision-item-recovery-decision-block-0" &&
            decisionCommitted >= 0 && runCompleted >= 0 &&
            decisionCommitted < runCompleted,
        "fresh-start durable Decision commits before run completion without provider invocation"
    )
}
func terminalDecisionPersistenceFailureContract(): Unit {
    let model = PolicyCaptureModel()
    let decisions = RecordingModelDecisionPort(rejectPersistence: true)
    let catalog = ToolCatalog()
    let threads = InMemoryThreadRuntimeRegistry(
        ContextProjector("decision-persist-failure", ConservativeThreadTokenEstimator()),
        { => agentUtcMillis() }
    )
    let result = AgentCore(
        model, MemoryRuns(),
        ToolPipeline(catalog, MemoryOperations(), MemoryAudit(), FixtureIds()),
        catalog, threadRuntimes: Some(threads),
        modelDecisionRuntime: Some(decisions)
    ).start(AgentRunRequest(
        RunId("decision-persist-failure-run"),
        SessionId("decision-persist-failure-session"), "fixture", "terminal then crash"
    ))
    let snapshot = threads.acquire(
        ThreadId("decision-persist-failure-session"), "agent-core"
    ).value().getOrThrow().threadSnapshot()
    expect(result.isError() && decisions.attempts == 1 && decisions.decisions == 0 &&
        snapshot.items.size == 1,
        "provider-terminal Decision that fails before durability produces no canonical output")
}

class NeverInvokedRecoveryModel <: ModelPort {
    var calls: Int64 = 0
    public func execute(
        request: ModelRequest,
        events: ModelEventSink
    ): Result<ModelReply> {
        let _ = request.requestId
        let _ = events
        calls += 1
        Result.Err(AgentError(
            AgentErrorKind.Internal, "fixture.provider_must_not_run",
            "provider was invoked while a durable Decision awaited projection"
        ))
    }
}

class RecoverableDecisionPort <: ModelDecisionRuntimePort {
    var projected: Bool = false
    private let decision = ModelDecision(
        ModelDecisionId("recovery-decision"),
        ModelAttemptId("recovery-attempt"),
        SemanticModelRequestId("recovery-semantic-request"),
        [DurableDecisionBlock(
            DecisionBlockId("recovery-decision-block-0"), 0,
            ModelBlock(ModelBlockKind.Text, text: "recovered")
        )],
        TerminalEvidence(
            "fixture", "fixture_terminal", rawStopReason: "end_turn",
            messageTerminalObserved: true, streamEofObserved: true,
            adapterVersion: "fixture-v1"
        ),
        DecisionValidationStatus.Validated,
        CompletionDisposition.Complete,
        DecisionOutcome.Response,
        "content-recovery", "replay-recovery", 1,
        providerId: "fixture", providerResponseId: "recovery-response",
        createdAtMillis: 1
    )

    public func abandonOpenAttempts(runId: RunId, abandonedAtMillis: Int64): Result<Unit> {
        let _ = runId.value
        let _ = abandonedAtMillis
        Result.Ok(())
    }
    public func createAttempt(attempt: DurableModelAttempt): Result<Unit> {
        let _ = attempt.id.value
        Result.Ok(())
    }
    public func terminalizeAttempt(
        attemptId: ModelAttemptId, lifecycle: ModelAttemptLifecycle,
        failureKind: String, completedAtMillis: Int64
    ): Result<Unit> {
        let _ = attemptId.value
        let _ = lifecycle
        let _ = failureKind
        let _ = completedAtMillis
        Result.Ok(())
    }
    public func persistValidatedDecision(value: ModelDecision): Result<Unit> {
        let _ = value.id.value
        Result.Ok(())
    }
    public func finalizeUsage(
        decisionId: ModelDecisionId, usage: ModelUsage, finalizedAtMillis: Int64
    ): Result<Unit> {
        let _ = decisionId.value
        let _ = usage.outputTokens
        let _ = finalizedAtMillis
        Result.Ok(())
    }
    public func uncommittedDecision(runId: RunId): Result<?ModelDecision> {
        let _ = runId.value
        Result.Ok(if (projected) { None } else { Some(decision) })
    }
    public func recordCanonicalProjection(
        decisionId: ModelDecisionId, sources: Array<CommittedToolCallSource>
    ): Result<Unit> {
        let _ = sources.size
        if (decisionId.value != decision.id.value) {
            return Result.Err(AgentError(
                AgentErrorKind.Conflict, "fixture.decision_drift", "decision identity drift"
            ))
        }
        projected = true
        Result.Ok(())
    }
    public func committedToolCallSources(
        runId: RunId
    ): Result<Array<CommittedToolCallSource>> {
        let _ = runId.value
        Result.Ok([])
    }
}

func contextBoundaryContract(): Unit {
    let callA = ModelBlock(ModelBlockKind.ToolCall, callId: "call-a", name: "read")
    let callB = ModelBlock(ModelBlockKind.ToolCall, callId: "call-b", name: "grep")
    let resultA = ModelBlock(ModelBlockKind.ToolResult, callId: "call-a", name: "read")
    let resultB = ModelBlock(ModelBlockKind.ToolResult, callId: "call-b", name: "grep")
    let oneRound = [
        ModelMessage(ModelRole.User, [ModelBlock(ModelBlockKind.Text, text: "inspect")]),
        ModelMessage(ModelRole.Assistant, [callA]),
        ModelMessage(ModelRole.User, [resultA]),
        ModelMessage(ModelRole.Assistant, [ModelBlock(ModelBlockKind.Text, text: "done")])
    ]
    expect(findSafeCutPoint(oneRound, 2) == 3, "cut target on tool result drops the whole crossed tool round")
    expect(findSafeCutPoint(oneRound, 1) == 1, "cut target on assistant tool call retains the complete pair")

    let parallelRound = [
        ModelMessage(ModelRole.Assistant, [callA, callB]),
        ModelMessage(ModelRole.User, [resultA]),
        ModelMessage(ModelRole.User, [resultB]),
        ModelMessage(ModelRole.Assistant, [ModelBlock(ModelBlockKind.Text, text: "parallel done")])
    ]
    expect(
        isToolProtocolComplete(parallelRound) && findSafeCutPoint(parallelRound, 1) == 3 &&
            findSafeCutPoint(parallelRound, 2) == 3,
        "parallel tool calls and results remain an indivisible protocol group"
    )

    let consecutive = [
        ModelMessage(ModelRole.Assistant, [callA]),
        ModelMessage(ModelRole.User, [resultA]),
        ModelMessage(ModelRole.Assistant, [callB]),
        ModelMessage(ModelRole.User, [resultB]),
        ModelMessage(ModelRole.Assistant, [ModelBlock(ModelBlockKind.Text, text: "all done")])
    ]
    for (candidate in 0..consecutive.size) {
        let start = findSafeCutPoint(consecutive, candidate)
        let retained = ArrayList<ModelMessage>()
        for (index in start..consecutive.size) {
            retained.add(consecutive[index])
        }
        expect(
            isToolProtocolComplete(retained.toArray()),
            "every safe suffix preserves tool protocol for candidate " + candidate.toString()
        )
    }

    var huge = ""
    for (_ in 0..6000) {
        huge += "界"
    }
    let oversized = [
        ModelMessage(ModelRole.User, [ModelBlock(ModelBlockKind.Text, text: "large output")]),
        ModelMessage(ModelRole.Assistant, [callA]),
        ModelMessage(ModelRole.User, [ModelBlock(
            ModelBlockKind.ToolResult,
            callId: "call-a",
            name: "read",
            arguments: objectValue([ValueField("content", textValue(huge))])
        )]),
        ModelMessage(ModelRole.Assistant, [ModelBlock(ModelBlockKind.Text, text: "done")])
    ]
    let oversizedWindow = buildRequestContext(oversized, ResourceBudget(maxInputTokens: 1000))
    expect(
        !oversizedWindow.overBudget && oversizedWindow.estimatedTokens <= 1000 &&
            oversizedWindow.truncatedToolResults == 1 && isToolProtocolComplete(oversizedWindow.messages),
        "oversized tool output is truncated without orphaning its tool call"
    )
    let requestTools = [ModelToolDefinition(
        "read",
        "Read a bounded workspace file",
        objectValue([ValueField("type", textValue("object"))])
    )]
    let budgetedWindow = buildRequestContext(
        oversized,
        ResourceBudget(maxInputTokens: 1200),
        system: "System instructions and capability policy reserve input budget.",
        tools: requestTools
    )
    expect(
        !budgetedWindow.overBudget && budgetedWindow.estimatedTokens <= 1200,
        "request budget includes system prompt, tool definitions, framing, and conversation messages"
    )
    let laneBoundedWindow = buildRequestContext(oversized,
        ResourceBudget(maxInputTokens: 1200), inputTokenLimit: 600)
    expect(!laneBoundedWindow.overBudget && laneBoundedWindow.estimatedTokens <= 600 &&
        isToolProtocolComplete(laneBoundedWindow.messages),
        "immutable Model Lane input allowance also bounds context without changing resource policy")
    let oversizedPrompt = buildRequestContext(
        [ModelMessage(ModelRole.User, [ModelBlock(ModelBlockKind.Text, text: huge)])],
        ResourceBudget(maxInputTokens: 500)
    )
    expect(
        oversizedPrompt.overBudget && oversizedPrompt.messages.isEmpty(),
        "an oversized current user message fails the request budget instead of being silently omitted"
    )
    let incompleteCall = [
        ModelMessage(ModelRole.User, [ModelBlock(ModelBlockKind.Text, text: "start")]),
        ModelMessage(ModelRole.Assistant, [callA]),
        ModelMessage(ModelRole.Assistant, [ModelBlock(ModelBlockKind.Text, text: "recovered")])
    ]
    let repairedBoundary = findSafeCutPoint(incompleteCall, 0)
    expect(
        repairedBoundary == 2 && isToolProtocolComplete(incompleteCall[repairedBoundary..incompleteCall.size]),
        "a retained request never contains an assistant tool call without its required result"
    )

    let shortMessages = ArrayList<ModelMessage>()
    for (index in 0..20) {
        shortMessages.add(ModelMessage(
            ModelRole.User,
            [ModelBlock(ModelBlockKind.Text, text: "ok " + index.toString())]
        ))
    }
    let largeMessages = ArrayList<ModelMessage>()
    var large = ""
    for (_ in 0..1200) {
        large += "x"
    }
    for (_ in 0..8) {
        largeMessages.add(ModelMessage(ModelRole.User, [ModelBlock(ModelBlockKind.Text, text: large)]))
    }
    let policy = ContextCompactionPolicy(emergencyMessageLimit: 512)
    let triggerBudget = ResourceBudget(maxInputTokens: 1000)
    expect(
        !shouldCompactContext(shortMessages.toArray(), triggerBudget, policy) &&
            shouldCompactContext(largeMessages.toArray(), triggerBudget, policy),
        "token budget drives normal compaction while message count remains an emergency fallback"
    )
}

func modelIdleTimeoutContract(): Unit {
    let model = StalledModel()
    let conversations = MemoryConversations()
    let runs = MemoryRuns()
    let catalog = ToolCatalog()
    let core = AgentCore(
        model,
        runs,
        ToolPipeline(
            catalog,
            MemoryOperations(),
            MemoryAudit(),
            FixtureIds()
        ),
        catalog
    )
    let result = core.start(AgentRunRequest(
        RunId("idle-timeout-run"),
        SessionId("idle-timeout-session"),
        "fixture",
        "wait forever",
        budget: ResourceBudget(
            maxWallMillis: 5000,
            maxIdleMillis: 30
        )
    ))
    expect(
        result.isError() && model.cancelled && match (result.error()) {
            case Some(error) => error.kind == AgentErrorKind.Timeout &&
                error.code == "model.stream_idle_timeout" && match (error.attemptFailure) {
                    case Some(value) => value.kind == AttemptFailureKind.StreamIdleTimeout
                    case None => false
                }
            case None => false
        },
        "an idle provider stream is cancelled and classified as a timeout"
    )
    let snapshot = runs.find(RunId("idle-timeout-run")).value().getOrThrow()
    let (succeeded, failed, cancelled) = requestOutcomeCounts(runs.eventLog)
    expect(
        snapshot.modelRequests == 2 && snapshot.turns == 1 &&
            snapshot.status == RunState.Failed && succeeded == 0 &&
            failed == 2 && cancelled == 0,
        "the bounded initial and escalated idle attempts are durably recorded"
    )
}

func idleRetryRecoversContract(): Unit {
    let conversations = MemoryConversations()
    let runs = MemoryRuns()
    let catalog = ToolCatalog()
    let model = StallThenAnswerModel()
    let core = AgentCore(
        model,
        runs,
        ToolPipeline(
            catalog,
            MemoryOperations(),
            MemoryAudit(),
            FixtureIds()
        ),
        catalog
    )
    let result = core.start(AgentRunRequest(
        RunId("idle-recover-run"),
        SessionId("idle-recover-session"),
        "fixture",
        "recover from idle",
        budget: ResourceBudget(
            maxWallMillis: 5000,
            maxIdleMillis: 30
        )
    ))
    expect(
        result.isOk(),
        "an idle stall that recovers on retry completes the run"
    )
    expect(
        match (result.value().getOrThrow()) {
            case AgentRunOutcome.Completed(snapshot) =>
                isCompleted(snapshot.status) && snapshot.modelRequests == 2
            case _ => false
        },
        "the retried model call is accounted in the completed run"
    )
    let (succeeded, failed, cancelled) = requestOutcomeCounts(runs.eventLog)
    expect(
        succeeded == 1 && failed == 1 && cancelled == 0,
        "a failed attempt followed by a successful retry remains one failure and one success"
    )
}

func retryBackoffControlContract(): Unit {
    let wallModel = RetryAfterModel()
    let wallConversations = MemoryConversations()
    let wallRuns = MemoryRuns()
    let wallCatalog = ToolCatalog()
    let wallCore = AgentCore(
        wallModel,
        wallRuns,
        ToolPipeline(
            wallCatalog,
            MemoryOperations(),
            MemoryAudit(),
            FixtureIds()
        ),
        wallCatalog
    )
    let wallStarted = MonoTime.now()
    let wallResult = wallCore.start(AgentRunRequest(
        RunId("retry-after-wall-run"),
        SessionId("retry-after-wall-session"),
        "fixture",
        "respect wall budget during provider backoff",
        budget: ResourceBudget(
            maxWallMillis: 40,
            maxIdleMillis: 1000
        )
    ))
    let wallElapsed = (MonoTime.now() - wallStarted).toMilliseconds()
    expect(
        wallResult.isError() && wallModel.callCount() == 1 &&
            wallElapsed < 1000 && match (wallResult.error()) {
                case Some(error) => error.code == "model.wall_timeout"
                case None => false
            },
        "provider Retry-After cannot outlive the run wall budget"
    )

    let deadlineModel = RetryAfterModel()
    let deadlineConversations = MemoryConversations()
    let deadlineRuns = MemoryRuns()
    let deadlineCatalog = ToolCatalog()
    let deadlineCore = AgentCore(
        deadlineModel,
        deadlineRuns,
        ToolPipeline(
            deadlineCatalog,
            MemoryOperations(),
            MemoryAudit(),
            FixtureIds()
        ),
        deadlineCatalog
    )
    let deadlineStarted = MonoTime.now()
    let deadlineResult = deadlineCore.start(AgentRunRequest(
        RunId("retry-after-deadline-run"),
        SessionId("retry-after-deadline-session"),
        "fixture",
        "respect absolute deadline during provider backoff",
        budget: ResourceBudget(
            maxWallMillis: 5000,
            maxIdleMillis: 1000,
            deadlineMillis: DateTime.nowUTC().toUnixTimeStamp().toMilliseconds() + 100
        )
    ))
    let deadlineElapsed = (MonoTime.now() - deadlineStarted).toMilliseconds()
    let deadlineEnforced = match (deadlineResult) {
        case Result.Ok(AgentRunOutcome.Suspended(_, SuspensionReason.BudgetExceeded(violation))) =>
            violation.code == "budget.deadline_exceeded"
        case Result.Err(error) => error.code == "budget.deadline_exceeded"
        case _ => false
    }
    expect(
        deadlineEnforced && deadlineModel.callCount() == 1 && deadlineElapsed < 1000,
        "provider Retry-After polling enforces the absolute deadline"
    )

    let cancelModel = RetryAfterModel()
    let cancelConversations = MemoryConversations()
    let cancelRuns = MemoryRuns()
    let cancelCatalog = ToolCatalog()
    let cancelCore = AgentCore(
        cancelModel,
        cancelRuns,
        ToolPipeline(
            cancelCatalog,
            MemoryOperations(),
            MemoryAudit(),
            FixtureIds()
        ),
        cancelCatalog
    )
    let cancelRunId = RunId("retry-after-cancel-run")
    let cancelFuture = spawn {
        cancelCore.start(AgentRunRequest(
            cancelRunId,
            SessionId("retry-after-cancel-session"),
            "fixture",
            "cancel provider backoff",
            budget: ResourceBudget(
                maxWallMillis: 5000,
                maxIdleMillis: 1000
            )
        ))
    }
    let callDeadline = MonoTime.now() + Duration.millisecond * 1000
    while (cancelModel.callCount() == 0 && MonoTime.now() < callDeadline) {
        sleep(Duration.millisecond * 5)
    }
    expect(cancelModel.callCount() == 1, "retry fixture reaches provider backoff")
    let cancelStarted = MonoTime.now()
    expect(cancelCore.cancel(cancelRunId).isOk(), "retry backoff accepts user cancellation")
    let finishDeadline = MonoTime.now() + Duration.millisecond * 1000
    while (cancelFuture.tryGet().isNone() && MonoTime.now() < finishDeadline) {
        sleep(Duration.millisecond * 5)
    }
    expect(
        cancelFuture.tryGet().isSome(),
        "retry backoff polls cancellation instead of sleeping for the provider hint"
    )
    let cancelResult = cancelFuture.get()
    let cancelElapsed = (MonoTime.now() - cancelStarted).toMilliseconds()
    expect(
        cancelResult.isError() && cancelElapsed < 1000 &&
            cancelModel.callCount() == 1 && match (cancelResult.error()) {
                case Some(error) => error.kind == AgentErrorKind.Cancelled
                case None => false
            },
        "cancellation stops retry backoff before another wire attempt"
    )
}

class StallThenAnswerModel <: ModelPort {
    var calls: Int64 = 0

    public func execute(
        request: ModelRequest,
        events: ModelEventSink
    ): Result<ModelReply> {
        calls += 1
        if (calls == 1) {
            // First attempt stalls without emitting any event.
            sleep(Duration.millisecond * 200)
            return Result.Err(AgentError(
                AgentErrorKind.Timeout,
                "model.idle_timeout",
                "test stall"
            ))
        }
        events(ModelEvent.Completed)
        Result.Ok(
            contractModelReply(
                [ModelBlock(ModelBlockKind.Text, text: "recovered")],
                stopReason: "end_turn"
            )
        )
    }
}

class RetryAfterModel <: ModelPort {
    private let lock = Mutex()
    private var calls: Int64 = 0

    public func execute(
        request: ModelRequest,
        events: ModelEventSink
    ): Result<ModelReply> {
        let _ = request
        let _ = events
        lock.lock()
        try { calls += 1 } finally { lock.unlock() }
        Result.Err(AgentError(
            AgentErrorKind.RateLimited,
            "model.rate_limited",
            "retry later",
            retryable: true,
            fields: [ErrorField(RETRY_AFTER_MILLIS_FIELD, "600000")]
        ))
    }

    public func cancel(requestId: String): Result<Unit> {
        let _ = requestId
        Result.Ok(())
    }

    func callCount(): Int64 {
        lock.lock()
        try { calls } finally { lock.unlock() }
    }
}

func invalidArgumentContinuesRunContract(): Unit {
    let conversations = MemoryConversations()
    let runs = MemoryRuns()
    let catalog = ToolCatalog()
    let tool = InvalidArgumentTool()
    expect(
        catalog.register(
            ToolDescriptor(
                ModelToolDefinition(
                    "strict",
                    "strict tool",
                    objectValue([])
                ),
                Capability(CapabilityKind.WorkspaceRead)
            ),
            tool
        ).isOk(),
        "invalid-argument tool registration"
    )
    let model = InvalidArgumentModel()
    let core = AgentCore(
        model,
        runs,
        ToolPipeline(
            catalog,
            MemoryOperations(),
            MemoryAudit(),
            FixtureIds()
        ),
        catalog
    )
    let outcome = core.start(AgentRunRequest(
        RunId("invalid-arg-run"),
        SessionId("invalid-arg-session"),
        "fixture",
        "start invalid argument contract",
        capabilities: CapabilitySet(values: [Capability(CapabilityKind.WorkspaceRead)])
    ))
    expect(
        outcome.isOk(),
        "run continues past an invalid tool argument"
    )
    expect(
        match (outcome.value().getOrThrow()) {
            case AgentRunOutcome.Completed(snapshot) =>
                isCompleted(snapshot.status) && snapshot.turns == 2
            case _ => false
        },
        "run completes both turns after the invalid argument"
    )
    // The failed tool call is recorded as an is_error tool result the model
    // can read back, not a run-terminating failure.
    let invalidMessages = coreMessages(core, SessionId("invalid-arg-session"))
    let invalidResults = transcriptToolResults(invalidMessages)
    expect(
        invalidResults.size == 1 && invalidResults[0].isError,
        "invalid tool arguments become is_error tool results"
    )
}
func invalidNetworkPolicyResultBoundaryContract(): Unit {
    let runs = MemoryRuns()
    let catalog = ToolCatalog()
    expect(
        catalog.register(
            ToolDescriptor(
                ModelToolDefinition(
                    "invalid-network",
                    "invalid network policy tool",
                    objectValue([])
                ),
                Capability(CapabilityKind.WorkspaceRead),
                networkPolicyResolver: Some({_ =>
                    parseNetworkPolicy(boolValue(true))
                })
            ),
            EchoTool()
        ).isOk(),
        "invalid-network tool registration"
    )
    let model = InvalidNetworkPolicyModel()
    let core = AgentCore(
        model,
        runs,
        ToolPipeline(catalog, MemoryOperations(), MemoryAudit(), FixtureIds()),
        catalog
    )
    let outcome = core.start(AgentRunRequest(
        RunId("invalid-network-run"),
        SessionId("invalid-network-session"),
        "fixture",
        "start invalid network policy contract",
        capabilities: CapabilitySet(values: [Capability(CapabilityKind.WorkspaceRead)])
    ))
    expect(
        outcome.isOk(),
        "invalid network policy becomes a canonical denial instead of escaping Result"
    )
    expect(
        match (outcome.value().getOrThrow()) {
            case AgentRunOutcome.Completed(snapshot) =>
                isCompleted(snapshot.status) && snapshot.turns == 2
            case _ => false
        },
        "run completes after invalid network policy denial"
    )
}

func permissionDeniedToolContinuesBatchContract(): Unit {
    let conversations = MemoryConversations()
    let runs = MemoryRuns()
    let catalog = ToolCatalog()
    expect(
        catalog.register(
            ToolDescriptor(
                ModelToolDefinition("read", "read a file", objectValue([])),
                Capability(CapabilityKind.WorkspaceRead)
            ),
            PermissionDeniedTool()
        ).isOk(),
        "permission-denied tool registration"
    )
    expect(
        catalog.register(
            ToolDescriptor(
                ModelToolDefinition("echo", "echo text", objectValue([])),
                Capability(CapabilityKind.WorkspaceRead)
            ),
            EchoTool()
        ).isOk(),
        "batch echo tool registration"
    )
    let model = PermissionDeniedBatchModel()
    let core = AgentCore(
        model,
        runs,
        ToolPipeline(catalog, MemoryOperations(), MemoryAudit(), FixtureIds()),
        catalog
    )
    let outcome = core.start(AgentRunRequest(
        RunId("permission-tool-run"),
        SessionId("permission-tool-session"),
        "fixture",
        "read three files",
        capabilities: CapabilitySet(values: [Capability(CapabilityKind.WorkspaceRead)])
    ))
    expect(outcome.isOk(), "a workspace path denial does not fail the agent run")
    expect(
        match (outcome.value().getOrThrow()) {
            case AgentRunOutcome.Completed(snapshot) => snapshot.status == RunState.Completed && snapshot.turns == 2
            case _ => false
        },
        "the model receives the failed result and completes the next turn"
    )
    let canonicalMessages = coreMessages(core, SessionId("permission-tool-session"))
    let results = transcriptToolResults(canonicalMessages)
    expect(results.size == 3, "every call in the batch receives a tool result")
    expect(
        results[0].kind == ModelBlockKind.ToolResult && results[0].callId == "call-outside" &&
            results[0].isError && results[0].arguments.field("error").getOrThrow().text ==
            "workspace.path_escape",
        "workspace denial is an is_error tool result bound to its original call id"
    )
    expect(
        results[1].callId == "call-next-1" && !results[1].isError &&
            results[2].callId == "call-next-2" && !results[2].isError,
        "a denied tool does not discard later calls from the same model reply"
    )
    expect(
        noErrorBlocks(canonicalMessages.toArray()),
        "recoverable tool denial does not append a top-level assistant error"
    )
}

func capabilityDenialLoopContract(): Unit {
    let conversations = MemoryConversations()
    let runs = MemoryRuns()
    let catalog = ToolCatalog()
    let restrictedTool = EchoTool()
    expect(
        catalog.register(
            ToolDescriptor(
                ModelToolDefinition("write", "write a file", objectValue([])),
                Capability(CapabilityKind.WorkspaceWrite)
            ),
            restrictedTool
        ).isOk(),
        "capability-denial loop tool registration"
    )
    let model = RepeatedCapabilityDeniedModel()
    let core = AgentCore(
        model,
        runs,
        ToolPipeline(catalog, MemoryOperations(), MemoryAudit(), FixtureIds()),
        catalog
    )
    let outcome = core.start(AgentRunRequest(
        RunId("capability-denial-loop-run"),
        SessionId("capability-denial-loop-session"),
        "fixture",
        "keep requesting an unavailable tool",
        capabilities: CapabilitySet(values: [Capability(CapabilityKind.WorkspaceRead)])
    ))
    var resultCount: Int64 = 0
    for (message in coreMessages(core, SessionId("capability-denial-loop-session"))) {
        for (block in message.blocks where block.kind == ModelBlockKind.ToolResult) {
            resultCount += 1
        }
    }
    expect(
        match (outcome) {
            case Result.Err(error) => error.kind == AgentErrorKind.PermissionDenied && error.code ==
                "run.capability_denial_loop" && error.field("consecutive_denials") == Some("3") && error
                .field("last_tool") == Some("write")
            case _ => false
        } && model.calls == 3 && resultCount == 3 && restrictedTool.executions == 0,
        "three consecutive capability denials terminate early after persisting every result"
    )

    let resetConversations = MemoryConversations()
    let resetCatalog = ToolCatalog()
    let resetRestricted = EchoTool()
    let allowed = EchoTool()
    expect(
        resetCatalog.register(
            ToolDescriptor(
                ModelToolDefinition("write", "write a file", objectValue([])),
                Capability(CapabilityKind.WorkspaceWrite)
            ),
            resetRestricted
        ).isOk() && resetCatalog.register(
            ToolDescriptor(
                ModelToolDefinition("echo", "echo text", objectValue([])),
                Capability(CapabilityKind.WorkspaceRead)
            ),
            allowed
        ).isOk(),
        "capability-denial reset tools register"
    )
    let resetModel = ResetCapabilityDeniedModel()
    let resetOutcome = AgentCore(
        resetModel,
        MemoryRuns(),
        ToolPipeline(resetCatalog, MemoryOperations(), MemoryAudit(), FixtureIds()),
        resetCatalog
    ).start(AgentRunRequest(
        RunId("capability-denial-reset-run"),
        SessionId("capability-denial-reset-session"),
        "fixture",
        "reset denial counter with a successful tool",
        capabilities: CapabilitySet(values: [Capability(CapabilityKind.WorkspaceRead)])
    ))
    expect(
        resetOutcome.isOk() && resetModel.calls == 5 && allowed.executions == 1 && resetRestricted.executions == 0,
        "a successful tool result resets the consecutive capability-denial counter"
    )
}

func noErrorBlocks(messages: Array<ModelMessage>): Bool {
    for (message in messages) {
        for (block in message.blocks) {
            if (block.kind == ModelBlockKind.Error) {
                return false
            }
        }
    }
    true
}

class OversizedUsageModel <: ModelPort {
    var calls: Int64 = 0
    var lastRequest: ?ModelRequest = None

    public func execute(
        request: ModelRequest,
        events: ModelEventSink
    ): Result<ModelReply> {
        calls += 1
        lastRequest = Some(request)
        events(ModelEvent.Completed)
        if (calls == 1) {
            Result.Ok(contractModelReply(
                [ModelBlock(ModelBlockKind.Text, text: "oversized")],
                stopReason: "end_turn",
                inputTokens: 200000,
                outputTokens: 1
            ))
        } else {
            Result.Ok(contractModelReply(
                [ModelBlock(ModelBlockKind.Text, text: "fine")],
                stopReason: "end_turn",
                inputTokens: 10,
                outputTokens: 1
            ))
        }
    }
}

class InvalidArgumentTool <: ToolExecutor {
    var executions: Int64 = 0

    public func execute(
        context: ToolInvocationContext,
        prepared: PreparedToolInvocation
    ): Result<ToolResult> {
        let call = preparedToolCall(prepared)
        executions += 1
        Result.Err(AgentError(
            AgentErrorKind.InvalidInput,
            "tool.invalid_argument",
            "invalid argument for test",
            fields: [ErrorField("tool", call.name)]
        ))
    }
}

class PermissionDeniedTool <: ToolExecutor {
    public func execute(
        context: ToolInvocationContext,
        prepared: PreparedToolInvocation
    ): Result<ToolResult> {
        Result.Err(AgentError(
            AgentErrorKind.PermissionDenied,
            "workspace.path_escape",
            "path escapes the configured workspace",
            fields: [ErrorField("path", "/tmp/cube_lib/test1.js")]
        ))
    }
}

class PermissionDeniedBatchModel <: ModelPort {
    var calls: Int64 = 0

    public func execute(
        request: ModelRequest,
        events: ModelEventSink
    ): Result<ModelReply> {
        calls += 1
        events(ModelEvent.Completed)
        if (calls == 1) {
            Result.Ok(contractModelReply([
                ModelBlock(
                    ModelBlockKind.ToolCall,
                    callId: "call-outside",
                    name: "read",
                    arguments: objectValue([ValueField("path", textValue("/tmp/cube_lib/test1.js"))])
                ),
                ModelBlock(
                    ModelBlockKind.ToolCall,
                    callId: "call-next-1",
                    name: "echo",
                    arguments: objectValue([ValueField("text", textValue("one"))])
                ),
                ModelBlock(
                    ModelBlockKind.ToolCall,
                    callId: "call-next-2",
                    name: "echo",
                    arguments: objectValue([ValueField("text", textValue("two"))])
                )
            ]))
        } else {
            Result.Ok(contractModelReply(
                [ModelBlock(ModelBlockKind.Text, text: "used a permitted alternative")],
                stopReason: "end_turn"
            ))
        }
    }
}

class InvalidArgumentModel <: ModelPort {
    var calls: Int64 = 0

    public func execute(
        request: ModelRequest,
        events: ModelEventSink
    ): Result<ModelReply> {
        calls += 1
        events(ModelEvent.Completed)
        if (calls == 1) {
            Result.Ok(
            contractModelReply(
                    [
                        ModelBlock(
                            ModelBlockKind.ToolCall,
                            callId: "call-invalid",
                            name: "strict",
                            arguments: objectValue([])
                        )
                    ]
                )
            )
        } else {
            Result.Ok(
            contractModelReply(
                    [ModelBlock(ModelBlockKind.Text, text: "done")],
                    stopReason: "end_turn"
                )
            )
        }
    }
}

class InvalidNetworkPolicyModel <: ModelPort {
    var calls: Int64 = 0

    public func execute(
        request: ModelRequest,
        events: ModelEventSink
    ): Result<ModelReply> {
        calls += 1
        events(ModelEvent.Completed)
        if (calls == 1) {
            Result.Ok(contractModelReply([
                ModelBlock(
                    ModelBlockKind.ToolCall,
                    callId: "call-invalid-network",
                    name: "invalid-network",
                    arguments: objectValue([])
                )
            ]))
        } else {
            Result.Ok(contractModelReply(
                [ModelBlock(ModelBlockKind.Text, text: "done")],
                stopReason: "end_turn"
            ))
        }
    }
}

class MultiTurnModel <: ModelPort {
    var calls: Int64 = 0
    let turns: Int64
    let inputTokensPerCall: Int64
    var lastMessagesSize: Int64 = 0
    var observedMessages: Array<ModelMessage> = []

    public init(turns!: Int64 = 6, inputTokensPerCall!: Int64 = 3000) {
        this.turns = max(1, turns)
        this.inputTokensPerCall = max(0, inputTokensPerCall)
    }

    public func execute(
        request: ModelRequest,
        events: ModelEventSink
    ): Result<ModelReply> {
        calls += 1
        lastMessagesSize = request.messages.size
        observedMessages = request.messages
        events(ModelEvent.Completed)
        if (calls < turns) {
            Result.Ok(contractModelReply([ModelBlock(
                ModelBlockKind.ToolCall,
                callId: "call-" + calls.toString(),
                name: "echo",
                arguments: objectValue([
                    ValueField("text", textValue("t" + calls.toString()))
                ])
            )], inputTokens: inputTokensPerCall, outputTokens: 50))
        } else {
            Result.Ok(contractModelReply(
                [ModelBlock(ModelBlockKind.Text, text: "done")],
                stopReason: "end_turn",
                inputTokens: inputTokensPerCall,
                outputTokens: 50
            ))
        }
    }
}

func singleRequestInputBudgetContract(): Unit {
    let conversations = MemoryConversations()
    let runs = MemoryRuns()
    let catalog = ToolCatalog()
    let echoTool = EchoTool(observer: Some(conversations))
    expect(catalog.register(
        ToolDescriptor(
            ModelToolDefinition(
                "echo",
                "echo text",
                objectValue([])
            ),
            Capability(CapabilityKind.WorkspaceRead)
        ),
        echoTool
    ).isOk(), "tool registration")
    let model = MultiTurnModel(turns: 2, inputTokensPerCall: 5000)
    let core = AgentCore(
        model,
        runs,
        ToolPipeline(catalog, MemoryOperations(), MemoryAudit(), FixtureIds()),
        catalog
    )
    let result = core.start(AgentRunRequest(
        RunId("single-input-budget-run"),
        SessionId("single-input-budget-session"),
        "fixture",
        "go",
        capabilities: CapabilitySet(values: [Capability(CapabilityKind.WorkspaceRead)]),
        budget: ResourceBudget(maxRequestInputTokens: 1000)
    ))
    expect(
        result.isError() && match (result.error()) {
            case Some(error) =>
                error.kind == AgentErrorKind.BudgetExceeded &&
                    error.code == "run.budget_exceeded"
            case None => false
        },
        "a single request whose input exceeds maxInputTokens fails the run"
    )
}

func cumulativeInputTripsExecutionBudgetContract(): Unit {
    // Request-window validation and cumulative Run accounting are separate
    // dimensions; the latter is opt-in through maxTotalInputTokens.
    let conversations = MemoryConversations()
    let runs = MemoryRuns()
    let catalog = ToolCatalog()
    let echoTool = EchoTool(observer: Some(conversations))
    expect(catalog.register(
        ToolDescriptor(
            ModelToolDefinition(
                "echo",
                "echo text",
                objectValue([])
            ),
            Capability(CapabilityKind.WorkspaceRead)
        ),
        echoTool
    ).isOk(), "tool registration")
    let model = MultiTurnModel(turns: 6, inputTokensPerCall: 3000)
    let core = AgentCore(
        model,
        runs,
        ToolPipeline(catalog, MemoryOperations(), MemoryAudit(), FixtureIds()),
        catalog
    )
    let result = core.start(AgentRunRequest(
        RunId("cumulative-input-run"),
        SessionId("cumulative-input-session"),
        "fixture",
        "go",
        capabilities: CapabilitySet(values: [Capability(CapabilityKind.WorkspaceRead)]),
        budget: ResourceBudget(
            maxRequestInputTokens: 10000,
            maxInputTokens: Some(10000)
        )
    ))
    expect(match (result) {
        case Result.Ok(AgentRunOutcome.Suspended(snapshot, SuspensionReason.BudgetExceeded(violation))) =>
            snapshot.status == RunState.Suspended && violation.dimension == BudgetDimension.InputTokens
        case Result.Err(error) =>
            error.kind == AgentErrorKind.BudgetExceeded &&
                error.code == "budget.total_input_tokens_exceeded"
        case _ => false
    }, "cumulative model input tokens enforce explicit ResourceLedger budget")
}

class BudgetProbeModel <: ModelPort {
    var calls: Int64 = 0
    var workRequests: Int64 = 0
    var drainWireCalls: Int64 = 0
    var sawBudgetPressureNotice: Bool = false
    var lastRequestToolsEmpty: Bool = false
    var lastRequestToolChoiceNoTools: Bool = false
    let drainToolCall: Bool
    let drainFailures: Int64
    let sleepMillisPerWorkCall: Int64
    let usagePerCall: ?ModelUsage

    init(
        drainToolCall!: Bool = false,
        drainFailures!: Int64 = 0,
        sleepMillisPerWorkCall!: Int64 = 0,
        usagePerCall!: ?ModelUsage = None
    ) {
        this.drainToolCall = drainToolCall
        this.drainFailures = drainFailures
        this.sleepMillisPerWorkCall = sleepMillisPerWorkCall
        this.usagePerCall = usagePerCall
    }

    public func transcriptSnapshot(request: ModelRequest): ?String {
        let _ = request.requestId
        Some("budget-probe-transcript-v1")
    }

    public func validateTranscriptSnapshot(snapshot: String): Bool {
        snapshot == "budget-probe-transcript-v1"
    }
    public func execute(
        request: ModelRequest,
        events: ModelEventSink
    ): Result<ModelReply> {
        calls += 1
        for (message in request.messages) {
            for (block in message.blocks) {
                if (block.text.contains("[budget pressure]")) {
                    sawBudgetPressureNotice = true
                }
            }
        }
        lastRequestToolsEmpty = request.tools.isEmpty()
        lastRequestToolChoiceNoTools = match (request.toolChoice) {
            case ModelToolChoice.NoTools => true
            case _ => false
        }
        if (request.tools.isEmpty()) {
            drainWireCalls += 1
            if (drainWireCalls <= drainFailures) {
                return Result.Err(AgentError(
                    AgentErrorKind.Transport,
                    "fixture.drain_transport",
                    "drain transport failure",
                    retryable: true
                ))
            }
            if (drainToolCall) {
                return Result.Ok(contractModelReply([ModelBlock(
                    ModelBlockKind.ToolCall,
                    callId: "drain-call",
                    name: "echo",
                    arguments: objectValue([ValueField("text", textValue("nope"))])
                )], stopReason: "tool_use"))
            }
            events(ModelEvent.Completed)
            return Result.Ok(contractModelReply(
                [ModelBlock(ModelBlockKind.Text, text: "drain report: completed work; next step: resume from checkpoint")],
                stopReason: "end_turn",
                usage: usagePerCall
            ))
        }
        workRequests += 1
        if (sleepMillisPerWorkCall > 0) {
            sleep(Duration.millisecond * sleepMillisPerWorkCall)
        }
        return Result.Ok(contractModelReply([ModelBlock(
            ModelBlockKind.ToolCall,
            callId: "call-" + calls.toString(),
            name: "echo",
            arguments: objectValue([ValueField("text", textValue("t" + calls.toString()))])
        )], usage: usagePerCall))
    }
}

func countBudgetSignals(
    events: ArrayList<AgentEvent>,
    code: String
): Int64 {
    var count: Int64 = 0
    for (event in events) {
        if (eventCode(event) == code) { count += 1 }
    }
    count
}

func budgetRunCore(
    model: ModelPort,
    runs: MemoryRuns,
    catalog: ToolCatalog,
    runId: String,
    sessionId: String,
    budget: ResourceBudget,
    pricing!: ?ModelPricing = None,
    sleepyTool!: Bool = false
): Result<AgentRunOutcome> {
    let executor: ToolExecutor = if (sleepyTool) {
        SleepEchoTool()
    } else {
        EchoTool()
    }
    expect(catalog.register(
        ToolDescriptor(
            ModelToolDefinition("echo", "echo text", objectValue([])),
            Capability(CapabilityKind.WorkspaceRead)
        ),
        executor
    ).isOk(), "tool registration")
    AgentCore(
        model,
        runs,
        ToolPipeline(catalog, MemoryOperations(), MemoryAudit(), FixtureIds()),
        catalog
    ).start(AgentRunRequest(
        RunId(runId),
        SessionId(sessionId),
        "fixture", "go",
        capabilities: CapabilitySet(values: [Capability(CapabilityKind.WorkspaceRead)]),
        pricing: pricing,
        budget: budget
    ))
}

func completedSnapshotOrThrow(
    result: Result<AgentRunOutcome>,
    label: String
): RunSnapshot {
    match (result) {
        case Result.Ok(outcome) => match (outcome) {
            case AgentRunOutcome.Completed(snapshot) => snapshot
            case _ => throw IllegalStateException(label + ": run did not complete")
        }
        case Result.Err(error) => throw IllegalStateException(
            label + ": " + error.code + ": " + error.message
        )
    }
}

func suspendedOutcomeOrThrow(
    result: Result<AgentRunOutcome>,
    label: String
): (RunSnapshot, SuspensionReason) {
    match (result) {
        case Result.Ok(outcome) => match (outcome) {
            case AgentRunOutcome.Suspended(snapshot, reason) => (snapshot, reason)
            case _ => throw IllegalStateException(label + ": run did not suspend")
        }
        case Result.Err(error) => throw IllegalStateException(
            label + ": " + error.code + ": " + error.message
        )
    }
}

class BoundedLoopModel <: ModelPort {
    let targetToolTurns: Int64
    var calls: Int64 = 0
    let usagePerCall: ?ModelUsage

    init(targetToolTurns: Int64, usagePerCall!: ?ModelUsage = None) {
        this.targetToolTurns = targetToolTurns
        this.usagePerCall = usagePerCall
    }

    public func execute(request: ModelRequest, events: ModelEventSink): Result<ModelReply> {
        let _ = request
        calls += 1
        if (calls <= targetToolTurns) {
            return Result.Ok(contractModelReply([ModelBlock(
                ModelBlockKind.ToolCall,
                callId: "loop-call-" + calls.toString(),
                name: "echo",
                arguments: objectValue([ValueField("text", textValue("n" + calls.toString()))])
            )], usage: usagePerCall))
        }
        events(ModelEvent.Completed)
        Result.Ok(contractModelReply(
            [ModelBlock(ModelBlockKind.Text, text: "completed " + targetToolTurns.toString() + " tool turns")],
            stopReason: "end_turn",
            usage: usagePerCall
        ))
    }
}

func unboundedDefaultWorkBudgetExceeds1000TurnsContract(): Unit {
    let runs = MemoryRuns(retainHistoricalAttempts: false)
    let catalog = ToolCatalog()
    let model = BoundedLoopModel(1005)
    let result = budgetRunCore(
        model, runs, catalog,
        "unbounded-1005-turns-run", "unbounded-1005-turns-session",
        ResourceBudget()
    )
    let completed = completedSnapshotOrThrow(
        result, "default unbounded budget must complete 1005 tool turns without cap or drain"
    )
    expect(
        completed.status == RunState.Completed &&
            completed.turns == 1006 &&
            completed.toolCalls == 1005 &&
            model.calls == 1006 &&
            countBudgetSignals(runs.eventLog, "budget.pressure") == 0 &&
            countBudgetSignals(runs.eventLog, "budget.draining") == 0,
        "default unbounded Run runs past 32, 100, and 1000 turns with zero Drain and zero pressure"
    )
}

func finiteWorkTurnBudgetSuspendsWithoutDrainContract(): Unit {
    let runs = MemoryRuns()
    let catalog = ToolCatalog()
    let model = BudgetProbeModel()
    let result = budgetRunCore(
        model, runs, catalog,
        "finite-turn-suspend-run", "finite-turn-suspend-session",
        ResourceBudget(maxWorkTurns: Some(4))
    )
    let (snapshot, reason) = suspendedOutcomeOrThrow(
        result, "explicit finite work-turn budget must suspend cleanly without drain"
    )
    expect(
        snapshot.status == RunState.Suspended &&
            snapshot.turns == 4 &&
            model.workRequests == 4 &&
            model.drainWireCalls == 0 &&
            match (reason) {
                case SuspensionReason.BudgetExceeded(v) => v.dimension == BudgetDimension.WorkTurns
                case _ => false
            } &&
            countBudgetSignals(runs.eventLog, "budget.draining") == 0,
        "explicit budget exhaustion suspends cleanly without any extra drain model request"
    )
}

func explicitSuspendResumeSameRunPreservesUsageContract(): Unit {
    let runs = MemoryRuns()
    let catalog = ToolCatalog()
    let model = BoundedLoopModel(6, usagePerCall: Some(ModelUsage(inputTokens: 10, outputTokens: 5)))
    expect(catalog.register(
        ToolDescriptor(
            ModelToolDefinition("echo", "echo text", objectValue([])),
            Capability(CapabilityKind.WorkspaceRead)
        ),
        EchoTool()
    ).isOk(), "tool registration")
    let core = AgentCore(
        model,
        runs,
        ToolPipeline(catalog, MemoryOperations(), MemoryAudit(), FixtureIds()),
        catalog
    )
    let runId = RunId("suspend-resume-same-run")
    let sessionId = SessionId("suspend-resume-same-session")
    let request = AgentRunRequest(
        runId, sessionId, "fixture", "work across suspension",
        capabilities: CapabilitySet(values: [Capability(CapabilityKind.WorkspaceRead)]),
        budget: ResourceBudget(maxWorkTurns: Some(3))
    )
    let first = core.start(request)
    let (suspended, _) = suspendedOutcomeOrThrow(first, "first segment must suspend at 3 turns")
    expect(suspended.runId.value == runId.value && suspended.turns == 3 && suspended.inputTokens == 30,
        "suspended snapshot preserves RunId and accumulated usage")
    let resumed = core.resumeSuspended(
        request,
        { _ => () },
        Some(ResourceBudget(maxWorkTurns: Some(10)))
    )
    let completed = completedSnapshotOrThrow(resumed, "expanded budget resume must complete on same RunId")
    expect(
        completed.runId.value == runId.value &&
            completed.status == RunState.Completed &&
            completed.turns == 7 &&
            completed.inputTokens == 70 &&
            completed.outputTokens == 35 &&
            model.calls == 7,
        "resuming a Suspended Run keeps the same RunId and monotonically preserves Usage without reset"
    )
    // Real SQLite regression:
    // (1) Same-process live SQLite core1.start() -> Suspended -> core1.resumeSuspended(expandedBudget)
    // (2) Cross-reopen SQLite coreA.start() -> Suspended -> DB reopen -> coreB.resumeSuspended(expandedBudget)
    // Both must keep run_request_snapshots immutable (1 row with initialBudget=Some(2)) while updating
    // runs.budget to effectiveBudget=Some(6), advancing epoch, preserving Usage, and firing epoch-scoped
    // budget pressure without duplicate_item collisions.
    let dbDir = "/tmp/axyndra-sqlite-suspend-resume-" + agentUtcMillis().toString()
    Directory.create(dbDir, recursive: true)
    try {
        let sqlCatalog = ToolCatalog()
        expect(sqlCatalog.register(
            ToolDescriptor(
                ModelToolDefinition("echo", "echo text", objectValue([])),
                Capability(CapabilityKind.WorkspaceRead)
            ),
            EchoTool()
        ).isOk(), "sqlite suspend tool registration")
        // (1) Same-process live SQLite suspend -> resumeSuspended(expandedBudget)
        let liveDbPath = dbDir + "/live.db"
        let liveDb = SqliteDatabase(liveDbPath)
        try {
            let liveRepo = SqliteRunRepository(liveDb)
            let liveOps = DurableOperationStore(liveDb)
            let liveModel = BoundedLoopModel(4, usagePerCall: Some(ModelUsage(inputTokens: 15, outputTokens: 5)))
            let liveCore = AgentCore(
                liveModel, liveRepo,
                ToolPipeline(sqlCatalog, liveOps, MemoryAudit(), FixtureIds()),
                sqlCatalog,
                threadRuntimes: Some(SqliteThreadRuntimeRegistry(
                    liveDb, ContextProjector("sqlite-live-suspend", ConservativeThreadTokenEstimator()), { => agentUtcMillis() }
                )),
                operationRuntime: Some(liveOps),
                modelDecisionRuntime: Some(SqliteModelDecisionStore(liveDb))
            )
            let liveRunId = RunId("sqlite-live-suspend-run")
            let liveRequest = AgentRunRequest(
                liveRunId, SessionId("sqlite-live-suspend-session"), "fixture", "same-process sqlite suspend resume",
                capabilities: CapabilitySet(values: [Capability(CapabilityKind.WorkspaceRead)]),
                budget: ResourceBudget(maxWorkTurns: Some(2))
            )
            let (liveSusp, _) = suspendedOutcomeOrThrow(liveCore.start(liveRequest), "same-process sqlite segment 1 must suspend at 2 turns")
            expect(liveSusp.status == RunState.Suspended && liveSusp.turns == 2 && liveSusp.inputTokens == 30,
                "same-process sqlite suspend preserves turns=2 and inputTokens=30")
            let liveDone = completedSnapshotOrThrow(
                liveCore.resumeSuspended(liveRequest, { _ => () }, Some(ResourceBudget(maxWorkTurns: Some(6)))),
                "same-process sqlite resumeSuspended must complete cleanly without PaidHeld/control leak"
            )
            expect(liveDone.status == RunState.Completed && liveDone.turns == 5 &&
                liveDone.inputTokens == 75 && liveDone.outputTokens == 25 &&
                Int64.parse(liveDb.query("SELECT COUNT(*) FROM run_request_snapshots WHERE run_id=?", [SqlParameter.Text(liveRunId.value)])[0].required(0)) == 1 &&
                Int64.parse(liveDb.query("SELECT COUNT(*) FROM run_continuations WHERE run_id=?", [SqlParameter.Text(liveRunId.value)])[0].required(0)) == 0,
                "same-process sqlite suspend->resumeSuspended preserves immutable request snapshot, Usage, and tombstones continuation")
        } finally { liveDb.close() }

        // (2) Cross-reopen SQLite suspend -> close DB -> reopen DB -> resumeSuspended(expandedBudget)
        let dbPath = dbDir + "/state.db"
        let sqlIds = FixtureIds()
        let sqlModel = BoundedLoopModel(4, usagePerCall: Some(ModelUsage(inputTokens: 15, outputTokens: 5)))
        let sqlRunId = RunId("sqlite-suspend-resume-run")
        let sqlSessionId = SessionId("sqlite-suspend-resume-session")
        let sqlRequest = AgentRunRequest(
            sqlRunId, sqlSessionId, "fixture", "sqlite suspend resume",
            capabilities: CapabilitySet(values: [Capability(CapabilityKind.WorkspaceRead)]),
            budget: ResourceBudget(maxWorkTurns: Some(2))
        )
        let db1 = SqliteDatabase(dbPath)
        var epochBefore: Int64 = 0
        try {
            let repo1 = SqliteRunRepository(db1)
            let ops1 = DurableOperationStore(db1)
            let core1 = AgentCore(
                sqlModel,
                repo1,
                ToolPipeline(sqlCatalog, ops1, MemoryAudit(), sqlIds),
                sqlCatalog,
                threadRuntimes: Some(SqliteThreadRuntimeRegistry(
                    db1,
                    ContextProjector("sqlite-suspend-resume", ConservativeThreadTokenEstimator()),
                    { => agentUtcMillis() }
                )),
                operationRuntime: Some(ops1),
                modelDecisionRuntime: Some(SqliteModelDecisionStore(db1))
            )
            let seg1 = core1.start(sqlRequest)
            let (sqlSuspended, _) = suspendedOutcomeOrThrow(seg1, "sqlite segment 1 must suspend at 2 turns")
            expect(sqlSuspended.status == RunState.Suspended && sqlSuspended.turns == 2 && sqlSuspended.inputTokens == 30,
                "sqlite suspended snapshot preserves turns=2 and inputTokens=30")
            epochBefore = Int64.parse(db1.query("SELECT epoch FROM runs WHERE id=?", [SqlParameter.Text(sqlRunId.value)])[0].required(0))
            let snapCountBefore = Int64.parse(db1.query("SELECT COUNT(*) FROM run_request_snapshots WHERE run_id=?", [SqlParameter.Text(sqlRunId.value)])[0].required(0))
            expect(snapCountBefore == 1, "run_request_snapshots holds exactly 1 immutable row before resume")
        } finally { db1.close() }

        let db2 = SqliteDatabase(dbPath)
        try {
            let repo2 = SqliteRunRepository(db2)
            let ops2 = DurableOperationStore(db2)
            let core2 = AgentCore(
                sqlModel,
                repo2,
                ToolPipeline(sqlCatalog, ops2, MemoryAudit(), sqlIds),
                sqlCatalog,
                threadRuntimes: Some(SqliteThreadRuntimeRegistry(
                    db2,
                    ContextProjector("sqlite-suspend-resume", ConservativeThreadTokenEstimator()),
                    { => agentUtcMillis() }
                )),
                operationRuntime: Some(ops2),
                modelDecisionRuntime: Some(SqliteModelDecisionStore(db2))
            )
            let seg2 = core2.resumeSuspended(
                sqlRequest,
                { _ => () },
                Some(ResourceBudget(maxWorkTurns: Some(6)))
            )
            let sqlCompleted = completedSnapshotOrThrow(seg2, "sqlite resumed Run with expanded budget must complete without tripping snapshot immutability")
            let epochAfter = Int64.parse(db2.query("SELECT epoch FROM runs WHERE id=?", [SqlParameter.Text(sqlRunId.value)])[0].required(0))
            let snapCountAfter = Int64.parse(db2.query("SELECT COUNT(*) FROM run_request_snapshots WHERE run_id=?", [SqlParameter.Text(sqlRunId.value)])[0].required(0))
            let liveContAfter = Int64.parse(db2.query("SELECT COUNT(*) FROM run_continuations WHERE run_id=?", [SqlParameter.Text(sqlRunId.value)])[0].required(0))
            expect(
                sqlCompleted.runId.value == sqlRunId.value &&
                    sqlCompleted.status == RunState.Completed &&
                    sqlCompleted.turns == 5 &&
                    sqlCompleted.inputTokens == 75 &&
                    sqlCompleted.outputTokens == 25 &&
                    epochAfter == epochBefore + 1 &&
                    snapCountAfter == 1 &&
                    liveContAfter == 0,
                "sqlite suspend->reopen->resumeSuspended(expandedBudget) preserves immutable RunRequestSnapshot, advances epoch, preserves Usage, and tombstones continuation on completion"
            )
        } finally { db2.close() }
    } finally {
        let _ = remove(Path(dbDir), recursive: true)
    }
}

func budgetPressureSignalsOnceOnFiniteBudgetOnlyContract(): Unit {
    let runs = MemoryRuns()
    let catalog = ToolCatalog()
    let model = BudgetProbeModel()
    let result = budgetRunCore(
        model, runs, catalog,
        "budget-pressure-run", "budget-pressure-session",
        ResourceBudget(maxWorkTurns: Some(4))
    )
    let (snapshot, _) = suspendedOutcomeOrThrow(result, "pressure run suspends cleanly")
    expect(
        snapshot.status == RunState.Suspended &&
            countBudgetSignals(runs.eventLog, "budget.pressure") == 1 &&
            countBudgetSignals(runs.eventLog, "budget.draining") == 0 &&
            model.sawBudgetPressureNotice,
        "budget pressure signals once on explicit finite budget, injects model guidance, and never triggers Drain"
    )

    // Usage-triggered pressure crossed after turn 1's reply (860 / 1000 total
    // tokens >= 80%) must emit budget.pressure once AND still inject the
    // model-facing [budget pressure] notice before turn 2 dispatches.
    let tokenRuns = MemoryRuns()
    let tokenCatalog = ToolCatalog()
    let tokenModel = BudgetProbeModel(
        usagePerCall: Some(ModelUsage(inputTokens: 850, outputTokens: 10))
    )
    let tokenResult = budgetRunCore(
        tokenModel, tokenRuns, tokenCatalog,
        "budget-token-pressure-run", "budget-token-pressure-session",
        ResourceBudget(maxTotalTokens: Some(1000))
    )
    let (tokenSnapshot, _) = suspendedOutcomeOrThrow(tokenResult, "token pressure run suspends cleanly")
    expect(
        tokenSnapshot.status == RunState.Suspended &&
            tokenModel.workRequests == 2 &&
            countBudgetSignals(tokenRuns.eventLog, "budget.pressure") == 1 &&
            countBudgetSignals(tokenRuns.eventLog, "budget.draining") == 0 &&
            tokenModel.sawBudgetPressureNotice,
        "usage-triggered budget pressure emits one frontend signal and still delivers the model-facing notice on the next turn"
    )
}

func runDeadlineStopsWithoutExtraModelRequestContract(): Unit {
    let runs = MemoryRuns()
    let catalog = ToolCatalog()
    let model = BudgetProbeModel()
    let result = budgetRunCore(
        model, runs, catalog,
        "deadline-run", "deadline-session",
        ResourceBudget(maxWorkTurns: Some(4), deadlineMillis: Some(agentUtcMillis() + 100)),
        sleepyTool: true
    )
    expect(match (result) {
        case Result.Err(error) =>
            error.code == "run.deadline_exceeded" && model.drainWireCalls == 0
        case Result.Ok(AgentRunOutcome.Suspended(snapshot, SuspensionReason.BudgetExceeded(v))) =>
            snapshot.status == RunState.Suspended && v.dimension == BudgetDimension.Deadline && model.drainWireCalls == 0
        case _ => false
    }, "an expired run deadline admits no extra model request")
    let final = runs.find(RunId("deadline-run"))
    expect(final.isOk() && final.value().getOrThrow().turns >= 1,
        "the deadline stop still persists durable usage")
}

func costBoundarySuspendsWithoutExtraModelRequestContract(): Unit {
    let runs = MemoryRuns()
    let catalog = ToolCatalog()
    let model = BudgetProbeModel(usagePerCall: Some(ModelUsage(
        inputTokens: 100, outputTokens: 20
    )))
    let result = budgetRunCore(
        model, runs, catalog,
        "cost-boundary-run", "cost-boundary-session",
        ResourceBudget(maxWorkTurns: Some(4), maxCostMicros: Some(280)),
        pricing: Some(ModelPricing(
            inputMicrosPerMillion: Some(1000000),
            outputMicrosPerMillion: Some(2000000)
        ))
    )
    let (snapshot, reason) = suspendedOutcomeOrThrow(
        result, "cost boundary must suspend without any extra provider request"
    )
    expect(
        snapshot.status == RunState.Suspended && model.drainWireCalls == 0 &&
            match (reason) {
                case SuspensionReason.BudgetExceeded(v) => v.dimension == BudgetDimension.Cost
                case _ => false
            },
        "a cost-exhausted budget suspends cleanly without any extra model call"
    )
}

func childBudgetPoolSettlesUsageContract(): Unit {
    let parent = ResourceLedger(budget: ResourceBudget(
        maxInputTokens: Some(1000),
        maxOutputTokens: Some(1000),
        maxCostMicros: Some(1000)
    ))
    let pool = ChildBudgetPool(parent, 4)
    let childBudget = ResourceBudget(
        maxInputTokens: Some(800),
        maxOutputTokens: Some(800),
        maxCostMicros: Some(600)
    )
    let lease = match (pool.reserve("child-1", childBudget)) {
        case Result.Ok(value) => value
        case Result.Err(error) => throw IllegalStateException(
            "child reserve failed: " + error.code
        )
    }
    let combined = ExecutionUsage(
        inputTokens: 130, outputTokens: 70, costMicros: Some(280)
    )
    match (lease.settle(combined)) {
        case Result.Ok(_) => ()
        case Result.Err(error) => throw IllegalStateException(
            "child settle failed: " + error.code
        )
    }
    let snapshot = pool.snapshot()
    expect(
        snapshot.activeReservations == 0 &&
            snapshot.consumed.inputTokens == 130 &&
            snapshot.consumed.outputTokens == 70 &&
            snapshot.consumed.costMicros == Some(280),
        "child budget settlement records exact usage without residue"
    )
}

func childBudgetPoolSchedulingGatesContract(): Unit {
    let parent = ResourceLedger(budget: ResourceBudget(maxCostMicros: Some(1000)))
    let childBudget = ResourceBudget(maxCostMicros: Some(100))
    let capped = ChildBudgetPool(parent, 1)
    let first = capped.reserve("c-1", childBudget)
    expect(first.isOk(), "first child reserves")
    let second = capped.reserve("c-2", childBudget)
    expect(second.isError() && second.error().getOrThrow().code ==
        "child.max_children_exceeded",
        "the total children gate still blocks after the cap")
    let concurrent = ChildBudgetPool(parent, 8, maxConcurrentChildren: 1)
    let unbounded = concurrent.reserve("d-3", ResourceBudget())
    expect(unbounded.isError() && unbounded.error().getOrThrow().code ==
        "child.unbounded_cost_reservation",
        "unbounded cost children stay rejected under a bounded parent")
    let active = concurrent.reserve("d-1", childBudget)
    expect(active.isOk(), "first concurrent child reserves")
    let blocked = concurrent.reserve("d-2", childBudget)
    expect(blocked.isError() && blocked.error().getOrThrow().code ==
        "child.max_concurrent_children_exceeded",
        "the concurrency gate still blocks a second live lease")
    let overSettle = active.value().getOrThrow().settle(ExecutionUsage(costMicros: Some(101)))
    expect(overSettle.isError() && overSettle.error().getOrThrow().code ==
        "child.actual_usage_exceeds_reservation",
        "settling above the reserved child budget stays rejected")
    let repeatedSettle = active.value().getOrThrow().settle(ExecutionUsage(costMicros: Some(80)))
    expect(repeatedSettle.isError() && repeatedSettle.error().getOrThrow().code ==
        "child.budget_lease_settled",
        "an overspent lease is terminal instead of accepting replacement usage")
    let afterOverspend = concurrent.snapshot()
    expect(afterOverspend.activeReservations == 0 &&
        afterOverspend.consumed.costMicros == Some(101),
        "overspent usage is accounted and its concurrency slot is released")
    expect(concurrent.reserve("d-4", childBudget).isOk(),
        "a terminal lease frees its concurrency slot for the next child")
}

func budgetModeOrthogonalToApprovalContract(): Unit {
    let conversations = MemoryConversations()
    let runs = MemoryRuns()
    let operations = MemoryOperations()
    let catalog = ToolCatalog()
    let tool = EchoTool(observer: Some(conversations))
    expect(catalog.register(
        ToolDescriptor(
            ModelToolDefinition("echo", "side effect fixture", objectValue([])),
            Capability(CapabilityKind.WorkspaceWrite),
            sideEffecting: true
        ),
        tool
    ).isOk(), "side effect tool registration")
    let model = BudgetProbeModel()
    let core = AgentCore(
        model,
        runs,
        ToolPipeline(catalog, operations, MemoryAudit(), FixtureIds()),
        catalog
    )
    let request = AgentRunRequest(
        RunId("budget-approval-run"), SessionId("budget-approval-session"),
        "fixture", "go",
        capabilities: CapabilitySet(values: [Capability(CapabilityKind.WorkspaceWrite)]),
        budget: ResourceBudget(maxWorkTurns: Some(2))
    )
    let first = core.start(request).value().getOrThrow()
    let firstApproval = match (first) {
        case AgentRunOutcome.AwaitingApproval(_, value) => value
        case _ => throw IllegalStateException("first approval must pause the run")
    }
    let second = core.decide(request, firstApproval, ApprovalDecision.Approve)
    let secondApproval = match (second.value().getOrThrow()) {
        case AgentRunOutcome.AwaitingApproval(_, value) => value
        case _ => throw IllegalStateException("second approval must pause the run")
    }
    let settled = core.decide(request, secondApproval, ApprovalDecision.Approve)
    let (snapshot, _) = suspendedOutcomeOrThrow(settled, "approval resume suspends cleanly at turn cap")
    expect(
        snapshot.status == RunState.Suspended && snapshot.turns == 2 &&
            model.drainWireCalls == 0 && tool.executions == 2,
        "approval path remains orthogonal to finite budget and suspends cleanly without Drain"
    )
}


func usageAccountingContract(): Unit {
    let catalog = ToolCatalog()
    let pricedRuns = MemoryRuns()
    let pricedModel = DetailedUsageModel()
    let pricedCore = AgentCore(
        pricedModel,
        pricedRuns,
        ToolPipeline(catalog, MemoryOperations(), MemoryAudit(), FixtureIds()),
        catalog
    )
    let priced = pricedCore.start(AgentRunRequest(
        RunId("priced-usage-run"),
        SessionId("priced-usage-session"),
        "fixture",
        "account usage",
        serviceTier: "priority",
        pricing: Some(ModelPricing(
            inputMicrosPerMillion: Some(1000000),
            outputMicrosPerMillion: Some(2000000),
            cacheReadMicrosPerMillion: Some(500000),
            cacheWriteMicrosPerMillion: Some(1500000)
        ))
    )).value().getOrThrow()
    let pricedSnapshot = match (priced) {
        case AgentRunOutcome.Completed(snapshot) => snapshot
        case _ => throw IllegalStateException("priced usage run did not complete")
    }
    expect(
        !pricedRuns.snapshots.isEmpty() && pricedRuns.snapshots[0].modelRequests == 0 &&
            pricedRuns.snapshots[0].costMicros.isNone(),
        "a new run with no model request keeps cost unknown"
    )
    expect(
        pricedSnapshot.inputTokens == 100 && pricedSnapshot.outputTokens == 20 &&
            pricedSnapshot.reasoningTokens == 5 && pricedSnapshot.cacheReadTokens == 30 &&
            pricedSnapshot.cacheWriteTokens == 10 && match (pricedSnapshot.costMicros) {
                case Some(value) => value == 130
                case None => false
            } && pricedSnapshot.lastInputTokens == 100 && pricedSnapshot.lastOutputTokens == 20 &&
            pricedSnapshot.lastRequestDurationMillis >= 0 && pricedModel.observedServiceTier == "priority",
        "canonical usage, explicit fixed-point cost, last-request metrics, and service tier reach the final snapshot"
    )

    let unknownRuns = MemoryRuns()
    let unknownCatalog = ToolCatalog()
    let unknown = AgentCore(
        DetailedUsageModel(),
        unknownRuns,
        ToolPipeline(unknownCatalog, MemoryOperations(), MemoryAudit(), FixtureIds()),
        unknownCatalog
    ).start(AgentRunRequest(
        RunId("unknown-price-run"),
        SessionId("unknown-price-session"),
        "fixture",
        "unknown price"
    )).value().getOrThrow()
    expect(match (unknown) {
        case AgentRunOutcome.Completed(snapshot) => snapshot.modelRequests == 1 && snapshot.costMicros.isNone()
        case _ => false
    }, "usage without explicit catalog pricing keeps cost unknown")
}

func failedAttemptUsageObeysRequestBudgetContract(): Unit {
    let model = FailedUsageOverLimitModel()
    let runs = MemoryRuns()
    let catalog = ToolCatalog()
    let result = AgentCore(
        model,
        runs,
        ToolPipeline(catalog, MemoryOperations(), MemoryAudit(), FixtureIds()),
        catalog
    ).start(AgentRunRequest(
        RunId("failed-usage-budget-run"),
        SessionId("failed-usage-budget-session"),
        "fixture",
        "reject over-limit failed usage",
        budget: ResourceBudget(
            maxRequestInputTokens: 1000,
            maxRequestOutputTokens: 100,
            maxWallMillis: Some(5000),
            maxIdleMillis: 1000
        ),
        pricing: Some(ModelPricing(
            inputMicrosPerMillion: Some(1000000),
            outputMicrosPerMillion: Some(1000000),
            cacheReadMicrosPerMillion: Some(1000000),
            cacheWriteMicrosPerMillion: Some(1000000)
        ))
    ))
    let snapshot = runs.find(
        RunId("failed-usage-budget-run")
    ).value().getOrThrow()
    let budgetFailure = match (result.error()) {
        case Some(error) => error.kind == AgentErrorKind.BudgetExceeded &&
            error.code == "run.budget_exceeded" &&
            error.field("resource") == Some("output_tokens")
        case None => false
    }
    var attemptUsagePreserved = false
    for (event in runs.eventLog) {
        match (event.payload) {
            case AgentEventPayload.ModelRequestAttemptCompleted(value) =>
                match (value.usage) {
                    case Some(usage) => attemptUsagePreserved =
                        usage.inputTokens == 10 && usage.outputTokens == 101 &&
                        usage.reasoningTokens == 50 && usage.cacheReadTokens == 2 &&
                        usage.cacheWriteTokens == 1 && usage.costMicros == Some(111)
                    case None => ()
                }
            case _ => ()
        }
    }
    expect(
        result.isError() && budgetFailure && model.calls == 1 &&
            snapshot.modelRequests == 1 && snapshot.inputTokens == 10 &&
            snapshot.outputTokens == 101 && snapshot.reasoningTokens == 50 &&
            snapshot.cacheReadTokens == 2 && snapshot.cacheWriteTokens == 1 &&
            snapshot.costMicros == Some(111) && attemptUsagePreserved,
        "failed attempt usage keeps all buckets, applies per-request limits, and prevents retry"
    )
}

func timeoutAttemptUsageIsSettledContract(): Unit {
    let model = TimeoutUsageModel()
    let runs = MemoryRuns()
    let catalog = ToolCatalog()
    let result = AgentCore(
        model,
        runs,
        ToolPipeline(catalog, MemoryOperations(), MemoryAudit(), FixtureIds()),
        catalog
    ).start(AgentRunRequest(
        RunId("timeout-usage-run"),
        SessionId("timeout-usage-session"),
        "fixture",
        "preserve provider usage reported with a timeout",
        budget: ResourceBudget(
            maxInputTokens: 1000,
            maxOutputTokens: 100,
            maxWallMillis: 5000,
            maxIdleMillis: 1000
        )
    ))
    let snapshot = runs.find(RunId("timeout-usage-run")).value().getOrThrow()
    var attemptUsagePreserved = false
    for (event in runs.eventLog) {
        match (event.payload) {
            case AgentEventPayload.ModelRequestAttemptCompleted(value) =>
                match (value.usage) {
                    case Some(usage) => attemptUsagePreserved =
                        usage.inputTokens == 12 && usage.outputTokens == 5 &&
                        usage.reasoningTokens == 2 && usage.cacheReadTokens == 3 &&
                        usage.cacheWriteTokens == 1
                    case None => ()
                }
            case _ => ()
        }
    }
    expect(result.isError() && result.error().getOrThrow().code ==
        "fixture.billed_timeout" && model.calls == 1 &&
        snapshot.status == RunState.Failed && snapshot.inputTokens == 12 &&
        snapshot.outputTokens == 5 && snapshot.reasoningTokens == 2 &&
        snapshot.cacheReadTokens == 3 && snapshot.cacheWriteTokens == 1 &&
        attemptUsagePreserved,
        "provider-reported usage remains visible when an attempt times out")
}

func zeroUsageFailureThenPricedSuccessContract(): Unit {
    let model = ZeroUsageFailureThenPricedSuccessModel()
    let runs = MemoryRuns()
    let catalog = ToolCatalog()
    let result = AgentCore(
        model,
        runs,
        ToolPipeline(catalog, MemoryOperations(), MemoryAudit(), FixtureIds()),
        catalog
    ).start(AgentRunRequest(
        RunId("zero-usage-retry-run"),
        SessionId("zero-usage-retry-session"),
        "fixture",
        "retain the priced retry",
        pricing: Some(ModelPricing(
            inputMicrosPerMillion: Some(1000000),
            outputMicrosPerMillion: Some(1000000)
        ))
    ))
    let completed = match (result) {
        case Result.Ok(value) => match (value) {
            case AgentRunOutcome.Completed(snapshot) => snapshot
            case _ => throw IllegalStateException("priced retry did not complete")
        }
        case Result.Err(error) => throw IllegalStateException(error.message)
    }
    expect(
        model.calls == 2 && completed.modelRequests == 2 &&
            completed.inputTokens == 10 && completed.outputTokens == 5 &&
            completed.costMicros == Some(15),
        "a priced success after a zero-usage failure remains cost-accounted"
    )
}

func contextCompactionContract(): Unit {
    // 8 turns grow the history far beyond maxContextMessages 6; the final
    // request must carry at most 6 messages and must not start on an orphan
    // tool result whose paired assistant call was compacted away.
    let conversations = MemoryConversations()
    let runs = MemoryRuns()
    let catalog = ToolCatalog()
    let echoTool = EchoTool(observer: Some(conversations))
    expect(catalog.register(
        ToolDescriptor(
            ModelToolDefinition(
                "echo",
                "echo text",
                objectValue([])
            ),
            Capability(CapabilityKind.WorkspaceRead)
        ),
        echoTool
    ).isOk(), "tool registration")
    let model = MultiTurnModel(turns: 8, inputTokensPerCall: 3000)
    let core = AgentCore(
        model,
        runs,
        ToolPipeline(catalog, MemoryOperations(), MemoryAudit(), FixtureIds()),
        catalog
    )
    let result = core.start(AgentRunRequest(
        RunId("compact-run"),
        SessionId("compact-session"),
        "fixture",
        "go",
        capabilities: CapabilitySet(values: [Capability(CapabilityKind.WorkspaceRead)]),
        budget: ResourceBudget(maxInputTokens: 100000, maxContextMessages: 6)
    ))
    expect(result.isOk(), "compacted run completes")
    expect(
        model.lastMessagesSize <= 6,
        "the final request keeps at most maxContextMessages messages"
    )
    var firstIsOrphanResult = false
    if (!model.observedMessages.isEmpty()) {
        let first = model.observedMessages[0]
        var allResults = first.role == ModelRole.User && !first.blocks.isEmpty()
        for (block in first.blocks where block.kind != ModelBlockKind.ToolResult) {
            allResults = false
        }
        firstIsOrphanResult = allResults
    }
    expect(
        !firstIsOrphanResult,
        "compaction never leaves an orphan tool result at the window start"
    )
}

func queueModeContract(): Unit {
    let immediate = runSteeringContract(RunInterruptMode.Immediate)
    expect(
        immediate.tool.executions == 1 && immediate.model.calls == 2 && immediate.model.toolResultMessages == 1 &&
            immediate.model.toolResultBlocks == 2 && hasEvent(
        immediate.runs.eventLog,
        "tool.execution_skipped"
        ) && hasEvent(
            immediate.runs.eventLog,
            "interaction.injected"
        ),
        "immediate steering skips remaining tools and injects all messages"
    )
    let waiting = runSteeringContract(RunInterruptMode.Wait)
    expect(
        waiting.tool.executions == 2 && waiting.model.calls == 2 && waiting.model.toolResultMessages == 1 &&
            waiting.model.toolResultBlocks == 2 && !hasEvent(
        waiting.runs.eventLog,
        "tool.execution_skipped"
        ) && hasEvent(
            waiting.runs.eventLog,
            "interaction.injected"
        ),
        "wait steering finishes the tool batch before injection"
    )

    let oneAtATime = TestInteractions(steeringMode: QueueDeliveryMode.OneAtATime)
    let oneResult = runSteeringContract(
        RunInterruptMode.Immediate,
        interactions: oneAtATime
    )
    expect(
        oneResult.model.calls == 3,
        "one-at-a-time steering delivers one message per model turn"
    )

    let followAll = TestInteractions(followUpMode: QueueDeliveryMode.All)
    followAll.addFollowUp("follow one")
    followAll.addFollowUp("follow two")
    let allFollowModel = runFollowUpContract(followAll)
    expect(
        allFollowModel.calls == 2,
        "all follow-ups are delivered together after the agent would stop"
    )
    let followOne = TestInteractions(followUpMode: QueueDeliveryMode.OneAtATime)
    followOne.addFollowUp("follow one")
    followOne.addFollowUp("follow two")
    let oneFollowModel = runFollowUpContract(followOne)
    expect(
        oneFollowModel.calls == 3,
        "one-at-a-time follow-ups each receive a model turn"
    )
}

class SteeringContractResult {
    let tool: SteeringTool
    let model: TwoToolModel
    let runs: MemoryRuns

    init(tool: SteeringTool, model: TwoToolModel, runs: MemoryRuns) {
        this.tool = tool
        this.model = model
        this.runs = runs
    }
}
func runFrozenToolSnapshotContract(): Unit {
    let catalog = ToolCatalog()
    let v1 = EchoTool()
    let v2 = EchoTool()
    let toolName = "snapshot.echo"
    let readCapability = Capability(CapabilityKind.WorkspaceRead)
    let schema = objectValue([])
    expect(catalog.register(
        ToolDescriptor(
            ModelToolDefinition(toolName, "frozen implementation v1", schema),
            readCapability,
            implementationVersion: "snapshot-v1",
            implementationFingerprint: "snapshot-fingerprint-v1"
        ),
        v1
    ).isOk(), "register initial snapshot tool implementation")
    let replacement = ToolDescriptor(
        ModelToolDefinition(toolName, "replacement implementation v2", schema),
        readCapability,
        implementationVersion: "snapshot-v2",
        implementationFingerprint: "snapshot-fingerprint-v2"
    )
    let model = CatalogMutationModel(catalog, toolName, replacement, v2)
    let runs = MemoryRuns()
    let core = AgentCore(
        model,
        runs,
        ToolPipeline(catalog, MemoryOperations(), MemoryAudit(), FixtureIds()),
        catalog
    )
    let outcome = core.start(AgentRunRequest(
        RunId("snapshot-core-run"),
        SessionId("snapshot-core-session"),
        "fixture",
        "execute the snapshotted tool",
        capabilities: CapabilitySet(values: [readCapability])
    ))
    expect(
        outcome.isOk() && model.requests.size == 2 &&
            model.requests[0].tools.size == 1 && model.requests[1].tools.size == 1 &&
            model.requests[0].tools[0].description == "frozen implementation v1" &&
            model.requests[1].tools[0].description == "replacement implementation v2" &&
            v1.executions == 1 && v1.persistedResults == 1 && v2.executions == 0,
        "catalog mutation preserves the current call and becomes visible at the next canonical model cut"
    )
}

func incompleteToolSnapshotBlocksRecoveryContract(): Unit {
    let runs = MemoryRuns(failClaimBeforeCommitAt: 1)
    let decisions = InMemoryModelDecisionRuntimePort()
    let model = ResumeAnswerModel()
    let catalog = ToolCatalog()
    let capability = Capability(CapabilityKind.WorkspaceWrite)
    expect(catalog.register(
        ToolDescriptor(
            ModelToolDefinition("write", "write a file", objectValue([])),
            capability,
            implementationVersion: "identity-v1",
            implementationFingerprint: "identity-fingerprint-v1"
        ),
        EchoTool()
    ).isOk(), "register complete implementation before recovery fixture")
    let request = AgentRunRequest(
        RunId("missing-identity-run"), SessionId("missing-identity-session"),
        "fixture", "recover with missing tool identity",
        capabilities: CapabilitySet(values: [capability])
    )
    let completeThreads = resumeThreadRegistry("missing-identity-complete")
    let first = AgentCore(
        model, runs,
        ToolPipeline(catalog, MemoryOperations(), MemoryAudit(), FixtureIds()),
        catalog, threadRuntimes: Some(completeThreads),
        modelDecisionRuntime: Some(decisions)
    ).start(request)
    expect(first.isError() && model.calls == 0 && runs.modelAttempts.size == 1,
        "prepared attempt persists before the injected dispatch failure")

    let brokenThreads = resumeThreadRegistry("missing-identity-broken")
    let runtime = brokenThreads.acquire(
        ThreadId(request.sessionId.value), "workspace:default"
    ).value().getOrThrow()
    let incompleteLane = ModelLane(
        ModelLaneRole.Main,
        "configured", request.model, "agent-core",
        ModelLaneCapabilitiesSnapshot(tools: true),
        request.contextWindow, request.budget.maxRequestOutputTokens,
        request.providerSafetyMargin,
        "conservative-v1", "never", "default",
        ToolSetSnapshot("missing-identity-tools", [ToolSnapshotEntry(
            "write", "write a file", objectValue([]), "identity-v1", [capability]
        )]),
        "system-v1"
    )
    let brokenStart = runtime.startTurn(
        SemanticTurnId("turn-" + request.runId.value), request.runId,
        ItemId("user-" + request.runId.value),
        ThreadItemContent.UserMessage([ThreadMessagePart.Text(request.prompt)]),
        incompleteLane, request.contextSnapshot, createdAtMillis: 1
    )
    expect(brokenStart.isOk(), "install active Run with incomplete durable identity")
    let resumed = AgentCore(
        model, runs,
        ToolPipeline(catalog, MemoryOperations(), MemoryAudit(), FixtureIds()),
        catalog, threadRuntimes: Some(brokenThreads),
        modelDecisionRuntime: Some(decisions)
    ).resume(request)
    expect(resumed.isError() && match (resumed.error()) {
        case Some(error) => error.code == "run.tool_snapshot_identity_missing"
        case None => false
    } && model.calls == 0 && runs.modelAttempts.size == 1,
        "recovery blocks before provider I/O when implementation identity is absent")
}

func runSteeringContract(
    interruptMode: RunInterruptMode,
    interactions!: ?TestInteractions = None
): SteeringContractResult {
    let source = match (interactions) {
        case Some(value) => value
        case None => TestInteractions(steeringMode: QueueDeliveryMode.All)
    }
    source.currentInterruptMode = interruptMode
    let conversations = MemoryConversations()
    let runs = MemoryRuns()
    let catalog = ToolCatalog()
    let tool = SteeringTool(source)
    expect(catalog.register(
        ToolDescriptor(
            ModelToolDefinition("echo", "echo text", objectValue([])),
            Capability(CapabilityKind.WorkspaceRead)
        ),
        tool
    ).isOk(), "steering tool registration")
    let model = TwoToolModel()
    let core = AgentCore(
        model,
        runs,
        ToolPipeline(
            catalog,
            MemoryOperations(),
            MemoryAudit(),
            FixtureIds()
        ),
        catalog
    )
    let outcome = core.start(
        AgentRunRequest(
            RunId("queue-run"),
            SessionId("queue-session"),
            "fixture",
            "start queue contract",
            capabilities: CapabilitySet(values: [Capability(CapabilityKind.WorkspaceRead)]),
            interactions: Some(source)
        )
    )
    expect(outcome.isOk(), "steering contract completes: " + match (outcome) {
        case Result.Err(error) => error.describe()
        case _ => "ok"
    })
    SteeringContractResult(tool, model, runs)
}

func runFollowUpContract(interactions: TestInteractions): TerminalModel {
    let conversations = MemoryConversations()
    let runs = MemoryRuns()
    let catalog = ToolCatalog()
    let model = TerminalModel()
    let core = AgentCore(
        model,
        runs,
        ToolPipeline(
            catalog,
            MemoryOperations(),
            MemoryAudit(),
            FixtureIds()
        ),
        catalog
    )
    let outcome = core.start(
        AgentRunRequest(
            RunId("follow-run"),
            SessionId("follow-session"),
            "fixture",
            "start follow-up contract",
            interactions: Some(interactions)
        )
    )
    expect(outcome.isOk(), "follow-up contract completes")
    model
}

func approvalResumeContract(): Unit {
    let conversations = MemoryConversations()
    let runs = MemoryRuns()
    let operations = MemoryOperations()
    let ids = FixtureIds()
    let catalog = ToolCatalog()
    let tool = EchoTool()
    expect(catalog.register(
        ToolDescriptor(
            ModelToolDefinition(
                "write_preview",
                "side effect fixture",
                objectValue([])
            ),
            Capability(CapabilityKind.WorkspaceWrite),
            sideEffecting: true
        ),
        tool
    ).isOk(), "side-effect tool registration")
    let core = AgentCore(
        TwoStepModel(toolName: "write_preview"),
        runs,
        ToolPipeline(catalog, operations, MemoryAudit(), ids),
        catalog
    )
    let request = AgentRunRequest(
        RunId("approval-run"),
        SessionId("approval-session"),
        "fixture",
        "write hello",
        capabilities: CapabilitySet(values: [Capability(CapabilityKind.WorkspaceWrite)])
    )
    let pending = core.start(request).value().getOrThrow()
    let approval = match (pending) {
        case AgentRunOutcome.AwaitingApproval(_, value) => value
        case _ => throw IllegalStateException("contract failed: side effect must pause")
    }
    expect(tool.executions == 0, "approval pause happens before execution")
    let mismatched = ApprovalRequest(
        approval.operationId,
        approval.callId,
        approval.toolName,
        approval.capability,
        preview: approval.preview,
        sessionId: approval.sessionId,
        argumentHash: approval.argumentHash + "-changed",
        riskFlags: approval.riskFlags,
        review: approval.review,
        metadata: approval.metadata,
        decisionSource: approval.decisionSource
    )
    match (core.decide(request, mismatched, ApprovalDecision.Approve)) {
        case Result.Err(error) => expect(
            error.kind == AgentErrorKind.Conflict && tool.executions == 0,
            "approval argument hash is bound before execution"
        )
        case _ => throw IllegalStateException("mismatched approval binding executed")
    }
    let completed = core.decide(
        request,
        approval,
        ApprovalDecision.Approve
    )
    expect(completed.isOk(), "approved run resumes: " + match (completed.error()) {
        case Some(error) => error.describe()
        case None => "ok"
    })
    expect(match (completed.value().getOrThrow()) {
        case AgentRunOutcome.Completed(snapshot) => snapshot.modelRequests == 2 && snapshot.turns == 2 &&
            snapshot.toolCalls == 1
        case _ => false
    }, "approved run reaches completion with cumulative budgets")
    expect(tool.executions == 1, "approved operation executes exactly once")
    expect(
        eventIndex(runs.eventLog, "approval.approved") >= 0 && eventIndex(
            runs.eventLog,
            "approval.approved"
        ) < eventIndex(runs.eventLog, "tool.execution_completed"),
        "approval decision is journaled before the approved tool settles"
    )
    var previous: Int64 = 0
    for (event in runs.eventLog) {
        expect(event.sequence > previous, "event sequence survives approval resume")
        previous = event.sequence
    }
}

func eventCode(event: AgentEvent): String {
    match (eventProtocolDetail(event).field("code")) {
        case Some(value) => if (value.unifiedKind == ValueKind.Text) { value.text } else { "" }
        case None => ""
    }
}

func eventIndex(events: ArrayList<AgentEvent>, code: String): Int64 {
    for (index in 0..events.size) {
        if (eventCode(events[index]) == code) { return index }
    }
    0 - 1
}
func eventIndexAfter(
    events: ArrayList<AgentEvent>,
    code: String,
    after: Int64
): Int64 {
    for (index in 0..events.size) {
        if (index > after && eventCode(events[index]) == code) { return index }
    }
    0 - 1
}

func stateTransitionIndex(
    events: ArrayList<AgentEvent>,
    from: RunState,
    to: RunState
): Int64 {
    for (index in 0..events.size) {
        match (events[index].payload) {
            case AgentEventPayload.RunStateChanged(actualFrom, actualTo, _) =>
                if (actualFrom == from && actualTo == to) { return index }
            case _ => ()
        }
    }
    0 - 1
}

func stateTransitionIndexAfter(
    events: ArrayList<AgentEvent>,
    from: RunState,
    to: RunState,
    after: Int64
): Int64 {
    for (index in 0..events.size) {
        if (index <= after) { continue }
        match (events[index].payload) {
            case AgentEventPayload.RunStateChanged(actualFrom, actualTo, _) =>
                if (actualFrom == from && actualTo == to) { return index }
            case _ => ()
        }
    }
    0 - 1
}

func eventCount(events: ArrayList<AgentEvent>, code: String): Int64 {
    var count: Int64 = 0
    for (event in events) {
        if (eventCode(event) == code) { count += 1 }
    }
    count
}

func hasEvent(events: ArrayList<AgentEvent>, code: String): Bool {
    eventIndex(events, code) >= 0
}

func eventIndexForAttempt(
    events: ArrayList<AgentEvent>,
    code: String,
    attemptId: ModelAttemptId
): Int64 {
    for (index in 0..events.size) {
        match (events[index].meta.attemptId) {
            case Some(value) => if (value.value == attemptId.value &&
                eventCode(events[index]) == code) {
                return index
            }
            case None => ()
        }
    }
    0 - 1
}

func requestAttemptIndex(
    events: ArrayList<AgentEvent>,
    attemptNo: Int64,
    outcome: ModelRequestOutcome
): Int64 {
    for (index in 0..events.size) {
        match (events[index].payload) {
            case AgentEventPayload.ModelRequestAttemptCompleted(value) =>
                if (value.attempt == attemptNo && value.outcome == outcome) {
                    return index
                }
            case _ => ()
        }
    }
    0 - 1
}

func requestOutcomeCounts(
    events: ArrayList<AgentEvent>
): (Int64, Int64, Int64) {
    var succeeded: Int64 = 0
    var failed: Int64 = 0
    var cancelled: Int64 = 0
    for (event in events) {
        match (event.payload) {
            case AgentEventPayload.ModelRequestAttemptCompleted(value) =>
                match (value.outcome) {
                    case ModelRequestOutcome.Succeeded => succeeded += 1
                    case ModelRequestOutcome.Failed => failed += 1
                    case ModelRequestOutcome.Cancelled => cancelled += 1
                }
            case _ => ()
        }
    }
    (succeeded, failed, cancelled)
}

func expect(condition: Bool, message: String): Unit {
    if (!condition) {
        throw IllegalStateException("contract failed: ${message}")
    }
}

func contractModelReply(
    blocks: Array<ModelBlock>,
    stopReason!: String = "",
    inputTokens!: Int64 = 0,
    outputTokens!: Int64 = 0,
    acceptedOutput!: Bool = true,
    providerId!: String = "contract",
    responseId!: String = "contract-response",
    reasoningTokens!: Int64 = 0,
    cacheReadTokens!: Int64 = 0,
    cacheWriteTokens!: Int64 = 0,
    costMicros!: ?Int64 = None,
    usage!: ?ModelUsage = None,
    structuredOutput!: ?AgentValue = None
): ModelReply {
    var hasTool = false
    var hasRefusal = false
    for (block in blocks) {
        if (block.kind == ModelBlockKind.ToolCall) { hasTool = true }
        if (block.kind == ModelBlockKind.Refusal) { hasRefusal = true }
    }
    ModelReply(
        blocks, stopReason: stopReason, inputTokens: inputTokens,
        outputTokens: outputTokens, acceptedOutput: acceptedOutput,
        providerId: providerId, responseId: responseId,
        reasoningTokens: reasoningTokens, cacheReadTokens: cacheReadTokens,
        cacheWriteTokens: cacheWriteTokens, costMicros: costMicros,
        usage: usage, structuredOutput: structuredOutput,
        terminalEvidence: Some(TerminalEvidence(
            "contract", "message_stop", rawStopReason: stopReason,
            messageTerminalObserved: true, streamEofObserved: true,
            adapterVersion: "agent-core-contract-v1"
        )),
        completionDisposition: if (hasTool) {
            CompletionDisposition.ToolUse
        } else { CompletionDisposition.Complete },
        decisionOutcome: if (hasRefusal) {
            DecisionOutcome.Refusal
        } else if (hasTool) {
            DecisionOutcome.ToolCalls
        } else { DecisionOutcome.Response },
        validationVersion: 1
    )
}

class RecordingModelDecisionPort <: ModelDecisionRuntimePort {
    var attempts: Int64 = 0
    var decisions: Int64 = 0
    var lastPolicy: ?AgentValue = None
    let persisted = ArrayList<ModelDecision>()
    let createdAttempts = ArrayList<DurableModelAttempt>()
    var recoveredDecision: ?ModelDecision = None
    let terminalizedIds = ArrayList<ModelAttemptId>()
    let terminalizedLifecycles = ArrayList<ModelAttemptLifecycle>()
    var projected = false
    private let rejectPersistence: Bool

    init(rejectPersistence!: Bool = false) {
        this.rejectPersistence = rejectPersistence
    }

    public func abandonOpenAttempts(runId: RunId, abandonedAtMillis: Int64): Result<Unit> {
        let _ = runId.value
        let _ = abandonedAtMillis
        Result.Ok(())
    }

    public func createAttempt(attempt: DurableModelAttempt): Result<Unit> {
        attempts += 1
        lastPolicy = Some(attempt.policy)
        createdAttempts.add(attempt)
        Result.Ok(())
    }

    public func terminalizeAttempt(
        attemptId: ModelAttemptId,
        lifecycle: ModelAttemptLifecycle,
        failureKind: String,
        completedAtMillis: Int64
    ): Result<Unit> {
        terminalizedIds.add(attemptId)
        terminalizedLifecycles.add(lifecycle)
        let _ = failureKind
        let _ = completedAtMillis
        Result.Ok(())
    }

    public func persistValidatedDecision(decision: ModelDecision): Result<Unit> {
        if (rejectPersistence) {
            return Result.Err(AgentError(
                AgentErrorKind.RecoveryRequired,
                "fixture.decision_persist_interrupted",
                "fault injection before durable Decision commit"
            ))
        }
        decisions += 1
        persisted.add(decision)
        Result.Ok(())
    }

    public func finalizeUsage(
        decisionId: ModelDecisionId,
        usage: ModelUsage,
        finalizedAtMillis: Int64
    ): Result<Unit> {
        let _ = decisionId.value
        let _ = usage.outputTokens
        let _ = finalizedAtMillis
        Result.Ok(())
    }

    public func uncommittedDecision(runId: RunId): Result<?ModelDecision> {
        let _ = runId.value
        if (projected) {
            return Result.Ok(None)
        }
        match (recoveredDecision) {
            case Some(value) => Result.Ok(Some(value))
            case None => Result.Ok(if (persisted.isEmpty()) {
                None
            } else {
                Some(persisted[persisted.size - 1])
            })
        }
    }


    public func committedToolCallSources(
        runId: RunId
    ): Result<Array<CommittedToolCallSource>> {
        let _ = runId.value
        Result.Ok([])
    }

    public func recordCanonicalProjection(
        decisionId: ModelDecisionId,
        sources: Array<CommittedToolCallSource>
    ): Result<Unit> {
        let _ = decisionId.value
        let _ = sources.size
        projected = true
        Result.Ok(())
    }
}

func isCompleted(status: RunState): Bool {
    match (status) {
        case RunState.Completed => true
        case _ => false
    }
}

class RepeatedCapabilityDeniedModel <: ModelPort {
    var calls: Int64 = 0

    public func execute(
        request: ModelRequest,
        events: ModelEventSink
    ): Result<ModelReply> {
        let _ = request
        calls += 1
        events(ModelEvent.Completed)
        Result.Ok(
            contractModelReply(
                [
                    ModelBlock(
                        ModelBlockKind.ToolCall,
                        callId: "restricted-" + calls.toString(),
                        name: "write",
                        arguments: objectValue([])
                    )
                ]
            )
        )
    }
}

class ResetCapabilityDeniedModel <: ModelPort {
    var calls: Int64 = 0

    public func execute(
        request: ModelRequest,
        events: ModelEventSink
    ): Result<ModelReply> {
        let _ = request
        calls += 1
        events(ModelEvent.Completed)
        if (calls == 5) {
            return Result.Ok(
            contractModelReply(
                    [ModelBlock(ModelBlockKind.Text, text: "done")],
                    stopReason: "end_turn"
                )
            )
        }
        let tool = if (calls == 2) { "echo" } else { "write" }
        Result.Ok(
            contractModelReply(
                [
                    ModelBlock(
                        ModelBlockKind.ToolCall,
                        callId: "reset-" + calls.toString(),
                        name: tool,
                        arguments: objectValue([])
                    )
                ]
            )
        )
    }
}
class CatalogMutationModel <: ModelPort {
    private let catalog: ToolCatalog
    private let toolName: String
    private let replacement: ToolDescriptor
    private let replacementExecutor: ToolExecutor
    var calls: Int64 = 0
    let requests = ArrayList<ModelRequest>()

    init(
        catalog: ToolCatalog,
        toolName: String,
        replacement: ToolDescriptor,
        replacementExecutor: ToolExecutor
    ) {
        this.catalog = catalog
        this.toolName = toolName
        this.replacement = replacement
        this.replacementExecutor = replacementExecutor
    }

    public func execute(
        request: ModelRequest,
        events: ModelEventSink
    ): Result<ModelReply> {
        requests.add(request)
        calls += 1
        events(ModelEvent.Completed)
        if (calls == 1) {
            if (!catalog.unregister(toolName)) {
                return Result.Err(AgentError(
                    AgentErrorKind.Internal,
                    "fixture.snapshot_retire_failed",
                    "could not retire the initial tool registration"
                ))
            }
            match (catalog.register(replacement, replacementExecutor)) {
                case Result.Ok(_) => ()
                case Result.Err(error) => return Result.Err(error)
            }
            return Result.Ok(contractModelReply([ModelBlock(
                ModelBlockKind.ToolCall,
                callId: "snapshot-call",
                name: toolName,
                arguments: objectValue([])
            )]))
        }
        Result.Ok(contractModelReply(
            [ModelBlock(ModelBlockKind.Text, text: "snapshot stable")],
            stopReason: "end_turn"
        ))
    }
}

class TwoStepModel <: ModelPort {
    var calls: Int64 = 0
    let requests = ArrayList<ModelRequest>()
    let toolName: String

    public init(toolName!: String = "echo") {
        this.toolName = toolName
    }

    public func execute(
        request: ModelRequest,
        events: ModelEventSink
    ): Result<ModelReply> {
        requests.add(request)
        calls += 1
        events(ModelEvent.Completed)
        if (calls == 1) {
            Result.Ok(
            contractModelReply(
                    [
                        ModelBlock(
                            ModelBlockKind.ToolCall,
                            callId: "call-1",
                            name: toolName,
                            arguments: objectValue([ValueField("text", textValue("hello"))])
                        )
                    ]
                )
            )
        } else {
            Result.Ok(contractModelReply([ModelBlock(ModelBlockKind.Text, text: "hello")], stopReason: "end_turn"))
        }
    }
}

class RecoveryAwareModel <: ModelPort {
    public func execute(
        request: ModelRequest,
        events: ModelEventSink
    ): Result<ModelReply> {
        events(ModelEvent.Completed)
        for (message in request.messages) {
            for (block in message.blocks where block.kind == ModelBlockKind.ToolResult && block.callId == "call-1") {
                return Result.Ok(contractModelReply(
                    [ModelBlock(ModelBlockKind.Text, text: "recovered")],
                    stopReason: "end_turn"
                ))
            }
        }
        Result.Ok(contractModelReply([
            ModelBlock(
                ModelBlockKind.ToolCall,
                callId: "call-1",
                name: "write_preview",
                arguments: objectValue([ValueField("text", textValue("once"))])
            )
        ]))
    }
}

class BlockingTextModel <: ModelPort {
    private let lock = Mutex()
    private var callbackReturned = false
    private var released = false

    public func execute(
        request: ModelRequest,
        events: ModelEventSink
    ): Result<ModelReply> {
        let _ = request
        events(ModelEvent.TextDelta("live-before-return"))
        lock.lock()
        callbackReturned = true
        lock.unlock()
        while (true) {
            lock.lock()
            let done = released
            lock.unlock()
            if (done) { break }
            sleep(Duration.millisecond)
        }
        events(ModelEvent.Completed)
        Result.Ok(contractModelReply(
            [ModelBlock(ModelBlockKind.Text, text: "canonical-after-live")],
            stopReason: "end_turn", responseId: "live-stream-response"
        ))
    }

    func callbackHasReturned(): Bool {
        lock.lock()
        try { callbackReturned } finally { lock.unlock() }
    }

    func release(): Unit {
        lock.lock()
        try { released = true } finally { lock.unlock() }
    }
}

class LockedEventCollector {
    private let lock = Mutex()
    private let values = ArrayList<AgentEvent>()

    func add(event: AgentEvent): Unit {
        lock.lock()
        try { values.add(event) } finally { lock.unlock() }
    }

    func snapshot(): Array<AgentEvent> {
        lock.lock()
        try { values.toArray() } finally { lock.unlock() }
    }
}

func liveStreamingBeforeProviderReturnContract(): Unit {
    let model = BlockingTextModel()
    let runs = MemoryRuns()
    let catalog = ToolCatalog()
    let threads = InMemoryThreadRuntimeRegistry(
        ContextProjector("live-stream-contract", ConservativeThreadTokenEstimator()),
        { => agentUtcMillis() }
    )
    let core = AgentCore(
        model,
        runs,
        ToolPipeline(catalog, MemoryOperations(), MemoryAudit(), FixtureIds()),
        catalog,
        threadRuntimes: Some(threads)
    )
    let collected = LockedEventCollector()
    let future = spawn {
        core.start(
            AgentRunRequest(
                RunId("live-stream-run"), SessionId("live-stream-session"),
                "fixture", "stream while provider is blocked",
                budget: ResourceBudget(maxWallMillis: 5000, maxIdleMillis: 1000)
            ),
            { event => collected.add(event) }
        )
    }
    var callbackObserved = false
    for (_ in 0..200) {
        if (model.callbackHasReturned()) {
            callbackObserved = true
            break
        }
        sleep(Duration.millisecond)
    }
    let beforeRelease = collected.snapshot()
    var liveIndex: Int64 = -1
    var terminalIndex: Int64 = -1
    for (index in 0..beforeRelease.size) {
        match (beforeRelease[index].payload) {
            case AgentEventPayload.TextDelta(value) => if (value == "live-before-return") {
                liveIndex = index
            }
            case AgentEventPayload.ModelRequestAttemptCompleted(_) => terminalIndex = index
            case _ => ()
        }
    }
    expect(
        callbackObserved && liveIndex >= 0 && terminalIndex < 0,
        "text delta reaches the attempt-scoped live sink before the provider returns"
    )
    model.release()
    let result = future.get()
    let afterRelease = collected.snapshot()
    var liveCount: Int64 = 0
    var completedAttemptIndex: Int64 = -1
    for (index in 0..afterRelease.size) {
        match (afterRelease[index].payload) {
            case AgentEventPayload.TextDelta(value) => if (value == "live-before-return") {
                liveCount += 1
            }
            case AgentEventPayload.ModelRequestAttemptCompleted(_) => completedAttemptIndex = index
            case _ => ()
        }
    }
    expect(
        result.isOk() && liveCount == 1 && completedAttemptIndex > liveIndex,
        "live text is not duplicated when the durable attempt completes"
    )
}

class StalledModel <: ModelPort {
    private let lock = Mutex()
    var cancelled = false

    public func execute(
        request: ModelRequest,
        events: ModelEventSink
    ): Result<ModelReply> {
        let _ = request
        let _ = events
        // Each attempt is an independent stall: reset the cancelled flag so a
        // retried call stalls again until its own idle timeout fires.
        lock.lock()
        try {
            cancelled = false
        } finally {
            lock.unlock()
        }
        while (true) {
            lock.lock()
            let stopped = try {
                cancelled
            } finally {
                lock.unlock()
            }
            if (stopped) {
                return Result.Err(AgentError(
                    AgentErrorKind.Cancelled,
                    "fixture.cancelled",
                    "fixture model cancelled"
                ))
            }
            sleep(Duration.millisecond * 5)
        }
        Result.Err(AgentError(
            AgentErrorKind.Internal,
            "fixture.unreachable",
            "unreachable"
        ))
    }

    public func cancel(requestId: String): Result<Unit> {
        let _ = requestId
        lock.lock()
        try {
            cancelled = true
        } finally {
            lock.unlock()
        }
        Result.Ok(())
    }
}

class SleepEchoTool <: ToolExecutor {
    public func execute(
        context: ToolInvocationContext,
        prepared: PreparedToolInvocation
    ): Result<ToolResult> {
        let call = preparedToolCall(prepared)
        sleep(Duration.millisecond * 200)
        Result.Ok(ToolResult(call.callId, call.arguments))
    }

    public func afterResultPersisted(
        context: ToolInvocationContext,
        result: ToolResult
    ): Result<Unit> {
        let _ = context
        let _ = result
        Result.Ok(())
    }
}


class EchoTool <: ToolExecutor {
    var executions: Int64 = 0
    var persistedResults: Int64 = 0
    var persistedConversationSize: Int64 = 0
    private let observer: ?MemoryConversations

    init(observer!: ?MemoryConversations = None) {
        this.observer = observer
    }

    public func execute(
        context: ToolInvocationContext,
        prepared: PreparedToolInvocation
    ): Result<ToolResult> {
        let call = preparedToolCall(prepared)
        executions += 1
        Result.Ok(
            ToolResult(
                call.callId,
                call.arguments
            )
        )
    }

    public func afterResultPersisted(
        context: ToolInvocationContext,
        result: ToolResult
    ): Result<Unit> {
        let _ = context
        let _ = result
        persistedResults += 1
        match (observer) {
            case Some(value) => persistedConversationSize = value.messages.size
            case None => ()
        }
        Result.Ok(())
    }
}

class ContractModifyToolHook <: CoreToolHookRuntime {
    private let replacement: AgentValue
    var beforeCalls: Int64 = 0
    var afterCalls: Int64 = 0
    var afterArguments = ""

    init(replacement: AgentValue) {
        this.replacement = replacement
    }

    public func beforeTool(
        context: ToolInvocationContext,
        committed: CommittedToolCallRef,
        arguments: AgentValue
    ): CoreToolHookDecision {
        let _ = context
        let _ = committed
        let _ = arguments
        beforeCalls += 1
        CoreToolHookDecision.Modify(replacement)
    }

    public func afterTool(
        context: ToolInvocationContext,
        committed: CommittedToolCallRef,
        event: CoreToolHookPostEvent
    ): Unit {
        let _ = context
        let _ = committed
        afterCalls += 1
        afterArguments = canonicalAgentValue(event.arguments)
    }
}

class ModifiedArgumentsApprovalTool <: ToolExecutor {
    var executions: Int64 = 0
    var executedArguments = ""

    public func execute(
        context: ToolInvocationContext,
        prepared: PreparedToolInvocation
    ): Result<ToolResult> {
        let _ = context
        let call = preparedToolCall(prepared)
        executions += 1
        executedArguments = canonicalAgentValue(call.arguments)
        Result.Ok(ToolResult(call.callId, call.arguments))
    }
}

class ToolContextProbe <: ToolExecutor {
    private let expectedRoot: String
    private let lock = Mutex()
    private let registrations = ArrayList<CancellationRegistration>()
    private var invocations: Int64 = 0
    private var cancelledInvocations: Int64 = 0
    private let invokedCallIds = ArrayList<String>()
    private var valid = true

    init(expectedRoot: String) {
        this.expectedRoot = expectedRoot
    }

    public func execute(
        context: ToolInvocationContext,
        prepared: PreparedToolInvocation
    ): Result<ToolResult> {
        let call = preparedToolCall(prepared)
        lock.lock()
        try {
            invocations += 1
            invokedCallIds.add(call.callId)
                context.cwd == expectedRoot + "/src" &&
                context.environment.value("CONTEXT_VISIBLE") == Some("explicit") &&
                context.services.contains(ToolServiceKind.Custom, name: "context-probe") &&
                !context.cancellation.isCancelled()
            registrations.add(context.cancellation.onCancel({_ => markCancelled()}))
        } finally {
            lock.unlock()
        }
        Result.Ok(ToolResult(call.callId, call.arguments))
    }

    func invocationCount(): Int64 {
        lock.lock()
        try { invocations } finally { lock.unlock() }
    }
    func invocationIds(): Array<String> {
        lock.lock()
        try { invokedCallIds.toArray() } finally { lock.unlock() }
    }

    func cancelledInvocationCount(): Int64 {
        lock.lock()
        try { cancelledInvocations } finally { lock.unlock() }
    }

    func metadataMatches(): Bool {
        lock.lock()
        try { valid } finally { lock.unlock() }
    }

    private func markCancelled(): Unit {
        lock.lock()
        try { cancelledInvocations += 1 } finally { lock.unlock() }
    }
}

class DecisionBoundTool <: ToolExecutor {
    private let runs: MemoryRuns
    var executions: Int64 = 0
    var decisionDurableAtExecution = false

    init(runs: MemoryRuns) {
        this.runs = runs
    }

    public func execute(
        context: ToolInvocationContext,
        prepared: PreparedToolInvocation
    ): Result<ToolResult> {
        let call = preparedToolCall(prepared)
        let _ = context
        executions += 1
        decisionDurableAtExecution = runs.savedDecision.isSome()
        Result.Ok(ToolResult(call.callId, call.arguments, isError: true))
    }
}

class TestInteractions <: AgentInteractionSource {
    let steering = ArrayList<AgentQueuedInput>()
    let followUps = ArrayList<AgentQueuedInput>()
    var steeringMode: QueueDeliveryMode
    var followUpMode: QueueDeliveryMode
    var currentInterruptMode = RunInterruptMode.Immediate

    init(
        steeringMode!: QueueDeliveryMode = QueueDeliveryMode.OneAtATime,
        followUpMode!: QueueDeliveryMode = QueueDeliveryMode.OneAtATime
    ) {
        this.steeringMode = steeringMode
        this.followUpMode = followUpMode
    }

    func addSteering(value: String): Unit {
        steering.add(AgentQueuedInput(value))
    }

    func addFollowUp(value: String): Unit {
        followUps.add(AgentQueuedInput(value))
    }

    public func takeSteering(): Array<AgentQueuedInput> {
        take(steering, steeringMode)
    }

    public func hasSteering(): Bool {
        !steering.isEmpty()
    }

    public func takeFollowUps(): Array<AgentQueuedInput> {
        take(followUps, followUpMode)
    }

    public func interruptMode(): RunInterruptMode {
        currentInterruptMode
    }

    private func take(
        source: ArrayList<AgentQueuedInput>,
        mode: QueueDeliveryMode
    ): Array<AgentQueuedInput> {
        if (source.isEmpty()) {
            return []
        }
        match (mode) {
            case QueueDeliveryMode.OneAtATime =>
                let first = source[0]
                source.remove(at: 0)
                [first]
            case QueueDeliveryMode.All =>
                let values = source.toArray()
                source.clear()
                values
        }
    }
}

class SteeringTool <: ToolExecutor {
    private let interactions: TestInteractions
    var executions: Int64 = 0

    init(interactions: TestInteractions) {
        this.interactions = interactions
    }

    public func execute(
        context: ToolInvocationContext,
        prepared: PreparedToolInvocation
    ): Result<ToolResult> {
        let call = preparedToolCall(prepared)
        let _ = context
        executions += 1
        if (executions == 1) {
            interactions.addSteering("steer one")
            interactions.addSteering("steer two")
        }
        Result.Ok(ToolResult(call.callId, call.arguments))
    }
}

class ToolWaveProbe {
    private let lock = Mutex()
    private var active: Int64 = 0
    var maxActive: Int64 = 0
    var waveAFinished = false
    var waveBStartedBeforeAFinished = false

    func entered(name: String): Unit {
        lock.lock()
        try {
            if (name == "wave_b" && !waveAFinished) {
                waveBStartedBeforeAFinished = true
            }
            active += 1
            maxActive = max(maxActive, active)
        } finally {
            lock.unlock()
        }
    }

    func left(name: String): Unit {
        lock.lock()
        try {
            if (name == "wave_a") {
                waveAFinished = true
            }
            active -= 1
        } finally {
            lock.unlock()
        }
    }
}

class WaveTool <: ToolExecutor {
    private let name: String
    private let delayMillis: Int64
    private let probe: ToolWaveProbe

    init(name: String, delayMillis: Int64, probe: ToolWaveProbe) {
        this.name = name
        this.delayMillis = delayMillis
        this.probe = probe
    }

    public func execute(
        context: ToolInvocationContext,
        prepared: PreparedToolInvocation
    ): Result<ToolResult> {
        let call = preparedToolCall(prepared)
        let _ = context
        probe.entered(name)
        sleep(Duration.millisecond * delayMillis)
        probe.left(name)
        Result.Ok(ToolResult(call.callId, objectValue([
            ValueField("tool", textValue(name))
        ])))
    }
}

class ParallelBatchModel <: ModelPort {
    var calls: Int64 = 0
    var observedStableResultOrder = false

    public func execute(
        request: ModelRequest,
        events: ModelEventSink
    ): Result<ModelReply> {
        calls += 1
        events(ModelEvent.Completed)
        if (calls == 1) {
            return Result.Ok(contractModelReply([
                ModelBlock(
                    ModelBlockKind.ToolCall,
                    callId: "wave-call-a",
                    name: "wave_a",
                    arguments: objectValue([])
                ),
                ModelBlock(
                    ModelBlockKind.ToolCall,
                    callId: "wave-call-b",
                    name: "wave_b",
                    arguments: objectValue([])
                ),
                ModelBlock(
                    ModelBlockKind.ToolCall,
                    callId: "wave-call-c",
                    name: "wave_c",
                    arguments: objectValue([])
                )
            ]))
        }
        let ids = modelRequestToolResultIds(request)
        observedStableResultOrder = ids.size == 3 && ids[0] == "wave-call-a" &&
            ids[1] == "wave-call-b" && ids[2] == "wave-call-c"
            Result.Ok(contractModelReply(
            [ModelBlock(ModelBlockKind.Text, text: "parallel done")],
            stopReason: "end_turn"
        ))
    }
}

class OrderedConflictProbe {
    private let lock = Mutex()
    private var bFinished = false
    private var violation = false

    func entered(name: String): Unit {
        lock.lock()
        try {
            if (name == "ordered_c" && !bFinished) {
                violation = true
            }
        } finally { lock.unlock() }
    }

    func left(name: String): Unit {
        lock.lock()
        try {
            if (name == "ordered_b") { bFinished = true }
        } finally { lock.unlock() }
    }

    func cStartedBeforeBFinished(): Bool {
        lock.lock()
        try { violation } finally { lock.unlock() }
    }
}

class OrderedConflictTool <: ToolExecutor {
    private let name: String
    private let delayMillis: Int64
    private let probe: OrderedConflictProbe

    init(name: String, delayMillis: Int64, probe: OrderedConflictProbe) {
        this.name = name
        this.delayMillis = delayMillis
        this.probe = probe
    }

    public func execute(
        context: ToolInvocationContext,
        prepared: PreparedToolInvocation
    ): Result<ToolResult> {
        let call = preparedToolCall(prepared)
        let _ = context
        probe.entered(name)
        sleep(Duration.millisecond * delayMillis)
        probe.left(name)
        Result.Ok(ToolResult(call.callId, objectValue([
            ValueField("tool", textValue(name))
        ])))
    }
}

class OrderedConflictBatchModel <: ModelPort {
    var calls: Int64 = 0
    var observedStableResultOrder = false

    public func execute(
        request: ModelRequest,
        events: ModelEventSink
    ): Result<ModelReply> {
        calls += 1
        events(ModelEvent.Completed)
        if (calls == 1) {
            return Result.Ok(contractModelReply([
                ModelBlock(
                    ModelBlockKind.ToolCall,
                    callId: "ordered-call-a",
                    name: "ordered_a",
                    arguments: objectValue([])
                ),
                ModelBlock(
                    ModelBlockKind.ToolCall,
                    callId: "ordered-call-b",
                    name: "ordered_b",
                    arguments: objectValue([])
                ),
                ModelBlock(
                    ModelBlockKind.ToolCall,
                    callId: "ordered-call-c",
                    name: "ordered_c",
                    arguments: objectValue([])
                )
            ]))
        }
        let ids = modelRequestToolResultIds(request)
        observedStableResultOrder = ids.size == 3 &&
            ids[0] == "ordered-call-a" && ids[1] == "ordered-call-b" &&
            ids[2] == "ordered-call-c"
        Result.Ok(contractModelReply(
            [ModelBlock(ModelBlockKind.Text, text: "ordered done")],
            stopReason: "end_turn"
        ))
    }
}

class DelayedHandoffTool <: ToolExecutor {
    private let delayMillis: Int64
    let executions = AtomicInt64(0)

    init(delayMillis: Int64) { this.delayMillis = delayMillis }

    public func execute(
        context: ToolInvocationContext,
        prepared: PreparedToolInvocation
    ): Result<ToolResult> {
        let call = preparedToolCall(prepared)
        let _ = context
        let _ = executions.fetchAdd(1)
        sleep(Duration.millisecond * delayMillis)
        Result.Ok(ToolResult(call.callId, call.arguments))
    }
}

class HandoffFailureBatchModel <: ModelPort {
    public func execute(
        request: ModelRequest,
        events: ModelEventSink
    ): Result<ModelReply> {
        let _ = request
        events(ModelEvent.Completed)
        Result.Ok(contractModelReply([
            ModelBlock(
                ModelBlockKind.ToolCall,
                callId: "handoff-call-a",
                name: "handoff_a",
                arguments: objectValue([])
            ),
            ModelBlock(
                ModelBlockKind.ToolCall,
                callId: "handoff-call-b",
                name: "handoff_b",
                arguments: objectValue([])
            )
        ]))
    }
}

class FailingSecondExecutionRuntime <: OperationRuntimePort {
    private let delegate = InMemoryOperationRuntimePort()
    let markExecutingCalls = AtomicInt64(0)
    let handoffCalls = AtomicInt64(0)
    private var failingOperationId: ?OperationId = None

    public func prepare(
        operationId: OperationId,
        runId: RunId,
        toolCall: CommittedToolCallRef,
        plan: NormalizedOperationPlan
    ): Result<Unit> {
        if (toolCall.block.callId == "handoff-call-b") {
            failingOperationId = Some(operationId)
        }
        delegate.prepare(operationId, runId, toolCall, plan)
    }
    public func prepareTrustedControlOperation(
        operationId: OperationId,
        runId: RunId,
        toolCallItemId: ItemId,
        plan: NormalizedOperationPlan
    ): Result<Unit> {
        delegate.prepareTrustedControlOperation(operationId, runId, toolCallItemId, plan)
    }

    public func prepareDerivedInvocation(operation: OperationId, parent: OperationId, run: RunId,
        source: OperationRootSource, key: String, call: ToolCall, plan: NormalizedOperationPlan): Result<OperationId> {
        delegate.prepareDerivedInvocation(operation, parent, run, source, key, call, plan)
    }
    public func prepareDerivedOperation(
        operationId: OperationId,
        parentOperationId: OperationId,
        runId: RunId,
        rootToolCall: CommittedToolCallRef,
        requestKey: String,
        plan: NormalizedOperationPlan
    ): Result<OperationId> {
        delegate.prepareDerivedOperation(
            operationId, parentOperationId, runId, rootToolCall, requestKey, plan
        )
    }

    public func waitForApproval(
        operationId: OperationId,
        runId: RunId
    ): Result<Unit> {
        delegate.waitForApproval(operationId, runId)
    }

    public func recordApproval(
        approvalId: String,
        operationId: OperationId,
        runId: RunId,
        reviewedPlan: NormalizedOperationPlan,
        capabilityCeiling: CapabilitySet,
        approved: Bool,
        source: String,
        expiresAtMillis: ?Int64
    ): Result<Unit> {
        delegate.recordApproval(
            approvalId, operationId, runId, reviewedPlan, capabilityCeiling,
            approved, source, expiresAtMillis
        )
    }

    public func markExecuting(
        operationId: OperationId,
        runId: RunId,
        executionPlan: NormalizedOperationPlan,
        nowMillis: Int64,
        approvalRequired: Bool
    ): Result<Unit> {
        let _ = markExecutingCalls.fetchAdd(1)
        if (failingOperationId.isSome() &&
            failingOperationId.getOrThrow().value == operationId.value) {
            return Result.Err(AgentError(
                AgentErrorKind.Internal,
                "fixture.execution_handoff_failed",
                "injected execution handoff failure"
            ))
        }
        delegate.markExecuting(
            operationId, runId, executionPlan, nowMillis, approvalRequired
        )
    }

    public func markExecutionHandoff(
        operationId: OperationId,
        runId: RunId,
        threadId: ThreadId,
        observedAtMillis: Int64
    ): Result<Unit> {
        let _ = handoffCalls.fetchAdd(1)
        delegate.markExecutionHandoff(
            operationId, runId, threadId, observedAtMillis
        )
    }

    public func loadPlan(
        operationId: OperationId,
        runId: RunId
    ): Result<NormalizedOperationPlan> {
        delegate.loadPlan(operationId, runId)
    }
    public func loadCall(
        operationId: OperationId,
        runId: RunId
    ): Result<ToolCall> {
        delegate.loadCall(operationId, runId)
    }
    public func loadCommittedToolResult(
        operationId: OperationId,
        runId: RunId
    ): Result<?ToolResult> {
        delegate.loadCommittedToolResult(operationId, runId)
    }
}

class FatalWaveTool <: ToolExecutor {
    let executions = AtomicInt64(0)
    public func execute(
        context: ToolInvocationContext,
        prepared: PreparedToolInvocation
    ): Result<ToolResult> {
        let _ = context
        let _ = prepared
        let _ = executions.fetchAdd(1)
        Result.Err(AgentError(
            AgentErrorKind.Internal,
            "fixture.wave_fatal",
            "injected fatal tool failure"
        ))
    }
}

class PartialFailureBatchModel <: ModelPort {
    public func execute(
        request: ModelRequest,
        events: ModelEventSink
    ): Result<ModelReply> {
        let _ = request
        events(ModelEvent.Completed)
        Result.Ok(contractModelReply([
            ModelBlock(
                ModelBlockKind.ToolCall,
                callId: "partial-call-fatal",
                name: "wave_fatal",
                arguments: objectValue([])
            ),
            ModelBlock(
                ModelBlockKind.ToolCall,
                callId: "partial-call-success",
                name: "wave_success",
                arguments: objectValue([])
            )
        ]))
    }
}

class ApprovalBatchModel <: ModelPort {
    var calls: Int64 = 0
    var observedStableResultOrder = false

    public func execute(
        request: ModelRequest,
        events: ModelEventSink
    ): Result<ModelReply> {
        calls += 1
        events(ModelEvent.Completed)
        if (calls == 1) {
            return Result.Ok(contractModelReply([
                ModelBlock(
                    ModelBlockKind.ToolCall,
                    callId: "approval-call-a",
                    name: "batch_safe",
                    arguments: objectValue([])
                ),
                ModelBlock(
                    ModelBlockKind.ToolCall,
                    callId: "approval-call-b",
                    name: "batch_write",
                    arguments: objectValue([])
                ),
                ModelBlock(
                    ModelBlockKind.ToolCall,
                    callId: "approval-call-c",
                    name: "batch_safe",
                    arguments: objectValue([])
                )
            ]))
        }
        let ids = modelRequestToolResultIds(request)
        observedStableResultOrder = ids.size == 3 && ids[0] == "approval-call-a" &&
            ids[1] == "approval-call-b" && ids[2] == "approval-call-c"
            Result.Ok(contractModelReply(
            [ModelBlock(ModelBlockKind.Text, text: "approval batch done")],
            stopReason: "end_turn"
        ))
    }
}

class BlockingApprovalBatchModel <: ModelPort {
    private let lock = Mutex()
    private var calls: Int64 = 0
    private var resumed = false
    private var cancelled = false

    public func execute(
        request: ModelRequest,
        events: ModelEventSink
    ): Result<ModelReply> {
        let call = nextCall()
        if (call == 1) {
            events(ModelEvent.Completed)
            return Result.Ok(contractModelReply([
                ModelBlock(
                    ModelBlockKind.ToolCall,
                    callId: "approval-call-a",
                    name: "batch_safe",
                    arguments: objectValue([])
                ),
                ModelBlock(
                    ModelBlockKind.ToolCall,
                    callId: "approval-call-b",
                    name: "batch_write",
                    arguments: objectValue([])
                ),
                ModelBlock(
                    ModelBlockKind.ToolCall,
                    callId: "approval-call-c",
                    name: "batch_safe",
                    arguments: objectValue([])
                )
            ]))
        }
        let _ = request
        lock.lock()
        try { resumed = true } finally { lock.unlock() }
        while (!wasCancelled()) {
            sleep(Duration.millisecond * 5)
        }
        Result.Err(AgentError(
            AgentErrorKind.Cancelled,
            "fixture.context_cancelled",
            "context cancellation fixture stopped"
        ))
    }

    public func cancel(requestId: String): Result<Unit> {
        let _ = requestId
        lock.lock()
        try { cancelled = true } finally { lock.unlock() }
        Result.Ok(())
    }

    func resumeModelStarted(): Bool {
        lock.lock()
        try { resumed } finally { lock.unlock() }
    }
    func callCount(): Int64 {
        lock.lock()
        try { calls } finally { lock.unlock() }
    }

    private func nextCall(): Int64 {
        lock.lock()
        try {
            calls += 1
            calls
        } finally {
            lock.unlock()
        }
    }

    private func wasCancelled(): Bool {
        lock.lock()
        try { cancelled } finally { lock.unlock() }
    }
}

func modelRequestToolResultIds(request: ModelRequest): Array<String> {
    let ids = ArrayList<String>()
    for (message in request.messages) {
        for (block in message.blocks where block.kind == ModelBlockKind.ToolResult) {
            ids.add(block.callId)
        }
    }
    ids.toArray()
}

class TwoToolModel <: ModelPort {
    var calls: Int64 = 0
    var toolResultMessages: Int64 = 0
    var toolResultBlocks: Int64 = 0

    public func execute(
        request: ModelRequest,
        events: ModelEventSink
    ): Result<ModelReply> {
        calls += 1
        if (calls > 1) {
            for (message in request.messages) {
                var count: Int64 = 0
                for (block in message.blocks where block.kind == ModelBlockKind.ToolResult) {
                    count += 1
                }
                if (count > 0) {
                    toolResultMessages += 1
                    toolResultBlocks += count
                }
            }
        }
        events(ModelEvent.Completed)
        if (calls == 1) {
            Result.Ok(
            contractModelReply(
                    [
                        ModelBlock(
                            ModelBlockKind.ToolCall,
                            callId: "queue-call-1",
                            name: "echo",
                            arguments: objectValue([])
                        ),
                        ModelBlock(
                            ModelBlockKind.ToolCall,
                            callId: "queue-call-2",
                            name: "echo",
                            arguments: objectValue([])
                        )
                    ]
                )
            )
        } else {
            Result.Ok(contractModelReply([ModelBlock(ModelBlockKind.Text, text: "queue handled")], stopReason: "end_turn"))
        }
    }
}

class TerminalModel <: ModelPort {
    var calls: Int64 = 0

    public func execute(
        request: ModelRequest,
        events: ModelEventSink
    ): Result<ModelReply> {
        let _ = request
        calls += 1
        events(ModelEvent.Completed)
        Result.Ok(contractModelReply([ModelBlock(ModelBlockKind.Text, text: "done")], stopReason: "end_turn"))
    }
}

class SkillObservingModel <: ModelPort {
    var system: String = ""

    public func execute(
        request: ModelRequest,
        events: ModelEventSink
    ): Result<ModelReply> {
        system = request.system
        events(ModelEvent.Completed)
            Result.Ok(contractModelReply(
            [ModelBlock(ModelBlockKind.Text, text: "reviewed")],
            stopReason: "end_turn"
        ))
    }
}

class DetailedUsageModel <: ModelPort {
    var observedServiceTier: String = ""
    var calls: Int64 = 0

    public func execute(
        request: ModelRequest,
        events: ModelEventSink
    ): Result<ModelReply> {
        calls += 1
        observedServiceTier = request.serviceTier
        events(ModelEvent.Completed)
            Result.Ok(contractModelReply(
            [ModelBlock(ModelBlockKind.Text, text: "accounted")],
            stopReason: "end_turn",
            usage: Some(ModelUsage(
                inputTokens: 100,
                outputTokens: 20,
                reasoningTokens: 5,
                cacheReadTokens: 30,
                cacheWriteTokens: 10
            ))
        ))
    }
}

class FailedUsageOverLimitModel <: ModelPort {
    var calls: Int64 = 0

    public func execute(
        request: ModelRequest,
        events: ModelEventSink
    ): Result<ModelReply> {
        let _ = request
        let _ = events
        calls += 1
        Result.Err(AgentError(
            AgentErrorKind.Protocol,
            "fixture.failed_usage",
            "provider rejected a request after consuming output tokens",
            retryable: true,
            fields: [
                ErrorField("usage_input_tokens", "10"),
                ErrorField("usage_output_tokens", "101"),
                ErrorField("usage_reasoning_tokens", "50"),
                ErrorField("usage_cache_read_tokens", "2"),
                ErrorField("usage_cache_write_tokens", "1")
            ]
        ))
    }
}

class TimeoutUsageModel <: ModelPort {
    var calls: Int64 = 0

    public func execute(
        request: ModelRequest,
        events: ModelEventSink
    ): Result<ModelReply> {
        let _ = request
        let _ = events
        calls += 1
        Result.Err(AgentError(
            AgentErrorKind.Timeout,
            "fixture.billed_timeout",
            "provider timed out after reporting billable usage",
            fields: [
                ErrorField("usage_input_tokens", "12"),
                ErrorField("usage_output_tokens", "5"),
                ErrorField("usage_reasoning_tokens", "2"),
                ErrorField("usage_cache_read_tokens", "3"),
                ErrorField("usage_cache_write_tokens", "1")
            ]
        ))
    }
}

class LateSettlementModel <: ModelPort {
    private let lock = Mutex()
    private var cancelled = false
    private var completed = false
    private var initialUsagePublished = false
    private var completionReleased = false

    public func execute(
        request: ModelRequest,
        events: ModelEventSink
    ): Result<ModelReply> {
        let _ = request
        events(ModelEvent.UsageUpdated(10, 2))
        lock.lock()
        try { initialUsagePublished = true } finally { lock.unlock() }
        sleep(Duration.millisecond * 500)
        while (true) {
            lock.lock()
            let released = completionReleased
            lock.unlock()
            if (released) { break }
            sleep(Duration.millisecond)
        }
        events(ModelEvent.UsageUpdated(40, 8))
        lock.lock()
        try { completed = true } finally { lock.unlock() }
        Result.Ok(contractModelReply(
            [ModelBlock(ModelBlockKind.Text, text: "late completion")],
            stopReason: "end_turn",
            usage: Some(ModelUsage(
                inputTokens: 40,
                outputTokens: 8,
                reasoningTokens: 3,
                cacheReadTokens: 4,
                cacheWriteTokens: 5
            )),
            responseId: "late-settlement-response"
        ))
    }

    public func cancel(requestId: String): Result<Unit> {
        let _ = requestId
        lock.lock()
        try { cancelled = true } finally { lock.unlock() }
        let deadline = MonoTime.now() + Duration.millisecond * 2000
        while (true) {
            lock.lock()
            let published = initialUsagePublished
            lock.unlock()
            if (published) { break }
            if (MonoTime.now() >= deadline) {
                throw IllegalStateException("late fixture did not publish initial usage")
            }
            sleep(Duration.millisecond)
        }
        Result.Ok(())
    }

    func releaseCompletion(): Unit {
        lock.lock()
        try { completionReleased = true } finally { lock.unlock() }
    }

    func wasCancelled(): Bool {
        lock.lock()
        try { cancelled } finally { lock.unlock() }
    }

    func hasCompleted(): Bool {
        lock.lock()
        try { completed } finally { lock.unlock() }
    }
}

class ZeroUsageFailureThenPricedSuccessModel <: ModelPort {
    var calls: Int64 = 0

    public func execute(
        request: ModelRequest,
        events: ModelEventSink
    ): Result<ModelReply> {
        let _ = request
        calls += 1
        if (calls == 1) {
            let _ = events
            return Result.Err(AgentError(
                AgentErrorKind.Transport,
                "fixture.zero_usage_failure",
                "provider failed before reporting usage",
                retryable: true
            ))
        }
        events(ModelEvent.Completed)
        Result.Ok(contractModelReply(
            [ModelBlock(ModelBlockKind.Text, text: "priced retry")],
            stopReason: "end_turn",
            usage: Some(ModelUsage(inputTokens: 10, outputTokens: 5)),
            responseId: "priced-retry-response"
        ))
    }
}

class MemoryConversations {
    let messages = ArrayList<ModelMessage>()
}
class MemoryRuns <: RunRepository {
    let snapshots = ArrayList<RunSnapshot>()
    let eventLog = ArrayList<AgentEvent>()
    let modelAttempts = ArrayList<DurableModelAttempt>()
    let failStreamTelemetry: Bool
    var failClaimBeforeCommitAt: Int64
    var failClaimAfterCommitAt: Int64
    var claims: Int64 = 0
    var savedContinuation: ?RunContinuation = None
    var savedDecision: ?ApprovalDecisionReceipt = None
    let savedDecisions = ArrayList<ApprovalDecisionReceipt>()
    private let initialSaveLock = Mutex()
    private let snapshotEventLock = Mutex()
    private let blockInitialSave: Bool
    private let retainHistoricalAttempts: Bool
    private var initialSaveEntered: Bool = false
    private var initialSaveReleased: Bool = false
    private var lastEventSequence: Int64 = 0

    public init(
        failStreamTelemetry!: Bool = false,
        failClaimBeforeCommitAt!: Int64 = 0,
        failClaimAfterCommitAt!: Int64 = 0,
        blockInitialSave!: Bool = false,
        retainHistoricalAttempts!: Bool = true
    ) {
        this.failStreamTelemetry = failStreamTelemetry
        this.failClaimBeforeCommitAt = failClaimBeforeCommitAt
        this.failClaimAfterCommitAt = failClaimAfterCommitAt
        this.blockInitialSave = blockInitialSave
        this.retainHistoricalAttempts = retainHistoricalAttempts
    }

    public func save(snapshot: RunSnapshot): Result<Unit> {
        if (blockInitialSave && snapshots.isEmpty()) {
            initialSaveLock.lock()
            initialSaveEntered = true
            initialSaveLock.unlock()
            while (true) {
                initialSaveLock.lock()
                let released = initialSaveReleased
                initialSaveLock.unlock()
                if (released) { break }
                sleep(Duration.millisecond)
            }
        }
        snapshotEventLock.lock()
        try {
            if (!retainHistoricalAttempts) { snapshots.clear() }
            snapshots.add(snapshot)
            Result.Ok(())
        } finally { snapshotEventLock.unlock() }
    }

    public func initialSaveStarted(): Bool {
        initialSaveLock.lock()
        try { initialSaveEntered } finally { initialSaveLock.unlock() }
    }

    public func releaseInitialSave(): Unit {
        initialSaveLock.lock()
        try { initialSaveReleased = true } finally { initialSaveLock.unlock() }
    }

    public func find(runId: RunId): Result<RunSnapshot> {
        snapshotEventLock.lock()
        try {
            if (snapshots.isEmpty()) {
                Result.Err(missing("run"))
            } else {
                Result.Ok(snapshots[snapshots.size - 1])
            }
        } finally { snapshotEventLock.unlock() }
    }

    public func events(runId: RunId, after: Int64): Result<EventPage> {
        snapshotEventLock.lock()
        try {
            Result.Ok(EventPage(eventLog.toArray(), lastEventSequence + 1))
        } finally { snapshotEventLock.unlock() }
    }

    public func append(event: AgentEvent): Result<Unit> {
        snapshotEventLock.lock()
        try {
        if (failStreamTelemetry && event.meta.attemptId.isSome() && match (event.payload) {
            case AgentEventPayload.TextDelta(_) | AgentEventPayload.ReasoningDelta(_) => true
            case AgentEventPayload.Extension(_, detail) => match (detail.field("code")) {
                case Some(value) => value.unifiedKind == ValueKind.Text &&
                    value.text == "model.tool_arguments"
                case None => false
            }
            case _ => false
        }) {
            return Result.Err(AgentError(
                AgentErrorKind.Internal,
                "fixture.telemetry_persistence_failed",
                "fixture rejects provisional stream telemetry"
            ))
        }
        if (event.sequence != lastEventSequence + 1) {
            return Result.Err(
                AgentError(
                    AgentErrorKind.Conflict,
                    "fixture.event_sequence",
                    "event sequence must increase"
                )
            )
        }
        lastEventSequence = event.sequence
        if (retainHistoricalAttempts || eventCode(event).startsWith("budget.")) {
            eventLog.add(event)
        }
        Result.Ok(())
        } finally { snapshotEventLock.unlock() }
    }

    public func saveContinuation(value: RunContinuation): Result<Unit> {
        savedContinuation = Some(if (value.isSealed()) { value } else { sealRunContinuation(value) })
        Result.Ok(())
    }

    public func continuation(runId: RunId): Result<RunContinuation> {
        match (savedContinuation) {
            case Some(value) => if (value.runId.value == runId.value) {
                Result.Ok(value)
            } else {
                Result.Err(missing("continuation"))
            }
            case None => Result.Err(AgentError(
                AgentErrorKind.RecoveryRequired,
                "run.continuation_recovery_required",
                "pending approval continuation is missing"
            ))
        }
    }

    public func pendingContinuation(sessionId: SessionId): Result<?RunContinuation> {
        if (snapshots.isEmpty() || snapshots[snapshots.size - 1].status != RunState.WaitingApproval ||
            snapshots[snapshots.size - 1].sessionId.value != sessionId.value) {
            return Result.Ok(None)
        }
        match (continuation(snapshots[snapshots.size - 1].runId)) {
            case Result.Ok(value) => Result.Ok(Some(value))
            case Result.Err(error) => Result.Err(error)
        }
    }

    public func pendingRecoveryContinuation(
        sessionId: SessionId
    ): Result<?RunContinuation> {
        match (savedContinuation) {
            case Some(value) => if (value.modelCheckpoint().isSome()) {
                Result.Ok(Some(value))
            } else { Result.Ok(None) }
            case None => Result.Ok(None)
        }
    }

    public func prepareModelAttempt(
        attempt: DurableModelAttempt,
        event: AgentEvent,
        continuation: RunContinuation
    ): Result<Unit> {
        for (existing in modelAttempts where existing.id.value == attempt.id.value) {
            if (existing.semanticRequestDigest == attempt.semanticRequestDigest &&
                existing.wirePolicyDigest == attempt.wirePolicyDigest &&
                eventLogContainsExact(event)) {
                savedContinuation = Some(continuation)
                return Result.Ok(())
            }
            return Result.Err(AgentError(
                AgentErrorKind.Conflict,
                "fixture.model_attempt_conflict",
                "prepared model Attempt identity drift"
            ))
        }
        match (append(event)) {
            case Result.Ok(_) => ()
            case Result.Err(error) => return Result.Err(error)
        }
        if (!retainHistoricalAttempts) {
            modelAttempts.clear()
        }
        modelAttempts.add(attempt)
        savedContinuation = Some(continuation)
        Result.Ok(())
    }

    public func prepareRestartModelAttempt(
        parent: DurableModelAttempt,
        attempt: DurableModelAttempt,
        policyEvent: AgentEvent,
        duplicateEvent: AgentEvent,
        continuation: RunContinuation
    ): Result<Unit> {
        let current = match (savedContinuation) {
            case Some(value) => value
            case None => return Result.Err(AgentError(
                AgentErrorKind.RecoveryRequired,
                "fixture.restart_continuation_missing",
                "restart continuation is missing"
            ))
        }
        if (current.modelCheckpoint().isNone() ||
            current.modelCheckpoint().getOrThrow().activeAttemptId.value != parent.id.value ||
            attempt.parentAttemptId.isNone() ||
            attempt.parentAttemptId.getOrThrow().value != parent.id.value ||
            duplicateEvent.sequence != policyEvent.sequence + 1) {
            return Result.Err(AgentError(
                AgentErrorKind.Conflict,
                "fixture.restart_boundary_conflict",
                "restart model boundary identity drift"
            ))
        }
        var parentIndex: Int64 = -1
        for (index in 0..modelAttempts.size where
            modelAttempts[index].id.value == parent.id.value) {
            parentIndex = index
        }
        if (parentIndex < 0 ||
            modelAttempts[parentIndex].dispatchState !=
                ModelAttemptDispatchState.DispatchClaimed ||
            modelAttempts[parentIndex].replayBarrier !=
                ModelAttemptReplayBarrier.NoBarrier) {
            return Result.Err(AgentError(
                AgentErrorKind.RecoveryRequired,
                "fixture.restart_parent_invalid",
                "restart parent Attempt is not recoverable"
            ))
        }
        match (append(policyEvent)) {
            case Result.Ok(_) => ()
            case Result.Err(error) => return Result.Err(error)
        }
        match (append(duplicateEvent)) {
            case Result.Ok(_) => ()
            case Result.Err(error) => return Result.Err(error)
        }
        modelAttempts[parentIndex] = fixtureAttemptAbandoned(
            modelAttempts[parentIndex], duplicateEvent.meta.occurredAtMillis
        )
        modelAttempts.add(attempt)
        savedContinuation = Some(continuation)
        Result.Ok(())
    }

    public func modelAttempt(
        attemptId: ModelAttemptId
    ): Result<DurableModelAttempt> {
        for (attempt in modelAttempts where attempt.id.value == attemptId.value) {
            return Result.Ok(attempt)
        }
        Result.Err(AgentError(
            AgentErrorKind.RecoveryRequired,
            "fixture.model_attempt_missing",
            "durable model Attempt is missing"
        ))
    }

    public func claimModelAttemptDispatch(
        attemptId: ModelAttemptId,
        event: AgentEvent
    ): Result<Bool> {
        claims += 1
        if (failClaimBeforeCommitAt == claims) {
            return Result.Err(AgentError(
                AgentErrorKind.RecoveryRequired,
                "fixture.crash_before_dispatch_claim",
                "fault injected before dispatch claim commit"
            ))
        }
        for (index in 0..modelAttempts.size where
            modelAttempts[index].id.value == attemptId.value) {
            let attempt = modelAttempts[index]
            if (attempt.dispatchState == ModelAttemptDispatchState.DispatchClaimed) {
                return Result.Ok(false)
            }
            if (attempt.dispatchState != ModelAttemptDispatchState.Prepared ||
                attempt.replayBarrier != ModelAttemptReplayBarrier.NoBarrier) {
                return Result.Err(AgentError(
                    AgentErrorKind.RecoveryRequired,
                    "fixture.model_attempt_not_dispatchable",
                    "durable model Attempt is not dispatchable"
                ))
            }
            match (append(event)) {
                case Result.Ok(_) => ()
                case Result.Err(error) => return Result.Err(error)
            }
            modelAttempts[index] = fixtureAttemptWithDispatch(attempt, event.meta.occurredAtMillis)
            if (failClaimAfterCommitAt == claims) {
                return Result.Err(AgentError(
                    AgentErrorKind.RecoveryRequired,
                    "fixture.crash_after_dispatch_claim",
                    "fault injected after dispatch claim commit"
                ))
            }
            return Result.Ok(true)
        }
        Result.Err(AgentError(
            AgentErrorKind.RecoveryRequired,
            "fixture.model_attempt_missing",
            "durable model Attempt is missing"
        ))
    }

    public func markModelAttemptReplayBarrier(
        attemptId: ModelAttemptId,
        barrier: ModelAttemptReplayBarrier,
        event: AgentEvent
    ): Result<Unit> {
        for (index in 0..modelAttempts.size where
            modelAttempts[index].id.value == attemptId.value) {
            let attempt = modelAttempts[index]
            if (attempt.replayBarrier == barrier) {
                return if (eventLogContainsExact(event)) { Result.Ok(()) } else {
                    Result.Err(AgentError(
                        AgentErrorKind.Conflict,
                        "fixture.model_barrier_event_missing",
                        "model replay barrier event identity drift"
                    ))
                }
            }
            if (attempt.replayBarrier != ModelAttemptReplayBarrier.NoBarrier) {
                return Result.Err(AgentError(
                    AgentErrorKind.Conflict,
                    "fixture.model_barrier_conflict",
                    "model replay barrier identity drift"
                ))
            }
            match (append(event)) {
                case Result.Ok(_) => ()
                case Result.Err(error) => return Result.Err(error)
            }
            modelAttempts[index] = fixtureAttemptWithBarrier(attempt, barrier)
            return Result.Ok(())
        }
        Result.Err(AgentError(
            AgentErrorKind.RecoveryRequired,
            "fixture.model_attempt_missing",
            "durable model Attempt is missing"
        ))
    }

    public func clearModelExecutionContinuation(
        runId: RunId,
        activeAttemptId: ModelAttemptId
    ): Result<Unit> {
        match (savedContinuation) {
            case Some(value) => match (value.modelCheckpoint()) {
                case Some(checkpoint) => if (value.runId.value != runId.value ||
                    checkpoint.activeAttemptId.value != activeAttemptId.value) {
                    return Result.Err(AgentError(
                        AgentErrorKind.Conflict,
                        "fixture.model_continuation_conflict",
                        "model continuation Attempt binding drift"
                    ))
                }
                case None => return Result.Err(AgentError(
                    AgentErrorKind.Conflict,
                    "fixture.model_continuation_kind",
                    "continuation is not a model execution"
                ))
            }
            case None => return Result.Ok(())
        }
        savedContinuation = None
        Result.Ok(())
    }

    private func eventLogContainsExact(event: AgentEvent): Bool {
        for (existing in eventLog where existing.sequence == event.sequence) {
            return existing.runId.value == event.runId.value &&
                existing.kind == event.kind &&
                fixtureAgentValuesEqual(existing.detail, event.detail)
        }
        false
    }

    public func saveDecision(value: ApprovalDecisionReceipt): Result<Unit> {
        for (existing in savedDecisions where
            existing.operationId.value == value.operationId.value) {
            if (sameFixtureDecision(existing, value)) {
                return Result.Ok(())
            }
            return Result.Err(AgentError(
                AgentErrorKind.Conflict,
                "persistence.conflict",
                "approval decision receipt cannot be changed"
            ))
        }
        savedDecisions.add(value)
        if (savedDecision.isNone()) {
            savedDecision = Some(value)
        }
        Result.Ok(())
    }

    public func decision(operationId: OperationId): Result<ApprovalDecisionReceipt> {
        for (value in savedDecisions where
            value.operationId.value == operationId.value) {
            return Result.Ok(value)
        }
        Result.Err(missing("decision"))
    }

    public func recordDecision(
        value: ApprovalDecisionReceipt
    ): Result<RunSnapshot> {
        if (snapshots.isEmpty()) {
            return Result.Err(AgentError(
                AgentErrorKind.RecoveryRequired,
                "run.decision_recovery_required",
                "approval decision run snapshot is missing"
            ))
        }
        let snapshot = snapshots[snapshots.size - 1]
        if (snapshot.runId.value != value.runId.value ||
            snapshot.sessionId.value != value.sessionId.value) {
            return Result.Err(AgentError(
                AgentErrorKind.RecoveryRequired,
                "run.decision_recovery_required",
                "approval decision run binding is corrupt"
            ))
        }
        match (snapshot.status) {
            case RunState.WaitingApproval => match (saveDecision(value)) {
                case Result.Ok(_) => Result.Ok(snapshot)
                case Result.Err(error) => Result.Err(error)
            }
            case RunState.Completed => match (savedDecision) {
                case Some(existing) => if (sameFixtureDecision(existing, value)) {
                    Result.Ok(snapshot)
                } else {
                    Result.Err(AgentError(
                        AgentErrorKind.Conflict,
                        "persistence.conflict",
                        "completed run approval decision cannot be changed"
                    ))
                }
                case None => Result.Err(AgentError(
                    AgentErrorKind.RecoveryRequired,
                    "run.decision_recovery_required",
                    "completed approval run has no durable decision receipt"
                ))
            }
            case _ => Result.Err(AgentError(
                AgentErrorKind.Conflict,
                "run.not_awaiting_approval",
                "run is not waiting for an approval decision"
            ))
        }
    }
}

func fixtureAttemptWithDispatch(
    value: DurableModelAttempt,
    dispatchStartedAtMillis: Int64
): DurableModelAttempt {
    DurableModelAttempt(
        value.id, value.semanticRequestId, value.runId, value.attemptNo,
        value.lifecycle, value.policy, value.policyReason,
        value.startedAtMillis, value.lastActivityAtMillis,
        parentAttemptId: value.parentAttemptId,
        completedAtMillis: value.completedAtMillis,
        providerRequestId: value.providerRequestId,
        providerResponseId: value.providerResponseId,
        failureKind: value.failureKind,
        semanticRequestDigest: value.semanticRequestDigest,
        wirePolicyDigest: value.wirePolicyDigest,
        dispatchState: ModelAttemptDispatchState.DispatchClaimed,
        replayBarrier: value.replayBarrier,
        dispatchStartedAtMillis: Some(dispatchStartedAtMillis),
        providerTerminalAtMillis: value.providerTerminalAtMillis,
        transcriptSnapshot: value.transcriptSnapshot
    )
}

func fixtureAgentValuesEqual(left: AgentValue, right: AgentValue): Bool {
    if (left.unifiedKind != right.unifiedKind) { return false }
    match (left.unifiedKind) {
        case ValueKind.Null => true
        case ValueKind.Boolean => left.asBool() == right.asBool()
        case ValueKind.Number => left.asNumberText() == right.asNumberText()
        case ValueKind.Text => left.text == right.text
        case ValueKind.List =>
            if (left.items.size != right.items.size) { return false }
            for (index in 0..left.items.size) {
                if (!fixtureAgentValuesEqual(left.items[index], right.items[index])) {
                    return false
                }
            }
            true
        case ValueKind.Object =>
            if (left.fields.size != right.fields.size) { return false }
            for (field in left.fields) {
                match (right.field(field.name)) {
                    case Some(value) => if (!fixtureAgentValuesEqual(field.value, value)) {
                        return false
                    }
                    case None => return false
                }
            }
            true
    }
}

func fixtureAttemptWithTranscriptSnapshot(
    value: DurableModelAttempt,
    transcriptSnapshot: String
): DurableModelAttempt {
    DurableModelAttempt(
        value.id, value.semanticRequestId, value.runId, value.attemptNo,
        value.lifecycle, value.policy, value.policyReason,
        value.startedAtMillis, value.lastActivityAtMillis,
        parentAttemptId: value.parentAttemptId,
        completedAtMillis: value.completedAtMillis,
        providerRequestId: value.providerRequestId,
        providerResponseId: value.providerResponseId,
        failureKind: value.failureKind,
        semanticRequestDigest: value.semanticRequestDigest,
        wirePolicyDigest: value.wirePolicyDigest,
        dispatchState: value.dispatchState,
        replayBarrier: value.replayBarrier,
        dispatchStartedAtMillis: value.dispatchStartedAtMillis,
        providerTerminalAtMillis: value.providerTerminalAtMillis,
        transcriptSnapshot: transcriptSnapshot
    )
}

func fixtureAttemptWithBarrier(
    value: DurableModelAttempt,
    barrier: ModelAttemptReplayBarrier
): DurableModelAttempt {
    DurableModelAttempt(
        value.id, value.semanticRequestId, value.runId, value.attemptNo,
        value.lifecycle, value.policy, value.policyReason,
        value.startedAtMillis, value.lastActivityAtMillis,
        parentAttemptId: value.parentAttemptId,
        completedAtMillis: value.completedAtMillis,
        providerRequestId: value.providerRequestId,
        providerResponseId: value.providerResponseId,
        failureKind: value.failureKind,
        semanticRequestDigest: value.semanticRequestDigest,
        wirePolicyDigest: value.wirePolicyDigest,
        dispatchState: value.dispatchState,
        replayBarrier: barrier,
        dispatchStartedAtMillis: value.dispatchStartedAtMillis,
        providerTerminalAtMillis: if (barrier == ModelAttemptReplayBarrier.ProviderTerminal) {
            Some(agentUtcMillis())
        } else { value.providerTerminalAtMillis },
        transcriptSnapshot: value.transcriptSnapshot
    )
}

func fixtureAttemptAbandoned(
    value: DurableModelAttempt,
    completedAtMillis: Int64
): DurableModelAttempt {
    DurableModelAttempt(
        value.id, value.semanticRequestId, value.runId, value.attemptNo,
        ModelAttemptLifecycle.Abandoned, value.policy, value.policyReason,
        value.startedAtMillis, completedAtMillis,
        parentAttemptId: value.parentAttemptId,
        completedAtMillis: Some(completedAtMillis),
        providerRequestId: value.providerRequestId,
        providerResponseId: value.providerResponseId,
        failureKind: "process_restart_possible_duplicate",
        semanticRequestDigest: value.semanticRequestDigest,
        wirePolicyDigest: value.wirePolicyDigest,
        dispatchState: value.dispatchState,
        replayBarrier: value.replayBarrier,
        dispatchStartedAtMillis: value.dispatchStartedAtMillis,
        providerTerminalAtMillis: value.providerTerminalAtMillis,
        transcriptSnapshot: value.transcriptSnapshot
    )
}

func sameFixtureDecision(
    left: ApprovalDecisionReceipt,
    right: ApprovalDecisionReceipt
): Bool {
    left.operationId.value == right.operationId.value && left.runId.value == right.runId.value &&
        left.sessionId.value == right.sessionId.value && left.callId == right.callId &&
        left.argumentHash == right.argumentHash && left.decision == right.decision
}

type MemoryOperations = InMemoryOperationRuntimePort

class FixtureIds <: IdGenerator {
    private let lock = Mutex()
    private var operation: Int64 = 0

    public func nextRunId(): RunId {
        RunId("generated-run")
    }
    public func nextSessionId(): SessionId {
        SessionId("generated-session")
    }
    public func nextOperationId(): OperationId {
        lock.lock()
        try {
            operation += 1
            OperationId("operation-${operation}")
        } finally {
            lock.unlock()
        }
    }
}

class MemoryAudit <: AuditPort {
    public func append(event: AgentEvent): Result<Unit> {
        Result.Ok(())
    }
}

func missing(resource: String): AgentError {
    AgentError(
        AgentErrorKind.InvalidInput,
        "fixture.missing",
        "fixture resource is missing",
        fields: [ErrorField("resource", resource)]
    )
}

func toolBudgetPreparationFailureContract(): Unit {
    let runs = MemoryRuns()
    let catalog = ToolCatalog()
    let tool = EchoTool()
    catalog.register(
        ToolDescriptor(
            ModelToolDefinition("echo", "echo", objectValue([])),
            Capability(CapabilityKind.WorkspaceRead)
        ),
        tool
    ).value().getOrThrow()
    let registry = InMemoryThreadRuntimeRegistry(
        ContextProjector("budget", ConservativeThreadTokenEstimator()),
        { => agentUtcMillis() }
    )
    let core = AgentCore(
        TwoToolModel(),
        runs,
        ToolPipeline(catalog, MemoryOperations(), MemoryAudit(), FixtureIds()),
        catalog,
        threadRuntimes: Some(registry)
    )
    let session = SessionId("budget-preparation-session")
    let result = core.start(AgentRunRequest(
        RunId("budget-preparation-run"),
        session,
        "fixture",
        "test",
        budget: ResourceBudget(maxToolCalls: 1),
        capabilities: CapabilitySet(values: [Capability(CapabilityKind.WorkspaceRead)]),
        parallelToolCalls: true
    ))
    expect(match (result) {
        case Result.Ok(AgentRunOutcome.Suspended(_, SuspensionReason.BudgetExceeded(violation))) =>
            violation.code == "budget.tool_calls_exceeded"
        case _ => false
    }, "partial preparation suspends cleanly on explicit tool_calls budget exhaustion")
    let saved = runs.find(RunId("budget-preparation-run")).value().getOrThrow()
    expect(
        saved.status == RunState.Suspended && saved.toolCalls == 1 && tool.executions == 0,
        "only admitted reservation charged and no tool effects executed"
    )
    let ids = transcriptToolResultIds(coreMessages(core, session))
    expect(
        ids.size == 2 && ids[0] == "queue-call-1" && ids[1] == "queue-call-2",
        "budget-suspended preparation pairs every committed call in order"
    )
    for (message in coreMessages(core, session)) {
        for (block in message.blocks where block.kind == ModelBlockKind.ToolResult) {
            expect(
                block.isError,
                "unexecuted calls are paired with errors, never fabricated successes"
            )
        }
    }
    let runtimeAfterSuspend = registry.acquire(ThreadId(session.value), "agent-core").value().getOrThrow()
    expect(
        runtimeAfterSuspend.activeRun().isNone(),
        "suspended tool preparation releases live execution slot"
    )
    // Explicitly settle the suspended Run before starting a brand-new Run on the same Thread.
    expect(
        runtimeAfterSuspend.cancel(agentUtcMillis(), expectedRunId: Some(RunId("budget-preparation-run"))).isOk(),
        "cancelling suspended Run releases thread cursor for a new Run"
    )
    // MemoryRuns has a single-run event log; the next Core shares the public
    // Thread registry but uses a fresh repository fixture for its own run.
    let nextCore = AgentCore(
        TerminalModel(),
        MemoryRuns(),
        ToolPipeline(catalog, MemoryOperations(), MemoryAudit(), FixtureIds()),
        catalog,
        threadRuntimes: Some(registry)
    )
    let next = nextCore.start(AgentRunRequest(
        RunId("budget-preparation-next"), session, "fixture", "next"
    ))
    match (next) {
        case Result.Ok(_) => ()
        case Result.Err(error) => expect(
            false,
            "session accepts next run after preparation budget failure: " + error.code
        )
    }
}

func conflictingToolDependencyContract(): Unit {
    let catalog = ToolCatalog()
    let state = ConflictWaveState()
    let x = ToolResourceAccess("workspace", "/x", ToolAccessMode.Write)
    let y = ToolResourceAccess("workspace", "/y", ToolAccessMode.Write)
    for ((name, accesses) in [("wave_a", [x]), ("wave_b", [x, y]), ("wave_c", [y])]) {
        catalog.register(
            ToolDescriptor(
                ModelToolDefinition(name, name, objectValue([])),
                Capability(CapabilityKind.WorkspaceRead),
                concurrency: sharedToolConcurrency(accesses: accesses)
            ),
            ConflictWaveTool(name, state)
        ).value().getOrThrow()
    }
    let core = AgentCore(
        ParallelBatchModel(),
        MemoryRuns(),
        ToolPipeline(catalog, MemoryOperations(), MemoryAudit(), FixtureIds()),
        catalog
    )
    let result = core.start(AgentRunRequest(
        RunId("wave-order"),
        SessionId("wave-order"),
        "fixture",
        "test",
        capabilities: CapabilitySet(values: [Capability(CapabilityKind.WorkspaceRead)]),
        budget: ResourceBudget(maxConcurrentTools: 2)
    ))
    expect(
        result.isOk() && state.cObservedB.load(),
        "later conflicting C observes earlier B effect across resource bridge"
    )
}

class ConflictWaveState {
    let bFinished = AtomicBool(false)
    let cObservedB = AtomicBool(false)
}

class ConflictWaveTool <: ToolExecutor {
    let name: String
    let state: ConflictWaveState

    init(name: String, state: ConflictWaveState) {
        this.name = name
        this.state = state
    }

    public func execute(context: ToolInvocationContext, prepared: PreparedToolInvocation): Result<ToolResult> {
        let call = preparedToolCall(prepared)
        if (name == "wave_b") {
            state.bFinished.store(true)
        }
        if (name == "wave_c") {
            state.cObservedB.store(state.bFinished.load())
        }
        Result.Ok(ToolResult(call.callId, objectValue([])))
    }
}

func internalTotalBudgetContract(): Unit {
    for (inputLimit in [0, 50]) {
        let runs = MemoryRuns()
        let runId = RunId("internal-total")
        runs.save(RunSnapshot(
            runId, SessionId("total"), RunState.WaitingApproval
        )).value().getOrThrow()
        let parent = AgentRunRequest(runId, SessionId("total"), "fixture", "total",
            budget: ResourceBudget(
                maxInputTokens: if (inputLimit == 0) { None } else { Some(inputLimit) },
                maxOutputTokens: if (inputLimit == 0) { Some(10) } else { None }
            ))
        let modelControl = ControlledModelPort(DetailedUsageModel(), runs: Some(runs))
        let _ = internalModelTestCore(modelControl, runs)
        let outcome = modelControl.executeInternal(
            ModelRequest("fixture", [], requestId: "total", tools: [],
                parallelToolCalls: false, toolChoice: ModelToolChoice.NoTools),
            InternalModelCallOptions(timeoutMillis: 1000, parent: Some(parent)))
        let charged = runs.find(runId).value().getOrThrow()
        expect(outcome.isError() && charged.inputTokens == 100 && charged.outputTokens == 20,
            "internal cumulative token rejection retains actual consumed usage")
    }
}

class StubbornOwnedModel <: ModelPort {
    let started = AtomicBool(false)
    let release = AtomicBool(false)
    let finished = AtomicBool(false)
    public func execute(_request: ModelRequest, _sink: ModelEventSink): Result<ModelReply> {
        started.store(true)
        while (!release.load()) { sleep(Duration.millisecond) }
        finished.store(true)
        Result.Ok(contractModelReply([ModelBlock(ModelBlockKind.Text, text: "late old result")]))
    }
    public func cancel(_requestId: String): Result<Unit> { Result.Ok(()) }
}

func stubbornModelOwnershipContract(): Unit {
    let runs = MemoryRuns()
    let model = StubbornOwnedModel()
    let catalog = ToolCatalog()
    let core = AgentCore(model, runs,
        ToolPipeline(catalog, MemoryOperations(), MemoryAudit(), FixtureIds()), catalog)
    let runId = RunId("stubborn-owned")
    let pending = spawn { core.start(AgentRunRequest(runId, SessionId("stubborn"), "fixture", "wait")) }
    while (!model.started.load()) { sleep(Duration.millisecond) }
    core.cancel(runId).value().getOrThrow()
    expect(pending.get().isError() && !model.finished.load() &&
        runs.find(runId).value().getOrThrow().status == RunState.RecoveryRequired,
        "uncooperative model remains owned and cannot report settled cancellation")
    model.release.store(true)
    while (!model.finished.load()) { sleep(Duration.millisecond) }
    expect(runs.find(runId).value().getOrThrow().status == RunState.RecoveryRequired,
        "late model result cannot overwrite terminal recovery state")
}

func standaloneInternalBudgetContract(): Unit {
    let runs = MemoryRuns()
    let provider = DetailedUsageModel()
    let control = ControlledModelPort(provider, runs: Some(runs))
    let parent = AgentRunRequest(RunId("standalone"), SessionId("standalone"), "fixture", "summary",
        budget: ResourceBudget(maxInputTokens: Some(50)))
    let request = ModelRequest("fixture", [], requestId: "standalone-request", tools: [],
        parallelToolCalls: false, toolChoice: ModelToolChoice.NoTools)
    expect(control.executeInternal(request, InternalModelCallOptions(parent: Some(parent))).isError() &&
        provider.calls == 0, "missing durable parent never silently switches accounting mode")
    let bounded = control.executeInternal(request, InternalModelCallOptions(parent: Some(parent),
        standaloneAccounting: true))
    expect(bounded.isError() && bounded.error().getOrThrow().kind == AgentErrorKind.BudgetExceeded &&
        provider.calls == 1, "explicit standalone calls enforce cumulative tokens without a canonical Run")
    let retryProvider = StandaloneRetryModel()
    let retryParent = AgentRunRequest(RunId("standalone-retry"), SessionId("standalone"), "fixture", "summary",
        budget: ResourceBudget(maxModelRequests: 1))
    let retry = ControlledModelPort(retryProvider, runs: Some(runs)).executeInternal(request,
        InternalModelCallOptions(parent: Some(retryParent), standaloneAccounting: true))
    expect(retry.isError() && retry.error().getOrThrow().kind == AgentErrorKind.BudgetExceeded &&
        retryProvider.calls == 1, "standalone retries share the request reservation ledger")
    let unlimited = AgentRunRequest(RunId("standalone-unlimited"), SessionId("standalone"), "fixture", "summary")
    expect(control.executeInternal(request, InternalModelCallOptions(parent: Some(unlimited),
        standaloneAccounting: true)).isOk() && provider.calls == 2,
        "zero cumulative standalone token limits remain unbounded")
}

class StandaloneRetryModel <: ModelPort {
    var calls: Int64 = 0
    public func execute(_request: ModelRequest, _events: ModelEventSink): Result<ModelReply> {
        calls += 1
        Result.Err(AgentError(AgentErrorKind.RateLimited, "retry", "retry", retryable: true,
            fields: [ErrorField(RETRY_AFTER_MILLIS_FIELD, "1")]))
    }
    public func cancel(_requestId: String): Result<Unit> { Result.Ok(()) }
}
