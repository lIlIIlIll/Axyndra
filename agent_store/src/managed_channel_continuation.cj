package agent_store

import agent_domain.*
import std.convert.*
import yjson.*
import yjson_support.*

// The prior sealed fact remains the parent checkpoint. The child is a
// foreground review, not a second Run, an execution grant or parent settlement.
private let MANAGED_PARENT_FACT = "managed_parent_fact_v1"

private func managedReviewParent(current: DurableRunContinuationV1): OperationId {
    match (current.phase) {
        case RunExecutionPhase.WaitingApproval(_) => ()
        case _ => throw IllegalStateException("managed review has no waiting parent")
    }
    let parent = current.pendingOperationId.getOrThrow()
    let approval = current.pendingApprovalId.getOrThrow()
    let debt = current.workDebt
    if (approval.value != "legacy-approval-" + parent.value || current.waitingExternal.isSome() ||
        !debt.waitingExternal.isEmpty() || current.semanticRequestId.isSome() || current.attemptId.isSome() ||
        current.reservedDecisionId.isSome() || current.reservedUsageId.isSome() || !current.reservedItemIds.isEmpty() ||
        !debt.activeAttempts.isEmpty() || !debt.uncommittedDecisions.isEmpty() ||
        debt.unsettledOperations.size != 1 || debt.unsettledOperations[0].value != parent.value ||
        debt.pendingApprovals.size != 1 || debt.pendingApprovals[0].value != approval.value ||
        runExecutionPhasePayload(current.phase).field(MANAGED_PARENT_FACT).isSome()) {
        throw IllegalStateException("managed review cannot replace unrelated foreground work")
    }
    parent
}

func publishManagedChildReview(tx: SqliteTransaction, current: DurableRunContinuationV1,
    next: RunContinuation, snapshot: AgentValue): Unit {
    let parent = managedReviewParent(current)
    let child = next.approval.operationId
    let thread = ThreadId(next.sessionId.value)
    let prior = optionalRunRequestSnapshotFromDurableContinuation(current).getOrThrow().field("approval").getOrThrow()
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
        [SqlParameter.Text(next.runId.value), SqlParameter.Text(thread.value), SqlParameter.Text(current.turnId.value),
         SqlParameter.Text(parent.value), SqlParameter.Text(child.value)])
    if (rows.size != 1) { throw IllegalStateException("managed child lacks its original executing parent") }
    let row = rows[0]
    let parentPlan = decodeOperationPlan(row.required(0))
    let childPlan = decodeOperationPlan(row.required(1))
    let expected = managedChannelPreparedEvidence(parent, child, next.runId, thread, Int64.parse(row.required(4)),
        parentPlan, childPlan, row.required(2), row.required(3), Some(next.approval))
    if (!managedChannelOwnedChildAllowed(parentPlan, childPlan) || parentPlan.bindingDigest != row.required(6) ||
        httpIntentText(prior, "operation_id") != parent.value || httpIntentText(prior, "tool_name") != parentPlan.toolName ||
        canonicalAgentValue(prior.field("preview").getOrThrow()) != canonicalAgentValue(parentPlan.canonicalArguments) ||
        !managedChannelApprovalMatches(next.approval, child, thread, row.required(3), childPlan) ||
        managedChannelOwnedRequestKey(httpIntentText(prior, "call_id"), childPlan) != row.required(2) ||
        encodeStoredValue(expected) != row.required(5)) {
        throw IllegalStateException("managed child review changed its prepared binding")
    }
    let saved = managedReviewProjection(current, parent, child, snapshot)
    putRunContinuation(tx, thread, saved, continuationObservedAtMillis(next))
}

