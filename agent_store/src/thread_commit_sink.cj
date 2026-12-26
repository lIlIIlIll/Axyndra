package agent_store

import yjson_support.*

import yjson.*

import std.collection.*
import std.convert.*
import agent_domain.*
import agent_runtime.*

// SQLite is the canonical durable owner; ThreadCoordinator is its in-process
// serialized cache. Every accepted transition is committed under the expected
// Thread revision before the coordinator publishes its new snapshot.
public class SqliteThreadCommitSink <: ThreadCommitSink & ReturningModelLaneCommitSink159 & ReturningModelLaneCutCommitSink159 {
    private let database: SqliteDatabase

    private let continuationVerifier: ?ContinuationRunTransactionVerifier
    private let knownParentAllocation: ?(Int64)->LogicalJsonOwnerReservation
    public init(database: SqliteDatabase, continuationVerifier!: ?ContinuationRunTransactionVerifier = None,
        knownParentAllocation!: ?(Int64)->LogicalJsonOwnerReservation = None) {
        this.database = database; this.continuationVerifier = continuationVerifier
        this.knownParentAllocation=knownParentAllocation
    }

    public func createThread(threadId: ThreadId, workspaceId: String): AgentThreadSnapshot {
        let record = ThreadRecord(threadId, 0, workspaceId, ThreadStatus.Open, 1)
        database.execute(
            "INSERT INTO threads (id,revision,workspace_id,status,next_item_ordinal,active_turn_id) VALUES (" +
                sqliteText(threadId.value) + ",0," + sqliteText(record.workspaceId) + ",'open',1,NULL)"
        )
        AgentThreadSnapshot(record, [], [])
    }

    public func loadThread(threadId: ThreadId): AgentThreadSnapshot {
        // Header, Turns, Items and active Run must describe one durable revision.
        database.readTransaction { transaction => loadThreadSnapshot(transaction, threadId) }
    }

    private func loadThreadSnapshot(
        transaction: SqliteTransaction,
        threadId: ThreadId
    ): AgentThreadSnapshot {
        let threadRows = transaction.query(
            "SELECT revision,workspace_id,status,next_item_ordinal,COALESCE(active_turn_id,'') " +
                "FROM threads WHERE id=" + sqliteText(threadId.value)
        )
        if (threadRows.size != 1) { throw IllegalStateException("durable Thread does not exist") }
        let row = threadRows[0]
        let activeTurnText = row.required(4)
        let activeTurnId: ?SemanticTurnId = if (activeTurnText == "") {
            None
        } else {
            Some(SemanticTurnId(activeTurnText))
        }
        let thread = ThreadRecord(
            threadId,
            parseStoreInt(row.required(0), "Thread revision"),
            row.required(1),
            parseThreadStatus(row.required(2)),
            parseStoreInt(row.required(3), "Thread item ordinal"),
            activeTurnId: activeTurnId
        )
        let turns = loadTurns(transaction, threadId)
        let items = loadItems(transaction, threadId)
        var activeRunId: ?RunId = None
        var activeEpoch: Int64 = 0
        var nextResultSequence: Int64 = 1
        match (activeTurnId) {
            case Some(turnId) =>
                var selected: ?TurnRecord = None
                for (turn in turns where turn.id.value == turnId.value) { selected = Some(turn) }
                let activeTurn = selected.getOrThrow()
                activeRunId = activeTurn.activeRunId
                let runId = activeTurn.activeRunId.getOrThrow()
                let runRows = transaction.query(
                    "SELECT epoch FROM runs WHERE id=" + sqliteText(runId.value) +
                        " AND thread_id=" + sqliteText(threadId.value) +
                        " AND turn_id=" + sqliteText(turnId.value)
                )
                if (runRows.size != 1) {
                    throw IllegalStateException("active durable Run is missing")
                }
                activeEpoch = parseStoreInt(runRows[0].required(0), "Run epoch")
                for (item in items where item.turnId.value == turnId.value) {
                    nextResultSequence += 1
                }
                // The user Item is not a worker result.
                nextResultSequence -= 1
            case None =>
                // Terminal Threads retain their fencing epoch across process
                // reopen. Read it from their existing canonical Run records in
                // this same snapshot transaction; do not mint a second counter.
                let epochs = transaction.query(
                    "SELECT COALESCE(MAX(epoch),0) FROM runs WHERE thread_id=" + sqliteText(threadId.value)
                )
                if (epochs.size != 1) { throw IllegalStateException("durable Thread epoch is missing") }
                activeEpoch = parseStoreInt(epochs[0].required(0), "inactive Thread epoch")
                if (activeEpoch < 0) { throw IllegalStateException("durable Thread epoch is invalid") }
        }
        AgentThreadSnapshot(
            thread, turns, items,
            activeRunId: activeRunId,
            activeEpoch: activeEpoch,
            nextResultSequence: nextResultSequence
        )
    }

    public func commitModelLane159(transition: ThreadTransition, input: OwnedModelLaneSnapshot159): Result<Unit> {
        // Exactly the original synchronous transaction/codec/statement path.
        // Neither this adapter nor SqliteDatabase stores the transition/DOM.
        let result = commit(transition)
        match (result) {
            case Result.Ok(_) =>
                // A continuation verifier receives a proof retaining the full
                // transition and may export launch snapshots. The ordinary
                // SQLite return alone does not retire that independent alias.
                if (transition.continuationAdmission.isNone()) { input.recordSqlCommitReturned159() }
            case Result.Err(_) => ()
        }
        result
    }

    public func commitModelLaneCut159(transition: ThreadTransition, input: OwnedModelLaneCut159): Result<Unit> {
        let result = commit(transition)
        match (result) {
            case Result.Ok(_) =>
                if (transition.continuationAdmission.isNone()) { input.recordSqlCommitReturned159() }
            case Result.Err(_) => ()
        }
        result
    }

    public func commit(transition: ThreadTransition): Result<Unit> {
        try {
            database.transaction { transaction => commitTransition(transaction, transition) }
            Result.Ok(())
        } catch (error: Exception) {
            Result.Err(AgentError(
                AgentErrorKind.RecoveryRequired,
                "thread.durable_commit_failed",
                error.message,
                fields: [
                    ErrorField("thread_id", transition.before.thread.id.value),
                    ErrorField("expected_revision", transition.before.thread.revision.toString())
                ]
            ))
        }
    }

    public func recordOperationReceipt(
        runId: RunId,
        receipt: VNextOperationReceipt
    ): Result<Unit> {
        try {
            database.transaction { transaction =>
                let rows = transaction.query(
                    "SELECT run_id,state FROM operations WHERE id=" +
                        sqliteText(receipt.operationId.value)
                )
                if (rows.size != 1 || rows[0].required(0) != runId.value ||
                    (rows[0].required(1) != "executing" &&
                        rows[0].required(1) != "rejected")) {
                    throw IllegalStateException(
                        "Operation is not the expected executing or rejected operation"
                    )
                }
                insertOperationReceipt(transaction, receipt)
                let state = rows[0].required(1)
                if (state == "executing") {
                    let nextState = if (receipt.outcome == OperationOutcome.Unknown) {
                        "recovery_required"
                    } else {
                        "failed"
                    }
                    transaction.execute(
                        "UPDATE operations SET state=" + sqliteText(nextState) +
                            ",revision=revision+1 WHERE id=" + sqliteText(receipt.operationId.value) +
                            " AND state='executing'"
                    )
                    requireStoreChanged(transaction, "Operation receipt lost its executing owner")
                    mirrorOperationState(transaction, receipt.operationId, nextState)
                } else {
                    transaction.execute(
                        "UPDATE operations SET revision=revision+1 WHERE id=" +
                            sqliteText(receipt.operationId.value) + " AND state='rejected'"
                    )
                    requireStoreChanged(transaction, "Rejected Operation receipt lost its owner")
                    mirrorOperationState(transaction, receipt.operationId, "rejected")
                }
            }
            Result.Ok(())
        } catch (error: Exception) {
            Result.Err(AgentError(
                AgentErrorKind.RecoveryRequired,
                "operation.receipt_commit_failed",
                error.message,
                fields: [
                    ErrorField("operation_id", receipt.operationId.value),
                    ErrorField("run_id", runId.value)
                ]
            ))
        }
    }

