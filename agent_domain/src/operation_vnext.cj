package agent_domain

import std.collection.*

import oros.json.*
import json_support.*
import std.deriving.*

@Derive[Equatable]
public enum OperationEffectClass {
    ReadOnly | WorkspaceMutation | ExternalMutation
}

@Derive[Equatable]
public enum OperationRetryDisposition {
    Safe | ByIdempotencyKey | VerifyThenRetry | Never
}

public class RecoveryProbeId {
    public let value: String
    public init(value: String) { this.value = operationEffectId("recovery probe", value) }
}

public class CompensationPlanId {
    public let value: String
    public init(value: String) { this.value = operationEffectId("compensation plan", value) }
}

public enum ReplayDisposition {
    Pure
    | SafeReplay
    | Idempotent(String)
    | RecoverByProbe(RecoveryProbeId)
    | Compensatable(CompensationPlanId)
    | AtMostOnce
    | NeverReplay
}

public class ToolImplementationIdentity {
    public let toolId: String
    public let toolVersion: String
    public let implementationFingerprint: String
    public let schemaDigest: String
    public let effectiveArgumentsDigest: String
    public let replayContractVersion: UInt32

    public init(
        toolId: String,
        toolVersion: String,
        implementationFingerprint: String,
        schemaDigest: String,
        effectiveArgumentsDigest: String,
        replayContractVersion!: UInt32 = 1u32
    ) {
        if (toolId.trimAscii() == "" || toolVersion.trimAscii() == "" ||
            implementationFingerprint.trimAscii() == "" || schemaDigest.trimAscii() == "" ||
            effectiveArgumentsDigest.trimAscii() == "" || replayContractVersion == 0u32) {
            throw IllegalArgumentException("tool implementation identity is incomplete")
        }
        this.toolId = toolId.trimAscii()
        this.toolVersion = toolVersion.trimAscii()
        this.implementationFingerprint = implementationFingerprint.trimAscii()
        this.schemaDigest = schemaDigest.trimAscii()
        this.effectiveArgumentsDigest = effectiveArgumentsDigest.trimAscii()
        this.replayContractVersion = replayContractVersion
    }
}

public enum ReplayRecoveryAction {
    Recompute | Replay | ReplayWithIdempotencyKey(String) | Probe(RecoveryProbeId)
    | Compensate(CompensationPlanId) | Interrupt | RequireRecovery
}

public func replayRecoveryAction(
    disposition: ReplayDisposition,
    frozen: ToolImplementationIdentity,
    current: ToolImplementationIdentity
): ReplayRecoveryAction {
    let sameImplementation = frozen.toolId == current.toolId &&
        frozen.toolVersion == current.toolVersion &&
        frozen.implementationFingerprint == current.implementationFingerprint &&
        frozen.schemaDigest == current.schemaDigest &&
        frozen.replayContractVersion == current.replayContractVersion
    match (disposition) {
        case ReplayDisposition.Pure => ReplayRecoveryAction.Recompute
        case ReplayDisposition.SafeReplay => if (sameImplementation) {
            ReplayRecoveryAction.Replay
        } else { ReplayRecoveryAction.RequireRecovery }
        case ReplayDisposition.Idempotent(key) => if (sameImplementation) {
            ReplayRecoveryAction.ReplayWithIdempotencyKey(key)
        } else { ReplayRecoveryAction.RequireRecovery }
        case ReplayDisposition.RecoverByProbe(probe) => ReplayRecoveryAction.Probe(probe)
        case ReplayDisposition.Compensatable(plan) => ReplayRecoveryAction.Compensate(plan)
        case ReplayDisposition.AtMostOnce => ReplayRecoveryAction.Interrupt
        case ReplayDisposition.NeverReplay => ReplayRecoveryAction.RequireRecovery
    }
}

@Derive[Equatable]
public enum OperationState {
    Prepared
    | WaitingApproval
    | Executing
    | Committed
    | Rejected
    | Cancelled
    | TimedOut
    | Failed
    | RecoveryRequired
}

