package agent_store

import agent_domain.*
import agent_runtime.*
import std.collection.*
import std.convert.*
import oros.json.*
import json_support.*

public class SqliteThreadRuntimeRecovery {
    private let database: SqliteDatabase

    public init(database: SqliteDatabase) { this.database = database }

    public func pendingActions(threadId: ThreadId): Array<RecoveryAction> {
        OperationRecoveryPlanner(database).inspect(threadId)
    }

    // Closed-loop reconciliation for deterministic durable crash windows where
    // reliable evidence already exists (e.g., Receipt exists before canonical
    // ToolResult commit, ToolResult missing after commit, Rejected approval
    // before ToolResult commit, or waiting_external after ToolResult commit).
    // Loops to a bounded fixed point so cascading windows (C5/C6 -> C7) settle
    // cleanly. Never re-executes tools, never charges Usage again, and never
    // guesses outcomes for Unknown/handed-off operations.
    public func reconcileDeterministicActions(
        threadId: ThreadId,
        nowMillis: () -> Int64
    ): Result<Int64> {
        try {
            var reconciled: Int64 = 0
            var pass: Int64 = 0
            while (pass < 64) {
                pass += 1
                var progressed = false
                let actions = pendingActions(threadId)
                for (action in actions) {
                    match (action.kind) {
                        case RecoveryActionKind.FinalizeFromReceipt |
                             RecoveryActionKind.AppendToolResultOnce =>
                            let opId = action.operationId.getOrThrow()
                            if (reconcileFromReceipt(threadId, action.turnId, action.runId, action.toolCallItemId, opId, nowMillis())) {
                                reconciled += 1
                                progressed = true
                            }
                        case RecoveryActionKind.FinalizeRejectedApproval =>
                            let opId = action.operationId.getOrThrow()
                            if (reconcileRejectedApproval(threadId, action.turnId, action.runId, action.toolCallItemId, opId, nowMillis())) {
                                reconciled += 1
                                progressed = true
                            }
                        case RecoveryActionKind.AdvanceRunWithoutDuplicate =>
                            let opId = action.operationId.getOrThrow()
                            if (advanceWaitingExternalRun(threadId, action.turnId, action.runId, opId, nowMillis())) {
                                reconciled += 1
                                progressed = true
                            }
                        case _ => ()
                    }
                }
                if (!progressed) { break }
            }
            Result.Ok(reconciled)
        } catch (error: Exception) {
            Result.Err(AgentError(
                AgentErrorKind.RecoveryRequired,
                "thread.reconcile_failed",
                error.message,
                fields: [ErrorField("thread_id", threadId.value)]
            ))
        }
    }

    private func reconcileFromReceipt(
        threadId: ThreadId,
        turnId: SemanticTurnId,
        runId: RunId,
        callItemId: ItemId,
        operationId: OperationId,
        observedAtMillis: Int64
    ): Bool {
        database.transaction<Bool>({ tx =>
            reconcileFromReceiptInTransaction(tx, threadId, turnId, runId, callItemId, operationId, observedAtMillis)
        })
    }

