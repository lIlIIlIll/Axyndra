package agent_store

import agent_domain.*
import agent_runtime.*
import oros.json.*
import json_support.*
import std.collection.*
import std.convert.*

public func withContextBoundaryState(
    value: RunContinuation,
    boundary: ContextBoundaryState
): RunContinuation {
    let nextPhase: RunExecutionPhase = match (value.phase) {
        case RunExecutionPhase.ContextCompiling(data) =>
            RunExecutionPhase.ContextCompiling(ContextCompilingPhaseData(
                reason: data.reason,
                previousToolSetId: data.previousToolSetId,
                toolSetId: data.toolSetId,
                boundary: Some(boundary)
            ))
        case RunExecutionPhase.ContextReady(manifestId, _) =>
            RunExecutionPhase.ContextReady(manifestId, Some(boundary))
        case _ => throw IllegalStateException("ContextBoundaryState is only valid in ContextCompiling or ContextReady")
    }
    let result = sealRunContinuation(RunContinuation(
        value.runId, value.laneId, value.turnId, value.stepOrdinal, nextPhase,
        value.compositionSnapshotId, value.modelLaneSnapshotId,
        request: value.request,
        contextManifestId: value.contextManifestId,
        toolBatch: value.toolBatch,
        toolLoopState: value.toolLoopState,
        workDebt: value.workDebt,
        recoveryPolicyVersion: value.recoveryPolicyVersion
    ))
    let _ = RunContextBoundary(result)
    result
}

// Re-read canonical SQL inside the caller's transaction. This data check is
// never a Source or permission to replay unknown execution/cleanup obligations.
public func requireContextBoundaryCurrent(tx: SqliteTransaction, expected: RunContextBoundary): RunContextBoundary {
    let v = expected.continuation
    let rows = tx.query("SELECT f.payload,c.digest,r.thread_id,r.epoch,r.lane_snapshot,r.skill_snapshot,b.snapshot_id,f.request_snapshot_digest,s.payload " +
        "FROM run_continuations c JOIN run_continuation_facts f ON f.run_id=c.run_id AND f.revision=c.revision " +
        "LEFT JOIN run_request_snapshots s ON s.run_id=f.run_id AND s.snapshot_digest=f.request_snapshot_digest " +
        "JOIN runs r ON r.id=c.run_id JOIN turns turn ON turn.id=r.turn_id " +
        "JOIN threads t ON t.id=r.thread_id JOIN run_composition_bindings b ON b.run_id=r.id " +
        "WHERE r.id=? AND r.turn_id=? AND r.state='running' AND r.finished_at_millis IS NULL " +
        "AND turn.state='active' AND turn.active_run_id=r.id AND t.active_turn_id=turn.id " +
        "AND f.thread_id=r.thread_id AND f.commit_sequence=c.updated_commit_sequence AND f.digest=c.digest",
        [SqlParameter.Text(v.runId.value), SqlParameter.Text(v.turnId.value)])
    let (expectedFactPayload, expectedReqPayload, expectedReqDigest) = encodeRunContinuationFact(v)
    if (rows.size != 1 || rows[0].required(1) != v.digest || rows[0].required(0) != expectedFactPayload ||
        rows[0][7] != expectedReqDigest || rows[0][8] != expectedReqPayload) {
        throw IllegalStateException("context boundary current revision changed") }
    let actual = RunContextBoundary(decodeRunContinuationFact(
        rows[0].required(0),
        requestPayload: rows[0][8],
        expectedRequestDigest: rows[0][7]
    ))
    let state = actual.state
    if (rows[0].required(2) != state.threadId.value ||
        rows[0].required(3) != state.epoch.toString() ||
        rows[0].required(6) != v.compositionSnapshotId.value ||
        contextReadProjectionDigest(contextSnapshotFromValue(decodeStoredValue(rows[0].required(5)))) != state.contextDigest ||
        modelPolicySha256Text(canonicalAgentValue(decodeStoredValue(rows[0].required(4)))) != state.laneDigest) {
        throw IllegalStateException("context boundary owner, lane, composition or context changed") }
    requireUserOrConsumedContinuation(tx, ThreadId(rows[0].required(2)), v.turnId, v.runId, state.epoch)
    let debt = v.workDebt
    if (!debt.isEmpty() || v.pendingOperationId().isSome() ||
        v.pendingApprovalId().isSome() || v.externalWait().isSome() || v.activeAttemptId().isSome()) {
        throw IllegalStateException("context.boundary_durable_resource_owner_unavailable") }
    if (!tx.query("SELECT o.id FROM operations o LEFT JOIN operation_receipts receipt ON receipt.operation_id=o.id WHERE o.run_id=? AND (o.state!='committed' OR receipt.id IS NULL)",
        [SqlParameter.Text(v.runId.value)]).isEmpty() ||
        !tx.query("SELECT id FROM model_attempts WHERE run_id=? AND (lifecycle IN ('created','streaming') OR completed_at_millis IS NULL)",
            [SqlParameter.Text(v.runId.value)]).isEmpty() ||
        !tx.query("SELECT d.id FROM model_decisions d JOIN model_attempts a ON a.id=d.attempt_id " +
            "WHERE a.run_id=? AND d.validation_status='validated' AND d.canonical_committed_at_millis IS NULL",
            [SqlParameter.Text(v.runId.value)]).isEmpty()) {
        throw IllegalStateException("context boundary cannot restart unknown effects") }
    let pending = HashSet<String>()
    for (row in tx.query("SELECT payload FROM items WHERE thread_id=? AND turn_id=? " +
        "AND kind IN ('tool_call','tool_result') ORDER BY ordinal", [SqlParameter.Text(state.threadId.value), SqlParameter.Text(v.turnId.value)])) {
        match (decodeStoredThreadContent(row.required(0))) {
            case ThreadItemContent.ToolCall(id, _, _) =>
                if (pending.contains(id.value)) { throw IllegalStateException("duplicate canonical call at context recovery") }
                pending.add(id.value)
            case ThreadItemContent.ToolResult(id, _, _, _, _) => pending.remove(id.value)
            case _ => throw IllegalStateException("invalid canonical tool round at context recovery") }
    }
    if (!pending.isEmpty()) { throw IllegalStateException("context recovery requires terminal canonical ToolResults") }
    requireContextBoundaryBudget(tx, v.runId, state.usage)
    actual
}