public func operationStateName(state: OperationState): String {
    match (state) {
        case OperationState.Prepared => "prepared"
        case OperationState.WaitingApproval => "waiting_approval"
        case OperationState.Executing => "executing"
        case OperationState.Committed => "committed"
        case OperationState.Rejected => "rejected"
        case OperationState.Cancelled => "cancelled"
        case OperationState.TimedOut => "timed_out"
        case OperationState.Failed => "failed"
        case OperationState.RecoveryRequired => "recovery_required"
    }
}

public func operationStateFromName(value: String): OperationState {
    match (value) {
        case "prepared" => OperationState.Prepared
        case "waiting_approval" => OperationState.WaitingApproval
        case "executing" => OperationState.Executing
        case "committed" => OperationState.Committed
        case "rejected" => OperationState.Rejected
        case "cancelled" => OperationState.Cancelled
        case "timed_out" => OperationState.TimedOut
        case "failed" => OperationState.Failed
        case "recovery_required" => OperationState.RecoveryRequired
        case _ => throw IllegalStateException("unknown durable Operation state: " + value)
    }
}

public func isTerminalOperationState(state: OperationState): Bool {
    match (state) {
        case OperationState.Committed | OperationState.Rejected |
             OperationState.Cancelled | OperationState.TimedOut |
             OperationState.Failed | OperationState.RecoveryRequired => true
        case _ => false
    }
}

public func legalOperationTransition(from: OperationState, to: OperationState): Bool {
    match ((from, to)) {
        case (OperationState.Prepared, OperationState.WaitingApproval) |
             (OperationState.Prepared, OperationState.Executing) |
             (OperationState.Prepared, OperationState.Committed) |
             (OperationState.Prepared, OperationState.Rejected) |
             (OperationState.Prepared, OperationState.Cancelled) |
             (OperationState.Prepared, OperationState.Failed) |
             (OperationState.Prepared, OperationState.RecoveryRequired) |
             (OperationState.WaitingApproval, OperationState.Prepared) |
             (OperationState.WaitingApproval, OperationState.Rejected) |
             (OperationState.WaitingApproval, OperationState.Committed) |
             (OperationState.WaitingApproval, OperationState.Cancelled) |
             (OperationState.WaitingApproval, OperationState.Failed) |
             (OperationState.WaitingApproval, OperationState.RecoveryRequired) |
             (OperationState.Executing, OperationState.Committed) |
             (OperationState.Executing, OperationState.Rejected) |
             (OperationState.Executing, OperationState.Cancelled) |
             (OperationState.Executing, OperationState.TimedOut) |
             (OperationState.Executing, OperationState.Failed) |
             (OperationState.Executing, OperationState.RecoveryRequired) |
             // A rejected or detached-receipt terminal operation may advance to Committed
             // when its canonical ToolResult is paired from durable non-unknown evidence.
             (OperationState.Rejected, OperationState.Committed) |
             (OperationState.Rejected, OperationState.Rejected) |
             (OperationState.Failed, OperationState.Committed) |
             (OperationState.Cancelled, OperationState.Committed) |
             (OperationState.TimedOut, OperationState.Committed) |
             (OperationState.RecoveryRequired, OperationState.Committed) => true
        case _ => false
    }
}

@Derive[Equatable]
public enum OperationOutcome {
    Completed | Rejected | Cancelled | TimedOut | Failed | Unknown
}

@Derive[Equatable]
public enum OperationAttemptStage {
    Prepared | Executing
}

public class OperationTerminalResolution {
    public let receipt: OperationReceipt
    public let toolResult: ?ToolResult
    public let error: ?AgentError
    public let retryDecision: OperationRetryDecision

    public init(
        receipt: OperationReceipt,
        retryDecision: OperationRetryDecision,
        toolResult!: ?ToolResult = None,
        error!: ?AgentError = None
    ) {
        if (toolResult.isNone() && error.isNone()) {
            throw IllegalArgumentException(
                "terminal operation resolution requires a ToolResult or stopping error"
            )
        }
        this.receipt = receipt
        this.toolResult = toolResult
        this.error = error
        this.retryDecision = retryDecision
    }
}

