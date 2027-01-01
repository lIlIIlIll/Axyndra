package agent_domain

import oros.json.*
import json_support.*
import std.collection.*
import std.deriving.*

public class LaneId {
    public let value: String
    public init(value: String) { this.value = validatedIdentifier("lane", value) }
}

public class CompositionSnapshotId {
    public let value: String
    public init(value: String) {
        this.value = validatedIdentifier("composition snapshot", value)
    }
}

public class ModelLaneSnapshotId {
    public let value: String
    public init(value: String) {
        this.value = validatedIdentifier("model lane snapshot", value)
    }
}

public class ContextManifestId {
    public let value: String
    public init(value: String) {
        this.value = validatedIdentifier("context manifest", value)
    }
}

public class UsageRecordId {
    public let value: String
    public init(value: String) { this.value = validatedIdentifier("usage record", value) }
}

public class ApprovalId {
    public let value: String
    public init(value: String) { this.value = validatedIdentifier("approval", value) }
}

public class InboxEntryId {
    public let value: String
    public init(value: String) { this.value = validatedIdentifier("inbox entry", value) }
}

public class ExternalHandleId {
    public let value: String
    public init(value: String) { this.value = validatedIdentifier("external handle", value) }
}

public class OwnedTaskId {
    public let value: String
    public init(value: String) { this.value = validatedIdentifier("owned task", value) }
}

public class DeferredContextId {
    public let value: String
    public init(value: String) { this.value = validatedIdentifier("deferred context", value) }
}

// Frozen, persistable execution request inputs. Owns no RunState, execution
// phase, approval state, active attempt, live ledger, or live authority handles.
// initialBudget records historical request input only; effective live/expanded
// Run budgets belong to ResourceLedger and durable Run records.
public class RunRequestSnapshot {
    public let model: String
    public let prompt: String
    public let system: String
    public let thinking: ThinkingLevel
    public let requestedPolicy: ?RequestedModelPolicy
    public let modelCapabilitiesSnapshot: ?ModelExecutionCapabilitiesSnapshot
    public let resolverVersion: UInt32
    public let capabilities: CapabilitySet
    public let initialBudget: ResourceBudget
    public let approvalMode: String
    public let autoRetry: Bool
    public let serviceTier: String
    public let pricing: ?ModelPricing
    public let imageInputs: Array<ModelImage>
    public let structuredOutput: ?StructuredOutputSpec
    public let cachePolicy: ModelCachePolicy
    public let cacheKey: String
    public let parallelToolCalls: Bool
    public let contextSnapshotPayload: AgentValue
    public let contextWindow: Int64
    public let providerSafetyMargin: Int64
    public let toolContextPayload: AgentValue
    public let planContextFacts: AgentValue