    public func recordRunTransition(
        threadId: ThreadId,
        turnId: SemanticTurnId,
        runId: RunId,
        epoch: Int64,
        transition: RunTransition,
        observedAtMillis: Int64
    ): Result<Unit> {
        if (epoch < 1 || observedAtMillis < 0) {
            return Result.Err(AgentError(
                AgentErrorKind.InvalidInput,
                "run.transition_metadata_invalid",
                "durable Run transition metadata is invalid"
            ))
        }
        try {
            database.transaction { transaction =>
                let rows = transaction.query(
                    "SELECT state FROM runs WHERE id=" + sqliteText(runId.value) +
                        " AND thread_id=" + sqliteText(threadId.value) +
                        " AND turn_id=" + sqliteText(turnId.value) +
                        " AND epoch=" + epoch.toString()
                )
                if (rows.size != 1) {
                    throw IllegalStateException("durable Run ownership does not match transition")
                }
                let from = runStateName(transition.from)
                let to = runStateName(transition.to)
                let current = rows[0].required(0)
                if (from == "waiting_approval" && to == "running" &&
                    !transaction.query("SELECT id FROM model_attempts WHERE run_id=? AND lifecycle IN ('created','streaming') " +
                        "AND policy_reason IN ('internal_approval_review','internal_context_compaction')",
                        [SqlParameter.Text(runId.value)]).isEmpty()) {
                    throw IllegalStateException("approval cannot resume while its internal model Attempt is unsettled")
                }
                if (current == from) {
                    transaction.execute(
                        "UPDATE runs SET state=" + sqliteText(to) + " WHERE id=" +
                            sqliteText(runId.value) + " AND state=" + sqliteText(from)
                    )
                    requireStoreChanged(transaction, "Run transition lost its owner")
                } else if (current != to) {
                    throw IllegalStateException("durable Run state does not match transition")
                }
                let existing = transaction.query(
                    "SELECT kind,payload FROM run_journal WHERE run_id=" +
                        sqliteText(runId.value) + " AND sequence=" + transition.sequence.toString()
                )
                let payload = encodeStoredValue(objectValue([
                    ValueField("from", textValue(from)),
                    ValueField("to", textValue(to)),
                    ValueField("reason", textValue(transition.reason))
                ]))
                if (existing.isEmpty()) {
                    transaction.execute(
                        "INSERT INTO run_journal " +
                            "(run_id,sequence,kind,payload,created_at_millis) VALUES (" +
                            sqliteText(runId.value) + "," + transition.sequence.toString() +
                            ",'state_transition'," + sqliteText(payload) + "," +
                            observedAtMillis.toString() + ")"
                    )
                } else if (existing.size != 1 || existing[0].required(0) != "state_transition" ||
                    existing[0].required(1) != payload) {
                    throw IllegalStateException("Run transition sequence already has different evidence")
                }
            }
            Result.Ok(())
        } catch (error: Exception) {
            Result.Err(AgentError(
                AgentErrorKind.RecoveryRequired,
                "run.transition_commit_failed",
                error.message,
                fields: [ErrorField("run_id", runId.value)]
            ))
        }
    }

    public func recordModelUsage(sample: RunModelUsageSample): Result<Unit> {
        try {
            database.transaction { transaction =>
                requireStoreRow(
                    transaction,
                    "SELECT thread_id,turn_id,epoch FROM runs WHERE id=" +
                        sqliteText(sample.runId.value),
                    [
                        sample.threadId.value, sample.turnId.value, sample.epoch.toString()
                    ],
                    "model usage does not belong to the durable Run"
                )
                let cost = match (sample.actual.costMicros) {
                    case Some(value) => value.toString()
                    case None => "NULL"
                }
                let existing = transaction.query(
                    "SELECT role,estimated_input_tokens,actual_input_tokens,output_tokens," +
                        "reasoning_tokens,cache_read_tokens,cache_write_tokens," +
                        "COALESCE(cost_micros,-1),created_at_millis FROM run_model_usage WHERE run_id=" +
                        sqliteText(sample.runId.value) + " AND request_sequence=" +
                        sample.requestSequence.toString()
                )
                let expected = [
                    modelLaneRoleName(sample.role), sample.estimatedInputTokens.toString(),
                    sample.actual.inputTokens.toString(), sample.actual.outputTokens.toString(),
                    sample.actual.reasoningTokens.toString(),
                    sample.actual.cacheReadTokens.toString(),
                    sample.actual.cacheWriteTokens.toString(),
                    match (sample.actual.costMicros) {
                        case Some(value) => value.toString()
                        case None => "-1"
                    },
                    sample.observedAtMillis.toString()
                ]
                if (existing.isEmpty()) {
                    transaction.execute(
                        "INSERT INTO run_model_usage " +
                            "(run_id,request_sequence,role,estimated_input_tokens," +
                            "actual_input_tokens,output_tokens,reasoning_tokens,cache_read_tokens," +
                            "cache_write_tokens,cost_micros,created_at_millis) VALUES (" +
                            sqliteText(sample.runId.value) + "," +
                            sample.requestSequence.toString() + "," +
                            sqliteText(modelLaneRoleName(sample.role)) + "," +
                            sample.estimatedInputTokens.toString() + "," +
                            sample.actual.inputTokens.toString() + "," +
                            sample.actual.outputTokens.toString() + "," +
                            sample.actual.reasoningTokens.toString() + "," +
                            sample.actual.cacheReadTokens.toString() + "," +
                            sample.actual.cacheWriteTokens.toString() + "," + cost + "," +
                            sample.observedAtMillis.toString() + ")"
                    )
                } else {
                    if (existing.size != 1 || existing[0].size != expected.size) {
                        throw IllegalStateException("model usage sample identity is ambiguous")
                    }
                    for (index in 0..expected.size where
                        existing[0].required(index) != expected[index]) {
                        throw IllegalStateException("model usage sequence already has different evidence")
                    }
                }
                let aggregate = transaction.query(
                    "SELECT COALESCE(SUM(actual_input_tokens),0)," +
                        "COALESCE(SUM(output_tokens),0),COALESCE(SUM(reasoning_tokens),0)," +
                        "COALESCE(SUM(cache_read_tokens),0),COALESCE(SUM(cache_write_tokens),0)," +
                        "CASE WHEN COUNT(cost_micros)=COUNT(*) THEN SUM(cost_micros) ELSE NULL END " +
                        "FROM run_model_usage WHERE run_id=" + sqliteText(sample.runId.value)
                )[0]
                let usage = objectValue([
                    ValueField("input_tokens", integerValue(parseStoreInt(
                        aggregate.required(0), "aggregate input tokens"
                    ))),
                    ValueField("output_tokens", integerValue(parseStoreInt(
                        aggregate.required(1), "aggregate output tokens"
                    ))),
                    ValueField("reasoning_tokens", integerValue(parseStoreInt(
                        aggregate.required(2), "aggregate reasoning tokens"
                    ))),
                    ValueField("cache_read_tokens", integerValue(parseStoreInt(
                        aggregate.required(3), "aggregate cache read tokens"
                    ))),
                    ValueField("cache_write_tokens", integerValue(parseStoreInt(
                        aggregate.required(4), "aggregate cache write tokens"
                    ))),
                    ValueField("cost_micros", match (aggregate[5]) {
                        case Some(value) => integerValue(parseStoreInt(value, "aggregate cost"))
                        case None => nullValue()
                    })
                ])
                transaction.execute(
                    "UPDATE runs SET usage=" + sqliteText(encodeStoredValue(usage)) +
                        " WHERE id=" + sqliteText(sample.runId.value)
                )
                requireStoreChanged(transaction, "model usage lost its Run owner")
            }
            Result.Ok(())
        } catch (error: Exception) {
            Result.Err(AgentError(
                AgentErrorKind.RecoveryRequired,
                "run.usage_commit_failed",
                error.message,
                fields: [ErrorField("run_id", sample.runId.value)]
            ))
        }
    }