    private func reconcileFromReceiptInTransaction(
        tx: SqliteTransaction,
        threadId: ThreadId,
        turnId: SemanticTurnId,
        runId: RunId,
        callItemId: ItemId,
        operationId: OperationId,
        observedAtMillis: Int64
    ): Bool {
        var modified = false
        let runRows = tx.query(
            "SELECT state,finished_at_millis FROM runs WHERE id=? AND thread_id=? AND turn_id=?",
            [SqlParameter.Text(runId.value), SqlParameter.Text(threadId.value), SqlParameter.Text(turnId.value)]
        )
        if (runRows.size != 1) {
            throw IllegalStateException("FinalizeFromReceipt owning Run is missing")
        }
        let runState = runStateFromName(runRows[0].required(0))
        if (isTerminalRunState(runState) || runRows[0][1].isSome()) {
            return false
        }
        let opRows = tx.query(
            "SELECT o.state,e.reserved_result_item_id,call.payload," +
                "r.id,r.outcome,r.detail,r.created_at_millis " +
                "FROM operations o " +
                "JOIN operation_effect_records e ON e.operation_id=o.id " +
                "JOIN items call ON call.id=o.tool_call_item_id " +
                "JOIN operation_receipts r ON r.operation_id=o.id " +
                "WHERE o.id=? AND o.run_id=? AND o.tool_call_item_id=?",
            [SqlParameter.Text(operationId.value), SqlParameter.Text(runId.value), SqlParameter.Text(callItemId.value)]
        )
        if (opRows.size != 1) {
            throw IllegalStateException("FinalizeFromReceipt lost durable Operation/Receipt evidence")
        }
        let row = opRows[0]
        let opState = row.required(0)
        let reservedResultId = row.required(1)
        let receiptId = row.required(3)
        let outcomeText = row.required(4)
        let detailValue = decodeStoredValue(row.required(5))
        let createdAt = Int64.parse(row.required(6))
        if (outcomeText == "unknown") {
            // Unknown external outcome must NOT be fabricated into a completed or failed result.
            return false
        }
        let callId = match (decodeStoredThreadContent(row.required(2))) {
            case ThreadItemContent.ToolCall(id, _, _) => id
            case _ => throw IllegalStateException("ToolCall item payload is corrupt")
        }
        let existingResult = tx.query(
            "SELECT id FROM items WHERE id=?",
            [SqlParameter.Text(reservedResultId)]
        )
        if (existingResult.isEmpty()) {
            let threadRows = tx.query(
                "SELECT revision,next_item_ordinal FROM threads WHERE id=? AND active_turn_id=?",
                [SqlParameter.Text(threadId.value), SqlParameter.Text(turnId.value)]
            )
            if (threadRows.size != 1) { throw IllegalStateException("Thread active_turn_id mismatch during FinalizeFromReceipt") }
            let rev = Int64.parse(threadRows[0].required(0))
            let nextOrd = Int64.parse(threadRows[0].required(1))
            let isError = outcomeText != "completed"
            let resultItem = ThreadItem(
                ItemId(reservedResultId), threadId, turnId, nextOrd,
                ThreadItemContent.ToolResult(callId, operationId, receiptId, detailValue, isError),
                ItemProvenance("operation", runId: Some(runId), operationId: Some(operationId)),
                createdAtMillis: createdAt
            )
            tx.execute(
                "INSERT INTO items(id,thread_id,turn_id,ordinal,kind,payload,provenance,created_at_millis) " +
                    "VALUES (?,?,?,?,'tool_result',?,?,?)",
                [
                    SqlParameter.Text(resultItem.id.value),
                    SqlParameter.Text(threadId.value),
                    SqlParameter.Text(turnId.value),
                    SqlParameter.Int64Value(nextOrd),
                    SqlParameter.Text(encodeStoredThreadContent(resultItem.content)),
                    SqlParameter.Text(encodeStoredProvenance(resultItem.provenance)),
                    SqlParameter.Int64Value(createdAt)
                ]
            )
            tx.execute(
                "UPDATE threads SET revision=revision+1,next_item_ordinal=next_item_ordinal+1 " +
                    "WHERE id=? AND active_turn_id=? AND revision=? AND next_item_ordinal=?",
                [
                    SqlParameter.Text(threadId.value),
                    SqlParameter.Text(turnId.value),
                    SqlParameter.Int64Value(rev),
                    SqlParameter.Int64Value(nextOrd)
                ]
            )
            requireStoreChanged(tx, "FinalizeFromReceipt Thread revision CAS failed")
            modified = true
        }
        if (opState != "committed") {
            let _ = updateOperationState(
                tx, operationId, operationStateFromName(opState), OperationState.Committed
            )
            modified = true
        }
        if (settleReconciledOperationContinuation(tx, threadId, runId, operationId, observedAtMillis)) {
            modified = true
        }
        modified
    }