public enum OperationResolution {
    WaitingApproval(ApprovalRequest) | Terminal(OperationTerminalResolution)
}

public class NormalizedOperationPlan {
    public let toolName: String
    public let policyVersion: String
    public let canonicalArguments: AgentValue
    public let approvedWriteRoots: Array<String>
    public let resolvedPaths: Array<String>
    public let resolvedHosts: Array<String>
    public let networkPolicy: NetworkPolicy
    public let cwd: String
    public let relevantEnvironment: Array<ValueField>
    public let requiredCapabilities: Array<Capability>
    public let approvalMetadata: ToolApprovalMetadata
    public let effectClass: OperationEffectClass
    public let retryDisposition: OperationRetryDisposition
    public let idempotencyKey: String
    public let bindingDigest: String
    public let replayDisposition: ReplayDisposition
    public let implementation: ToolImplementationIdentity
    private let readFacts: Array<ContextReadFactLink>
    public prop contextReadFacts: Array<ContextReadFactLink> { get() { readFacts.clone() } }
    // A DATA count lets the payer fund the original clone BEFORE allocation.
    public func contextReadFactCount180(): Int64 { readFacts.size }
    // Closed numeric observation of every variable String occurrence in the
    // fact wire graph. Immutable constructor bounds also bound this sum; no
    // fact, Origin, String, Array clone or authority leaves this helper.
    public func contextReadFactTextBytes180(): Int64 {
        var bytes: Int64 = 0
        for (fact in readFacts) {
            bytes += fact.operationId.value.size + fact.runId.value.size + fact.sourceItemId.value.size +
                fact.resultItemId.value.size + fact.receiptId.size + fact.outputDigest.size
            let origin = fact.origin
            bytes += origin.ownerNamespace.size + origin.packageDigest.size + origin.configurationDigest.size +
                origin.projectionDigest.size * 2 + origin.readPlanDigest.size + origin.requestId.size +
                origin.parentCallItemId.size + origin.parentKind.size + origin.parentOperationId.size +
                origin.parentDecisionId.size + origin.parentScopedCallId.size
        }
        bytes
    }

    public init(
        toolName: String,
        canonicalArguments: AgentValue,
        requiredCapabilities: Array<Capability>,
        effectClass: OperationEffectClass,
        retryDisposition: OperationRetryDisposition,
        bindingDigest: String,
        resolvedPaths!: Array<String> = [],
        resolvedHosts!: Array<String> = [],
        networkPolicy!: ?NetworkPolicy = None,
        cwd!: String = "",
        relevantEnvironment!: Array<ValueField> = [],
        approvalMetadata!: ?ToolApprovalMetadata = None,
        idempotencyKey!: String = "",
        replayDisposition!: ?ReplayDisposition = None,
        toolVersion!: String = "builtin-v1",
        implementationFingerprint!: String = "",
        schemaDigest!: String = "",
        effectiveArgumentsDigest!: String = "",
        replayContractVersion!: UInt32 = 1u32,
        contextReadFacts!: Array<ContextReadFactLink> = [],
        policyVersion!: String = "tool-policy-v1",
        approvedWriteRoots!: Array<String> = []
    ) {
        if (policyVersion.trimAscii() == "") { throw IllegalArgumentException("operation policy version is required") }
        if (toolName.trimAscii() == "" || bindingDigest.trimAscii() == "" ||
            canonicalArguments.unifiedKind != ValueKind.Object ||
            (requiredCapabilities.isEmpty() &&
                (effectClass != OperationEffectClass.ReadOnly ||
                retryDisposition != OperationRetryDisposition.Never))) {
            throw IllegalArgumentException("normalized operation plan is incomplete")
        }
        if (retryDisposition == OperationRetryDisposition.ByIdempotencyKey &&
            idempotencyKey.trimAscii() == "") {
            throw IllegalArgumentException(
                "idempotency-key retry requires a stable idempotency key"
            )
        }
        this.readFacts = validatedContextReadFactLinks(contextReadFacts)
        this.approvedWriteRoots = approvedWriteRoots
        this.policyVersion = policyVersion
        this.toolName = toolName.trimAscii()
        this.canonicalArguments = canonicalArguments
        this.resolvedPaths = resolvedPaths
        this.resolvedHosts = resolvedHosts
        this.networkPolicy = match (networkPolicy) {
            case Some(value) => value
            case None => NetworkPolicy(NetworkPolicyMode.Denied)
        }
        this.cwd = cwd
        this.relevantEnvironment = relevantEnvironment
        this.requiredCapabilities = requiredCapabilities
        this.approvalMetadata = match (approvalMetadata) {
            case Some(value) => value
            case None => defaultToolApprovalMetadata(if (requiredCapabilities.isEmpty()) {
                Capability(CapabilityKind.WorkspaceRead)
            } else {
                requiredCapabilities[0]
            })
        }
        this.effectClass = effectClass
        this.retryDisposition = retryDisposition
        this.idempotencyKey = idempotencyKey.trimAscii()
        this.bindingDigest = bindingDigest.trimAscii()
        let resolvedReplay = match (replayDisposition) {
            case Some(value) => value
            case None => defaultReplayDisposition(retryDisposition, idempotencyKey, bindingDigest)
        }
        requireReplayDisposition(resolvedReplay)
        this.replayDisposition = resolvedReplay
        this.implementation = ToolImplementationIdentity(
            this.toolName,
            toolVersion,
            if (implementationFingerprint.trimAscii() == "") {
                bindingDigest
            } else { implementationFingerprint },
            if (schemaDigest.trimAscii() == "") { bindingDigest } else { schemaDigest },
            if (effectiveArgumentsDigest.trimAscii() == "") {
                bindingDigest
            } else { effectiveArgumentsDigest },
            replayContractVersion: replayContractVersion
        )
    }
}