    private func commitTransition(transaction: SqliteTransaction, transition: ThreadTransition): Unit {
        requireThreadRevision(transaction, transition.before)
        match (transition.kind) {
            case ThreadTransitionKind.ModelLaneChanged =>
                commitModelLaneSafeCut(transaction, transition)
                updateThreadRecord(transaction, transition.before, transition.after)
            case ThreadTransitionKind.TurnStarted => commitTurnStart(transaction, transition)
            case ThreadTransitionKind.ExternalInputCommitted =>
                commitExternalInput(transaction, transition)
            case ThreadTransitionKind.ItemCommitted =>
                for (item in transition.committedItems) {
                    insertThreadItem(transaction, item)
                }
                for (item in transition.committedItems) { recordContextReadAdmission(transaction, transition, item) }
                commitCanonicalDecisionProjection(transaction, transition)
                updateThreadRecord(transaction, transition.before, transition.after)
            case ThreadTransitionKind.OperationResultCommitted =>
                commitOperationTransition(transaction, transition)
            case ThreadTransitionKind.TurnCompleted =>
                commitSettlement(transaction, transition, "completed", "completed")
            case ThreadTransitionKind.TurnFailed =>
                commitSettlement(transaction, transition, "failed", "failed")
            case ThreadTransitionKind.TurnRecoveryRequired =>
                commitSettlement(transaction, transition, "failed", "recovery_required")
            case ThreadTransitionKind.RunCancelled =>
                commitSettlement(transaction, transition, "cancelled", "cancelled")
        }
    }

    private func commitExternalInput(
        transaction: SqliteTransaction,
        transition: ThreadTransition
    ): Unit {
        let turn = transition.committedTurn.getOrThrow()
        let item = transition.committedItems[0]
        let runId = item.provenance.runId.getOrThrow()
        transaction.execute(
            "INSERT INTO turns (id,thread_id,ordinal,state,user_item_id,active_run_id) VALUES (" +
                sqliteText(turn.id.value) + "," + sqliteText(turn.threadId.value) + "," +
                turn.ordinal.toString() + ",'completed'," + sqliteText(item.id.value) + ",NULL)"
        )
        insertThreadItem(transaction, item)
        let empty = encodeStoredValue(objectValue([]))
        let finished = transition.finishedAtMillis.getOrThrow()
        transaction.execute(
            "INSERT INTO runs (id,thread_id,turn_id,epoch,state,lane_snapshot,skill_snapshot,budget,usage," +
                "started_at_millis,finished_at_millis,cancellation_reason) VALUES (" +
                sqliteText(runId.value) + "," + sqliteText(turn.threadId.value) + "," +
                sqliteText(turn.id.value) + "," + transition.after.activeEpoch.toString() +
                ",'completed'," + sqliteText(empty) + "," + sqliteText(empty) + "," +
                sqliteText(empty) + "," + sqliteText(empty) + "," +
                item.createdAtMillis.toString() + "," + finished.toString() + ",NULL)"
        )
        updateThreadRecord(transaction, transition.before, transition.after)
    }

    private func commitTurnStart(transaction: SqliteTransaction, transition: ThreadTransition): Unit {
        verifyContinuationTurnStart(transaction, transition, continuationVerifier)
        let turn = transition.committedTurn.getOrThrow()
        let item = transition.committedItems[0]
        let runId = turn.activeRunId.getOrThrow()
        match (item.provenance.directOrigin) {
            case Some(DirectCallOrigin.ManagedJob(binding)) =>
                verifyManagedJobLaunchInTransaction(transaction, binding, agentUtcMillis())
                channelStoreRequire(isManagedJobInitiator(item) && item.threadId.value == binding.declaration.threadId.value &&
                    runId.value == binding.declaration.runId.value &&
                    canonicalAgentValue(transition.runBudgetSnapshot) == canonicalAgentValue(managedJobRunBudget(binding)))
            case _ => ()
        }
        transaction.execute(
            "INSERT INTO turns (id,thread_id,ordinal,state,user_item_id,active_run_id) VALUES (" +
                sqliteText(turn.id.value) + "," + sqliteText(turn.threadId.value) + "," +
                turn.ordinal.toString() + ",'active'," + sqliteText(turn.userItemId.value) + "," +
                sqliteText(runId.value) + ")"
        )
        insertThreadItem(transaction, item)
        let empty = encodeStoredValue(objectValue([]))
        transaction.execute(
            "INSERT INTO runs (id,thread_id,turn_id,epoch,state,lane_snapshot,skill_snapshot,budget,usage," +
                "started_at_millis,finished_at_millis,cancellation_reason) VALUES (" +
                sqliteText(runId.value) + "," + sqliteText(turn.threadId.value) + "," +
                sqliteText(turn.id.value) + "," + transition.after.activeEpoch.toString() +
                ",'running'," + sqliteText(encodeStoredValue(transition.runLaneSnapshot)) + "," +
                sqliteText(encodeStoredValue(transition.runContextSnapshot)) + "," +
                sqliteText(encodeStoredValue(transition.runBudgetSnapshot)) + "," +
                sqliteText(empty) + "," + item.createdAtMillis.toString() + ",NULL,NULL)"
        )
        commitVnextRunAdmission(transaction, transition, turn, item, runId)
        updateThreadRecord(transaction, transition.before, transition.after)
        // Run/Turn/Item/composition/claim/revision writes are still inside the
        // same transaction. A query deadline or cancellation that fired during
        // verification must roll all of them back before the actual COMMIT.
        match (transition.continuationAdmission) {
            case Some(admission) => match (admission.verifyTransition(transition)) {
                case Result.Err(error) => throw IllegalStateException(error.code)
                case Result.Ok(_) => () }
            case None => ()
        }
    }

    private func commitOperationTransition(
        transaction: SqliteTransaction,
        transition: ThreadTransition
    ): Unit {
        match(knownParentAllocation){
            case Some(allocate)=>match(transition.ownedCanonicalParent){
                case Some(scope)=>if(isManagedChannelOwnedParentPlan(scope.plan)){
                    withManagedKnownCanonicalParentCommit(transaction,transition,scope,allocate,{ appended =>
                        commitOperationTransitionOriginal(transaction,transition,appended: Some(appended))})
                }else{withLiveKnownCanonicalParentCommit(transaction,transition,scope,allocate,{=>
                    commitOperationTransitionOriginal(transaction,transition)})}
                case None=>commitOperationTransitionOriginal(transaction,transition)}
            // Default retains the exact original canonical obligation. It
            // neither mints neutral evidence nor claims known debt discharged.
            case None=>commitOperationTransitionOriginal(transaction,transition)
        }
    }