    public init(
        model: String,
        prompt: String,
        system!: String = "",
        thinking!: ThinkingLevel = ThinkingLevel.Medium,
        requestedPolicy!: ?RequestedModelPolicy = None,
        modelCapabilitiesSnapshot!: ?ModelExecutionCapabilitiesSnapshot = None,
        resolverVersion!: UInt32 = MODEL_POLICY_RESOLUTION_VERSION,
        capabilities!: CapabilitySet = CapabilitySet(),
        initialBudget!: ResourceBudget = ResourceBudget(),
        approvalMode!: String = "",
        autoRetry!: Bool = true,
        serviceTier!: String = "",
        pricing!: ?ModelPricing = None,
        imageInputs!: Array<ModelImage> = [],
        structuredOutput!: ?StructuredOutputSpec = None,
        cachePolicy!: ModelCachePolicy = ModelCachePolicy.Default,
        cacheKey!: String = "",
        parallelToolCalls!: Bool = false,
        contextSnapshotPayload!: AgentValue = objectValue([]),
        contextWindow!: Int64 = 0,
        providerSafetyMargin!: Int64 = 1024,
        toolContextPayload!: AgentValue = objectValue([]),
        planContextFacts!: AgentValue = objectValue([])
    ) {
        if (model.trimAscii() == "" || prompt.trimAscii() == "" ||
            contextSnapshotPayload.unifiedKind != ValueKind.Object ||
            toolContextPayload.unifiedKind != ValueKind.Object ||
            planContextFacts.unifiedKind != ValueKind.Object ||
            contextWindow < 0 || providerSafetyMargin < 0) {
            throw IllegalArgumentException("run request snapshot is invalid")
        }
        this.model = model
        this.prompt = prompt
        this.system = system
        this.thinking = thinking
        this.requestedPolicy = requestedPolicy
        this.modelCapabilitiesSnapshot = modelCapabilitiesSnapshot
        this.resolverVersion = resolverVersion
        this.capabilities = capabilities
        this.initialBudget = initialBudget
        this.approvalMode = approvalMode
        this.autoRetry = autoRetry
        this.serviceTier = serviceTier
        this.pricing = pricing
        this.imageInputs = imageInputs
        this.structuredOutput = structuredOutput
        this.cachePolicy = cachePolicy
        this.cacheKey = cacheKey.trimAscii()
        this.parallelToolCalls = parallelToolCalls
        this.contextSnapshotPayload = contextSnapshotPayload
        this.contextWindow = contextWindow
        this.providerSafetyMargin = providerSafetyMargin
        this.toolContextPayload = toolContextPayload
        this.planContextFacts = planContextFacts
    }
}

// Minimal model execution identity & retry contract. Holds zero budget or
// usage counters; resource accounting belongs solely to ResourceLedger and
// durable usage records.
public class ModelCheckpoint {
    public let semanticRequestId: SemanticModelRequestId
    public let canonicalRequest: AgentValue
    public let semanticRequestDigest: String
    public let wirePolicyDigest: String
    public let originalAttemptId: ModelAttemptId
    public let activeAttemptId: ModelAttemptId
    public let reservedDecisionId: ModelDecisionId
    public let reservedUsageId: UsageRecordId
    public let stableTurnId: String
    public let stableRequestId: String
    public let requestStartedAtMillis: Int64

    public init(
        semanticRequestId: SemanticModelRequestId,
        canonicalRequest: AgentValue,
        semanticRequestDigest: String,
        wirePolicyDigest: String,
        originalAttemptId: ModelAttemptId,
        activeAttemptId: ModelAttemptId,
        reservedDecisionId: ModelDecisionId,
        reservedUsageId: UsageRecordId,
        stableTurnId: String,
        stableRequestId: String,
        requestStartedAtMillis: Int64
    ) {
        if (canonicalRequest.unifiedKind != ValueKind.Object ||
            semanticRequestDigest.trimAscii() == "" || wirePolicyDigest.trimAscii() == "" ||
            stableTurnId.trimAscii() == "" || stableRequestId.trimAscii() == "" ||
            requestStartedAtMillis < 0) {
            throw IllegalArgumentException("model checkpoint is invalid")
        }
        this.semanticRequestId = semanticRequestId
        this.canonicalRequest = canonicalRequest
        this.semanticRequestDigest = semanticRequestDigest
        this.wirePolicyDigest = wirePolicyDigest
        this.originalAttemptId = originalAttemptId
        this.activeAttemptId = activeAttemptId
        this.reservedDecisionId = reservedDecisionId
        this.reservedUsageId = reservedUsageId
        this.stableTurnId = stableTurnId
        this.stableRequestId = stableRequestId
        this.requestStartedAtMillis = requestStartedAtMillis
    }
}

public class ApprovalCheckpoint {
    public let approvalId: ApprovalId
    public let request: ApprovalRequest
    // Present only for nested managed-channel child review pointing back to
    // the sealed parent WaitingApproval continuation digest.
    public let parentContinuationDigest: ?String

