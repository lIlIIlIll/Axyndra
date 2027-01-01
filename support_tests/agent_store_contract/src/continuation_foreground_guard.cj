package agent_store_contract

import agent_domain.*
import agent_ports.*
import agent_store.*
import oros.json.*
import json_support.*

func foregroundModelContinuation(f: ApprovalContinuationFixture, current: RunContinuation): RunContinuation {
    let checkpoint = ModelCheckpoint(SemanticModelRequestId("next-model"), objectValue([]),
        "semantic-digest", "wire-digest", ModelAttemptId("next-attempt"), ModelAttemptId("next-attempt"),
        ModelDecisionId("next-decision"), UsageRecordId("next-usage"),
        f.cut.turn.value, "next-request", 40)
    sealRunContinuation(RunContinuation(
        f.cut.run, current.laneId, f.cut.turn, current.stepOrdinal,
        RunExecutionPhase.ModelEffectPending(checkpoint),
        current.compositionSnapshotId, current.modelLaneSnapshotId,
        request: Some(f.request)
    ))
}

func foregroundApprovalContinuation(f: ApprovalContinuationFixture, current: RunContinuation, different: Bool): RunContinuation {
    let opId = if (different) { f.laterOperation } else { f.operation }
    let approval = ApprovalRequest(opId, f.call.callId,
        f.call.name, Capability(CapabilityKind.WorkspaceRead), preview: f.plan.canonicalArguments,
        sessionId: f.cut.thread.value, argumentHash: "original-call-and-capabilities-hash")
    sealRunContinuation(RunContinuation(
        f.cut.run, current.laneId, f.cut.turn, current.stepOrdinal,
        RunExecutionPhase.WaitingApproval(ApprovalCheckpoint(ApprovalId("approval-" + opId.value), approval)),
        current.compositionSnapshotId, current.modelLaneSnapshotId,
        request: Some(f.request),
        toolBatch: current.toolBatch
    ))
}

