package agent_store

import json_support.*
import oros.json.*
import std.collection.*
import std.convert.*
import agent_domain.*

public const RUN_CONTINUATION_SCHEMA_VERSION: Int64 = 3

public func encodeRunRequestSnapshotPayload(snapshot: RunRequestSnapshot): (String, String) {
    let payload = encodeStoredValue(encodeRunRequestSnapshot(snapshot))
    (payload, modelPolicySha256Text(payload))
}

public func runRequestSnapshotDigest(snapshot: RunRequestSnapshot): String {
    encodeRunRequestSnapshotPayload(snapshot)[1]
}

// Single-pass splicing of the sealed "digest" field onto an encoded 15-field
// runContinuationFactValue(..., includeDigest: false) payload, eliminating a
// second full AgentValue construction and serialization pass.
func spliceSealedFactDigest(encodedWithoutDigest: String, digest: String): String {
    if (!encodedWithoutDigest.startsWith("o2:15")) {
        throw IllegalStateException("unexpected RunContinuation fact frame header")
    }
    let digestBytes = unsafe { digest.rawData() }
    "o2:16" + encodedWithoutDigest[5..] + "6:digests" + digestBytes.size.toString() + ":" + digest
}

public func sealRunContinuation(value: RunContinuation): RunContinuation {
    let requestDigest: ?String = match (value.request) {
        case Some(snapshot) => Some(runRequestSnapshotDigest(snapshot))
        case None => None
    }
    let encodedWithoutDigest = encodeStoredValue(runContinuationFactValue(value, requestDigest, false))
    copyRunContinuation(value, modelPolicySha256Text(encodedWithoutDigest))
}

// Single-pass canonical encoding returning (factPayload, requestPayload, requestDigest).
// Only the lean O(P) fact payload (containing request_snapshot_digest) is stored
// per revision in run_continuation_facts; RunRequestSnapshot is stored once in
// run_request_snapshots.
public func encodeRunContinuationFact(value: RunContinuation): (String, ?String, ?String) {
    if (!value.isSealed()) {
        throw IllegalArgumentException("RunContinuation must be sealed")
    }
    let (requestPayload, requestDigest): (?String, ?String) = match (value.request) {
        case Some(snapshot) =>
            let (payload, digest) = encodeRunRequestSnapshotPayload(snapshot)
            (Some(payload), Some(digest))
        case None => (None, None)
    }
    let encodedWithoutDigest = encodeStoredValue(runContinuationFactValue(value, requestDigest, false))
    let expected = modelPolicySha256Text(encodedWithoutDigest)
    if (expected != value.digest) {
        throw IllegalArgumentException("RunContinuation digest does not match payload")
    }
    (spliceSealedFactDigest(encodedWithoutDigest, value.digest), requestPayload, requestDigest)
}

public func encodeRunContinuation(value: RunContinuation): String {
    encodeRunContinuationFact(value)[0]
}

public func decodeRunContinuationFact(
    source: String,
    requestPayload!: ?String = None,
    expectedRequestDigest!: ?String = None
): RunContinuation {
    let root = decodeStoredValue(source, maxBytes: 16777216)
    if (continuationInt(root, "schema_version") != RUN_CONTINUATION_SCHEMA_VERSION) {
        throw IllegalStateException("unsupported RunContinuation schema version")
    }
    let phase = decodeRunExecutionPhase(
        continuationText(root, "phase"),
        continuationField(root, "phase_data")
    )
    let factRequestDigest = optionalText(root, "request_snapshot_digest", { text => text })
    if (let Some(expected) <- expectedRequestDigest) {
        if (factRequestDigest != Some(expected)) {
            throw IllegalStateException("RunContinuation request_snapshot_digest column mismatch")
        }
    }
    let request: ?RunRequestSnapshot = match (factRequestDigest) {
        case None =>
            if (requestPayload.isSome()) {
                throw IllegalStateException("unexpected RunRequestSnapshot payload when request_snapshot_digest is null")
            }
            None
        case Some(reqDigest) =>
            let rawReq = match (requestPayload) {
                case Some(value) => value
                case None => throw IllegalStateException("missing RunRequestSnapshot payload for digest " + reqDigest)
            }
            if (modelPolicySha256Text(rawReq) != reqDigest) {
                throw IllegalStateException("RunRequestSnapshot digest mismatch")
            }
            let reqValue = decodeStoredValue(rawReq, maxBytes: 16777216)
            let snap = decodeRunRequestSnapshot(reqValue)
            if (encodeStoredValue(encodeRunRequestSnapshot(snap)) != rawReq) {
                throw IllegalStateException("RunRequestSnapshot encoding is not canonical")
            }
            Some(snap)
    }
    let toolBatchValue = continuationField(root, "tool_batch")
    let toolBatch: ?ToolBatchContinuation = if (toolBatchValue.unifiedKind == ValueKind.Null) {
        None
    } else {
        Some(decodeToolBatch(toolBatchValue))
    }
    let loopValue = continuationField(root, "tool_loop_state")
    let toolLoopState = ToolLoopState(
        consecutiveCapabilityDenials: continuationInt(loopValue, "consecutive_capability_denials"),
        lastCapabilityDeniedTool: continuationText(loopValue, "last_capability_denied_tool")
    )
    let debt = continuationField(root, "work_debt")
    let recoveryVersion = parseBoundedUInt32(
        continuationInt(root, "recovery_policy_version"), "recovery_policy_version"
    )
    let decoded = RunContinuation(
        RunId(continuationText(root, "run_id")),
        LaneId(continuationText(root, "lane_id")),
        SemanticTurnId(continuationText(root, "turn_id")),
        continuationInt(root, "step_ordinal"),
        phase,
        CompositionSnapshotId(continuationText(root, "composition_snapshot_id")),
        ModelLaneSnapshotId(continuationText(root, "model_lane_snapshot_id")),
        request: request,
        contextManifestId: optionalText(root, "context_manifest_id", { text => ContextManifestId(text) }),
        toolBatch: toolBatch,
        toolLoopState: toolLoopState,
        workDebt: WorkDebtSnapshot(
            unclaimedInputs: decodeTextList(debt, "unclaimed_inputs", { text => InboxEntryId(text) }),
            activeAttempts: decodeTextList(debt, "active_attempts", { text => ModelAttemptId(text) }),
            uncommittedDecisions: decodeTextList(debt, "uncommitted_decisions", { text => ModelDecisionId(text) }),
            unsettledOperations: decodeTextList(debt, "unsettled_operations", { text => OperationId(text) }),
            pendingApprovals: decodeTextList(debt, "pending_approvals", { text => ApprovalId(text) }),
            waitingExternal: decodeTextList(debt, "waiting_external", { text => ExternalHandleId(text) }),
            activeChildRuns: decodeTextList(debt, "active_child_runs", { text => RunId(text) }),
            ownedTasks: decodeTextList(debt, "owned_tasks", { text => OwnedTaskId(text) }),
            deferredContexts: decodeTextList(debt, "deferred_contexts", { text => DeferredContextId(text) })
        ),
        recoveryPolicyVersion: recoveryVersion,
        digest: continuationText(root, "digest")
    )
    let encodedWithoutDigest = encodeStoredValue(runContinuationFactValue(decoded, factRequestDigest, false))
    if (modelPolicySha256Text(encodedWithoutDigest) != decoded.digest) {
        throw IllegalStateException("RunContinuation digest does not match payload")
    }
    if (spliceSealedFactDigest(encodedWithoutDigest, decoded.digest) != source) {
        throw IllegalStateException("RunContinuation encoding is not canonical")
    }
    decoded
}