    private func commitOperationTransitionOriginal(
        transaction: SqliteTransaction,
        transition: ThreadTransition,
        appended!: ?ApprovalSettlementAppend = None
    ): Unit {
        let item = transition.committedItems[0]
        let receipt = transition.operationReceipt.getOrThrow()
        let runId = item.provenance.runId.getOrThrow()
        let rows = transaction.query(
            "SELECT run_id,state FROM operations WHERE id=" +
                sqliteText(receipt.operationId.value)
        )
        if (rows.size != 1 || rows[0].required(0) != runId.value) {
            throw IllegalStateException("Operation is not owned by the expected Run")
        }
        let taskSource = transaction.query("SELECT tool_call_item_id,normalized_plan FROM operations WHERE id=? AND run_id=?",
            [SqlParameter.Text(receipt.operationId.value), SqlParameter.Text(runId.value)])
        channelStoreRequire(taskSource.size == 1)
        let taskCall = transaction.query("SELECT provenance FROM items WHERE id=?", [SqlParameter.Text(taskSource[0].required(0))])
        channelStoreRequire(taskCall.size == 1)
        match (effectiveDirectCallOrigin(decodeStoredProvenance(taskCall[0].required(0)))) {
            case DirectCallOrigin.ManagedJob(binding) =>
                requireManagedJobOriginBinding(transaction, receipt.operationId, runId, ItemId(taskSource[0].required(0)),
                    binding, allowCancellingSettlement: true)
                requireManagedJobPlan(transaction, ItemId(taskSource[0].required(0)), decodeOperationPlan(taskSource[0].required(1)))
            case _ => ()
        }
        requireCancellationSettlementOutcome(transaction, transition, item, receipt)
        requireDirectPreparationRejectionOutcome(transaction, transition, item, receipt)
        if (isFrozenReadonlyDelegationParentPlan(decodeOperationPlan(taskSource[0].required(1))) ||
            hasReadonlyExecChildren(transaction, receipt.operationId, runId)) {
            requireReadonlyDescendantsSettled(transaction, receipt.operationId, runId, receipt.outcome)
        }
        let observedState = rows[0].required(1)
        requireCanonicalUnstartedExecution204(transaction, transition, item, receipt, knownParentAllocation)
        if ((observedState == "prepared" || observedState == "waiting_approval") && receipt.outcome == OperationOutcome.Failed) {
            // A budget or validation error may settle before executor
            // handoff. Commit its paired ToolResult atomically, only while
            // durable ownership and the absence of handoff still hold.
            let stage = receipt.verification.field("stage")
            if (stage.isNone() || stage.getOrThrow().unifiedKind != ValueKind.Text ||
                stage.getOrThrow().text != "prepared") {
                throw IllegalStateException("Prepared failure requires pre-execution evidence")
            }
            requireStoreRow(transaction,
                "SELECT o.id FROM operations o JOIN runs r ON r.id=o.run_id " +
                    "JOIN threads t ON t.id=r.thread_id " +
                    "JOIN turns turn ON turn.id=r.turn_id " +
                    "JOIN items call ON call.id=o.tool_call_item_id " +
                    "AND call.thread_id=r.thread_id AND call.turn_id=r.turn_id " +
                    "WHERE o.id=" + sqliteText(receipt.operationId.value) +
                    " AND r.id=" + sqliteText(runId.value) +
                    " AND r.thread_id=" + sqliteText(item.threadId.value) +
                    " AND r.turn_id=" + sqliteText(item.turnId.value) +
                    " AND r.epoch=" + transition.before.activeEpoch.toString() +
                    " AND r.state IN ('running','waiting_external','waiting_approval') " +
                    "AND t.active_turn_id=r.turn_id AND turn.active_run_id=r.id " +
                    "AND call.kind='tool_call' AND NOT EXISTS (SELECT 1 FROM audit_events handoff " +
                    "WHERE handoff.operation_id=o.id AND handoff.kind='operation_execution_handoff')",
                [receipt.operationId.value],
                "Prepared failure does not own an active operation without executor handoff")
        } else if (!operationStateMayCommitOutcome(observedState, receipt.outcome)) {
            throw IllegalStateException(
                "Operation state cannot commit the observed execution outcome"
            )
        }
        insertOperationReceipt(transaction, receipt)
        transaction.execute(
            "UPDATE operations SET state=" + sqliteText(
                if (receipt.outcome == OperationOutcome.Unknown) {
                    "recovery_required"
                } else {
                    "committed"
                }
            ) + ",revision=revision+1 WHERE id=" +
                sqliteText(receipt.operationId.value) + " AND state=" +
                sqliteText(observedState)
        )
        requireStoreChanged(transaction, "Operation commit lost its owner")
        mirrorOperationState(
            transaction,
            receipt.operationId,
            if (receipt.outcome == OperationOutcome.Unknown) {
                "recovery_required"
            } else {
                "committed"
            }
        )
        insertThreadItem(transaction, item)
        settleCanonicalApprovalContinuation(transaction, transition, item, receipt, observedState, appended: appended)
        transaction.execute(
            "UPDATE runs SET state=" + sqliteText(transition.nextRunState) +
                " WHERE id=" + sqliteText(runId.value) + " AND thread_id=" +
                sqliteText(item.threadId.value) + " AND turn_id=" + sqliteText(item.turnId.value)
        )
        requireStoreChanged(transaction, "Run transition lost its owner")
        updateThreadRecord(transaction, transition.before, transition.after)
    }