func defaultReplayDisposition(
    retry: OperationRetryDisposition,
    idempotencyKey: String,
    bindingDigest: String
): ReplayDisposition {
    match (retry) {
        case OperationRetryDisposition.Safe => ReplayDisposition.SafeReplay
        case OperationRetryDisposition.ByIdempotencyKey => ReplayDisposition.Idempotent(idempotencyKey)
        case OperationRetryDisposition.VerifyThenRetry => ReplayDisposition.RecoverByProbe(
            RecoveryProbeId("probe-" + bindingDigest)
        )
        case OperationRetryDisposition.Never => ReplayDisposition.NeverReplay
    }
}

func requireReplayDisposition(value: ReplayDisposition): Unit {
    match (value) {
        case ReplayDisposition.Idempotent(key) => if (key.trimAscii() == "") {
            throw IllegalArgumentException("idempotent replay requires a frozen key")
        }
        case _ => ()
    }
}

func operationEffectId(kind: String, value: String): String {
    if (value.trimAscii() == "") {
        throw IllegalArgumentException(kind + " id must not be empty")
    }
    value.trimAscii()
}

public class OperationReceipt {
    public let receiptId: String
    public let operationId: OperationId
    public let outcome: OperationOutcome
    public let detail: AgentValue
    public let verification: AgentValue
    public let observedAtMillis: Int64

    public init(
        receiptId: String,
        operationId: OperationId,
        outcome: OperationOutcome,
        detail: AgentValue,
        verification: AgentValue,
        observedAtMillis: Int64
    ) {
        if (receiptId.trimAscii() == "" || observedAtMillis < 0) {
            throw IllegalArgumentException("operation receipt identity is invalid")
        }
        this.receiptId = receiptId.trimAscii()
        this.operationId = operationId
        this.outcome = outcome
        this.detail = detail
        this.verification = verification
        this.observedAtMillis = observedAtMillis
    }
}

@Derive[Equatable]
public enum OperationRetryDecision {
    Retry | VerifyFirst | Stop
}

