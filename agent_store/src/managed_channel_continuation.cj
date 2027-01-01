package agent_store

import agent_domain.*
import std.convert.*
import oros.json.*
import json_support.*

// The prior sealed fact remains the parent checkpoint. The child is a
// foreground review, not a second Run, an execution grant or parent settlement.
private func managedReviewParent(current: RunContinuation): ApprovalCheckpoint {
    let cp = match (current.phase) {
        case RunExecutionPhase.WaitingApproval(checkpoint) => checkpoint
        case _ => throw IllegalStateException("managed review has no waiting parent")
    }
    let parent = cp.operationId
    let approval = cp.approvalId
    let debt = current.workDebt
    if (approval.value != "approval-" + parent.value ||
        !debt.waitingExternal.isEmpty() ||
        !debt.activeAttempts.isEmpty() || !debt.uncommittedDecisions.isEmpty() ||
        !debt.unsettledOperations.isEmpty() || !debt.pendingApprovals.isEmpty() ||
        cp.parentContinuationDigest.isSome()) {
        throw IllegalStateException("managed review cannot replace unrelated foreground work")
    }
    cp
}

public func publishManagedChildReview(
    tx: SqliteTransaction,
    current: RunContinuation,
    childApproval: ApprovalRequest,
    observedAtMillis: Int64
): ContinuationPosition {
    let parentCp = managedReviewParent(current)
    let parent = parentCp.operationId
    let child = childApproval.operationId
    let thread = ThreadId(childApproval.sessionId)
    let prior = parentCp.request
    let rows = tx.query("SELECT p.normalized_plan,c.normalized_plan,a.request_key,a.child_call_id,r.epoch,m.payload," +
        "ap.operation_digest FROM runs r JOIN operations p ON p.run_id=r.id " +
        "JOIN derived_operation_admissions a ON a.parent_operation_id=p.id AND a.root_operation_id=p.id AND a.depth=1 " +
        "JOIN operations c ON c.id=a.operation_id AND c.run_id=p.run_id AND c.tool_call_item_id=p.tool_call_item_id " +
        "JOIN approvals ap ON ap.operation_id=p.id AND ap.decision='approved' " +
        "JOIN approval_decisions d ON d.operation_id=p.id AND d.run_id=p.run_id " +
        "JOIN audit_events m ON m.operation_id=c.id AND m.run_id=r.id AND m.thread_id=r.thread_id " +
        "AND m.kind='managed_channel_child_prepared_v1' " +
        "WHERE r.id=? AND r.thread_id=? AND r.turn_id=? AND p.id=? AND c.id=? AND p.state='executing' " +
        "AND c.state='waiting_approval' AND NOT EXISTS(SELECT 1 FROM operation_receipts WHERE operation_id IN (p.id,c.id)) " +
        "AND NOT EXISTS(SELECT 1 FROM approvals WHERE operation_id=c.id) " +
        "AND NOT EXISTS(SELECT 1 FROM audit_events WHERE operation_id=c.id AND kind='operation_execution_handoff')",
        [SqlParameter.Text(current.runId.value), SqlParameter.Text(thread.value), SqlParameter.Text(current.turnId.value),
         SqlParameter.Text(parent.value), SqlParameter.Text(child.value)])
    if (rows.size != 1) { throw IllegalStateException("managed child lacks its original executing parent") }
    let row = rows[0]
    let parentPlan = decodeOperationPlan(row.required(0))
    let childPlan = decodeOperationPlan(row.required(1))
    let expected = managedChannelPreparedEvidence(parent, child, current.runId, thread, Int64.parse(row.required(4)),
        parentPlan, childPlan, row.required(2), row.required(3), Some(childApproval))
    if (!managedChannelOwnedChildAllowed(parentPlan, childPlan) || parentPlan.bindingDigest != row.required(6) ||
        prior.operationId.value != parent.value || prior.toolName != parentPlan.toolName ||
        canonicalAgentValue(prior.preview) != canonicalAgentValue(parentPlan.canonicalArguments) ||
        !managedChannelApprovalMatches(childApproval, child, thread, row.required(3), childPlan) ||
        managedChannelOwnedRequestKey(prior.callId, childPlan) != row.required(2) ||
        encodeStoredValue(expected) != row.required(5)) {
        throw IllegalStateException("managed child review changed its prepared binding")
    }
    let saved = managedReviewContinuation(current, parentCp, childApproval)
    persistContinuation(tx, thread, None, saved, observedAtMillis)
}