    private func settleReconciledOperationContinuation(
        tx: SqliteTransaction,
        threadId: ThreadId,
        runId: RunId,
        operationId: OperationId,
        observedAtMillis: Int64
    ): Bool {
        let current = match (loadRunContinuation(tx, runId)) {
            case Some(value) => value
            case None => return false
        }
        var settledApprovalId: ?ApprovalId = None
        let matchesForeground = match (current.phase) {
            case RunExecutionPhase.WaitingApproval(cp) =>
                if (cp.operationId.value == operationId.value) {
                    settledApprovalId = Some(cp.approvalId)
                    true
                } else { false }
            case RunExecutionPhase.ToolEffectPending(opId) => opId.value == operationId.value
            case RunExecutionPhase.ToolSettling(opId) => opId.value == operationId.value
            case _ => false
        }
        let nextToolBatch: ?ToolBatchContinuation = match (current.toolBatch) {
            case Some(batch) =>
                if (batch.nextOperationOrdinal < batch.operationIds.size &&
                    batch.operationIds[batch.nextOperationOrdinal].value == operationId.value) {
                    Some(ToolBatchContinuation(
                        batch.batchId,
                        batch.nextOperationOrdinal + 1,
                        batch.operationIds
                    ))
                } else {
                    Some(batch)
                }
            case None => None
        }
        let batchAdvanced = match ((current.toolBatch, nextToolBatch)) {
            case (Some(before), Some(after)) => before.nextOperationOrdinal != after.nextOperationOrdinal
            case _ => false
        }
        if (!matchesForeground && !batchAdvanced) { return false }
        let approvalRows = tx.query(
            "SELECT id FROM approvals WHERE operation_id=?",
            [SqlParameter.Text(operationId.value)]
        )
        let excludedApprovals = HashSet<String>()
        if (let Some(aid) <- settledApprovalId) { excludedApprovals.add(aid.value) }
        for (arow in approvalRows) { excludedApprovals.add(arow.required(0)) }
        let nextPhase: RunExecutionPhase = if (matchesForeground) {
            RunExecutionPhase.Checkpoint(CheckpointPhaseData(settledOperationId: Some(operationId)))
        } else {
            current.phase
        }
        let settled = sealRunContinuation(RunContinuation(
            current.runId, current.laneId, current.turnId, current.stepOrdinal,
            nextPhase,
            current.compositionSnapshotId, current.modelLaneSnapshotId,
            request: current.request,
            contextManifestId: current.contextManifestId,
            toolBatch: nextToolBatch,
            toolLoopState: current.toolLoopState,
            workDebt: WorkDebtSnapshot(
                unclaimedInputs: current.workDebt.unclaimedInputs,
                activeAttempts: current.workDebt.activeAttempts,
                uncommittedDecisions: current.workDebt.uncommittedDecisions,
                unsettledOperations: filterOperationId(current.workDebt.unsettledOperations, operationId),
                pendingApprovals: filterApprovalIds(current.workDebt.pendingApprovals, excludedApprovals),
                waitingExternal: current.workDebt.waitingExternal,
                activeChildRuns: current.workDebt.activeChildRuns,
                ownedTasks: current.workDebt.ownedTasks,
                deferredContexts: current.workDebt.deferredContexts
            ),
            recoveryPolicyVersion: current.recoveryPolicyVersion
        ))
        let _ = persistContinuation(tx, threadId, None, settled, observedAtMillis)
        true
    }