func continuationForegroundGuardContracts(): Unit {
    // No safe cut is requested in these cases. The real public Store writer
    // must reject a lossy checkpoint even when dynamic context is unchanged.
    for (mode in ["pending", "unknown", "decision-missing", "other-debt", "corrupt-payload", "wrong-column-digest",
        "approved", "same-approval", "different-approval", "waiting-external", "same-approval-batch",
        "model-batch-cursor", "model-batch-missing", "model-batch-settled",
        "phase-external", "phase-tool-effect", "phase-tool-settling", "phase-terminalizing"]) {
        let f = ApprovalContinuationFixture()
        try {
            if (mode == "unknown") { let _ = f.resolve("unknown") }
            if (mode == "decision-missing") {
                f.cut.database.execute("DELETE FROM approval_decisions")
                let _ = f.resolve("approved")
            }
            if (mode == "other-debt") {
                f.save(WorkDebtSnapshot(unsettledOperations: [f.operation, OperationId("other-operation")],
                    pendingApprovals: [ApprovalId("approval-" + f.operation.value)]))
                let _ = f.resolve("approved")
            }
            if (mode == "waiting-external") {
                f.save(WorkDebtSnapshot(unsettledOperations: [f.operation],
                    pendingApprovals: [ApprovalId("approval-" + f.operation.value)],
                    waitingExternal: [ExternalHandleId("unsettled-external")]))
                let _ = f.resolve("approved")
            }
            if (mode == "approved") { let _ = f.resolve("approved") }
            if (mode == "same-approval-batch") {
                f.save(f.cut.continuation().workDebt, batch: Some(ToolBatchContinuation(ToolBatchId("retained-batch"),
                    0, [f.operation, f.laterOperation])))
            }
            if (mode.startsWith("model-batch-")) {
                let _ = f.resolve("approved")
                f.save(WorkDebtSnapshot(), batch: Some(ToolBatchContinuation(ToolBatchId("guard-batch"),
                    if (mode == "model-batch-cursor") { 0 } else { 1 },
                    [if (mode == "model-batch-missing") { f.laterOperation } else { f.operation }])))
            }
            if (mode.startsWith("phase-")) { foregroundInjectPendingPhase(f, mode) }
            let baseCurrent = f.cut.continuation()
            if (mode == "corrupt-payload") {
                f.cut.database.execute("UPDATE run_continuation_facts SET payload='invalid-existing-checkpoint' WHERE run_id='cut-run'")
            }
            if (mode == "wrong-column-digest") {
                f.cut.database.execute("UPDATE run_continuations SET digest='wrong-persisted-digest'")
            }
            let original = f.cut.database.query("SELECT c.digest,c.revision,f.payload FROM run_continuations c JOIN run_continuation_facts f ON f.run_id=c.run_id AND f.revision=c.revision")[0]
            let isModelTarget = !(mode == "same-approval" || mode == "different-approval" || mode == "same-approval-batch")
            if (isModelTarget) {
                // Seed the referenced ModelAttempt row so run_continuations.active_attempt_id FK is satisfied.
                f.cut.database.execute(
                    "INSERT INTO model_attempts(id,semantic_request_id,run_id,parent_attempt_id,attempt_no," +
                        "lifecycle,policy,policy_reason,started_at_millis,last_activity_at_millis,completed_at_millis," +
                        "provider_request_id,provider_response_id,failure_kind,semantic_request_digest,wire_policy_digest," +
                        "dispatch_state,replay_barrier) VALUES ('next-attempt','next-model','cut-run',NULL,1," +
                        "'created','{}','initial',40,40,NULL,'','','','semantic-digest','wire-digest','prepared','no_barrier')"
                )
            }
            let modelRows = f.cut.database.scalarInt("SELECT COUNT(*) FROM model_attempts")
            let next = if (!isModelTarget) {
                foregroundApprovalContinuation(f, baseCurrent, mode == "different-approval")
            } else { foregroundModelContinuation(f, baseCurrent) }
            var rejected = false
            try {
                f.cut.database.transaction { tx =>
                    let _ = persistContinuation(tx, f.cut.thread, None, next, 40)
                }
            } catch (_: Exception) { rejected = true }
            let allowed = ["approved", "same-approval", "same-approval-batch", "model-batch-settled"].contains(mode)
            expect(rejected != allowed, "only proved settlement or the same approval may replace its checkpoint: " + mode)
            let after = f.cut.database.query("SELECT c.digest,c.revision,f.payload FROM run_continuations c JOIN run_continuation_facts f ON f.run_id=c.run_id AND f.revision=c.revision")[0]
            if (!allowed) {
                expect(after.required(0) == original.required(0) && after.required(1) == original.required(1) &&
                    after.required(2) == original.required(2), "denied projection preserves all existing bytes and revision: " + mode)
            } else if (mode == "approved" || mode == "model-batch-settled") {
                let current = f.cut.continuation()
                expect(runExecutionPhaseName(current.phase) == "model_effect_pending" && current.pendingOperationId().isNone() &&
                    current.pendingApprovalId().isNone() && current.workDebt.unsettledOperations.isEmpty() &&
                    current.workDebt.pendingApprovals.isEmpty(), "actual canonical approval settlement permits the next model checkpoint")
            }
            if (mode == "same-approval-batch") {
                let batch = f.cut.continuation().toolBatch.getOrThrow()
                expect(batch.batchId.value == "retained-batch" && batch.nextOperationOrdinal == 0 &&
                    batch.operationIds.size == 2 && batch.operationIds[0].value == f.operation.value &&
                    batch.operationIds[1].value == f.laterOperation.value, "same-approval save preserves the exact unfinished batch")
            }
            expect(f.cut.database.scalarInt("SELECT COUNT(*) FROM model_attempts") == modelRows &&
                f.cut.database.scalarInt("SELECT COUNT(*) FROM audit_events WHERE kind='context_snapshot_safe_cut'") == 0,
                "checkpoint validation does not create an Attempt or depend on a context cut")
        } finally { f.close() }
    }
    println("Store continuation foreground overwrite guard passed: 18 scenarios")
}

func foregroundInjectPendingPhase(f: ApprovalContinuationFixture, mode: String): Unit {
    let phase = match (mode) {
        case "phase-external" => RunExecutionPhase.WaitingExternal(ExternalWaitState(
            ExternalHandleId("injected-ext"), "remote_job", objectValue([])
        ))
        case "phase-tool-effect" => RunExecutionPhase.ToolEffectPending(f.operation)
        case "phase-tool-settling" => RunExecutionPhase.ToolSettling(f.operation)
        case _ => RunExecutionPhase.Terminalizing
    }
    f.save(WorkDebtSnapshot(), phaseOverride: Some(phase))
}