public func operationRetryDecision(
    outcome: OperationOutcome,
    disposition: OperationRetryDisposition,
    verificationProvedNoEffect!: Bool = false
): OperationRetryDecision {
    if (outcome == OperationOutcome.Completed ||
        outcome == OperationOutcome.Rejected ||
        outcome == OperationOutcome.Cancelled) {
        return OperationRetryDecision.Stop
    }
    match (disposition) {
        case OperationRetryDisposition.Never => OperationRetryDecision.Stop
        case OperationRetryDisposition.Safe => OperationRetryDecision.Retry
        case OperationRetryDisposition.ByIdempotencyKey => OperationRetryDecision.Retry
        case OperationRetryDisposition.VerifyThenRetry =>
            if (verificationProvedNoEffect) {
                OperationRetryDecision.Retry
            } else {
                OperationRetryDecision.VerifyFirst
            }
    }
}

public func operationOutcomeName(outcome: OperationOutcome): String {
    match (outcome) {
        case OperationOutcome.Completed => "completed"
        case OperationOutcome.Rejected => "rejected"
        case OperationOutcome.Cancelled => "cancelled"
        case OperationOutcome.TimedOut => "timed_out"
        case OperationOutcome.Failed => "failed"
        case OperationOutcome.Unknown => "unknown"
    }
}

// Resolves the pre-terminal ToolPipeline result into the canonical operation model.
// Once execution of a mutating operation has begun, transport/cancel/timeout
// failures are evidence of an Unknown outcome, never evidence of no effect.
public func resolveOperationAttempt(
    operationId: OperationId,
    callId: CanonicalToolCallId,
    plan: NormalizedOperationPlan,
    stage: OperationAttemptStage,
    attempt: Result<ToolInvocationResult>,
    receiptId: String,
    observedAtMillis: Int64
): OperationResolution {
    match (attempt) {
        case Result.Ok(ToolInvocationResult.NeedsApproval(approval)) =>
            OperationResolution.WaitingApproval(approval)
        case Result.Ok(ToolInvocationResult.Completed(result)) =>
            let outcome = if (!result.isError) {
                OperationOutcome.Completed
            } else if (stage == OperationAttemptStage.Prepared) {
                // Validation, lookup and policy failures happen before the
                // executor owns the operation. They are explicit rejections,
                // not evidence that an external action completed or failed.
                OperationOutcome.Rejected
            } else {
                OperationOutcome.Failed
            }
            terminalToolResolution(
                operationId, plan, receiptId, observedAtMillis,
                outcome,
                ToolResult(
                    result.callId, result.output,
                    isError: result.isError, receiptId: receiptId
                ),
                objectValue([
                    ValueField("known_completion", boolValue(true)),
                    ValueField("stage", textValue(match (stage) {
                        case OperationAttemptStage.Prepared => "prepared"
                        case OperationAttemptStage.Executing => "executing"
                    }))
                ])
            )
        case Result.Ok(ToolInvocationResult.Denied(denial)) =>
            terminalToolResolution(
                operationId, plan, receiptId, observedAtMillis,
                OperationOutcome.Rejected,
                ToolResult(
                    denial.callId,
                    operationErrorValue(denial.reason),
                    isError: true,
                    receiptId: receiptId
                ),
                objectValue([ValueField("policy_rejected", boolValue(true))])
            )
        case Result.Err(error) =>
            let outcome = operationFailureOutcome(plan.effectClass, stage, error)
            let stopping = if (outcome == OperationOutcome.Unknown) {
                AgentError(
                    AgentErrorKind.RecoveryRequired,
                    "operation.outcome_unknown",
                    "external effect may have occurred; explicit reconciliation is required",
                    fields: [
                        ErrorField("operation_id", operationId.value),
                        ErrorField("cause", error.code)
                    ],
                    observation: error.observation
                )
            } else {
                error
            }
            let receipt = OperationReceipt(
                receiptId,
                operationId,
                outcome,
                operationErrorValue(error),
                objectValue([
                    ValueField("stage", textValue(match (stage) {
                        case OperationAttemptStage.Prepared => "prepared"
                        case OperationAttemptStage.Executing => "executing"
                    })),
                    ValueField("effect", textValue(operationEffectName(plan.effectClass)))
                ]),
                observedAtMillis
            )
            OperationResolution.Terminal(OperationTerminalResolution(
                receipt,
                operationRetryDecision(outcome, plan.retryDisposition),
                toolResult: Some(ToolResult(
                    callId.value,
                    objectValue([
                        ValueField("outcome", textValue(operationOutcomeName(outcome))),
                        ValueField("error", operationErrorValue(stopping)),
                        ValueField("reconciliation_required", boolValue(
                            outcome == OperationOutcome.Unknown
                        ))
                    ]),
                    isError: true,
                    receiptId: receiptId
                )),
                error: Some(stopping)
            ))
    }
}