    public init(
        approvalId: ApprovalId,
        request: ApprovalRequest,
        parentContinuationDigest!: ?String = None
    ) {
        if (let Some(digest) <- parentContinuationDigest) {
            if (!isLowerHexDigest(digest)) {
                throw IllegalArgumentException("parent continuation digest is invalid")
            }
        }
        this.approvalId = approvalId
        this.request = request
        this.parentContinuationDigest = parentContinuationDigest
    }

    public prop operationId: OperationId { get() { request.operationId } }
}

public struct ToolLoopState {
    public let consecutiveCapabilityDenials: Int64
    public let lastCapabilityDeniedTool: String

    public init(
        consecutiveCapabilityDenials!: Int64 = 0,
        lastCapabilityDeniedTool!: String = ""
    ) {
        if (consecutiveCapabilityDenials < 0) {
            throw IllegalArgumentException("capability denial count must not be negative")
        }
        this.consecutiveCapabilityDenials = consecutiveCapabilityDenials
        this.lastCapabilityDeniedTool = lastCapabilityDeniedTool
    }
}

@Derive[Equatable]
public enum ContextBoundaryPoint {
    AfterSafeCut | TurnReserved
}

public func contextBoundaryPointName(value: ContextBoundaryPoint): String {
    match (value) {
        case ContextBoundaryPoint.AfterSafeCut => "after_safe_cut"
        case ContextBoundaryPoint.TurnReserved => "turn_reserved"
    }
}

public func contextBoundaryPointFromName(value: String): ContextBoundaryPoint {
    match (value) {
        case "after_safe_cut" => ContextBoundaryPoint.AfterSafeCut
        case "turn_reserved" => ContextBoundaryPoint.TurnReserved
        case _ => throw IllegalArgumentException("unknown context boundary point: " + value)
    }
}

// Typed context-cut recovery state. Carries a single immutable ExecutionUsage
// snapshot (never a duplicate mutable counter or drain state) plus control serials.
public class ContextBoundaryState {
    public let point: ContextBoundaryPoint
    public let threadId: ThreadId
    public let epoch: Int64
    public let contextDigest: String
    public let laneDigest: String
    public let wallStartMillis: Int64
    public let usage: ExecutionUsage
    public let recentStats: RecentModelStats
    public let requestSerial: Int64
    public let turnSerial: Int64
    public let batchSerial: Int64
    public let contextReadSerial: Int64
    public let activeTurnId: ?String

    public init(
        point: ContextBoundaryPoint,
        threadId: ThreadId,
        epoch: Int64,
        contextDigest: String,
        laneDigest: String,
        wallStartMillis: Int64,
        usage: ExecutionUsage,
        recentStats!: RecentModelStats = RecentModelStats(),
        requestSerial!: Int64 = 0,
        turnSerial!: Int64 = 0,
        batchSerial!: Int64 = 0,
        contextReadSerial!: Int64 = 0,
        activeTurnId!: ?String = None
    ) {
        if (epoch < 1 || contextDigest.trimAscii() == "" || laneDigest.trimAscii() == "" ||
            wallStartMillis < 0 || usage.activeTools != 0 ||
            requestSerial < 0 || turnSerial < 0 || batchSerial < 0 || contextReadSerial < 0) {
            throw IllegalArgumentException("context boundary state is invalid")
        }
        if (let Some(turn) <- activeTurnId) {
            if (turn.trimAscii() == "") {
                throw IllegalArgumentException("active turn id in context boundary must not be empty")
            }
        }
        this.point = point
        this.threadId = threadId
        this.epoch = epoch
        this.contextDigest = contextDigest
        this.laneDigest = laneDigest
        this.wallStartMillis = wallStartMillis
        this.usage = usage
        this.recentStats = recentStats
        this.requestSerial = requestSerial
        this.turnSerial = turnSerial
        this.batchSerial = batchSerial
        this.contextReadSerial = contextReadSerial
        this.activeTurnId = activeTurnId
    }
}

public class AcceptedPhaseData {
    public let initiatorKind: String
    public let reason: String