    private func insertOperationReceipt(
        transaction: SqliteTransaction,
        receipt: VNextOperationReceipt
    ): Unit {
        if (receipt.outcome == OperationOutcome.Failed && receipt.detail.unifiedKind == ValueKind.Object &&
            httpIntentText(receipt.detail, "error") == "hub.process_broker_persist_required") {
            let rows = transaction.query("SELECT c.id FROM operations p JOIN derived_operation_admissions a " +
                "ON a.parent_operation_id=p.id JOIN operations c ON c.id=a.operation_id AND c.run_id=p.run_id " +
                "AND c.tool_call_item_id=p.tool_call_item_id JOIN operation_effect_records e ON e.operation_id=c.id " +
                "JOIN operation_receipts r ON r.id=e.reserved_receipt_id AND r.operation_id=c.id " +
                "WHERE p.id=? AND p.state='executing' AND a.root_operation_id=p.id AND a.depth=1 AND c.state='failed' " +
                "AND e.tool_id=? AND r.outcome='failed' AND r.detail=? AND r.verification=? " +
                "AND (SELECT COUNT(*) FROM derived_operation_admissions d WHERE d.parent_operation_id=p.id)=1",
                [SqlParameter.Text(receipt.operationId.value), SqlParameter.Text(HOST_PLUGIN_CHILD_TOOL111),
                 SqlParameter.Text(encodeStoredValue(brokerRefusalDetail180())),
                 SqlParameter.Text(encodeStoredValue(brokerRefusalVerification180()))])
            channelStoreRequire(rows.size == 1)
            requireBrokerRefusalAudit180(transaction, OperationId(rows[0].required(0)))
        }
        if (receipt.outcome == OperationOutcome.Unknown &&
            httpIntentText(receipt.detail, "code") == "managed_channel.reverse_quota_unresolved") {
            // Also guard the detached receipt path. An error string alone
            // cannot stand in for a committed failure of this parent's child.
            let fields = receipt.detail.field("fields").getOrThrow().items
            if (fields.size != 1 || httpIntentText(fields[0], "name") != "child_operation_id") {
                throw IllegalStateException("missing reverse quota child")
            }
            let expected = objectValue([ValueField("code", textValue("plugin.lifecycle_capacity")),
                ValueField("started", boolValue(false))])
            livePolicyRequireOne(transaction, "SELECT 1 FROM derived_operation_admissions a " +
                "JOIN operations c ON c.id=a.operation_id JOIN operations p ON p.id=a.parent_operation_id " +
                "JOIN operation_effect_records e ON e.operation_id=c.id " +
                "JOIN operation_receipts r ON r.id=e.reserved_receipt_id AND r.operation_id=c.id " +
                "WHERE p.id=? AND p.state='executing' AND c.id=? AND a.root_operation_id=p.id AND a.depth=1 " +
                "AND c.run_id=p.run_id AND c.tool_call_item_id=p.tool_call_item_id AND c.state='failed' " +
                "AND e.tool_id=? AND r.outcome='failed' AND r.detail=? AND r.verification=? " +
                "AND NOT EXISTS (SELECT 1 FROM derived_operation_admissions n WHERE n.parent_operation_id=p.id " +
                "AND n.call_sequence>a.call_sequence)",
                [SqlParameter.Text(receipt.operationId.value), SqlParameter.Text(httpIntentText(fields[0], "value")),
                 SqlParameter.Text(HOST_MANAGED_CHANNEL_SPAWN_TOOL), SqlParameter.Text(encodeStoredValue(expected)),
                 SqlParameter.Text(encodeStoredValue(objectValue([ValueField("stage", textValue("before_spawn"))])))],
                "reverse quota failure is not the actual final child")
        }
        transaction.execute(
            "INSERT INTO operation_receipts " +
                "(id,operation_id,outcome,detail,verification,created_at_millis) VALUES (" +
                sqliteText(receipt.receiptId) + "," + sqliteText(receipt.operationId.value) + "," +
                sqliteText(operationOutcomeName(receipt.outcome)) + "," +
                sqliteText(encodeStoredValue(receipt.detail)) + "," +
                sqliteText(encodeStoredValue(receipt.verification)) + "," +
                receipt.observedAtMillis.toString() + ")"
        )
    }

    private func commitSettlement(
        transaction: SqliteTransaction,
        transition: ThreadTransition,
        turnState: String,
        runState: String
    ): Unit {
        let turnId = transition.before.thread.activeTurnId.getOrThrow()
        let runId = transition.before.activeRunId.getOrThrow()
        if (runState == "completed") {
            requireCompletedRunHasNoWorkDebt(transaction, runId, knownParentAllocation)
            sealApprovedPlanCompletion(transaction, runId, knownParentAllocation)
        }
        transaction.execute(
            "UPDATE turns SET state=" + sqliteText(turnState) + ",active_run_id=NULL WHERE id=" +
                sqliteText(turnId.value) + " AND thread_id=" +
                sqliteText(transition.before.thread.id.value) + " AND active_run_id=" +
                sqliteText(runId.value)
        )
        requireStoreChanged(transaction, "Turn settlement lost its owner")
        transaction.execute(
            "UPDATE runs SET state=" + sqliteText(runState) +
                ",finished_at_millis=COALESCE(finished_at_millis," +
                match (transition.finishedAtMillis) {
                    case Some(value) => value.toString()
                    case None => "started_at_millis"
                } + "),cancellation_reason=" + match (transition.cancellationReason) {
                    case Some(value) => sqliteText(value)
                    case None => "cancellation_reason"
                } + " WHERE id=" +
                sqliteText(runId.value) + " AND thread_id=" +
                sqliteText(transition.before.thread.id.value) + " AND turn_id=" +
                sqliteText(turnId.value)
        )
        requireStoreChanged(transaction, "Run settlement lost its owner")
        transaction.execute(
            "UPDATE step_records SET status=" + sqliteText(stepStatusForRun(runState)) +
                ",settled_at_millis=COALESCE(settled_at_millis," +
                match (transition.finishedAtMillis) {
                    case Some(value) => value.toString()
                    case None => "opened_at_millis"
                } + "),revision=revision+1 WHERE run_id=" + sqliteText(runId.value) +
                " AND status='open'"
        )
        transaction.execute(
            "UPDATE lane_inbox_entries SET status='applied',revision=revision+1 " +
                "WHERE claimed_step_id IN (SELECT id FROM step_records WHERE run_id=" +
                sqliteText(runId.value) + ") AND status='claimed'"
        )
        updateThreadRecord(transaction, transition.before, transition.after)
    }

    private func insertThreadItem(transaction: SqliteTransaction, item: ThreadItem): Unit {
        transaction.execute(
            "INSERT INTO items (id,thread_id,turn_id,ordinal,kind,payload,provenance,created_at_millis) VALUES (" +
                sqliteText(item.id.value) + "," + sqliteText(item.threadId.value) + "," +
                sqliteText(item.turnId.value) + "," + item.ordinal.toString() + "," +
                sqliteText(storedItemKind(item.kind)) + "," +
                sqliteText(encodeStoredThreadContent(item.content)) + "," +
                sqliteText(encodeStoredProvenance(item.provenance)) + "," +
                item.createdAtMillis.toString() + ")"
        )
    }

    private func commitCanonicalDecisionProjection(
        transaction: SqliteTransaction,
        transition: ThreadTransition
    ): Unit {
        let bindings = transition.canonicalDecisionBindings
        if (bindings.isEmpty()) { return }
        let decisionId = bindings[0].decisionId.value
        for (binding in bindings where binding.decisionId.value != decisionId) {
            throw IllegalStateException(
                "one canonical Item batch cannot project multiple Model Decisions"
            )
        }
        requireStoreRow(
            transaction,
            "SELECT validation_status,COALESCE(canonical_committed_at_millis,-1) " +
                "FROM model_decisions WHERE id=" + sqliteText(decisionId),
            ["validated", "-1"],
            "canonical projection requires one uncommitted validated Model Decision"
        )
        let blockCount = transaction.query(
            "SELECT COUNT(*) FROM model_decision_blocks WHERE decision_id=" +
                sqliteText(decisionId)
        )[0].required(0)
        if (blockCount != bindings.size.toString()) {
            throw IllegalStateException(
                "canonical projection must atomically cover every Decision block"
            )
        }
        var committedAtMillis: Int64 = 0
        for (index in 0..bindings.size) {
            let binding = bindings[index]
            let item = transition.committedItems[index]
            requireStoreRow(
                transaction,
                "SELECT decision_id FROM model_decision_blocks WHERE id=" +
                    sqliteText(binding.decisionBlockId.value),
                [decisionId],
                "canonical Item does not belong to the projected Decision block"
            )
            transaction.execute(
                "INSERT INTO canonical_decision_items " +
                    "(decision_id,decision_block_id,item_id) VALUES (" +
                    sqliteText(decisionId) + "," +
                    sqliteText(binding.decisionBlockId.value) + "," +
                    sqliteText(binding.itemId.value) + ")"
            )
            if (item.createdAtMillis > committedAtMillis) {
                committedAtMillis = item.createdAtMillis
            }
        }
        transaction.execute(
            "UPDATE model_decisions SET canonical_committed_at_millis=" +
                committedAtMillis.toString() + " WHERE id=" + sqliteText(decisionId) +
                " AND canonical_committed_at_millis IS NULL"
        )
        requireStoreChanged(transaction, "canonical Decision projection lost its owner")
    }