public func runContinuationFactValue(
    value: RunContinuation,
    requestDigest: ?String,
    includeDigest: Bool
): AgentValue {
    let fields = ArrayList<ValueField>([
        ValueField("schema_version", integerValue(RUN_CONTINUATION_SCHEMA_VERSION)),
        ValueField("run_id", textValue(value.runId.value)),
        ValueField("lane_id", textValue(value.laneId.value)),
        ValueField("turn_id", textValue(value.turnId.value)),
        ValueField("step_ordinal", integerValue(value.stepOrdinal)),
        ValueField("phase", textValue(runExecutionPhaseName(value.phase))),
        ValueField("phase_data", encodeRunExecutionPhaseData(value.phase)),
        ValueField("request_snapshot_digest", optionalStringValue(requestDigest)),
        ValueField("composition_snapshot_id", textValue(value.compositionSnapshotId.value)),
        ValueField("model_lane_snapshot_id", textValue(value.modelLaneSnapshotId.value)),
        ValueField("context_manifest_id", optionalIdValue(value.contextManifestId, { item => item.value })),
        ValueField("tool_batch", match (value.toolBatch) {
            case Some(batch) => encodeToolBatch(batch)
            case None => nullValue()
        }),
        ValueField("tool_loop_state", objectValue([
            ValueField("consecutive_capability_denials", integerValue(value.toolLoopState.consecutiveCapabilityDenials)),
            ValueField("last_capability_denied_tool", textValue(value.toolLoopState.lastCapabilityDeniedTool))
        ])),
        ValueField("work_debt", workDebtValue(value.workDebt)),
        ValueField("recovery_policy_version", integerValue(Int64(value.recoveryPolicyVersion)))
    ])
    if (includeDigest) { fields.add(ValueField("digest", textValue(value.digest))) }
    objectValue(fields.toArray())
}

public func runContinuationValue(value: RunContinuation, includeDigest: Bool): AgentValue {
    let requestDigest: ?String = match (value.request) {
        case Some(snapshot) => Some(runRequestSnapshotDigest(snapshot))
        case None => None
    }
    runContinuationFactValue(value, requestDigest, includeDigest)
}

func copyRunContinuation(value: RunContinuation, digest: String): RunContinuation {
    RunContinuation(
        value.runId, value.laneId, value.turnId, value.stepOrdinal, value.phase,
        value.compositionSnapshotId, value.modelLaneSnapshotId,
        request: value.request,
        contextManifestId: value.contextManifestId,
        toolBatch: value.toolBatch,
        toolLoopState: value.toolLoopState,
        workDebt: value.workDebt,
        recoveryPolicyVersion: value.recoveryPolicyVersion,
        digest: digest
    )
}

public func encodeRunExecutionPhaseData(phase: RunExecutionPhase): AgentValue {
    match (phase) {
        case RunExecutionPhase.Accepted(data) => objectValue([
            ValueField("initiator_kind", textValue(data.initiatorKind)),
            ValueField("reason", textValue(data.reason))
        ])
        case RunExecutionPhase.ContextCompiling(data) => objectValue([
            ValueField("reason", textValue(data.reason)),
            ValueField("previous_tool_set_id", optionalStringValue(data.previousToolSetId)),
            ValueField("tool_set_id", optionalStringValue(data.toolSetId)),
            ValueField("boundary", match (data.boundary) {
                case Some(boundary) => encodeContextBoundaryState(boundary)
                case None => nullValue()
            })
        ])
        case RunExecutionPhase.ContextReady(manifestId, boundary) => objectValue([
            ValueField("context_manifest_id", textValue(manifestId.value)),
            ValueField("boundary", match (boundary) {
                case Some(state) => encodeContextBoundaryState(state)
                case None => nullValue()
            })
        ])
        case RunExecutionPhase.ModelEffectPending(cp) => encodeModelCheckpoint(cp)
        case RunExecutionPhase.ModelSettling(cp) => encodeModelCheckpoint(cp)
        case RunExecutionPhase.DecisionReady(decisionId, reservedItemIds) => objectValue([
            ValueField("decision_id", textValue(decisionId.value)),
            ValueField("reserved_item_ids", idListValue(reservedItemIds, { item => item.value }))
        ])
        case RunExecutionPhase.ToolBatchReady(batch) => encodeToolBatch(batch)
        case RunExecutionPhase.WaitingApproval(cp) => encodeApprovalCheckpoint(cp)
        case RunExecutionPhase.ToolEffectPending(opId) => objectValue([
            ValueField("operation_id", textValue(opId.value))
        ])
        case RunExecutionPhase.ToolSettling(opId) => objectValue([
            ValueField("operation_id", textValue(opId.value))
        ])
        case RunExecutionPhase.WaitingExternal(wait) => encodeExternalWait(wait)
        case RunExecutionPhase.Suspended(reason) => encodeSuspensionReason(reason)
        case RunExecutionPhase.Checkpoint(data) => objectValue([
            ValueField("settled_attempt_id", optionalIdValue(data.settledAttemptId, { item => item.value })),
            ValueField("settled_decision_id", optionalIdValue(data.settledDecisionId, { item => item.value })),
            ValueField("settled_approval_id", optionalIdValue(data.settledApprovalId, { item => item.value })),
            ValueField("settled_operation_id", optionalIdValue(data.settledOperationId, { item => item.value })),
            ValueField("settled_receipt_id", optionalStringValue(data.settledReceiptId))
        ])
        case RunExecutionPhase.Terminalizing => objectValue([])
    }
}

public func decodeRunExecutionPhase(name: String, data: AgentValue): RunExecutionPhase {
    match (name) {
        case "accepted" => RunExecutionPhase.Accepted(AcceptedPhaseData(
            initiatorKind: continuationText(data, "initiator_kind"),
            reason: continuationText(data, "reason")
        ))
        case "context_compiling" =>
            let boundaryField = continuationField(data, "boundary")
            let boundary: ?ContextBoundaryState = if (boundaryField.unifiedKind == ValueKind.Null) {
                None
            } else {
                Some(decodeContextBoundaryState(boundaryField))
            }
            RunExecutionPhase.ContextCompiling(ContextCompilingPhaseData(
                reason: continuationText(data, "reason"),
                previousToolSetId: optionalText(data, "previous_tool_set_id", { text => text }),
                toolSetId: optionalText(data, "tool_set_id", { text => text }),
                boundary: boundary
            ))
        case "context_ready" =>
            let boundaryField = continuationField(data, "boundary")
            let boundary: ?ContextBoundaryState = if (boundaryField.unifiedKind == ValueKind.Null) {
                None
            } else {
                Some(decodeContextBoundaryState(boundaryField))
            }
            RunExecutionPhase.ContextReady(
                ContextManifestId(continuationText(data, "context_manifest_id")),
                boundary
            )
        case "model_effect_pending" => RunExecutionPhase.ModelEffectPending(decodeModelCheckpoint(data))
        case "model_settling" => RunExecutionPhase.ModelSettling(decodeModelCheckpoint(data))
        case "decision_ready" => RunExecutionPhase.DecisionReady(
            ModelDecisionId(continuationText(data, "decision_id")),
            decodeTextList(data, "reserved_item_ids", { text => ItemId(text) })
        )
        case "tool_batch_ready" => RunExecutionPhase.ToolBatchReady(decodeToolBatch(data))
        case "waiting_approval" => RunExecutionPhase.WaitingApproval(decodeApprovalCheckpoint(data))
        case "tool_effect_pending" => RunExecutionPhase.ToolEffectPending(
            OperationId(continuationText(data, "operation_id"))
        )
        case "tool_settling" => RunExecutionPhase.ToolSettling(
            OperationId(continuationText(data, "operation_id"))
        )
        case "waiting_external" => RunExecutionPhase.WaitingExternal(decodeExternalWait(data))
        case "suspended" => RunExecutionPhase.Suspended(decodeSuspensionReason(data))
        case "checkpoint" => RunExecutionPhase.Checkpoint(CheckpointPhaseData(
            settledAttemptId: optionalText(data, "settled_attempt_id", { text => ModelAttemptId(text) }),
            settledDecisionId: optionalText(data, "settled_decision_id", { text => ModelDecisionId(text) }),
            settledApprovalId: optionalText(data, "settled_approval_id", { text => ApprovalId(text) }),
            settledOperationId: optionalText(data, "settled_operation_id", { text => OperationId(text) }),
            settledReceiptId: optionalText(data, "settled_receipt_id", { text => text })
        ))
        case "terminalizing" => RunExecutionPhase.Terminalizing
        case _ => throw IllegalStateException("unknown RunExecutionPhase: " + name)
    }
}