    private func reconcileRejectedApproval(
        threadId: ThreadId,
        turnId: SemanticTurnId,
        runId: RunId,
        callItemId: ItemId,
        operationId: OperationId,
        observedAtMillis: Int64
    ): Bool {
        database.transaction<Bool>({ tx =>
            let rows = tx.query(
                "SELECT e.reserved_receipt_id,o.state FROM operations o " +
                    "JOIN operation_effect_records e ON e.operation_id=o.id " +
                    "WHERE o.id=? AND o.run_id=? AND o.state IN ('rejected','waiting_approval','prepared')",
                [SqlParameter.Text(operationId.value), SqlParameter.Text(runId.value)]
            )
            if (rows.size != 1) { return false }
            let receiptId = rows[0].required(0)
            let opState = rows[0].required(1)
            if (opState == "waiting_approval" || opState == "prepared") {
                let rejectedApprovals = tx.query(
                    "SELECT 1 FROM approvals WHERE operation_id=? AND decision='rejected' LIMIT 1",
                    [SqlParameter.Text(operationId.value)]
                )
                if (rejectedApprovals.isEmpty()) { return false }
                let fromState = if (opState == "prepared") {
                    OperationState.Prepared
                } else {
                    OperationState.WaitingApproval
                }
                let _ = updateOperationState(
                    tx, operationId, fromState, OperationState.Rejected, runId: Some(runId)
                )
            }
            let detail = objectValue([
                ValueField("code", textValue("approval.rejected")),
                ValueField("message", textValue("operation approval was rejected"))
            ])
            let verification = objectValue([ValueField("policy_rejected", boolValue(true))])
            insertOperationReceipt(tx, OperationReceipt(
                receiptId, operationId, OperationOutcome.Rejected, detail, verification, observedAtMillis
            ))
            let finalized = reconcileFromReceiptInTransaction(
                tx, threadId, turnId, runId, callItemId, operationId, observedAtMillis
            )
            true || finalized
        })
    }

    private func advanceWaitingExternalRun(
        threadId: ThreadId,
        turnId: SemanticTurnId,
        runId: RunId,
        operationId: OperationId,
        observedAtMillis: Int64
    ): Bool {
        database.transaction<Bool>({ tx =>
            let rows = tx.query(
                "SELECT epoch,state FROM runs WHERE id=? AND thread_id=? AND turn_id=?",
                [SqlParameter.Text(runId.value), SqlParameter.Text(threadId.value), SqlParameter.Text(turnId.value)]
            )
            if (rows.size != 1 || rows[0].required(1) != "waiting_external") { return false }
            let epoch = Int64.parse(rows[0].required(0))
            let seqRows = tx.query(
                "SELECT COALESCE(MAX(sequence),0)+1 FROM run_journal WHERE run_id=?",
                [SqlParameter.Text(runId.value)]
            )
            let nextSeq = Int64.parse(seqRows[0].required(0))
            let binding = RunBinding(threadId, turnId, runId, epoch)
            let transition = RunTransition(
                nextSeq, RunState.WaitingExternal, RunState.Running,
                "recovery.advance_after_tool_result:" + operationId.value
            )
            persistRunTransition(tx, binding, transition, observedAtMillis)
            if (let Some(current) <- loadRunContinuation(tx, runId)) {
                match (current.phase) {
                    case RunExecutionPhase.WaitingExternal(wait) =>
                        let settled = sealRunContinuation(RunContinuation(
                            current.runId, current.laneId, current.turnId, current.stepOrdinal,
                            RunExecutionPhase.Checkpoint(CheckpointPhaseData(settledOperationId: Some(operationId))),
                            current.compositionSnapshotId, current.modelLaneSnapshotId,
                            request: current.request,
                            contextManifestId: current.contextManifestId,
                            toolBatch: current.toolBatch,
                            toolLoopState: current.toolLoopState,
                            workDebt: WorkDebtSnapshot(
                                unclaimedInputs: current.workDebt.unclaimedInputs,
                                activeAttempts: current.workDebt.activeAttempts,
                                uncommittedDecisions: current.workDebt.uncommittedDecisions,
                                unsettledOperations: filterOperationId(current.workDebt.unsettledOperations, operationId),
                                pendingApprovals: current.workDebt.pendingApprovals,
                                waitingExternal: filterExternalHandleId(current.workDebt.waitingExternal, wait.handleId),
                                activeChildRuns: current.workDebt.activeChildRuns,
                                ownedTasks: current.workDebt.ownedTasks,
                                deferredContexts: current.workDebt.deferredContexts
                            ),
                            recoveryPolicyVersion: current.recoveryPolicyVersion
                        ))
                        let _ = persistContinuation(tx, threadId, None, settled, observedAtMillis)
                    case _ => ()
                }
            }
            true
        })
    }