private func managedReviewContinuation(
    current: RunContinuation,
    parentCp: ApprovalCheckpoint,
    childApproval: ApprovalRequest
): RunContinuation {
    let debt = current.workDebt
    let childApprovalId = ApprovalId("approval-" + childApproval.operationId.value)
    let childCp = ApprovalCheckpoint(
        childApprovalId,
        childApproval,
        parentContinuationDigest: Some(current.digest)
    )
    sealRunContinuation(RunContinuation(
        current.runId, current.laneId, current.turnId, current.stepOrdinal,
        RunExecutionPhase.WaitingApproval(childCp),
        current.compositionSnapshotId, current.modelLaneSnapshotId,
        request: current.request,
        contextManifestId: current.contextManifestId,
        toolBatch: current.toolBatch,
        toolLoopState: current.toolLoopState,
        workDebt: WorkDebtSnapshot(
            unsettledOperations: [parentCp.operationId],
            pendingApprovals: [parentCp.approvalId],
            unclaimedInputs: debt.unclaimedInputs,
            activeChildRuns: debt.activeChildRuns,
            ownedTasks: debt.ownedTasks,
            deferredContexts: debt.deferredContexts
        ),
        recoveryPolicyVersion: current.recoveryPolicyVersion
    ))
}

// Called in the same transaction as the real child receipt, after the full
// owned-source/operation checks. Never return to the parent on Unknown.
func restoreManagedParentReview(tx: SqliteTransaction, parent: OperationId, child: OperationId,
    run: RunId, thread: ThreadId, receipt: OperationReceipt, allocate: (Int64) -> LogicalJsonOwnerReservation): Unit {
    if (receipt.outcome == OperationOutcome.Unknown) { return }
    let scope = ContinuationDocumentReadScope(allocate)
    try {
        let rows = scope.query(tx,
            "SELECT c.revision,f.payload,c.digest,f.request_snapshot_digest,s.payload FROM run_continuations c " +
                "JOIN run_continuation_facts f ON f.run_id=c.run_id AND f.revision=c.revision " +
                "LEFT JOIN run_request_snapshots s ON s.run_id=f.run_id AND s.snapshot_digest=f.request_snapshot_digest " +
                "WHERE c.run_id=?",
            [SqlParameter.Text(run.value)], 5)
        if (rows.isEmpty()) { return }
        let row = rows[0]
        scope.preflightStored(row.required(1))
        if (let Some(reqRaw) <- row[4]) { scope.preflightStored(reqRaw) }
        let current = decodeRunContinuationFact(
            row.required(1),
            requestPayload: row[4],
            expectedRequestDigest: row[3]
        )
        let childCp = match (current.phase) {
            case RunExecutionPhase.WaitingApproval(cp) => cp
            case _ => return
        }
        let digest = match (childCp.parentContinuationDigest) {
            case None => return
            case Some(value) => value
        }
        let revision = Int64.parse(row.required(0))
        let prior = scope.query(tx, "SELECT f.payload,f.request_snapshot_digest,s.payload FROM run_continuation_facts f " +
            "LEFT JOIN run_request_snapshots s ON s.run_id=f.run_id AND s.snapshot_digest=f.request_snapshot_digest " +
            "JOIN runs r ON r.id=f.run_id " +
            "JOIN operation_receipts cr ON cr.operation_id=? AND cr.id=? AND cr.outcome=? " +
            "WHERE f.run_id=? AND f.thread_id=? AND r.thread_id=f.thread_id AND r.turn_id=? AND f.revision=? AND f.digest=? AND f.phase<>'tombstone'",
            [SqlParameter.Text(child.value), SqlParameter.Text(receipt.receiptId), SqlParameter.Text(operationOutcomeName(receipt.outcome)),
             SqlParameter.Text(run.value), SqlParameter.Text(thread.value), SqlParameter.Text(current.turnId.value),
             SqlParameter.Int64Value(revision - 1), SqlParameter.Text(digest)], 3)
        if (prior.size != 1) { throw IllegalStateException("managed parent checkpoint missing") }
        scope.preflightStored(prior[0].required(0))
        if (let Some(priorReqRaw) <- prior[0][2]) { scope.preflightStored(priorReqRaw) }
        let original = decodeRunContinuationFact(
            prior[0].required(0),
            requestPayload: prior[0][2],
            expectedRequestDigest: prior[0][1]
        )
        let parentCp = managedReviewParent(original)
        if (current.digest != row.required(2) || current.runId.value != run.value || original.digest != digest ||
            original.runId.value != run.value || original.turnId.value != current.turnId.value ||
            parentCp.operationId.value != parent.value ||
            childCp.operationId.value != child.value ||
            childCp.request.sessionId != thread.value ||
            managedReviewContinuation(original, parentCp, childCp.request).digest != current.digest) {
            throw IllegalStateException("managed review lost its exact parent or child")
        }
        let _ = persistContinuation(tx, thread, Some(revision), original, receipt.observedAtMillis, enforceForegroundGuard: false)
    } finally { scope.close() }
}