public func encodeModelCheckpoint(cp: ModelCheckpoint): AgentValue {
    objectValue([
        ValueField("semantic_request_id", textValue(cp.semanticRequestId.value)),
        ValueField("canonical_request", cp.canonicalRequest),
        ValueField("semantic_request_digest", textValue(cp.semanticRequestDigest)),
        ValueField("wire_policy_digest", textValue(cp.wirePolicyDigest)),
        ValueField("original_attempt_id", textValue(cp.originalAttemptId.value)),
        ValueField("active_attempt_id", textValue(cp.activeAttemptId.value)),
        ValueField("reserved_decision_id", textValue(cp.reservedDecisionId.value)),
        ValueField("reserved_usage_id", textValue(cp.reservedUsageId.value)),
        ValueField("stable_turn_id", textValue(cp.stableTurnId)),
        ValueField("stable_request_id", textValue(cp.stableRequestId)),
        ValueField("request_started_at_millis", integerValue(cp.requestStartedAtMillis))
    ])
}

public func decodeModelCheckpoint(value: AgentValue): ModelCheckpoint {
    ModelCheckpoint(
        SemanticModelRequestId(continuationText(value, "semantic_request_id")),
        continuationField(value, "canonical_request"),
        continuationText(value, "semantic_request_digest"),
        continuationText(value, "wire_policy_digest"),
        ModelAttemptId(continuationText(value, "original_attempt_id")),
        ModelAttemptId(continuationText(value, "active_attempt_id")),
        ModelDecisionId(continuationText(value, "reserved_decision_id")),
        UsageRecordId(continuationText(value, "reserved_usage_id")),
        continuationText(value, "stable_turn_id"),
        continuationText(value, "stable_request_id"),
        continuationInt(value, "request_started_at_millis")
    )
}

public func encodeApprovalCheckpoint(cp: ApprovalCheckpoint): AgentValue {
    objectValue([
        ValueField("approval_id", textValue(cp.approvalId.value)),
        ValueField("request", encodeApprovalRequestValue(cp.request)),
        ValueField("parent_continuation_digest", optionalStringValue(cp.parentContinuationDigest))
    ])
}

public func decodeApprovalCheckpoint(value: AgentValue): ApprovalCheckpoint {
    ApprovalCheckpoint(
        ApprovalId(continuationText(value, "approval_id")),
        decodeApprovalRequestValue(continuationField(value, "request")),
        parentContinuationDigest: optionalText(value, "parent_continuation_digest", { text => text })
    )
}

public func encodeContextBoundaryState(state: ContextBoundaryState): AgentValue {
    objectValue([
        ValueField("point", textValue(contextBoundaryPointName(state.point))),
        ValueField("thread_id", textValue(state.threadId.value)),
        ValueField("epoch", integerValue(state.epoch)),
        ValueField("context_digest", textValue(state.contextDigest)),
        ValueField("lane_digest", textValue(state.laneDigest)),
        ValueField("wall_start_millis", integerValue(state.wallStartMillis)),
        ValueField("usage", encodeExecutionUsageValue(state.usage)),
        ValueField("recent_stats", objectValue([
            ValueField("last_input_tokens", integerValue(state.recentStats.lastInputTokens)),
            ValueField("last_output_tokens", integerValue(state.recentStats.lastOutputTokens)),
            ValueField("last_request_duration_millis", integerValue(state.recentStats.lastRequestDurationMillis))
        ])),
        ValueField("request_serial", integerValue(state.requestSerial)),
        ValueField("turn_serial", integerValue(state.turnSerial)),
        ValueField("batch_serial", integerValue(state.batchSerial)),
        ValueField("context_read_serial", integerValue(state.contextReadSerial)),
        ValueField("active_turn_id", optionalStringValue(state.activeTurnId))
    ])
}

public func decodeContextBoundaryState(value: AgentValue): ContextBoundaryState {
    let recent = continuationField(value, "recent_stats")
    ContextBoundaryState(
        contextBoundaryPointFromName(continuationText(value, "point")),
        ThreadId(continuationText(value, "thread_id")),
        continuationInt(value, "epoch"),
        continuationText(value, "context_digest"),
        continuationText(value, "lane_digest"),
        continuationInt(value, "wall_start_millis"),
        decodeExecutionUsageValue(continuationField(value, "usage")),
        recentStats: RecentModelStats(
            lastInputTokens: continuationInt(recent, "last_input_tokens"),
            lastOutputTokens: continuationInt(recent, "last_output_tokens"),
            lastRequestDurationMillis: continuationInt(recent, "last_request_duration_millis")
        ),
        requestSerial: continuationInt(value, "request_serial"),
        turnSerial: continuationInt(value, "turn_serial"),
        batchSerial: continuationInt(value, "batch_serial"),
        contextReadSerial: continuationInt(value, "context_read_serial"),
        activeTurnId: optionalText(value, "active_turn_id", { text => text })
    )
}

public func encodeRunRequestSnapshot(value: RunRequestSnapshot): AgentValue {
    let capabilities = ArrayList<AgentValue>()
    for (cap in value.capabilities.values) {
        capabilities.add(encodeCapabilityValue(cap))
    }
    let images = ArrayList<AgentValue>()
    for (img in value.imageInputs) {
        images.add(encodeModelImageValue(img))
    }
    objectValue([
        ValueField("model", textValue(value.model)),
        ValueField("prompt", textValue(value.prompt)),
        ValueField("system", textValue(value.system)),
        ValueField("thinking", textValue(encodeThinkingLevelName(value.thinking))),
        ValueField("requested_policy", match (value.requestedPolicy) {
            case Some(policy) => encodeRequestedModelPolicyValue(policy)
            case None => nullValue()
        }),
        ValueField("model_capabilities_snapshot", match (value.modelCapabilitiesSnapshot) {
            case Some(snapshot) => encodeModelCapabilitiesSnapshotValue(snapshot)
            case None => nullValue()
        }),
        ValueField("resolver_version", integerValue(Int64(value.resolverVersion))),
        ValueField("capabilities", listValue(capabilities.toArray())),
        ValueField("initial_budget", encodeResourceBudgetValue(value.initialBudget)),
        ValueField("approval_mode", textValue(value.approvalMode)),
        ValueField("auto_retry", boolValue(value.autoRetry)),
        ValueField("service_tier", textValue(value.serviceTier)),
        ValueField("pricing", match (value.pricing) {
            case Some(p) => encodeModelPricingValue(p)
            case None => nullValue()
        }),
        ValueField("image_inputs", listValue(images.toArray())),
        ValueField("structured_output", match (value.structuredOutput) {
            case Some(spec) => encodeStructuredOutputSpecValue(spec)
            case None => nullValue()
        }),
        ValueField("cache_policy", textValue(encodeModelCachePolicyName(value.cachePolicy))),
        ValueField("cache_key", textValue(value.cacheKey)),
        ValueField("parallel_tool_calls", boolValue(value.parallelToolCalls)),
        ValueField("context_snapshot", value.contextSnapshotPayload),
        ValueField("context_window", integerValue(value.contextWindow)),
        ValueField("provider_safety_margin", integerValue(value.providerSafetyMargin)),
        ValueField("tool_context", value.toolContextPayload),
        ValueField("plan_context_facts", value.planContextFacts)
    ])
}