func terminalToolResolution(
    operationId: OperationId,
    plan: NormalizedOperationPlan,
    receiptId: String,
    observedAtMillis: Int64,
    outcome: OperationOutcome,
    result: ToolResult,
    verification: AgentValue
): OperationResolution {
    OperationResolution.Terminal(OperationTerminalResolution(
        OperationReceipt(
            receiptId, operationId, outcome, result.output, verification, observedAtMillis
        ),
        operationRetryDecision(outcome, plan.retryDisposition),
        toolResult: Some(result)
    ))
}

func operationFailureOutcome(
    effect: OperationEffectClass,
    stage: OperationAttemptStage,
    error: AgentError
): OperationOutcome {
    if (error.kind == AgentErrorKind.RecoveryRequired) {
        return OperationOutcome.Unknown
    }
    // Rejected also covers the legacy gateway preflight outcome. Its
    // independent failure_class preserves infrastructure vs authorization
    // semantics; neither can trigger a permission escalation.
    if (error.code == "network.address_denied" ||
        error.code == "network.mode_denied" ||
        error.code == "network.policy_invalid" ||
        error.code == "network.gateway_unavailable") {
        return OperationOutcome.Rejected
    }
    if (error.code == "network.gateway_start_failed" || error.code == "probe.launch_failed" ||
        error.code == "probe.private_storage_unavailable") {
        // These concrete adapters certify failure before the target command
        // starts. Record failure without inventing an unknown side effect.
        return OperationOutcome.Failed
    }
    if (stage == OperationAttemptStage.Executing && effect != OperationEffectClass.ReadOnly) {
        return OperationOutcome.Unknown
    }
    match (error.kind) {
        case AgentErrorKind.Cancelled => OperationOutcome.Cancelled
        case AgentErrorKind.Timeout => OperationOutcome.TimedOut
        case AgentErrorKind.PermissionDenied => OperationOutcome.Rejected
        case _ => OperationOutcome.Failed
    }
}

public func operationFailureClass(error: AgentError): String {
    // A diagnostic hint can never turn a policy refusal or cancellation
    // into a recoverable infrastructure failure.
    if (error.kind == AgentErrorKind.PermissionDenied) { return "policy_denied" }
    if (error.kind == AgentErrorKind.Cancelled) { return "cancelled" }
    match (error.field("failure_class")) {
        case Some(value) => if (value == "infrastructure_unavailable" ||
            value == "dependency_unavailable" || value == "policy_denied") { return value }
        case None => ()
    }
    match (error.kind) {
        case AgentErrorKind.PermissionDenied => "policy_denied"
        case AgentErrorKind.Cancelled => "cancelled"
        case AgentErrorKind.Timeout => "timeout"
        case _ => "tool_failed"
    }
}

public func operationErrorValue(error: AgentError): AgentValue {
    let fields = ArrayList<ValueField>()
    // Use the same complete error shape as persisted diagnostic events.
    // Numeric command status is a ToolResult field, never inferred here.
    fields.add(all: eventErrorValue(error).fields)
    fields.add(ValueField("failure_class", textValue(operationFailureClass(error))))
    match (error.observation) {
        case Some(value) => fields.add(ValueField("observation", value.toValue()))
        case None => ()
    }
    objectValue(fields.toArray())
}

func operationEffectName(effect: OperationEffectClass): String {
    match (effect) {
        case OperationEffectClass.ReadOnly => "read_only"
        case OperationEffectClass.WorkspaceMutation => "workspace_mutation"
        case OperationEffectClass.ExternalMutation => "external_mutation"
    }
}
