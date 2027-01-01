package agent_store

import agent_domain.*
import agent_runtime.*
import std.convert.*
import std.collection.*
import oros.json.*
import json_support.*

// Binds the frozen RunRequestSnapshot onto the initial Accepted RunContinuation.
// Cannot replace an existing model/approval checkpoint or another epoch.
public func bindAcceptedContextRequestInTransaction(
    tx: SqliteTransaction,
    run: RunId,
    thread: SessionId,
    epoch: Int64,
    initiator: ThreadItemContent,
    request: RunRequestSnapshot,
    laneId: LaneId,
    observedAtMillis: Int64
): Unit {
    if (epoch < 1) {
        throw IllegalStateException("initial context request epoch is invalid")
    }
    match (initiator) {
        case ThreadItemContent.UserMessage(parts) =>
            if (parts.isEmpty()) { throw IllegalStateException("initial context has no user input") }
            match (parts[0]) {
                case ThreadMessagePart.Text(value) =>
                    if (value != request.prompt) {
                        throw IllegalStateException("initial prompt differs from user Item")
                    }
                case _ => throw IllegalStateException("initial context requires the canonical user prompt")
            }
        case ThreadItemContent.SystemNote(text) =>
            if (text != "Host continuation") {
                throw IllegalStateException("unsupported initial context initiator")
            }
        case _ => throw IllegalStateException("initial context cannot invent another initiator kind")
    }
    let encodedRequest = encodeStoredValue(encodeRunRequestSnapshot(request))
    let rows = tx.query(
        "SELECT r.turn_id,r.skill_snapshot,r.budget,i.payload,r.started_at_millis,r.lane_snapshot " +
            "FROM runs r JOIN turns t ON t.id=r.turn_id JOIN threads th ON th.id=r.thread_id " +
            "JOIN items i ON i.id=t.user_item_id " +
            "WHERE r.id=? AND r.thread_id=? AND r.epoch=? AND r.state='running' AND r.finished_at_millis IS NULL " +
            "AND t.state='active' AND t.active_run_id=r.id AND th.active_turn_id=t.id " +
            "AND i.thread_id=r.thread_id AND i.turn_id=t.id",
        [SqlParameter.Text(run.value), SqlParameter.Text(thread.value), SqlParameter.Int64Value(epoch)]
    )
    if (rows.size != 1 ||
        rows[0].required(1) != encodeStoredValue(request.contextSnapshotPayload) ||
        encodeStoredValue(encodeResourceBudgetValue(decodeRunBudgetColumnValue(decodeStoredValue(rows[0].required(2))))) !=
            encodeStoredValue(encodeResourceBudgetValue(request.initialBudget)) ||
        rows[0].required(3) != encodeStoredThreadContent(initiator) ||
        observedAtMillis < Int64.parse(rows[0].required(4))) {
        throw IllegalStateException("initial context request lost actual Run, user Item, budget or context")
    }
    if (modelLaneFromSnapshotValue(decodeStoredValue(rows[0].required(5))).modelId != request.model) {
        throw IllegalStateException("initial context model differs from actual model lane")
    }
    if (threadItemKind(initiator) == ItemKind.SystemNote) {
        requireConsumedContinuationRun(tx, ThreadId(thread.value), SemanticTurnId(rows[0].required(0)), run, epoch)
        let claim = tx.query(
            "SELECT payload FROM audit_events WHERE run_id=? AND thread_id=? AND kind='host_continuation_claim_consumed_v1'",
            [SqlParameter.Text(run.value), SqlParameter.Text(thread.value)]
        )
        let original = decodeStoredValue(claim[0].required(0)).field("request").getOrThrow()
        let model = modelRequestFromSnapshotValue(original.field("model_input").getOrThrow(), "").value().getOrThrow()
        let encodedCaps = ArrayList<AgentValue>()
        for (cap in request.capabilities.values) {
            encodedCaps.add(objectValue([
                ValueField("kind", textValue(capabilityDisplayName(cap.kind))),
                ValueField("resource", textValue(cap.resource))
            ]))
        }
        if (model.messages.size != 1 || model.messages[0].blocks.isEmpty() ||
            model.messages[0].blocks[0].text != request.prompt ||
            model.system != request.system || model.model != request.model ||
            encodeStoredValue(original.field("context").getOrThrow()) != encodeStoredValue(request.contextSnapshotPayload) ||
            encodeStoredValue(original.field("tool_context").getOrThrow()) != encodeStoredValue(request.toolContextPayload) ||
            encodeStoredValue(original.field("capabilities").getOrThrow()) != encodeStoredValue(listValue(encodedCaps.toArray())) ||
            canonicalAgentValue(initialContextPlanFacts(original)) != canonicalAgentValue(request.planContextFacts)) {
            throw IllegalStateException("continuation context request differs from its consumed frozen input")
        }
    }
    let liveRow = match (loadCurrentContinuationRow(tx, run)) {
        case None => throw IllegalStateException("initial continuation missing")
        case Some(value) => value
    }
    let (currentRevision, currentPayload, currentDigest, _, _, currentReqDigest, currentReqPayload) = liveRow
    let current = decodeRunContinuationFact(
        currentPayload,
        requestPayload: currentReqPayload,
        expectedRequestDigest: currentReqDigest
    )
    if (current.digest != currentDigest || current.runId.value != run.value ||
        current.turnId.value != rows[0].required(0) || current.laneId.value != laneId.value) {
        throw IllegalStateException("initial continuation identity changed")
    }
    match (current.phase) {
        case RunExecutionPhase.Accepted(_) => ()
        case _ => throw IllegalStateException("initial context requires Accepted phase")
    }
    if (!tx.query("SELECT id FROM operations WHERE run_id=?", [SqlParameter.Text(run.value)]).isEmpty() ||
        !tx.query("SELECT id FROM model_attempts WHERE run_id=?", [SqlParameter.Text(run.value)]).isEmpty() ||
        !tx.query("SELECT id FROM items WHERE thread_id=? AND turn_id=? AND id!=(SELECT user_item_id FROM turns WHERE id=?)",
            [SqlParameter.Text(thread.value), SqlParameter.Text(current.turnId.value), SqlParameter.Text(current.turnId.value)]).isEmpty() ||
        current.activeAttemptId().isSome() || current.pendingOperationId().isSome() ||
        current.pendingApprovalId().isSome() || current.toolBatch.isSome() || current.externalWait().isSome() ||
        !current.workDebt.isEmpty()) {
        throw IllegalStateException("initial context cannot replace already admitted work")
    }
    match (current.request) {
        case Some(old) =>
            if (encodeStoredValue(encodeRunRequestSnapshot(old)) != encodedRequest) {
                throw IllegalStateException("initial context request is immutable")
            }
            return
        case None => ()
    }
    let next = sealRunContinuation(RunContinuation(
        current.runId, current.laneId, current.turnId, current.stepOrdinal, current.phase,
        current.compositionSnapshotId, current.modelLaneSnapshotId,
        request: Some(request),
        contextManifestId: current.contextManifestId,
        toolBatch: current.toolBatch,
        toolLoopState: current.toolLoopState,
        workDebt: current.workDebt,
        recoveryPolicyVersion: current.recoveryPolicyVersion
    ))
    let pos = persistContinuation(tx, ThreadId(thread.value), Some(currentRevision), next, observedAtMillis)
    insertAuditEvent(
        tx, Some(ThreadId(thread.value)), Some(run), None,
        "initial_context_request_bound",
        encodeStoredValue(objectValue([
            ValueField("epoch", integerValue(epoch)),
            ValueField("request_digest", textValue(modelPolicySha256Text(encodedRequest))),
            ValueField("continuation_digest", textValue(next.digest))
        ])),
        observedAtMillis,
        pos.commitSequence
    )
}

func initialContextPlanFacts(request: AgentValue): AgentValue {
    match (request.field("plan_context_facts")) {
        case None => objectValue([])
        case Some(value) =>
            if (value.unifiedKind != ValueKind.Object || value.fields.isEmpty()) {
                throw IllegalStateException("initial context plan facts have an invalid shape")
            }
            value
    }
}