public func decodeRunRequestSnapshot(value: AgentValue): RunRequestSnapshot {
    let capValues = ArrayList<Capability>()
    for (item in continuationList(value, "capabilities")) {
        capValues.add(decodeCapabilityValue(item))
    }
    let images = ArrayList<ModelImage>()
    for (item in continuationList(value, "image_inputs")) {
        images.add(decodeModelImageValue(item))
    }
    let policyField = continuationField(value, "requested_policy")
    let requestedPolicy: ?RequestedModelPolicy = if (policyField.unifiedKind == ValueKind.Null) {
        None
    } else {
        Some(decodeRequestedModelPolicyValue(policyField))
    }
    let capSnapField = continuationField(value, "model_capabilities_snapshot")
    let capSnap: ?ModelExecutionCapabilitiesSnapshot = if (capSnapField.unifiedKind == ValueKind.Null) {
        None
    } else {
        Some(decodeModelCapabilitiesSnapshotValue(capSnapField))
    }
    let pricingField = continuationField(value, "pricing")
    let pricing: ?ModelPricing = if (pricingField.unifiedKind == ValueKind.Null) {
        None
    } else {
        Some(decodeModelPricingValue(pricingField))
    }
    let structuredField = continuationField(value, "structured_output")
    let structured: ?StructuredOutputSpec = if (structuredField.unifiedKind == ValueKind.Null) {
        None
    } else {
        Some(decodeStructuredOutputSpecValue(structuredField))
    }
    let resolverVersion = parseBoundedUInt32(
        continuationInt(value, "resolver_version"), "resolver_version"
    )
    RunRequestSnapshot(
        continuationText(value, "model"),
        continuationText(value, "prompt"),
        system: continuationText(value, "system"),
        thinking: decodeThinkingLevelName(continuationText(value, "thinking")),
        requestedPolicy: requestedPolicy,
        modelCapabilitiesSnapshot: capSnap,
        resolverVersion: resolverVersion,
        capabilities: CapabilitySet(values: capValues.toArray()),
        initialBudget: decodeResourceBudgetValue(continuationField(value, "initial_budget")),
        approvalMode: continuationText(value, "approval_mode"),
        autoRetry: continuationBool(value, "auto_retry"),
        serviceTier: continuationText(value, "service_tier"),
        pricing: pricing,
        imageInputs: images.toArray(),
        structuredOutput: structured,
        cachePolicy: decodeModelCachePolicyName(continuationText(value, "cache_policy")),
        cacheKey: continuationText(value, "cache_key"),
        parallelToolCalls: continuationBool(value, "parallel_tool_calls"),
        contextSnapshotPayload: continuationField(value, "context_snapshot"),
        contextWindow: continuationInt(value, "context_window"),
        providerSafetyMargin: continuationInt(value, "provider_safety_margin"),
        toolContextPayload: continuationField(value, "tool_context"),
        planContextFacts: continuationField(value, "plan_context_facts")
    )
}

public func encodeExecutionUsageValue(value: ExecutionUsage): AgentValue {
    let base = contextBoundaryUsageValue(value)
    if (value.settledChild.isEmpty()) {
        return base
    }
    let fields = ArrayList<ValueField>(base.fields)
    fields.add(ValueField("settled_child", objectValue([
        ValueField("input_tokens", integerValue(value.settledChild.inputTokens)),
        ValueField("output_tokens", integerValue(value.settledChild.outputTokens)),
        ValueField("reasoning_tokens", integerValue(value.settledChild.reasoningTokens)),
        ValueField("cache_read_tokens", integerValue(value.settledChild.cacheReadTokens)),
        ValueField("cache_write_tokens", integerValue(value.settledChild.cacheWriteTokens)),
        ValueField("known_cost_micros", integerValue(value.settledChild.knownCostMicros)),
        ValueField("has_unknown_cost", boolValue(value.settledChild.hasUnknownCost)),
        ValueField("has_priced_sample", boolValue(value.settledChild.hasPricedSample))
    ])))
    objectValue(fields.toArray())
}

public func decodeExecutionUsageValue(value: AgentValue): ExecutionUsage {
    match (value.field("settled_child")) {
        case None => contextBoundaryUsage(value)
        case Some(childVal) =>
            let stripped = ArrayList<ValueField>()
            for (field in value.fields where field.name != "settled_child") {
                stripped.add(field)
            }
            let base = contextBoundaryUsage(objectValue(stripped.toArray()))
            let child = SettledChildUsage(
                inputTokens: continuationInt(childVal, "input_tokens"),
                outputTokens: continuationInt(childVal, "output_tokens"),
                reasoningTokens: continuationInt(childVal, "reasoning_tokens"),
                cacheReadTokens: continuationInt(childVal, "cache_read_tokens"),
                cacheWriteTokens: continuationInt(childVal, "cache_write_tokens"),
                knownCostMicros: continuationInt(childVal, "known_cost_micros"),
                hasUnknownCost: continuationBool(childVal, "has_unknown_cost"),
                hasPricedSample: continuationBool(childVal, "has_priced_sample")
            )
            ExecutionUsage(
                workTurns: base.workTurns,
                modelRequests: base.modelRequests,
                internalModelCalls: base.internalModelCalls,
                toolCalls: base.toolCalls,
                activeTools: base.activeTools,
                inputTokens: base.inputTokens,
                outputTokens: base.outputTokens,
                reasoningTokens: base.reasoningTokens,
                cacheReadTokens: base.cacheReadTokens,
                cacheWriteTokens: base.cacheWriteTokens,
                costMicros: base.costMicros,
                hasUnknownCost: base.hasUnknownCost,
                knownCostMicros: base.knownCostMicros,
                settledChild: child
            )
    }
}

public func encodeResourceBudgetValue(value: ResourceBudget): AgentValue {
    objectValue([
        ValueField("max_work_turns", optionalIntValue(value.maxWorkTurns)),
        ValueField("max_model_requests", optionalIntValue(value.maxModelRequests)),
        ValueField("max_tool_calls", optionalIntValue(value.maxToolCalls)),
        ValueField("max_input_tokens", optionalIntValue(value.maxInputTokens)),
        ValueField("max_output_tokens", optionalIntValue(value.maxOutputTokens)),
        ValueField("max_total_tokens", optionalIntValue(value.maxTotalTokens)),
        ValueField("max_cost_micros", optionalIntValue(value.maxCostMicros)),
        ValueField("deadline_millis", optionalIntValue(value.deadlineMillis)),
        ValueField("max_wall_millis", optionalIntValue(value.maxWallMillis)),
        ValueField("max_request_input_tokens", integerValue(value.maxRequestInputTokens)),
        ValueField("max_request_output_tokens", integerValue(value.maxRequestOutputTokens)),
        ValueField("request_output_budget", objectValue([
            ValueField("hard_limit", integerValue(value.requestOutputBudget.hardLimit)),
            ValueField("min_visible_response_tokens", integerValue(value.requestOutputBudget.minVisibleResponseTokens))
        ])),
        ValueField("max_context_messages", integerValue(value.maxContextMessages)),
        ValueField("max_concurrent_tools", integerValue(value.maxConcurrentTools)),
        ValueField("max_idle_millis", integerValue(value.maxIdleMillis)),
        ValueField("max_children", integerValue(value.maxChildren)),
        ValueField("max_depth", integerValue(value.maxDepth)),
        ValueField("max_concurrent_children", integerValue(value.maxConcurrentChildren)),
        ValueField("process_limits", objectValue([
            ValueField("max_output_bytes", integerValue(value.processLimits.maxOutputBytes)),
            ValueField("address_space_bytes", integerValue(value.processLimits.addressSpaceBytes)),
            ValueField("file_size_bytes", integerValue(value.processLimits.fileSizeBytes)),
            ValueField("open_files", integerValue(value.processLimits.openFiles)),
            ValueField("processes", integerValue(value.processLimits.processes)),
            ValueField("cpu_seconds", integerValue(value.processLimits.cpuSeconds))
        ]))
    ])
}