    public init(initiatorKind!: String = "user", reason!: String = "turn_started") {
        if (initiatorKind.trimAscii() == "" || reason.trimAscii() == "") {
            throw IllegalArgumentException("accepted phase data is incomplete")
        }
        this.initiatorKind = initiatorKind.trimAscii()
        this.reason = reason.trimAscii()
    }
}

public class ContextCompilingPhaseData {
    public let reason: String
    public let previousToolSetId: ?String
    public let toolSetId: ?String
    public let boundary: ?ContextBoundaryState

    public init(
        reason!: String = "context_compiling",
        previousToolSetId!: ?String = None,
        toolSetId!: ?String = None,
        boundary!: ?ContextBoundaryState = None
    ) {
        if (reason.trimAscii() == "") {
            throw IllegalArgumentException("context compiling reason must not be empty")
        }
        this.reason = reason.trimAscii()
        this.previousToolSetId = previousToolSetId
        this.toolSetId = toolSetId
        this.boundary = boundary
    }
}

public class CheckpointPhaseData {
    public let settledAttemptId: ?ModelAttemptId
    public let settledDecisionId: ?ModelDecisionId
    public let settledApprovalId: ?ApprovalId
    public let settledOperationId: ?OperationId
    public let settledReceiptId: ?String

    public init(
        settledAttemptId!: ?ModelAttemptId = None,
        settledDecisionId!: ?ModelDecisionId = None,
        settledApprovalId!: ?ApprovalId = None,
        settledOperationId!: ?OperationId = None,
        settledReceiptId!: ?String = None
    ) {
        this.settledAttemptId = settledAttemptId
        this.settledDecisionId = settledDecisionId
        this.settledApprovalId = settledApprovalId
        this.settledOperationId = settledOperationId
        this.settledReceiptId = settledReceiptId
    }
}

public class ToolBatchContinuation {
    public let batchId: ToolBatchId
    public let nextOperationOrdinal: Int64
    public let operationIds: Array<OperationId>

    public init(
        batchId: ToolBatchId,
        nextOperationOrdinal: Int64,
        operationIds: Array<OperationId>
    ) {
        if (nextOperationOrdinal < 0 || nextOperationOrdinal > operationIds.size ||
            !uniqueOperationIds(operationIds)) {
            throw IllegalArgumentException("tool batch continuation is invalid")
        }
        this.batchId = batchId
        this.nextOperationOrdinal = nextOperationOrdinal
        this.operationIds = operationIds
    }

    public func isComplete(): Bool { nextOperationOrdinal == operationIds.size }
}

public class ExternalWaitState {
    public let handleId: ExternalHandleId
    public let kind: String
    public let payload: AgentValue

    public init(handleId: ExternalHandleId, kind: String, payload: AgentValue) {
        if (kind.trimAscii() == "" || payload.unifiedKind != ValueKind.Object) {
            throw IllegalArgumentException("external wait state is invalid")
        }
        this.handleId = handleId
        this.kind = kind.trimAscii()
        this.payload = payload
    }
}

// Single authoritative execution position expression. Phase-specific identities
// are carried directly in their legal variants so invalid combinations cannot
// be constructed.
public enum RunExecutionPhase {
    Accepted(AcceptedPhaseData)
    | ContextCompiling(ContextCompilingPhaseData)
    | ContextReady(ContextManifestId, ?ContextBoundaryState)
    | ModelEffectPending(ModelCheckpoint)
    | ModelSettling(ModelCheckpoint)
    | DecisionReady(ModelDecisionId, Array<ItemId>)
    | ToolBatchReady(ToolBatchContinuation)
    | WaitingApproval(ApprovalCheckpoint)
    | ToolEffectPending(OperationId)
    | ToolSettling(OperationId)
    | WaitingExternal(ExternalWaitState)
    | Suspended(SuspensionReason)
    | Checkpoint(CheckpointPhaseData)
    | Terminalizing
}

