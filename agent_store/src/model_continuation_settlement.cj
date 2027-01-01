package agent_store

import agent_domain.*
import std.convert.*
import oros.json.*
import json_support.*

// Consumes only a proved, canonically committed model effect. Preserves the
// Run's lane, context identity, frozen request, and unrelated WorkDebt.
public func settleModelExecutionContinuation(
    transaction: SqliteTransaction, run: RunId, attempt: ModelAttemptId
): Unit {
    let proof = transaction.query("SELECT d.id,a.completed_at_millis FROM model_attempts a " +
        "JOIN model_decisions d ON d.attempt_id=a.id WHERE a.id=? AND a.run_id=? " +
        "AND a.lifecycle='completed' AND a.completed_at_millis IS NOT NULL " +
        "AND d.validation_status='validated' AND d.canonical_committed_at_millis IS NOT NULL",
        [SqlParameter.Text(attempt.value), SqlParameter.Text(run.value)])
    if (proof.size != 1) {
        throw IllegalStateException("model continuation settle requires its actually committed canonical Decision")
    }
    let decisionId = proof[0].required(0)
    let auditPayload = encodeStoredValue(objectValue([
        ValueField("attempt_id", textValue(attempt.value)),
        ValueField("decision_id", textValue(decisionId))]))
    let alreadySettled = !transaction.query("SELECT id FROM audit_events WHERE run_id=? " +
        "AND kind='model_continuation_settled' AND payload=?",
        [SqlParameter.Text(run.value), SqlParameter.Text(auditPayload)]).isEmpty()
    let runRows = transaction.query("SELECT thread_id FROM runs WHERE id=?", [SqlParameter.Text(run.value)])
    if (runRows.size != 1) { throw IllegalStateException("model continuation Run is missing") }
    let thread = ThreadId(runRows[0].required(0))
    let liveRow = match (loadCurrentContinuationRow(transaction, run)) {
        case None => return
        case Some(value) => value
    }
    let (revision, payload, digest, activeAttempt, _, reqDigest, reqPayload) = liveRow
    let current = decodeRunContinuationFact(
        payload,
        requestPayload: reqPayload,
        expectedRequestDigest: reqDigest
    )
    if (current.runId.value != run.value || current.digest != digest) {
        throw IllegalStateException("model continuation is inconsistent")
    }
    if (alreadySettled) { return }
    let matchedCp: ?ModelCheckpoint = match (current.phase) {
        case RunExecutionPhase.ModelEffectPending(cp) => Some(cp)
        case RunExecutionPhase.ModelSettling(cp) => Some(cp)
        case RunExecutionPhase.DecisionReady(dId, _) =>
            if (dId.value != decisionId) {
                throw IllegalStateException("model continuation Decision identity changed")
            }
            None
        case _ => throw IllegalStateException("model continuation no longer owns that effect phase")
    }
    if (let Some(cp) <- matchedCp) {
        if (cp.activeAttemptId.value != attempt.value ||
            (activeAttempt.isSome() && activeAttempt.getOrThrow() != attempt.value)) {
            throw IllegalStateException("model continuation Attempt identity changed")
        }
    }
    for (value in current.workDebt.activeAttempts where value.value != attempt.value) {
        throw IllegalStateException("model continuation owns another active Attempt")
    }
    for (value in current.workDebt.uncommittedDecisions where value.value != decisionId) {
        throw IllegalStateException("model continuation owns another uncommitted Decision")
    }
    let debt = current.workDebt
    let next = sealRunContinuation(RunContinuation(
        run, current.laneId, current.turnId, current.stepOrdinal,
        RunExecutionPhase.Checkpoint(CheckpointPhaseData(
            settledAttemptId: Some(attempt),
            settledDecisionId: Some(ModelDecisionId(decisionId))
        )),
        current.compositionSnapshotId, current.modelLaneSnapshotId,
        request: current.request,
        contextManifestId: current.contextManifestId,
        toolBatch: current.toolBatch,
        toolLoopState: current.toolLoopState,
        workDebt: WorkDebtSnapshot(
            unclaimedInputs: debt.unclaimedInputs,
            unsettledOperations: debt.unsettledOperations,
            pendingApprovals: debt.pendingApprovals,
            waitingExternal: debt.waitingExternal,
            activeChildRuns: debt.activeChildRuns,
            ownedTasks: debt.ownedTasks,
            deferredContexts: debt.deferredContexts
        ),
        recoveryPolicyVersion: current.recoveryPolicyVersion
    ))
    let observed = Int64.parse(proof[0].required(1))
    let pos = persistContinuation(transaction, thread, Some(revision), next, observed)
    insertAuditEvent(
        transaction, Some(thread), Some(run), None,
        "model_continuation_settled", auditPayload, observed, pos.commitSequence
    )
}