public func decodeResourceBudgetValue(value: AgentValue): ResourceBudget {
    let outBudget = continuationField(value, "request_output_budget")
    let proc = continuationField(value, "process_limits")
    ResourceBudget(
        maxWorkTurns: optionalInt(value, "max_work_turns"),
        maxModelRequests: optionalInt(value, "max_model_requests"),
        maxToolCalls: optionalInt(value, "max_tool_calls"),
        maxInputTokens: optionalInt(value, "max_input_tokens"),
        maxOutputTokens: optionalInt(value, "max_output_tokens"),
        maxTotalTokens: optionalInt(value, "max_total_tokens"),
        maxCostMicros: optionalInt(value, "max_cost_micros"),
        deadlineMillis: optionalInt(value, "deadline_millis"),
        maxWallMillis: optionalInt(value, "max_wall_millis"),
        maxRequestInputTokens: continuationInt(value, "max_request_input_tokens"),
        maxRequestOutputTokens: continuationInt(value, "max_request_output_tokens"),
        requestOutputBudget: RequestOutputBudget(
            continuationInt(outBudget, "hard_limit"),
            minVisibleResponseTokens: continuationInt(outBudget, "min_visible_response_tokens")
        ),
        maxContextMessages: continuationInt(value, "max_context_messages"),
        maxConcurrentTools: continuationInt(value, "max_concurrent_tools"),
        maxIdleMillis: continuationInt(value, "max_idle_millis"),
        maxChildren: continuationInt(value, "max_children"),
        maxDepth: continuationInt(value, "max_depth"),
        maxConcurrentChildren: continuationInt(value, "max_concurrent_children"),
        processLimits: ExecutionResourceLimits(
            maxOutputBytes: continuationInt(proc, "max_output_bytes"),
            addressSpaceBytes: continuationInt(proc, "address_space_bytes"),
            fileSizeBytes: continuationInt(proc, "file_size_bytes"),
            openFiles: continuationInt(proc, "open_files"),
            processes: continuationInt(proc, "processes"),
            cpuSeconds: continuationInt(proc, "cpu_seconds")
        )
    )
}

public func decodeRunBudgetColumnValue(value: AgentValue): ResourceBudget {
    if (value.unifiedKind != ValueKind.Object || value.fields.isEmpty()) {
        return ResourceBudget()
    }
    if (value.field("request_output_budget").isSome() && value.field("process_limits").isSome()) {
        return decodeResourceBudgetValue(value)
    }
    // Minimal synthetic budget object (e.g. partial test fixtures)
    let defaults = ResourceBudget()
    ResourceBudget(
        maxWorkTurns: if (value.field("max_work_turns").isSome()) { optionalInt(value, "max_work_turns") } else { defaults.maxWorkTurns },
        maxModelRequests: if (value.field("max_model_requests").isSome()) { optionalInt(value, "max_model_requests") } else { defaults.maxModelRequests },
        maxToolCalls: if (value.field("max_tool_calls").isSome()) { optionalInt(value, "max_tool_calls") } else { defaults.maxToolCalls },
        maxInputTokens: if (value.field("max_input_tokens").isSome()) { optionalInt(value, "max_input_tokens") } else { defaults.maxInputTokens },
        maxOutputTokens: if (value.field("max_output_tokens").isSome()) { optionalInt(value, "max_output_tokens") } else { defaults.maxOutputTokens },
        maxTotalTokens: if (value.field("max_total_tokens").isSome()) { optionalInt(value, "max_total_tokens") } else { defaults.maxTotalTokens },
        maxCostMicros: if (value.field("max_cost_micros").isSome()) { optionalInt(value, "max_cost_micros") } else { defaults.maxCostMicros },
        deadlineMillis: if (value.field("deadline_millis").isSome()) { optionalInt(value, "deadline_millis") } else { defaults.deadlineMillis },
        maxWallMillis: if (value.field("max_wall_millis").isSome()) { optionalInt(value, "max_wall_millis") } else { defaults.maxWallMillis },
        maxRequestInputTokens: if (value.field("max_request_input_tokens").isSome()) { continuationInt(value, "max_request_input_tokens") } else { defaults.maxRequestInputTokens },
        maxRequestOutputTokens: if (value.field("max_request_output_tokens").isSome()) { continuationInt(value, "max_request_output_tokens") } else { defaults.maxRequestOutputTokens },
        maxConcurrentTools: if (value.field("max_concurrent_tools").isSome()) { continuationInt(value, "max_concurrent_tools") } else { defaults.maxConcurrentTools }
    )
}

func parseBoundedUInt32(value: Int64, label: String): UInt32 {
    if (value < 1 || value > 4294967295) {
        throw IllegalStateException("out-of-range UInt32 for " + label + ": " + value.toString())
    }
    UInt32(value)
}

public func encodeSuspensionReason(reason: SuspensionReason): AgentValue {
    match (reason) {
        case SuspensionReason.BudgetExceeded(violation) => objectValue([
            ValueField("kind", textValue("budget_exceeded")),
            ValueField("dimension", textValue(budgetDimensionName(violation.dimension))),
            ValueField("limit", integerValue(violation.limit)),
            ValueField("observed", integerValue(violation.observed)),
            ValueField("code", textValue(violation.code))
        ])
        case SuspensionReason.UserRequested(detail) => objectValue([
            ValueField("kind", textValue("user_requested")),
            ValueField("detail", textValue(detail))
        ])
    }
}

public func decodeSuspensionReason(value: AgentValue): SuspensionReason {
    match (continuationText(value, "kind")) {
        case "budget_exceeded" => SuspensionReason.BudgetExceeded(BudgetViolation(
            budgetDimensionFromName(continuationText(value, "dimension")),
            continuationInt(value, "limit"),
            continuationInt(value, "observed"),
            continuationText(value, "code")
        ))
        case "user_requested" => SuspensionReason.UserRequested(continuationText(value, "detail"))
        case other => throw IllegalStateException("unknown SuspensionReason kind: " + other)
    }
}

public func encodeApprovalRequestValue(value: ApprovalRequest): AgentValue {
    objectValue([
        ValueField("operation_id", textValue(value.operationId.value)),
        ValueField("call_id", textValue(value.callId)),
        ValueField("tool_name", textValue(value.toolName)),
        ValueField("capability", encodeCapabilityValue(value.capability)),
        ValueField("preview", value.preview),
        ValueField("session_id", textValue(value.sessionId)),
        ValueField("argument_hash", textValue(value.argumentHash)),
        ValueField("risk_flags", encodeStringList(value.riskFlags)),
        ValueField("review", match (value.review) {
            case Some(r) => objectValue([
                ValueField("decision", textValue(match (r.decision) {
                    case ApprovalReviewDecision.Approve => "approve"
                    case ApprovalReviewDecision.Deny => "deny"
                    case ApprovalReviewDecision.AskUser => "ask_user"
                })),
                ValueField("reason", textValue(r.reason)),
                ValueField("risk_level", textValue(r.riskLevel)),
                ValueField("reviewer_model", textValue(r.reviewerModel)),
                ValueField("latency_millis", integerValue(r.latencyMillis)),
                ValueField("failure_type", textValue(r.failureType)),
                ValueField("approved_capabilities", encodeStringList(r.approvedCapabilities))
            ])
            case None => nullValue()
        }),
        ValueField("metadata", encodeToolApprovalMetadataValue(value.metadata)),
        ValueField("decision_source", textValue(approvalDecisionSourceName(value.decisionSource))),
        ValueField("session_approval_allowed", boolValue(value.sessionApprovalAllowed))
    ])
}