    private func updateThreadRecord(
        transaction: SqliteTransaction,
        before: AgentThreadSnapshot,
        after: AgentThreadSnapshot
    ): Unit {
        let active = match (after.thread.activeTurnId) {
            case Some(value) => sqliteText(value.value)
            case None => "NULL"
        }
        transaction.execute(
            "UPDATE threads SET revision=" + after.thread.revision.toString() +
                ",status=" + sqliteText(storedThreadStatus(after.thread.status)) +
                ",next_item_ordinal=" + after.thread.nextItemOrdinal.toString() +
                ",active_turn_id=" + active + " WHERE id=" + sqliteText(before.thread.id.value) +
                " AND revision=" + before.thread.revision.toString() +
                " AND next_item_ordinal=" + before.thread.nextItemOrdinal.toString() +
                " AND COALESCE(active_turn_id,'')=" + sqliteText(match (before.thread.activeTurnId) {
                    case Some(value) => value.value
                    case None => ""
                })
        )
        requireStoreChanged(transaction, "Thread revision lost its semantic owner")
    }

    private func requireThreadRevision(
        transaction: SqliteTransaction,
        snapshot: AgentThreadSnapshot
    ): Unit {
        requireStoreRow(
            transaction,
            "SELECT revision,workspace_id,status,next_item_ordinal,COALESCE(active_turn_id,'') " +
                "FROM threads WHERE id=" + sqliteText(snapshot.thread.id.value),
            [
                snapshot.thread.revision.toString(), snapshot.thread.workspaceId,
                storedThreadStatus(snapshot.thread.status), snapshot.thread.nextItemOrdinal.toString(),
                match (snapshot.thread.activeTurnId) {
                    case Some(value) => value.value
                    case None => ""
                }
            ],
            "durable Thread revision does not match coordinator state"
        )
    }

    private func loadTurns(transaction: SqliteTransaction, threadId: ThreadId): Array<TurnRecord> {
        let records = ArrayList<TurnRecord>()
        for (row in transaction.query(
            "SELECT id,ordinal,state,user_item_id,COALESCE(active_run_id,'') FROM turns WHERE thread_id=" +
                sqliteText(threadId.value) + " ORDER BY ordinal"
        )) {
            let active = row.required(4)
            records.add(TurnRecord(
                SemanticTurnId(row.required(0)), threadId,
                parseStoreInt(row.required(1), "Turn ordinal"),
                parseTurnState(row.required(2)), ItemId(row.required(3)),
                activeRunId: if (active == "") { None } else { Some(RunId(active)) }
            ))
        }
        records.toArray()
    }

    private func loadItems(transaction: SqliteTransaction, threadId: ThreadId): Array<ThreadItem> {
        let records = ArrayList<ThreadItem>()
        for (row in transaction.query(
            "SELECT id,turn_id,ordinal,kind,payload,provenance,created_at_millis FROM items WHERE thread_id=" +
                sqliteText(threadId.value) + " ORDER BY ordinal"
        )) {
            let content = decodeStoredThreadContent(row.required(4))
            if (storedItemKind(threadItemKind(content)) != row.required(3)) {
                throw IllegalStateException("durable Item kind and payload disagree")
            }
            records.add(ThreadItem(
                ItemId(row.required(0)), threadId, SemanticTurnId(row.required(1)),
                parseStoreInt(row.required(2), "Item ordinal"), content,
                decodeStoredProvenance(row.required(5)),
                createdAtMillis: parseStoreInt(row.required(6), "Item timestamp")
            ))
        }
        records.toArray()
    }
}

func commitVnextRunAdmission(
    transaction: SqliteTransaction,
    transition: ThreadTransition,
    turn: TurnRecord,
    item: ThreadItem,
    runId: RunId
): Unit {
    let threadId = turn.threadId
    let laneId = transition.executionLaneId
    let stepId = StepId("step-" + runId.value + "-0")
    let entryId = match (transition.queuedInitiator113) {
        case Some(value) => value.entryId
        case None => InboxEntryId("inbox-" + runId.value) }
    let compositionId = CompositionSnapshotId("composition-" + runId.value)
    let laneSnapshotId = ModelLaneSnapshotId("model-lane-" + runId.value)

    if (transaction.query(
        "SELECT 1 FROM lanes WHERE thread_id=? AND lane_id=? AND status='open'",
        [SqlParameter.Text(threadId.value), SqlParameter.Text(laneId.value)]
    ).size != 1) {
        throw IllegalStateException("Run execution Lane is absent or closed")
    }
    // runs_bind_main_lane provides backward-compatible admission for old
    // writers. The authoritative TurnStarted transaction immediately narrows
    // that binding to the explicitly requested execution Lane.
    transaction.execute(
        "UPDATE run_lane_bindings SET lane_id=? WHERE run_id=? AND thread_id=?",
        [SqlParameter.Text(laneId.value), SqlParameter.Text(runId.value),
            SqlParameter.Text(threadId.value)]
    )
    requireStoreChanged(transaction, "Run execution Lane binding was not committed")
    if (laneId.value != "main") {
        let parentRows = transaction.query(
            "SELECT edge.item_id,edge.depth FROM item_tree_edges edge " +
                "JOIN items prior ON prior.id=edge.item_id WHERE edge.thread_id=? " +
                "AND edge.lane_id=? AND prior.ordinal<? ORDER BY prior.ordinal DESC LIMIT 1",
            [SqlParameter.Text(threadId.value), SqlParameter.Text(laneId.value),
                SqlParameter.Int64Value(item.ordinal)]
        )
        let fallbackRows = transaction.query(
            "SELECT lane.fork_item_id,edge.depth FROM lanes lane " +
                "LEFT JOIN item_tree_edges edge ON edge.item_id=lane.fork_item_id " +
                "WHERE lane.thread_id=? AND lane.lane_id=?",
            [SqlParameter.Text(threadId.value), SqlParameter.Text(laneId.value)]
        )
        let parentId: ?String = if (!parentRows.isEmpty()) {
            Some(parentRows[0].required(0))
        } else if (!fallbackRows.isEmpty()) {
            fallbackRows[0][0]
        } else { None }
        let parentDepth: Int64 = if (!parentRows.isEmpty()) {
            parseStoreInt(parentRows[0].required(1), "Lane parent depth")
        } else if (!fallbackRows.isEmpty() && fallbackRows[0][1].isSome()) {
            parseStoreInt(fallbackRows[0].required(1), "Lane fork depth")
        } else { -1 }
        transaction.execute(
            "UPDATE item_tree_edges SET lane_id=?,parent_item_id=?,depth=? WHERE item_id=?",
            [SqlParameter.Text(laneId.value), match (parentId) {
                case Some(value) => SqlParameter.Text(value)
                case None => SqlParameter.Null
            }, SqlParameter.Int64Value(parentDepth + 1), SqlParameter.Text(item.id.value)]
        )
        requireStoreChanged(transaction, "Run input Item Lane binding was not committed")
    }

    // The accepted initiator (user Item or host service SystemNote) is both the canonical Thread input and the Step
    // enclosure. This avoids a second shadow Item while retaining durable
    // claim ownership and replay identity.
    match (transition.queuedInitiator113) {
        case Some(value) => commitActualRpcQueuedInitiator113(transaction, value, turn, item, stepId,
            transition.queuedInputPayment113.getOrThrow())
        case None =>
    transaction.execute(
        "INSERT INTO lane_inbox_entries(" +
            "id,thread_id,lane_id,kind,payload,status,created_at_millis,claimed_step_id,revision" +
            ") VALUES (?,?,?,?,?,'claimed',?,?,2)",
        [
            SqlParameter.Text(entryId.value), SqlParameter.Text(threadId.value),
            SqlParameter.Text(laneId.value), SqlParameter.Text(if (isHostServiceInitiator(item)) { "host_service" } else if (isExternalInitiator(item)) { "external" } else if (isInternalModelMaintenanceInitiator(item)) { "model_maintenance" } else if (isContinuationInitiatorDescription(item)) { "continuation" } else if (isManagedJobInitiator(item)) { "managed_job" } else { "user_prompt" }),
            SqlParameter.Text(encodeStoredValue(objectValue([
                ValueField("accepted_item_id", textValue(item.id.value))
            ]))),
            SqlParameter.Int64Value(item.createdAtMillis), SqlParameter.Text(stepId.value)
        ]
    )
    }
    transaction.execute(
        "INSERT INTO step_records(id,thread_id,lane_id,turn_id,run_id,ordinal," +
            "input_entry_id,accepted_item_id,status,opened_at_millis,settled_at_millis,revision) " +
            "VALUES (?,?,?,?,?,0,?,?,'open',?,NULL,1)",
        [
            SqlParameter.Text(stepId.value), SqlParameter.Text(threadId.value),
            SqlParameter.Text(laneId.value), SqlParameter.Text(turn.id.value),
            SqlParameter.Text(runId.value), SqlParameter.Text(entryId.value),
            SqlParameter.Text(item.id.value), SqlParameter.Int64Value(item.createdAtMillis)
        ]
    )

    let profile = AgentProfile(
        "agent-product", "1", [], [],
        objectValue([ValueField(laneId.value, transition.runLaneSnapshot)]),
        objectValue([ValueField("catalog", transition.runLaneSnapshot)]),
        CapabilitySet(),
        objectValue([ValueField("compiler", textValue("agent-product-context-v1"))]),
        objectValue([ValueField("policy", textValue("durable-run-kind-v1"))]),
        []
    )
    let composition = CompositionResolver().resolve(
        compositionId,
        profile,
        modelPolicySha256Text(encodeStoredValue(transition.runLaneSnapshot)),
        modelPolicySha256Text(encodeStoredValue(transition.runContextSnapshot))
    )
    transaction.execute(
        "INSERT INTO composition_snapshots(id,digest,payload,created_at_millis) VALUES (?,?,?,?)",
        [
            SqlParameter.Text(composition.id.value), SqlParameter.Text(composition.digest),
            SqlParameter.Text(encodeCompositionSnapshot(composition)),
            SqlParameter.Int64Value(item.createdAtMillis)
        ]
    )
    transaction.execute(
        "INSERT INTO run_composition_bindings(run_id,snapshot_id) VALUES (?,?)",
        [SqlParameter.Text(runId.value), SqlParameter.Text(composition.id.value)]
    )

    let accepted = sealDurableRunContinuation(DurableRunContinuationV1(
        runId,
        laneId,
        turn.id,
        0,
        RunExecutionPhase.Accepted(DurablePhaseState(objectValue([
            ValueField("inbox_entry_id", textValue(entryId.value)),
            ValueField("accepted_item_id", textValue(item.id.value))
        ]))),
        compositionId,
        laneSnapshotId
    ))
    putClaimContinuation(transaction, threadId, accepted, 0, item.createdAtMillis)
}