private func managedReviewProjection(current: DurableRunContinuationV1, parent: OperationId,
    child: OperationId, snapshot: AgentValue): DurableRunContinuationV1 {
    let phase = canonicalRunRequestPhaseState(snapshot)
    let debt = current.workDebt
    let approval = ApprovalId("legacy-approval-" + child.value)
    let nested = DurableRunContinuationV1(current.runId, current.laneId, current.turnId, current.stepOrdinal,
        RunExecutionPhase.WaitingApproval(phase), current.compositionSnapshotId, current.modelLaneSnapshotId,
        contextManifestId: current.contextManifestId, toolBatch: current.toolBatch,
        pendingOperationId: Some(child), pendingApprovalId: Some(approval),
        workDebt: WorkDebtSnapshot(unsettledOperations: [parent, child],
            pendingApprovals: [current.pendingApprovalId.getOrThrow(), approval],
            unclaimedInputs: debt.unclaimedInputs, activeChildRuns: debt.activeChildRuns,
            ownedTasks: debt.ownedTasks, deferredContexts: debt.deferredContexts),
        recoveryPolicyVersion: current.recoveryPolicyVersion)
    let fields = continuationPayloadWithoutProjection(nested)
    fields.add(ValueField(MANAGED_PARENT_FACT, textValue(current.digest)))
    withRunRequestSnapshotProjection(continuationWithPhaseFields(nested, fields), snapshot)
}

// Called in the same transaction as the real child receipt, after the full
// owned-source/operation checks. Never return to the parent on Unknown.
func restoreManagedParentReview(tx: SqliteTransaction, parent: OperationId, child: OperationId,
    run: RunId, thread: ThreadId, receipt: VNextOperationReceipt, allocate: (Int64) -> LogicalJsonOwnerReservation): Unit {
    if (receipt.outcome == OperationOutcome.Unknown) { return }
    let scope = ContinuationDocumentReadScope(allocate)
    try {
        let rows = scope.query(tx, "SELECT c.revision,c.payload,c.digest FROM run_continuations c WHERE c.run_id=?",
            [SqlParameter.Text(run.value)], 3)
        if (rows.isEmpty()) { return }
        let row = rows[0]
        scope.preflightStored(row.required(1))
        let current = decodeDurableRunContinuation(row.required(1))
        let digest = match (runExecutionPhasePayload(current.phase).field(MANAGED_PARENT_FACT)) {
            case None => return
            case Some(value) => value.text
        }
        let revision = Int64.parse(row.required(0))
        let prior = scope.query(tx, "SELECT f.payload FROM run_continuation_facts f JOIN runs r ON r.id=f.run_id " +
            "JOIN operation_receipts cr ON cr.operation_id=? AND cr.id=? AND cr.outcome=? " +
            "WHERE f.run_id=? AND f.thread_id=? AND r.thread_id=f.thread_id AND r.turn_id=? AND f.revision=? AND f.digest=?",
            [SqlParameter.Text(child.value), SqlParameter.Text(receipt.receiptId), SqlParameter.Text(operationOutcomeName(receipt.outcome)),
             SqlParameter.Text(run.value), SqlParameter.Text(thread.value), SqlParameter.Text(current.turnId.value),
             SqlParameter.Int64Value(revision - 1), SqlParameter.Text(digest)], 1)
        if (prior.size != 1) { throw IllegalStateException("managed parent checkpoint missing") }
        scope.preflightStored(prior[0].required(0))
        let original = decodeDurableRunContinuation(prior[0].required(0))
        let snapshot = optionalRunRequestSnapshotFromDurableContinuation(current).getOrThrow()
        let approval = snapshot.field("approval").getOrThrow()
        if (current.digest != row.required(2) || current.runId.value != run.value || original.digest != digest ||
            original.runId.value != run.value || original.turnId.value != current.turnId.value ||
            managedReviewParent(original).value != parent.value ||
            httpIntentText(approval, "operation_id") != child.value ||
            httpIntentText(approval, "session_id") != thread.value ||
            managedReviewProjection(original, parent, child, snapshot).digest != current.digest) {
            throw IllegalStateException("managed review lost its exact parent or child")
        }
        putClaimContinuation(tx, thread, original, revision, receipt.observedAtMillis)
    } finally { scope.close() }
}