public func decodeApprovalRequestValue(value: AgentValue): ApprovalRequest {
    let capability = decodeCapabilityValue(continuationField(value, "capability"))
    let reviewField = continuationField(value, "review")
    let review: ?ApprovalReview = if (reviewField.unifiedKind == ValueKind.Null) {
        None
    } else {
        let decision = match (continuationText(reviewField, "decision")) {
            case "approve" => ApprovalReviewDecision.Approve
            case "deny" => ApprovalReviewDecision.Deny
            case "ask_user" => ApprovalReviewDecision.AskUser
            case other => throw IllegalStateException("unknown approval review decision: " + other)
        }
        Some(ApprovalReview(
            decision,
            continuationText(reviewField, "reason"),
            continuationText(reviewField, "risk_level"),
            continuationText(reviewField, "reviewer_model"),
            latencyMillis: continuationInt(reviewField, "latency_millis"),
            failureType: continuationText(reviewField, "failure_type"),
            approvedCapabilities: decodeTextList(reviewField, "approved_capabilities", { t => t })
        ))
    }
    let decisionSource = match (continuationText(value, "decision_source")) {
        case "static_policy" => ApprovalDecisionSource.StaticPolicy
        case "session_grant" => ApprovalDecisionSource.SessionGrant
        case "ai_reviewer" => ApprovalDecisionSource.AiReviewer
        case "hard_deny" => ApprovalDecisionSource.HardDeny
        case "user" => ApprovalDecisionSource.User
        case other => throw IllegalStateException("unknown approval decision source: " + other)
    }
    ApprovalRequest(
        OperationId(continuationText(value, "operation_id")),
        continuationText(value, "call_id"),
        continuationText(value, "tool_name"),
        capability,
        preview: continuationField(value, "preview"),
        sessionId: continuationText(value, "session_id"),
        argumentHash: continuationText(value, "argument_hash"),
        riskFlags: decodeTextList(value, "risk_flags", { t => t }),
        review: review,
        metadata: decodeToolApprovalMetadataValue(continuationField(value, "metadata")),
        decisionSource: decisionSource,
        sessionApprovalAllowed: continuationBool(value, "session_approval_allowed")
    )
}

func encodeToolApprovalMetadataValue(value: ToolApprovalMetadata): AgentValue {
    objectValue([
        ValueField("capability_label", textValue(value.capabilityLabel)),
        ValueField("assessment", objectValue([
            ValueField("level", textValue(approvalRiskLevelName(value.assessment.level))),
            ValueField("flags", encodeStringList(value.assessment.flags)),
            ValueField("reasons", encodeStringList(value.assessment.reasons))
        ])),
        ValueField("grant_scope", objectValue([
            ValueField("capability", textValue(value.grantScope.capability)),
            ValueField("path_prefix", textValue(value.grantScope.pathPrefix)),
            ValueField("tool_name", textValue(value.grantScope.toolName)),
            ValueField("host", textValue(value.grantScope.host)),
            ValueField("session_only", boolValue(value.grantScope.sessionOnly))
        ])),
        ValueField("write_summary", match (value.writeSummary) {
            case Some(s) => objectValue([
                ValueField("path", textValue(s.path)),
                ValueField("action", textValue(s.action)),
                ValueField("exists", boolValue(s.exists)),
                ValueField("bytes", integerValue(s.bytes)),
                ValueField("lines", integerValue(s.lines)),
                ValueField("language", textValue(s.language)),
                ValueField("preview", encodeStringList(s.preview)),
                ValueField("truncated", boolValue(s.truncated)),
                ValueField("content_hash", textValue(s.contentHash)),
                ValueField("before_bytes", integerValue(s.beforeBytes)),
                ValueField("added_lines", integerValue(s.addedLines)),
                ValueField("removed_lines", integerValue(s.removedLines))
            ])
            case None => nullValue()
        }),
        ValueField("session_approval_allowed", boolValue(value.sessionApprovalAllowed))
    ])
}

func decodeToolApprovalMetadataValue(value: AgentValue): ToolApprovalMetadata {
    let assessmentObj = continuationField(value, "assessment")
    let level = match (continuationText(assessmentObj, "level")) {
        case "low" => ApprovalRiskLevel.Low
        case "medium" => ApprovalRiskLevel.Medium
        case "high" => ApprovalRiskLevel.High
        case "critical" => ApprovalRiskLevel.Critical
        case other => throw IllegalStateException("unknown risk level: " + other)
    }
    let assessment = RiskAssessment(
        level,
        flags: decodeTextList(assessmentObj, "flags", { t => t }),
        reasons: decodeTextList(assessmentObj, "reasons", { t => t })
    )
    let scopeObj = continuationField(value, "grant_scope")
    let grantScope = ApprovalGrantScope(
        continuationText(scopeObj, "capability"),
        pathPrefix: continuationText(scopeObj, "path_prefix"),
        toolName: continuationText(scopeObj, "tool_name"),
        host: continuationText(scopeObj, "host"),
        sessionOnly: continuationBool(scopeObj, "session_only")
    )
    let summaryField = continuationField(value, "write_summary")
    let summary: ?WriteApprovalSummary = if (summaryField.unifiedKind == ValueKind.Null) {
        None
    } else {
        Some(WriteApprovalSummary(
            continuationText(summaryField, "path"),
            continuationText(summaryField, "action"),
            continuationBool(summaryField, "exists"),
            continuationInt(summaryField, "bytes"),
            continuationInt(summaryField, "lines"),
            language: continuationText(summaryField, "language"),
            preview: decodeTextList(summaryField, "preview", { t => t }),
            truncated: continuationBool(summaryField, "truncated"),
            contentHash: continuationText(summaryField, "content_hash"),
            beforeBytes: continuationInt(summaryField, "before_bytes"),
            addedLines: continuationInt(summaryField, "added_lines"),
            removedLines: continuationInt(summaryField, "removed_lines")
        ))
    }
    ToolApprovalMetadata(
        continuationText(value, "capability_label"),
        assessment,
        grantScope,
        writeSummary: summary,
        sessionApprovalAllowed: continuationBool(value, "session_approval_allowed")
    )
}

public func encodeCapabilityValue(value: Capability): AgentValue {
    objectValue([
        ValueField("kind", textValue(encodeCapabilityKindName(value.kind))),
        ValueField("resource", textValue(value.resource))
    ])
}

public func decodeCapabilityValue(value: AgentValue): Capability {
    Capability(
        decodeCapabilityKindName(continuationText(value, "kind")),
        resource: continuationText(value, "resource")
    )
}

func encodeCapabilityKindName(kind: CapabilityKind): String {
    match (kind) {
        case CapabilityKind.WorkspaceRead => "workspace_read"
        case CapabilityKind.WorkspaceWrite => "workspace_write"
        case CapabilityKind.ProcessSpawn => "process_spawn"
        case CapabilityKind.NetworkAccess => "network_access"
        case CapabilityKind.PeerMessage => "peer_message"
        case CapabilityKind.Delegate => "delegate"
        case CapabilityKind.ExtensionInvoke => "extension_invoke"
    }
}

func decodeCapabilityKindName(value: String): CapabilityKind {
    match (value) {
        case "workspace_read" => CapabilityKind.WorkspaceRead
        case "workspace_write" => CapabilityKind.WorkspaceWrite
        case "process_spawn" => CapabilityKind.ProcessSpawn
        case "network_access" => CapabilityKind.NetworkAccess
        case "peer_message" => CapabilityKind.PeerMessage
        case "delegate" => CapabilityKind.Delegate
        case "extension_invoke" => CapabilityKind.ExtensionInvoke
        case other => throw IllegalStateException("unknown capability kind: " + other)
    }
}