public func runExecutionPhaseName(value: RunExecutionPhase): String {
    match (value) {
        case RunExecutionPhase.Accepted(_) => "accepted"
        case RunExecutionPhase.ContextCompiling(_) => "context_compiling"
        case RunExecutionPhase.ContextReady(_, _) => "context_ready"
        case RunExecutionPhase.ModelEffectPending(_) => "model_effect_pending"
        case RunExecutionPhase.ModelSettling(_) => "model_settling"
        case RunExecutionPhase.DecisionReady(_, _) => "decision_ready"
        case RunExecutionPhase.ToolBatchReady(_) => "tool_batch_ready"
        case RunExecutionPhase.WaitingApproval(_) => "waiting_approval"
        case RunExecutionPhase.ToolEffectPending(_) => "tool_effect_pending"
        case RunExecutionPhase.ToolSettling(_) => "tool_settling"
        case RunExecutionPhase.WaitingExternal(_) => "waiting_external"
        case RunExecutionPhase.Suspended(_) => "suspended"
        case RunExecutionPhase.Checkpoint(_) => "checkpoint"
        case RunExecutionPhase.Terminalizing => "terminalizing"
    }
}

// Independent / parallel / background obligations that are NOT already owned
// by the single current foreground RunExecutionPhase.
public class WorkDebtSnapshot {
    public let unclaimedInputs: Array<InboxEntryId>
    public let activeAttempts: Array<ModelAttemptId>
    public let uncommittedDecisions: Array<ModelDecisionId>
    public let unsettledOperations: Array<OperationId>
    public let pendingApprovals: Array<ApprovalId>
    public let waitingExternal: Array<ExternalHandleId>
    public let activeChildRuns: Array<RunId>
    public let ownedTasks: Array<OwnedTaskId>
    public let deferredContexts: Array<DeferredContextId>

    public init(
        unclaimedInputs!: Array<InboxEntryId> = [],
        activeAttempts!: Array<ModelAttemptId> = [],
        uncommittedDecisions!: Array<ModelDecisionId> = [],
        unsettledOperations!: Array<OperationId> = [],
        pendingApprovals!: Array<ApprovalId> = [],
        waitingExternal!: Array<ExternalHandleId> = [],
        activeChildRuns!: Array<RunId> = [],
        ownedTasks!: Array<OwnedTaskId> = [],
        deferredContexts!: Array<DeferredContextId> = []
    ) {
        requireUniqueWorkDebt(unclaimedInputs, {value => value.value}, "unclaimed input")
        requireUniqueWorkDebt(activeAttempts, {value => value.value}, "active attempt")
        requireUniqueWorkDebt(uncommittedDecisions, {value => value.value}, "decision")
        requireUniqueWorkDebt(unsettledOperations, {value => value.value}, "operation")
        requireUniqueWorkDebt(pendingApprovals, {value => value.value}, "approval")
        requireUniqueWorkDebt(waitingExternal, {value => value.value}, "external wait")
        requireUniqueWorkDebt(activeChildRuns, {value => value.value}, "child Run")
        requireUniqueWorkDebt(ownedTasks, {value => value.value}, "owned task")
        requireUniqueWorkDebt(deferredContexts, {value => value.value}, "deferred context")
        this.unclaimedInputs = unclaimedInputs
        this.activeAttempts = activeAttempts
        this.uncommittedDecisions = uncommittedDecisions
        this.unsettledOperations = unsettledOperations
        this.pendingApprovals = pendingApprovals
        this.waitingExternal = waitingExternal
        this.activeChildRuns = activeChildRuns
        this.ownedTasks = ownedTasks
        this.deferredContexts = deferredContexts
    }

    public func isEmpty(): Bool {
        unclaimedInputs.isEmpty() && activeAttempts.isEmpty() &&
            uncommittedDecisions.isEmpty() && unsettledOperations.isEmpty() &&
            pendingApprovals.isEmpty() && waitingExternal.isEmpty() &&
            activeChildRuns.isEmpty() && ownedTasks.isEmpty() && deferredContexts.isEmpty()
    }
}