func stepStatusForRun(runState: String): String {
    match (runState) {
        case "completed" => "completed"
        case "cancelled" => "cancelled"
        case "recovery_required" => "quarantined"
        case _ => "failed"
    }
}

// The continuation is the authoritative inventory of non-table work (child
// Runs, owned tasks, approvals and deferred context). Operation rows remain an
// independent durable invariant because their Receipt cardinality is enforced
// by the database and must converge before a successful Run can publish.
func requireCompletedRunHasNoWorkDebt(
    transaction: SqliteTransaction,
    runId: RunId,
    allocate: ?(Int64)->LogicalJsonOwnerReservation
): Unit {
    let continuationRows = transaction.query(
        "SELECT payload,digest FROM run_continuations WHERE run_id=?",
        [SqlParameter.Text(runId.value)]
    )
    if (continuationRows.size > 1) {
        throw IllegalStateException("Run has ambiguous durable continuation")
    }
    if (continuationRows.size == 1) {
        let continuation = decodeDurableRunContinuation(
            continuationRows[0].required(0)
        )
        if (!continuation.isSealed() ||
            continuation.digest != continuationRows[0].required(1) ||
            !continuation.workDebt.isEmpty() ||
            continuation.pendingOperationId.isSome() ||
            continuation.pendingApprovalId.isSome() ||
            continuation.waitingExternal.isSome()) {
            throw IllegalStateException(
                "completed Run still owns durable WorkDebt"
            )
        }
    }
    if (!transaction.query("SELECT id FROM model_attempts WHERE run_id=? AND lifecycle IN ('created','streaming')",
        [SqlParameter.Text(runId.value)]).isEmpty()) {
        throw IllegalStateException("completed Run still owns an unsettled model Attempt")
    }
    let unsettledOperations = transaction.query(
        "SELECT operations.rowid FROM operations LEFT JOIN operation_receipts receipt " +
            "ON receipt.operation_id=operations.id WHERE operations.run_id=? " +
            "AND (operations.state!='committed' OR receipt.id IS NULL)",
        [SqlParameter.Text(runId.value)]
    )
    for (row in unsettledOperations) {
        // Derived operations publish their own terminal state and reserved
        // Receipt, without a separate Thread ToolResult. A known, fully bound
        // child outcome is settled DATA, not unfinished Run work.
        requireCompletedDerivedSettlement240(transaction,
            parseStoreInt(row.required(0), "derived Operation row"), runId, allocate)
    }
}

func operationStateMayCommitOutcome(
    state: String,
    outcome: OperationOutcome
): Bool {
    match (outcome) {
        case OperationOutcome.Rejected =>
            state == "prepared" || state == "waiting_approval" ||
                state == "rejected" || state == "executing"
        case OperationOutcome.Cancelled =>
            state == "prepared" || state == "waiting_approval" || state == "executing"
        case OperationOutcome.Completed |
            OperationOutcome.TimedOut |
            OperationOutcome.Failed |
            OperationOutcome.Unknown => state == "executing"
    }
}

func requireStoreRow(
    transaction: SqliteTransaction,
    sql: String,
    expected: Array<String>,
    message: String
): Unit {
    let rows = transaction.query(sql)
    if (rows.size != 1 || rows[0].size != expected.size) { throw IllegalStateException(message) }
    for (index in 0..expected.size) {
        if (rows[0].required(index) != expected[index]) { throw IllegalStateException(message) }
    }
}

func requireStoreChanged(transaction: SqliteTransaction, message: String): Unit {
    if (transaction.query("SELECT changes()")[0].required(0) != "1") {
        throw IllegalStateException(message)
    }
}

func storedThreadStatus(status: ThreadStatus): String {
    match (status) {
        case ThreadStatus.Open => "open"
        case ThreadStatus.Closed => "closed"
    }
}

func parseThreadStatus(value: String): ThreadStatus {
    match (value) {
        case "open" => ThreadStatus.Open
        case "closed" => ThreadStatus.Closed
        case _ => throw IllegalStateException("unknown durable Thread status: " + value)
    }
}

func parseTurnState(value: String): TurnState {
    match (value) {
        case "active" => TurnState.Active
        case "completed" => TurnState.Completed
        case "cancelled" => TurnState.Cancelled
        case "failed" => TurnState.Failed
        case "superseded" => TurnState.Superseded
        case _ => throw IllegalStateException("unknown durable Turn state: " + value)
    }
}