func encodeModelImageValue(value: ModelImage): AgentValue {
    objectValue([
        ValueField("source_kind", textValue(match (value.sourceKind) {
            case ModelImageSourceKind.Url => "url"
            case ModelImageSourceKind.Base64 => "base64"
        })),
        ValueField("data", textValue(value.data)),
        ValueField("media_type", textValue(value.mediaType)),
        ValueField("detail", textValue(match (value.detail) {
            case ModelImageDetail.Auto => "auto"
            case ModelImageDetail.Low => "low"
            case ModelImageDetail.High => "high"
        }))
    ])
}

func decodeModelImageValue(value: AgentValue): ModelImage {
    let sourceKind = match (continuationText(value, "source_kind")) {
        case "url" => ModelImageSourceKind.Url
        case "base64" => ModelImageSourceKind.Base64
        case other => throw IllegalStateException("unknown model image source kind: " + other)
    }
    let detail = match (continuationText(value, "detail")) {
        case "auto" => ModelImageDetail.Auto
        case "low" => ModelImageDetail.Low
        case "high" => ModelImageDetail.High
        case other => throw IllegalStateException("unknown model image detail: " + other)
    }
    ModelImage(
        sourceKind,
        continuationText(value, "data"),
        mediaType: continuationText(value, "media_type"),
        detail: detail
    )
}

func encodeRequestedModelPolicyValue(value: RequestedModelPolicy): AgentValue {
    objectValue([
        ValueField("user_requested_thinking", match (value.userRequestedThinking) {
            case Some(level) => textValue(encodeThinkingLevelName(level))
            case None => nullValue()
        }),
        ValueField("policy_requested_thinking", textValue(encodeThinkingLevelName(value.policyRequestedThinking))),
        ValueField("thinking_source", textValue(match (value.thinkingSource) {
            case ThinkingPreferenceSource.ExplicitUser => "explicit_user"
            case ThinkingPreferenceSource.ModePreference => "mode_preference"
            case ThinkingPreferenceSource.ModelDefault => "model_default"
        })),
        ValueField("output_hard_limit", integerValue(value.requestOutputBudget.hardLimit)),
        ValueField("min_visible_response_tokens", integerValue(value.requestOutputBudget.minVisibleResponseTokens))
    ])
}

func decodeRequestedModelPolicyValue(value: AgentValue): RequestedModelPolicy {
    let userField = continuationField(value, "user_requested_thinking")
    let userThinking: ?ThinkingLevel = if (userField.unifiedKind == ValueKind.Null) {
        None
    } else {
        Some(decodeThinkingLevelName(continuationTextValue(userField, "user_requested_thinking")))
    }
    let source = match (continuationText(value, "thinking_source")) {
        case "explicit_user" => ThinkingPreferenceSource.ExplicitUser
        case "mode_preference" => ThinkingPreferenceSource.ModePreference
        case "model_default" => ThinkingPreferenceSource.ModelDefault
        case other => throw IllegalStateException("unknown thinking preference source: " + other)
    }
    RequestedModelPolicy(
        decodeThinkingLevelName(continuationText(value, "policy_requested_thinking")),
        RequestOutputBudget(
            continuationInt(value, "output_hard_limit"),
            minVisibleResponseTokens: continuationInt(value, "min_visible_response_tokens")
        ),
        userRequestedThinking: userThinking,
        thinkingSource: source
    )
}

func encodeModelCapabilitiesSnapshotValue(value: ModelExecutionCapabilitiesSnapshot): AgentValue {
    let levels = ArrayList<AgentValue>()
    for (level in value.thinking.supportedLevels) {
        levels.add(textValue(encodeThinkingLevelName(level)))
    }
    let tiers = ArrayList<AgentValue>()
    for (tier in value.thinking.budgetTiers) {
        tiers.add(objectValue([
            ValueField("level", textValue(encodeThinkingLevelName(tier.level))),
            ValueField("budget_tokens", integerValue(tier.budgetTokens))
        ]))
    }
    let encoded = objectValue([
        ValueField("snapshot_schema_version", integerValue(Int64(value.snapshotSchemaVersion))),
        ValueField("model_id", textValue(value.modelId)),
        ValueField("thinking_mode", textValue(match (value.thinking.mode) {
            case ThinkingControlMode.NoThinking => "none"
            case ThinkingControlMode.Toggle => "toggle"
            case ThinkingControlMode.Effort => "effort"
            case ThinkingControlMode.Budget => "budget"
            case ThinkingControlMode.Adaptive => "adaptive"
        })),
        ValueField("supported_levels", listValue(levels.toArray())),
        ValueField("budget_tiers", listValue(tiers.toArray())),
        ValueField("model_max_output_tokens", integerValue(value.modelMaxOutputTokens)),
        ValueField("endpoint_max_output_tokens", optionalIntValue(value.endpointMaxOutputTokens)),
        ValueField("capability_fingerprint", textValue(value.capabilityFingerprint))
    ])
    if (value.configurationDigest != "") {
        encoded.put("configuration_digest", textValue(value.configurationDigest))
    }
    encoded
}

func decodeModelCapabilitiesSnapshotValue(value: AgentValue): ModelExecutionCapabilitiesSnapshot {
    let mode = match (continuationText(value, "thinking_mode")) {
        case "none" => ThinkingControlMode.NoThinking
        case "toggle" => ThinkingControlMode.Toggle
        case "effort" => ThinkingControlMode.Effort
        case "budget" => ThinkingControlMode.Budget
        case "adaptive" => ThinkingControlMode.Adaptive
        case other => throw IllegalStateException("unknown thinking control mode: " + other)
    }
    let levels = ArrayList<ThinkingLevel>()
    for (item in continuationList(value, "supported_levels")) {
        levels.add(decodeThinkingLevelName(continuationTextValue(item, "supported_levels")))
    }
    let tiers = ArrayList<ThinkingBudgetTier>()
    for (item in continuationList(value, "budget_tiers")) {
        tiers.add(ThinkingBudgetTier(
            decodeThinkingLevelName(continuationText(item, "level")),
            continuationInt(item, "budget_tokens")
        ))
    }
    let configDigest = match (value.field("configuration_digest")) {
        case Some(item) => continuationTextValue(item, "configuration_digest")
        case None => ""
    }
    let thinkingCaps = match (mode) {
        case ThinkingControlMode.NoThinking | ThinkingControlMode.Toggle =>
            ThinkingCapabilities(mode)
        case _ =>
            ThinkingCapabilities(mode, supportedLevels: levels.toArray(), budgetTiers: tiers.toArray())
    }
    let schemaVersion = parseBoundedUInt32(
        continuationInt(value, "snapshot_schema_version"), "snapshot_schema_version"
    )
    ModelExecutionCapabilitiesSnapshot(
        continuationText(value, "model_id"),
        thinkingCaps,
        continuationInt(value, "model_max_output_tokens"),
        endpointMaxOutputTokens: optionalInt(value, "endpoint_max_output_tokens"),
        capabilityFingerprint: continuationText(value, "capability_fingerprint"),
        snapshotSchemaVersion: schemaVersion,
        configurationDigest: configDigest
    )
}

func encodeModelPricingValue(value: ModelPricing): AgentValue {
    objectValue([
        ValueField("input_micros_per_million", optionalIntValue(value.inputMicrosPerMillion)),
        ValueField("output_micros_per_million", optionalIntValue(value.outputMicrosPerMillion)),
        ValueField("cache_read_micros_per_million", optionalIntValue(value.cacheReadMicrosPerMillion)),
        ValueField("cache_write_micros_per_million", optionalIntValue(value.cacheWriteMicrosPerMillion))
    ])
}