    public func resume(
        threadId: ThreadId,
        projector: ContextProjector,
        nowMillis: () -> Int64,
        continuationVerifier!: ?ContinuationRunTransactionVerifier = None,
        knownParentAllocation!: ?((Int64) -> LogicalJsonOwnerReservation) = None,
        reconcile!: Bool = false
    ): Result<AgentThreadRuntime> {
        try {
            if (reconcile) {
                match (reconcileDeterministicActions(threadId, nowMillis)) {
                    case Result.Err(error) => return Result.Err(error)
                    case Result.Ok(_) => ()
                }
            }
            let sink = SqliteThreadCommitSink(
                database,
                continuationVerifier: continuationVerifier,
                knownParentAllocation: knownParentAllocation
            )
            let thread = sink.loadThread(threadId)
            if (thread.thread.activeTurnId.isNone() || thread.activeRunId.isNone()) {
                return Result.Err(AgentError(
                    AgentErrorKind.Conflict,
                    "thread.recovery_no_active_run",
                    "Thread has no active Run to recover"
                ))
            }
            let actions = pendingActions(threadId)
            if (!actions.isEmpty()) {
                return Result.Err(AgentError(
                    AgentErrorKind.RecoveryRequired,
                    "thread.recovery_actions_pending",
                    "durable Operations must be reconciled before model execution resumes",
                    fields: [ErrorField("action_count", actions.size.toString())]
                ))
            }
            let run = SqliteRunStore(database).load(thread.activeRunId.getOrThrow())
            if (!run.hasRecoverableLaunchSnapshot()) {
                return Result.Err(AgentError(
                    AgentErrorKind.RecoveryRequired,
                    match (run.contextSnapshotIssue) { case Some(code) => code; case None => "run.launch_snapshot_missing" },
                    "active Run requires a supported immutable ModelLane/context snapshot; stored history is unchanged"
                ))
            }
            let restoredBudget = decodeRunBudgetColumnValue(run.budget)
            let baseUsage = if (run.usage.unifiedKind == ValueKind.Object && !run.usage.fields.isEmpty()) {
                decodeExecutionUsageValue(run.usage)
            } else {
                ExecutionUsage()
            }
            // Recover lower bounds for non-model counters from durable fact tables
            // so a mid-run SIGKILL before suspend/settlement never loses turns or tool calls.
            let durableStepCount: Int64 = database.readTransaction<Int64> { tx: SqliteTransaction =>
                let rows = tx.query("SELECT COUNT(*) FROM step_records WHERE run_id=?", [SqlParameter.Text(run.id.value)])
                if (rows.size == 1) { Int64.parse(rows[0].required(0)) } else { 0 }
            }
            let durableOpCount: Int64 = database.readTransaction<Int64> { tx: SqliteTransaction =>
                let rows = tx.query("SELECT COUNT(*) FROM operations WHERE run_id=?", [SqlParameter.Text(run.id.value)])
                if (rows.size == 1) { Int64.parse(rows[0].required(0)) } else { 0 }
            }
            let recordedUsageEntries: Array<RecordedModelUsageEntry> = database.readTransaction<Array<RecordedModelUsageEntry>> { tx: SqliteTransaction =>
                let rows = tx.query(
                    "SELECT attempt_id,request_sequence,actual_input_tokens,output_tokens,reasoning_tokens," +
                        "cache_read_tokens,cache_write_tokens,cost_micros FROM run_model_usage " +
                        "WHERE run_id=? ORDER BY request_sequence DESC LIMIT 256",
                    [SqlParameter.Text(run.id.value)]
                )
                let entries = ArrayList<RecordedModelUsageEntry>()
                var idx = rows.size - 1
                while (idx >= 0) {
                    let row = rows[idx]
                    let attemptKey = row.required(0)
                    let seq = row.required(1)
                    let key = if (attemptKey != "") { attemptKey } else { "seq-" + seq }
                    let cost: ?Int64 = match (row[7]) {
                        case Some(v) => Some(Int64.parse(v))
                        case None => None
                    }
                    entries.add(RecordedModelUsageEntry(
                        key,
                        ModelUsage(
                            inputTokens: Int64.parse(row.required(2)),
                            outputTokens: Int64.parse(row.required(3)),
                            reasoningTokens: Int64.parse(row.required(4)),
                            cacheReadTokens: Int64.parse(row.required(5)),
                            cacheWriteTokens: Int64.parse(row.required(6)),
                            costMicros: cost
                        )
                    ))
                    idx -= 1
                }
                entries.toArray()
            }
            let restoredUsage = ExecutionUsage(
                workTurns: max(baseUsage.workTurns, durableStepCount),
                modelRequests: baseUsage.modelRequests,
                internalModelCalls: baseUsage.internalModelCalls,
                toolCalls: max(baseUsage.toolCalls, durableOpCount),
                inputTokens: baseUsage.inputTokens,
                outputTokens: baseUsage.outputTokens,
                reasoningTokens: baseUsage.reasoningTokens,
                cacheReadTokens: baseUsage.cacheReadTokens,
                cacheWriteTokens: baseUsage.cacheWriteTokens,
                costMicros: baseUsage.costMicros,
                hasUnknownCost: baseUsage.hasUnknownCost,
                knownCostMicros: baseUsage.knownCostMicros,
                settledChild: baseUsage.settledChild
            )
            let coordinator = ThreadCoordinator(
                thread,
                sink,
                initialSuspended: run.state == RunState.Suspended,
                initialRunTransitionSequence: run.transitionSequence
            )
            Result.Ok(AgentThreadRuntime(
                coordinator, projector,
                RecoveredRunSpec(
                    run.turnId, run.id, run.epoch, run.state, run.transitionSequence,
                    run.lane.getOrThrow(), run.contextSnapshot.getOrThrow(),
                    budget: restoredBudget,
                    restoredUsage: restoredUsage,
                    deadlineMillis: restoredBudget.deadlineMillis ?? 0,
                    executionLaneId: run.executionLaneId,
                    startedAtMillis: run.startedAtMillis,
                    recordedUsageEntries: recordedUsageEntries
                ),
                nowMillis,
                checkpointRepository: Some(SqliteContextCheckpointStore(database)),
                knownParentHistoryEnabled: knownParentAllocation.isSome()
            ))
        } catch (error: Exception) {
            Result.Err(AgentError(
                AgentErrorKind.RecoveryRequired,
                "thread.runtime_recovery_failed",
                error.message,
                fields: [ErrorField("thread_id", threadId.value)]
            ))
        }
    }
}

func filterOperationId(values: Array<OperationId>, excluded: OperationId): Array<OperationId> {
    let out = ArrayList<OperationId>()
    for (item in values where item.value != excluded.value) {
        out.add(item)
    }
    out.toArray()
}

func filterApprovalIds(values: Array<ApprovalId>, excluded: HashSet<String>): Array<ApprovalId> {
    let out = ArrayList<ApprovalId>()
    for (item in values where !excluded.contains(item.value)) {
        out.add(item)
    }
    out.toArray()
}

func filterExternalHandleId(values: Array<ExternalHandleId>, excluded: ExternalHandleId): Array<ExternalHandleId> {
    let out = ArrayList<ExternalHandleId>()
    for (item in values where item.value != excluded.value) {
        out.add(item)
    }
    out.toArray()
}