// Single authoritative durable execution recovery model for a Run.
public class RunContinuation {
    public let runId: RunId
    public let laneId: LaneId
    public let turnId: SemanticTurnId
    public let stepOrdinal: Int64
    public let phase: RunExecutionPhase
    public let request: ?RunRequestSnapshot
    public let compositionSnapshotId: CompositionSnapshotId
    public let modelLaneSnapshotId: ModelLaneSnapshotId
    public let contextManifestId: ?ContextManifestId
    public let toolBatch: ?ToolBatchContinuation
    public let toolLoopState: ToolLoopState
    public let workDebt: WorkDebtSnapshot
    public let recoveryPolicyVersion: UInt32
    public let digest: String

    public init(
        runId: RunId,
        laneId: LaneId,
        turnId: SemanticTurnId,
        stepOrdinal: Int64,
        phase: RunExecutionPhase,
        compositionSnapshotId: CompositionSnapshotId,
        modelLaneSnapshotId: ModelLaneSnapshotId,
        request!: ?RunRequestSnapshot = None,
        contextManifestId!: ?ContextManifestId = None,
        toolBatch!: ?ToolBatchContinuation = None,
        toolLoopState!: ToolLoopState = ToolLoopState(),
        workDebt!: WorkDebtSnapshot = WorkDebtSnapshot(),
        recoveryPolicyVersion!: UInt32 = 1u32,
        digest!: String = ""
    ) {
        if (stepOrdinal < 0 || recoveryPolicyVersion == 0u32 ||
            (digest != "" && !isLowerHexDigest(digest))) {
            throw IllegalArgumentException("run continuation is invalid")
        }
        let resolvedContextManifest: ?ContextManifestId = match (phase) {
            case RunExecutionPhase.ContextReady(manifestId, _) =>
                if (let Some(explicit) <- contextManifestId) {
                    if (explicit.value != manifestId.value) {
                        throw IllegalArgumentException("ContextReady manifest mismatch")
                    }
                }
                Some(manifestId)
            case _ => contextManifestId
        }
        let resolvedBatch: ?ToolBatchContinuation = match (phase) {
            case RunExecutionPhase.ToolBatchReady(batch) =>
                if (let Some(explicit) <- toolBatch) {
                    var idsMatch = explicit.operationIds.size == batch.operationIds.size
                    if (idsMatch) {
                        for (idx in 0..batch.operationIds.size) {
                            if (explicit.operationIds[idx].value != batch.operationIds[idx].value) {
                                idsMatch = false
                                break
                            }
                        }
                    }
                    if (explicit.batchId.value != batch.batchId.value ||
                        explicit.nextOperationOrdinal != batch.nextOperationOrdinal ||
                        !idsMatch) {
                        throw IllegalArgumentException("ToolBatchReady batch mismatch")
                    }
                }
                Some(batch)
            case _ => toolBatch
        }
        match (phase) {
            case RunExecutionPhase.DecisionReady(_, reservedItemIds) =>
                if (!uniqueItemIds(reservedItemIds)) {
                    throw IllegalArgumentException("DecisionReady reserved item ids must be unique")
                }
            case RunExecutionPhase.Terminalizing =>
                if (!workDebt.isEmpty()) {
                    throw IllegalArgumentException("Terminalizing continuation cannot retain WorkDebt")
                }
                if (let Some(batch) <- resolvedBatch) {
                    if (!batch.isComplete()) {
                        throw IllegalArgumentException("Terminalizing continuation cannot retain unfinished ToolBatch")
                    }
                }
            case _ => ()
        }
        this.runId = runId
        this.laneId = laneId
        this.turnId = turnId
        this.stepOrdinal = stepOrdinal
        this.phase = phase
        this.request = request
        this.compositionSnapshotId = compositionSnapshotId
        this.modelLaneSnapshotId = modelLaneSnapshotId
        this.contextManifestId = resolvedContextManifest
        this.toolBatch = resolvedBatch
        this.toolLoopState = toolLoopState
        this.workDebt = workDebt
        this.recoveryPolicyVersion = recoveryPolicyVersion
        this.digest = digest
    }