func decodeModelPricingValue(value: AgentValue): ModelPricing {
    ModelPricing(
        inputMicrosPerMillion: optionalInt(value, "input_micros_per_million"),
        outputMicrosPerMillion: optionalInt(value, "output_micros_per_million"),
        cacheReadMicrosPerMillion: optionalInt(value, "cache_read_micros_per_million"),
        cacheWriteMicrosPerMillion: optionalInt(value, "cache_write_micros_per_million")
    )
}

func encodeStructuredOutputSpecValue(value: StructuredOutputSpec): AgentValue {
    objectValue([
        ValueField("name", textValue(value.name)),
        ValueField("description", textValue(value.description)),
        ValueField("schema", value.schema),
        ValueField("strict", boolValue(value.strict))
    ])
}

func decodeStructuredOutputSpecValue(value: AgentValue): StructuredOutputSpec {
    StructuredOutputSpec(
        continuationText(value, "name"),
        continuationField(value, "schema"),
        description: continuationText(value, "description"),
        strict: continuationBool(value, "strict")
    )
}

func encodeThinkingLevelName(value: ThinkingLevel): String {
    modelPolicyThinkingLevelName(value)
}

func decodeThinkingLevelName(value: String): ThinkingLevel {
    match (value) {
        case "off" => ThinkingLevel.Off
        case "minimal" => ThinkingLevel.Minimal
        case "low" => ThinkingLevel.Low
        case "medium" => ThinkingLevel.Medium
        case "high" => ThinkingLevel.High
        case "xhigh" => ThinkingLevel.XHigh
        case "max" => ThinkingLevel.Max
        case other => throw IllegalStateException("unknown thinking level: " + other)
    }
}

func encodeModelCachePolicyName(value: ModelCachePolicy): String {
    match (value) {
        case ModelCachePolicy.Default => "default"
        case ModelCachePolicy.StablePrefix => "stable_prefix"
    }
}

func decodeModelCachePolicyName(value: String): ModelCachePolicy {
    match (value) {
        case "default" => ModelCachePolicy.Default
        case "stable_prefix" => ModelCachePolicy.StablePrefix
        case other => throw IllegalStateException("unknown model cache policy: " + other)
    }
}

func encodeToolBatch(batch: ToolBatchContinuation): AgentValue {
    objectValue([
        ValueField("batch_id", textValue(batch.batchId.value)),
        ValueField("next_operation_ordinal", integerValue(batch.nextOperationOrdinal)),
        ValueField("operation_ids", idListValue(batch.operationIds, { item => item.value }))
    ])
}

func decodeToolBatch(value: AgentValue): ToolBatchContinuation {
    let operationIds = ArrayList<OperationId>()
    for (item in continuationList(value, "operation_ids")) {
        operationIds.add(OperationId(continuationTextValue(item, "tool batch operation id")))
    }
    ToolBatchContinuation(
        ToolBatchId(continuationText(value, "batch_id")),
        continuationInt(value, "next_operation_ordinal"),
        operationIds.toArray()
    )
}

func encodeExternalWait(wait: ExternalWaitState): AgentValue {
    objectValue([
        ValueField("handle_id", textValue(wait.handleId.value)),
        ValueField("kind", textValue(wait.kind)),
        ValueField("payload", wait.payload)
    ])
}

func decodeExternalWait(value: AgentValue): ExternalWaitState {
    ExternalWaitState(
        ExternalHandleId(continuationText(value, "handle_id")),
        continuationText(value, "kind"),
        continuationField(value, "payload")
    )
}

func workDebtValue(value: WorkDebtSnapshot): AgentValue {
    objectValue([
        ValueField("unclaimed_inputs", idListValue(value.unclaimedInputs, { item => item.value })),
        ValueField("active_attempts", idListValue(value.activeAttempts, { item => item.value })),
        ValueField("uncommitted_decisions", idListValue(value.uncommittedDecisions, { item => item.value })),
        ValueField("unsettled_operations", idListValue(value.unsettledOperations, { item => item.value })),
        ValueField("pending_approvals", idListValue(value.pendingApprovals, { item => item.value })),
        ValueField("waiting_external", idListValue(value.waitingExternal, { item => item.value })),
        ValueField("active_child_runs", idListValue(value.activeChildRuns, { item => item.value })),
        ValueField("owned_tasks", idListValue(value.ownedTasks, { item => item.value })),
        ValueField("deferred_contexts", idListValue(value.deferredContexts, { item => item.value }))
    ])
}

func optionalIdValue<T>(value: ?T, id: (T) -> String): AgentValue {
    match (value) {
        case Some(item) => textValue(id(item))
        case None => nullValue()
    }
}

func optionalStringValue(value: ?String): AgentValue {
    match (value) {
        case Some(text) => textValue(text)
        case None => nullValue()
    }
}

func optionalIntValue(value: ?Int64): AgentValue {
    match (value) {
        case Some(number) => integerValue(number)
        case None => nullValue()
    }
}

func encodeStringList(values: Array<String>): AgentValue {
    let result = ArrayList<AgentValue>()
    for (value in values) { result.add(textValue(value)) }
    listValue(result.toArray())
}

func idListValue<T>(values: Array<T>, id: (T) -> String): AgentValue {
    let result = ArrayList<AgentValue>()
    for (value in values) { result.add(textValue(id(value))) }
    listValue(result.toArray())
}

func optionalText<T>(value: AgentValue, name: String, factory: (String) -> T): ?T {
    let field = continuationField(value, name)
    if (field.unifiedKind == ValueKind.Null) { None } else {
        Some(factory(continuationTextValue(field, name)))
    }
}

func optionalInt(value: AgentValue, name: String): ?Int64 {
    let field = continuationField(value, name)
    if (field.unifiedKind == ValueKind.Null) { None } else {
        if (field.unifiedKind != ValueKind.Number) {
            throw IllegalStateException("RunContinuation optional integer expected: " + name)
        }
        try { Some(Int64.parse(field.asNumberText())) } catch (_: Exception) {
            throw IllegalStateException("RunContinuation optional integer is invalid: " + name)
        }
    }
}

func decodeTextList<T>(value: AgentValue, name: String, factory: (String) -> T): Array<T> {
    let result = ArrayList<T>()
    for (item in continuationList(value, name)) {
        result.add(factory(continuationTextValue(item, name)))
    }
    result.toArray()
}

func continuationField(value: AgentValue, name: String): AgentValue {
    if (value.unifiedKind != ValueKind.Object) {
        throw IllegalStateException("RunContinuation object expected")
    }
    for (field in value.fields where field.name == name) { return field.value }
    throw IllegalStateException("RunContinuation field is missing: " + name)
}

func continuationText(value: AgentValue, name: String): String {
    continuationTextValue(continuationField(value, name), name)
}

func continuationTextValue(value: AgentValue, name: String): String {
    if (value.unifiedKind != ValueKind.Text) {
        throw IllegalStateException("RunContinuation text expected: " + name)
    }
    value.text
}

func continuationBool(value: AgentValue, name: String): Bool {
    let field = continuationField(value, name)
    if (field.unifiedKind != ValueKind.Boolean) {
        throw IllegalStateException("RunContinuation boolean expected: " + name)
    }
    field.asBool()
}

func continuationInt(value: AgentValue, name: String): Int64 {
    let field = continuationField(value, name)
    if (field.unifiedKind != ValueKind.Number) {
        throw IllegalStateException("RunContinuation integer expected: " + name)
    }
    try { Int64.parse(field.asNumberText()) } catch (_: Exception) {
        throw IllegalStateException("RunContinuation integer is invalid: " + name)
    }
}

func continuationList(value: AgentValue, name: String): Array<AgentValue> {
    let field = continuationField(value, name)
    if (field.unifiedKind != ValueKind.List) {
        throw IllegalStateException("RunContinuation list expected: " + name)
    }
    field.items.toArray()
}