func contextBoundaryBudgetEventUsage(detail: AgentValue): ExecutionUsage {
    if (detail.field("code").isNone()) { return contextBoundaryUsage(detail) }
    contextBoundaryShape(detail, [
        "code", "work_turns", "model_requests", "internal_model_calls",
        "tool_calls", "active_tools", "input_tokens", "output_tokens",
        "reasoning_tokens", "cache_read_tokens", "cache_write_tokens",
        "cost_micros", "has_unknown_cost", "known_cost_micros"
    ])
    if (contextBoundaryText(detail, "code") != "budget.updated") {
        throw IllegalStateException("context boundary accounting discriminator is invalid") }
    let fields = ArrayList<ValueField>(13)
    for (field in detail.fields where field.name != "code") { fields.add(field) }
    contextBoundaryUsage(objectValue(fields.toArray()))
}

public func requireContextBoundaryBudget(tx: SqliteTransaction, run: RunId, usage: ExecutionUsage): Unit {
    if (usage.activeTools != 0) {
        throw IllegalStateException("context boundary accounting requires zero active tools")
    }
    let rows = tx.query("SELECT payload,sequence FROM app_run_events WHERE run_id=? AND json_valid(payload)=1 " +
        "AND json_extract(payload,'$.payload_type')='budget_updated' ORDER BY sequence DESC LIMIT 1", [SqlParameter.Text(run.value)])
    if (rows.size != 1 || rows[0].required(0).size > 8192) { throw IllegalStateException("context boundary accounting event missing") }
    let event = match (decodeAgentValue(rows[0].required(0), maxBytes: 8192)) {
        case Result.Ok(value) => value
        case Result.Err(error) => throw IllegalStateException(error.describe()) }
    contextBoundaryShape(event, ["format_version", "sequence", "run_id", "kind", "timestamp_ms", "trace_id",
        "turn_id", "request_id", "tool_batch_id", "tool_call_id", "operation_id", "payload_type", "detail"])
    for (name in ["turn_id", "request_id", "tool_batch_id", "tool_call_id", "operation_id"]) {
        let value = contextBoundaryField(event, name)
        if (value.unifiedKind != ValueKind.Null && (value.unifiedKind != ValueKind.Text || value.text == "")) {
            throw IllegalStateException("context boundary accounting event metadata is invalid") } }
    if (contextBoundaryInteger(event, "format_version") != 1 || contextBoundaryInteger(event, "sequence") < 1 ||
        contextBoundaryInteger(event, "sequence").toString() != rows[0].required(1) ||
        contextBoundaryInteger(event, "timestamp_ms") < 0 || contextBoundaryText(event, "trace_id") == "" ||
        contextBoundaryText(event, "kind") != "budget" ||
        contextBoundaryText(event, "run_id") != run.value || contextBoundaryText(event, "payload_type") != "budget_updated" ||
        canonicalAgentValue(contextBoundaryUsageValue(contextBoundaryBudgetEventUsage(contextBoundaryField(event, "detail")))) !=
            canonicalAgentValue(contextBoundaryUsageValue(usage))) {
        throw IllegalStateException("context boundary accounting mismatch") }
}