    public func isSealed(): Bool { isLowerHexDigest(digest) }

    public func activeAttemptId(): ?ModelAttemptId {
        match (phase) {
            case RunExecutionPhase.ModelEffectPending(cp) => Some(cp.activeAttemptId)
            case RunExecutionPhase.ModelSettling(cp) => Some(cp.activeAttemptId)
            case _ => None
        }
    }

    public func modelCheckpoint(): ?ModelCheckpoint {
        match (phase) {
            case RunExecutionPhase.ModelEffectPending(cp) => Some(cp)
            case RunExecutionPhase.ModelSettling(cp) => Some(cp)
            case _ => None
        }
    }

    public func approvalCheckpoint(): ?ApprovalCheckpoint {
        match (phase) {
            case RunExecutionPhase.WaitingApproval(cp) => Some(cp)
            case _ => None
        }
    }

    public func pendingOperationId(): ?OperationId {
        match (phase) {
            case RunExecutionPhase.WaitingApproval(cp) => Some(cp.operationId)
            case RunExecutionPhase.ToolEffectPending(opId) => Some(opId)
            case RunExecutionPhase.ToolSettling(opId) => Some(opId)
            case _ => None
        }
    }

    public func pendingApprovalId(): ?ApprovalId {
        match (phase) {
            case RunExecutionPhase.WaitingApproval(cp) => Some(cp.approvalId)
            case _ => None
        }
    }

    public func externalWait(): ?ExternalWaitState {
        match (phase) {
            case RunExecutionPhase.WaitingExternal(wait) => Some(wait)
            case _ => None
        }
    }

    public func contextBoundary(): ?ContextBoundaryState {
        match (phase) {
            case RunExecutionPhase.ContextCompiling(data) => data.boundary
            case RunExecutionPhase.ContextReady(_, boundary) => boundary
            case _ => None
        }
    }

    // Unified foreground + background work-debt check.
    public func hasPendingWork(): Bool {
        if (!workDebt.isEmpty()) { return true }
        if (let Some(batch) <- toolBatch) {
            if (!batch.isComplete()) { return true }
        }
        match (phase) {
            case RunExecutionPhase.ModelEffectPending(_) |
                 RunExecutionPhase.ModelSettling(_) |
                 RunExecutionPhase.DecisionReady(_, _) |
                 RunExecutionPhase.ToolBatchReady(_) |
                 RunExecutionPhase.WaitingApproval(_) |
                 RunExecutionPhase.ToolEffectPending(_) |
                 RunExecutionPhase.ToolSettling(_) |
                 RunExecutionPhase.WaitingExternal(_) => true
            case _ => false
        }
    }
}

func requireUniqueWorkDebt<T>(values: Array<T>, id: (T) -> String, kind: String): Unit {
    let seen = HashSet<String>()
    for (value in values) {
        let key = id(value)
        if (seen.contains(key)) {
            throw IllegalArgumentException("duplicate " + kind + " work debt")
        }
        seen.add(key)
    }
}

func uniqueOperationIds(values: Array<OperationId>): Bool {
    let seen = HashSet<String>()
    for (value in values) {
        if (seen.contains(value.value)) { return false }
        seen.add(value.value)
    }
    true
}

func uniqueItemIds(values: Array<ItemId>): Bool {
    let seen = HashSet<String>()
    for (value in values) {
        if (seen.contains(value.value)) { return false }
        seen.add(value.value)
    }
    true
}

public func isLowerHexDigest(value: String): Bool {
    if (value.size != 64) { return false }
    for (byte in value.toArray()) {
        if (!((byte >= 48 && byte <= 57) || (byte >= 97 && byte <= 102))) {
            return false
        }
    }
    true
}