func storedItemKind(kind: ItemKind): String {
    match (kind) {
        case ItemKind.UserMessage => "user_message"
        case ItemKind.AssistantMessage => "assistant_message"
        case ItemKind.ToolCall => "tool_call"
        case ItemKind.ToolResult => "tool_result"
        case ItemKind.ReasoningReference => "reasoning_reference"
        case ItemKind.ProviderOpaqueItem => "provider_opaque"
        case ItemKind.ArtifactReference => "artifact_reference"
        case ItemKind.SystemNote => "system_note"
    }
}

func parseStoreInt(value: String, field: String): Int64 {
    try {
        Int64.parse(value)
    } catch (_: Exception) {
        throw IllegalStateException(field + " is not an integer")
    }
}

// This marker is a candidate from the Core admission boundary, never evidence
// by itself. A commit-ambiguous admission cannot turn an Executing operation
// into a not-started rejection: all facts are checked in this same transaction.
func requireCanonicalUnstartedExecution204(transaction: SqliteTransaction,
    transition: ThreadTransition, item: ThreadItem, receipt: VNextOperationReceipt,
    allocate: ?(Int64)->LogicalJsonOwnerReservation): Unit {
    let code = receipt.detail.field("code")
    if (code.isNone() || code.getOrThrow().unifiedKind != ValueKind.Text ||
        code.getOrThrow().text != "tool.execution_not_admitted") { return }
    // The original sink bank pays only the extra cells this guard consumes.
    // Its full raw/DOM guard frame must return before physical retirement.
    let originalBank = match (allocate) {
        case Some(value) => value
        case None => throw IllegalStateException("unstarted canonical settlement requires its original sink bank") }
    let payment = originalBank(131072)
    try { requireCanonicalUnstartedExecutionFrame204(transaction, transition, item, receipt, payment) }
    finally { payment.close() }
}
func requireCanonicalUnstartedExecutionFrame204(transaction: SqliteTransaction,
    transition: ThreadTransition, item: ThreadItem, receipt: VNextOperationReceipt,
    payment: LogicalJsonOwnerReservation): Unit {
    let fields = receipt.detail.field("fields").getOrThrow()
    var started = ""
    var digest = ""
    var cause = ""
    if (fields.unifiedKind != ValueKind.List || fields.items.size != 3) {
        throw IllegalStateException("unstarted admission rejection fields changed") }
    for (field in fields.items) {
        let name = field.field("name").getOrThrow().text
        let value = field.field("value").getOrThrow().text
        match (name) {
            case "started" => if (started != "") { throw IllegalStateException("duplicate unstarted field") }; started = value
            case "plan_digest" => if (digest != "") { throw IllegalStateException("duplicate digest field") }; digest = value
            case "cause" => if (cause != "") { throw IllegalStateException("duplicate cause field") }; cause = value
            case _ => throw IllegalStateException("unexpected unstarted rejection field") }
    }
    if (started != "false" || digest == "" || cause == "" || receipt.outcome != OperationOutcome.Rejected ||
        canonicalAgentValue(receipt.verification) != canonicalAgentValue(objectValue([
            ValueField("policy_rejected", boolValue(true))]))) {
        throw IllegalStateException("unstarted rejection lacks exact candidate evidence") }
    let run = item.provenance.runId.getOrThrow()
    let lengths = transaction.query("SELECT length(CAST(o.normalized_plan AS BLOB))+length(CAST(call.payload AS BLOB))+length(CAST(call.provenance AS BLOB)) " +
        "FROM operations o JOIN items call ON call.id=o.tool_call_item_id WHERE o.id=? AND o.run_id=?",
        [SqlParameter.Text(receipt.operationId.value), SqlParameter.Text(run.value)])
    if (lengths.size != 1) { throw IllegalStateException("unstarted candidate has no canonical source extent") }
    let raw = planGuardRawPeak204(Int64.parse(lengths[0].required(0)))
    payment.ensureRetainedPeak(raw)
    let sources = transaction.query("SELECT o.normalized_plan,call.payload,call.provenance FROM operations o " +
        "JOIN runs r ON r.id=o.run_id JOIN threads t ON t.id=r.thread_id AND t.active_turn_id=r.turn_id " +
        "JOIN turns turn ON turn.id=r.turn_id AND turn.thread_id=r.thread_id AND turn.active_run_id=r.id AND turn.state='active' " +
        "JOIN items call ON call.id=o.tool_call_item_id AND call.thread_id=r.thread_id AND call.turn_id=r.turn_id " +
        "JOIN decision_operations source ON source.operation_id=o.id " +
        "JOIN model_decisions d ON d.id=source.decision_id " +
        "JOIN model_attempts attempt ON attempt.id=d.attempt_id AND attempt.run_id=r.id " +
        "JOIN model_decision_blocks b ON b.decision_id=d.id AND b.scoped_tool_call_id=source.scoped_tool_call_id " +
        "JOIN canonical_decision_items c ON c.decision_id=d.id AND c.decision_block_id=b.id AND c.item_id=call.id " +
        "JOIN operation_effect_records effect ON effect.operation_id=o.id AND effect.run_id=o.run_id " +
        "AND effect.tool_call_item_id=o.tool_call_item_id AND effect.normalized_plan=o.normalized_plan " +
        "JOIN operation_state_registers register ON register.operation_id=o.id AND register.state=o.state " +
        "WHERE o.id=? AND r.id=? AND r.thread_id=? AND r.turn_id=? AND r.epoch=? " +
        "AND r.state IN ('running','waiting_external','waiting_approval') AND r.finished_at_millis IS NULL " +
        "AND o.state IN ('prepared','waiting_approval') AND call.kind='tool_call' " +
        "AND d.validation_status='validated' AND d.canonical_committed_at_millis IS NOT NULL " +
        "AND NOT EXISTS (SELECT 1 FROM audit_events a WHERE a.operation_id=o.id AND a.kind='operation_execution_handoff')",
        [SqlParameter.Text(receipt.operationId.value), SqlParameter.Text(run.value),
            SqlParameter.Text(item.threadId.value), SqlParameter.Text(item.turnId.value),
            SqlParameter.Int64Value(transition.before.activeEpoch)])
    if (sources.size != 1) { throw IllegalStateException("unstarted rejection lacks its exact canonical prepared source") }
    var decoded: Int64 = 0
    for (index in 0..3) {
        decoded = checkedPlanReadSum204(decoded, preparedFramedValueCopyPeak204(sources[0].required(index).toArray())) }
    payment.ensureRetainedPeak(checkedPlanReadSum204(raw, decoded))
    if (decodeOperationPlan(sources[0].required(0)).bindingDigest != digest) {
        throw IllegalStateException("unstarted rejection changed its exact normalized plan") }
    let provenance = decodeStoredProvenance(sources[0].required(2))
    if (provenance.runId.isNone() || provenance.runId.getOrThrow().value != run.value ||
        provenance.operationId.isSome() || provenance.directOrigin.isSome()) {
        throw IllegalStateException("unstarted rejection source provenance changed") }
    let callId = match (decodeStoredThreadContent(sources[0].required(1))) {
        case ThreadItemContent.ToolCall(id, _, _) => id.value
        case _ => throw IllegalStateException("unstarted source is not a canonical tool call") }
    match (item.content) {
        case ThreadItemContent.ToolResult(id, operation, resultReceipt, output, isError) =>
            if (id.value != callId || operation.value != receipt.operationId.value || resultReceipt != receipt.receiptId ||
                !isError || canonicalAgentValue(output) != canonicalAgentValue(receipt.detail)) {
                throw IllegalStateException("unstarted rejection changed its canonical result binding") }
        case _ => throw IllegalStateException("unstarted rejection requires its paired canonical result") }
}