// Called only from the existing legal safe-cut transaction, after all its
// Root/Receipt, immutable old-Prepared, current context and lane checks passed.
func bindCoreContextBoundaryAtCut(tx: SqliteTransaction, continuation: RunContinuation,
    input: ContextBoundaryState, thread: ThreadId, epoch: Int64, context: InvocationContextProjection, lane: ModelLane): RunContinuation {
    if (input.threadId.value != thread.value) {
        throw IllegalStateException("context boundary thread ownership mismatch")
    }
    let bound = ContextBoundaryState(
        input.point,
        thread,
        epoch,
        contextReadProjectionDigest(context),
        modelPolicySha256Text(canonicalAgentValue(modelLaneSnapshotValue(lane))),
        input.wallStartMillis,
        input.usage,
        recentStats: input.recentStats,
        requestSerial: input.requestSerial,
        turnSerial: input.turnSerial,
        batchSerial: input.batchSerial,
        contextReadSerial: input.contextReadSerial,
        activeTurnId: input.activeTurnId
    )
    requireContextBoundaryBudget(tx, continuation.runId, bound.usage)
    withContextBoundaryState(continuation, bound)
}

public func advanceContextBoundaryTurn(tx: SqliteTransaction, expected: RunContextBoundary,
    replacement: ContextBoundaryState, observedAt: Int64): RunContextBoundary {
    let actual = requireContextBoundaryCurrent(tx, expected)
    let before = actual.state
    if (before.point != ContextBoundaryPoint.AfterSafeCut ||
        replacement.point != ContextBoundaryPoint.TurnReserved) {
        throw IllegalStateException("context boundary turn reservation is not a single transition")
    }
    if (before.threadId.value != replacement.threadId.value ||
        before.epoch != replacement.epoch ||
        before.contextDigest != replacement.contextDigest ||
        before.laneDigest != replacement.laneDigest ||
        before.wallStartMillis != replacement.wallStartMillis ||
        before.requestSerial != replacement.requestSerial ||
        before.batchSerial != replacement.batchSerial ||
        before.contextReadSerial != replacement.contextReadSerial) {
        throw IllegalStateException("turn reservation changed frozen boundary data")
    }
    if (before.usage.workTurns == Int64.Max ||
        replacement.usage.workTurns != before.usage.workTurns + 1) {
        throw IllegalStateException("turn charge is not exactly one")
    }
    if (before.usage.modelRequests != replacement.usage.modelRequests ||
        before.usage.internalModelCalls != replacement.usage.internalModelCalls ||
        before.usage.toolCalls != replacement.usage.toolCalls ||
        before.usage.activeTools != replacement.usage.activeTools ||
        before.usage.inputTokens != replacement.usage.inputTokens ||
        before.usage.outputTokens != replacement.usage.outputTokens ||
        before.usage.reasoningTokens != replacement.usage.reasoningTokens ||
        before.usage.cacheReadTokens != replacement.usage.cacheReadTokens ||
        before.usage.cacheWriteTokens != replacement.usage.cacheWriteTokens ||
        before.usage.costMicros != replacement.usage.costMicros ||
        before.usage.hasUnknownCost != replacement.usage.hasUnknownCost) {
        throw IllegalStateException("turn reservation changed another budget charge")
    }
    if (before.turnSerial == Int64.Max ||
        replacement.turnSerial != before.turnSerial + 1 ||
        replacement.activeTurnId != Some(actual.continuation.runId.value + "-turn-" + replacement.turnSerial.toString())) {
        throw IllegalStateException("context boundary turn identity was reused")
    }
    let next = withContextBoundaryState(actual.continuation, replacement)
    let live = match (loadCurrentContinuationRow(tx, next.runId)) {
        case Some(row) => row
        case None => throw IllegalStateException("context boundary turn CAS failed")
    }
    if (live[2] != actual.continuation.digest) {
        throw IllegalStateException("context boundary turn CAS digest mismatch")
    }
    let _ = persistContinuation(tx, before.threadId, Some(live[0]), next, observedAt)
    RunContextBoundary(next)
}
