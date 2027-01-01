package agent_store

import json_support.*

import oros.json.*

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

    public func loadThreadInTransaction(
        transaction: SqliteTransaction,
        threadId: ThreadId
    ): AgentThreadSnapshot {
        loadThreadSnapshot(transaction, threadId)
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
            database.transaction<Unit> { transaction: SqliteTransaction => commitTransition(transaction, transition) }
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
        receipt: OperationReceipt
    ): Result<Unit> {
        try {
            database.transaction<Unit> { transaction: SqliteTransaction =>
                let rows = transaction.query(
                    "SELECT run_id,state FROM operations WHERE id=?",
                    [SqlParameter.Text(receipt.operationId.value)]
                )
                if (rows.size != 1 || rows[0].required(0) != runId.value ||
                    (rows[0].required(1) != "executing" &&
                        rows[0].required(1) != "rejected")) {
                    throw IllegalStateException(
                        "Operation is not the expected executing or rejected operation"
                    )
                }
                insertOperationReceiptWithGuards(transaction, receipt)
                let state = rows[0].required(1)
                if (state == "executing") {
                    let nextState = match (receipt.outcome) {
                        case OperationOutcome.Unknown => OperationState.RecoveryRequired
                        case OperationOutcome.Cancelled => OperationState.Cancelled
                        case OperationOutcome.TimedOut => OperationState.TimedOut
                        case OperationOutcome.Rejected => OperationState.Rejected
                        case _ => OperationState.Failed
                    }
                    let _ = updateOperationState(transaction, receipt.operationId, OperationState.Executing, nextState)
                } else {
                    let _ = updateOperationState(transaction, receipt.operationId, OperationState.Rejected, OperationState.Rejected)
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
            database.transaction<Unit> { transaction: SqliteTransaction =>
                let rows = transaction.query(
                    "SELECT state FROM runs WHERE id=? AND thread_id=? AND turn_id=? AND epoch=?",
                    [SqlParameter.Text(runId.value), SqlParameter.Text(threadId.value),
                     SqlParameter.Text(turnId.value), SqlParameter.Int64Value(epoch)]
                )
                if (rows.size != 1) {
                    throw IllegalStateException("durable Run ownership does not match transition")
                }
                let from = runStateName(transition.from)
                let to = runStateName(transition.to)
                if (!legalRunTransition(transition.from, transition.to)) {
                    throw IllegalStateException("illegal Run lifecycle transition: " + from + " -> " + to)
                }
                let current = rows[0].required(0)
                if (from == "waiting_approval" && to == "running" &&
                    !transaction.query("SELECT id FROM model_attempts WHERE run_id=? AND lifecycle IN ('created','streaming') " +
                        "AND policy_reason IN ('internal_approval_review','internal_context_compaction')",
                        [SqlParameter.Text(runId.value)]).isEmpty()) {
                    throw IllegalStateException("approval cannot resume while its internal model Attempt is unsettled")
                }
                if (current == from) {
                    let binding = RunBinding(threadId, turnId, runId, epoch)
                    persistRunTransition(transaction, binding, transition, observedAtMillis)
                } else if (current == to) {
                    let existingJournal = transaction.query(
                        "SELECT kind,payload FROM run_journal WHERE run_id=? AND sequence=?",
                        [SqlParameter.Text(runId.value), SqlParameter.Int64Value(transition.sequence)]
                    )
                    let expectedPayload = encodeStoredValue(objectValue([
                        ValueField("from", textValue(from)),
                        ValueField("to", textValue(to)),
                        ValueField("reason", textValue(transition.reason))
                    ]))
                    if (existingJournal.size != 1 || existingJournal[0].required(0) != "state_transition" ||
                        existingJournal[0].required(1) != expectedPayload) {
                        throw IllegalStateException("durable Run is already in state " + to + " without matching transition evidence")
                    }
                } else {
                    throw IllegalStateException("durable Run state does not match transition")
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
            database.transaction<Unit> { transaction: SqliteTransaction =>
                let rows = transaction.query(
                    "SELECT thread_id,turn_id,epoch FROM runs WHERE id=?",
                    [SqlParameter.Text(sample.runId.value)]
                )
                if (rows.size != 1) {
                    throw IllegalStateException("model usage does not belong to the durable Run")
                }
                let storedThread = rows[0].required(0)
                let storedTurn = rows[0].required(1)
                let storedEpoch = Int64.parse(rows[0].required(2))
                // Historical epochs (1..=storedEpoch) may deliver late physical
                // consumption after suspend/resume bumped runs.epoch; future
                // forged epochs or mismatched thread/turn are rejected.
                if (storedThread != sample.threadId.value || storedTurn != sample.turnId.value ||
                    sample.epoch < 1 || sample.epoch > storedEpoch) {
                    throw IllegalStateException("model usage does not belong to the durable Run")
                }
                let _ = recordModelUsageSampleInTransaction(transaction, sample)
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
                if (let Some(activeRunId) <- transition.before.activeRunId) {
                    let runRows = transaction.query(
                        "SELECT state FROM runs WHERE id=? AND thread_id=? AND epoch=?",
                        [
                            SqlParameter.Text(activeRunId.value),
                            SqlParameter.Text(transition.before.thread.id.value),
                            SqlParameter.Int64Value(transition.before.activeEpoch)
                        ]
                    )
                    if (runRows.size == 1 && runRows[0].required(0) == "suspended") {
                        throw IllegalStateException("suspended Run cannot commit new semantic Items before resumption")
                    }
                }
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
            case ThreadTransitionKind.RunSuspended =>
                commitRunSuspension(transaction, transition)
            case ThreadTransitionKind.RunResumed =>
                commitRunResumption(transaction, transition)
        }
    }

    private func commitRunSuspension(
        transaction: SqliteTransaction,
        transition: ThreadTransition
    ): Unit {
        let binding = RunBinding(
            transition.before.thread.id,
            transition.before.thread.activeTurnId.getOrThrow(),
            transition.before.activeRunId.getOrThrow(),
            transition.before.activeEpoch
        )
        let runTr = transition.runTransition.getOrThrow()
        let observedAt = transition.runTransitionObservedAtMillis
        // Reject suspending while a model attempt is already dispatch-claimed in flight.
        if (!transaction.query(
            "SELECT id FROM model_attempts WHERE run_id=? AND lifecycle IN ('created','streaming') AND dispatch_state='dispatch_claimed'",
            [SqlParameter.Text(binding.runId.value)]
        ).isEmpty()) {
            throw IllegalStateException("cannot suspend Run while a dispatch-claimed model Attempt is unsettled")
        }
        // Abandon any un-dispatched (prepared) model_attempts atomically so suspending
        // before provider dispatch never strands a created attempt that blocks later completion.
        transaction.execute(
            "UPDATE model_attempts SET lifecycle='abandoned',failure_kind='suspended_before_dispatch'," +
                "completed_at_millis=?,last_activity_at_millis=? " +
                "WHERE run_id=? AND lifecycle='created' AND dispatch_state='prepared'",
            [
                SqlParameter.Int64Value(observedAt),
                SqlParameter.Int64Value(observedAt),
                SqlParameter.Text(binding.runId.value)
            ]
        )
        persistRunTransition(transaction, binding, runTr, observedAt, finalUsage: transition.finalUsage)
        if (let Some(reason) <- transition.suspensionReason) {
            if (let Some(current) <- loadRunContinuation(transaction, binding.runId)) {
                let suspended = sealRunContinuation(RunContinuation(
                    current.runId, current.laneId, current.turnId, current.stepOrdinal,
                    RunExecutionPhase.Suspended(reason),
                    current.compositionSnapshotId, current.modelLaneSnapshotId,
                    request: current.request,
                    contextManifestId: current.contextManifestId,
                    toolBatch: current.toolBatch,
                    toolLoopState: current.toolLoopState,
                    workDebt: current.workDebt,
                    recoveryPolicyVersion: current.recoveryPolicyVersion
                ))
                let _ = persistContinuation(transaction, binding.threadId, None, suspended, observedAt)
            }
        }
        updateThreadRecord(transaction, transition.before, transition.after)
    }

    private func commitRunResumption(
        transaction: SqliteTransaction,
        transition: ThreadTransition
    ): Unit {
        let turnId = transition.before.thread.activeTurnId.getOrThrow()
        let runId = transition.before.activeRunId.getOrThrow()
        let runTr = transition.runTransition.getOrThrow()
        if (runTr.from != RunState.Suspended || runTr.to != RunState.Running) {
            throw IllegalStateException("Run resumption requires Suspended -> Running transition")
        }
        let observedAt = transition.runTransitionObservedAtMillis
        // Resumption advances the fencing epoch on the same Run and optionally
        // persists the expanded effective budget atomically with Suspended -> Running.
        transaction.execute(
            "UPDATE runs SET epoch=?,state='running',budget=CASE WHEN ?<>'' THEN ? ELSE budget END " +
                "WHERE id=? AND thread_id=? AND turn_id=? AND epoch=? AND state='suspended'",
            [
                SqlParameter.Int64Value(transition.after.activeEpoch),
                SqlParameter.Text(if (transition.runBudgetSnapshot.unifiedKind == ValueKind.Object &&
                    !transition.runBudgetSnapshot.fields.isEmpty()) { "1" } else { "" }),
                SqlParameter.Text(encodeStoredValue(transition.runBudgetSnapshot)),
                SqlParameter.Text(runId.value),
                SqlParameter.Text(transition.before.thread.id.value),
                SqlParameter.Text(turnId.value),
                SqlParameter.Int64Value(transition.before.activeEpoch)
            ]
        )
        requireStoreChanged(transaction, "Run resume CAS failed")
        insertRunJournalEntry(transaction, runId, runTr, observedAt)
        if (let Some(current) <- loadRunContinuation(transaction, runId)) {
            match (current.phase) {
                case RunExecutionPhase.Suspended(_) =>
                    let resumed = sealRunContinuation(RunContinuation(
                        current.runId, current.laneId, current.turnId, current.stepOrdinal,
                        RunExecutionPhase.Checkpoint(CheckpointPhaseData()),
                        current.compositionSnapshotId, current.modelLaneSnapshotId,
                        request: current.request,
                        contextManifestId: current.contextManifestId,
                        toolBatch: current.toolBatch,
                        toolLoopState: current.toolLoopState,
                        workDebt: current.workDebt,
                        recoveryPolicyVersion: current.recoveryPolicyVersion
                    ))
                    let _ = persistContinuation(transaction, transition.before.thread.id, None, resumed, observedAt)
                case _ => ()
            }
        }
        updateThreadRecord(transaction, transition.before, transition.after)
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
        let initialRunTransition = transition.runTransition.getOrThrow()
        if (initialRunTransition.from != RunState.Created ||
            !legalRunTransition(initialRunTransition.from, initialRunTransition.to)) {
            throw IllegalStateException("Turn start requires a legal initial RunTransition from Created")
        }
        let initialState = runStateName(initialRunTransition.to)
        let initialUsage = encodeStoredValue(encodeExecutionUsageValue(ExecutionUsage()))
        transaction.execute(
            "INSERT INTO runs (id,thread_id,turn_id,epoch,state,lane_snapshot,skill_snapshot,budget,usage," +
                "started_at_millis,finished_at_millis,cancellation_reason) VALUES (?,?,?,?,?,?,?,?,?,?,NULL,NULL)",
            [
                SqlParameter.Text(runId.value), SqlParameter.Text(turn.threadId.value),
                SqlParameter.Text(turn.id.value), SqlParameter.Int64Value(transition.after.activeEpoch),
                SqlParameter.Text(initialState),
                SqlParameter.Text(encodeStoredValue(transition.runLaneSnapshot)),
                SqlParameter.Text(encodeStoredValue(transition.runContextSnapshot)),
                SqlParameter.Text(encodeStoredValue(transition.runBudgetSnapshot)),
                SqlParameter.Text(initialUsage),
                SqlParameter.Int64Value(item.createdAtMillis)
            ]
        )
        let observedAt = if (transition.runTransitionObservedAtMillis > 0) {
            transition.runTransitionObservedAtMillis
        } else {
            item.createdAtMillis
        }
        insertRunJournalEntry(transaction, runId, initialRunTransition, observedAt)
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
        insertOperationReceiptWithGuards(transaction, receipt)
        let targetOpState = if (receipt.outcome == OperationOutcome.Unknown) {
            OperationState.RecoveryRequired
        } else {
            OperationState.Committed
        }
        let _ = updateOperationState(
            transaction, receipt.operationId, operationStateFromName(observedState), targetOpState
        )
        insertThreadItem(transaction, item)
        settleCanonicalApprovalContinuation(transaction, transition, item, receipt, observedState, appended: appended)
        updateThreadRecord(transaction, transition.before, transition.after)
    }

    private func insertOperationReceiptWithGuards(
        transaction: SqliteTransaction,
        receipt: OperationReceipt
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
        insertOperationReceipt(transaction, receipt)
    }

    private func commitSettlement(
        transaction: SqliteTransaction,
        transition: ThreadTransition,
        turnState: String,
        runState: String
    ): Unit {
        let turnId = transition.before.thread.activeTurnId.getOrThrow()
        let runId = transition.before.activeRunId.getOrThrow()
        let terminalRunTransition = transition.runTransition.getOrThrow()
        if (!legalRunTransition(terminalRunTransition.from, terminalRunTransition.to) ||
            runStateName(terminalRunTransition.to) != runState) {
            throw IllegalStateException("Run settlement requires a legal terminal RunTransition")
        }
        if (runState == "completed") {
            let unknownOps = transaction.query(
                "SELECT o.id FROM operations o LEFT JOIN operation_receipts r ON r.operation_id=o.id " +
                    "WHERE o.run_id=? AND (o.state='recovery_required' OR r.outcome='unknown') LIMIT 1",
                [SqlParameter.Text(runId.value)]
            )
            if (!unknownOps.isEmpty()) {
                throw IllegalStateException(
                    "Run with recovery_required Operation or unknown Receipt cannot settle as completed"
                )
            }
            requireCompletedRunHasNoWorkDebt(transaction, runId, knownParentAllocation)
            sealApprovedPlanCompletion(transaction, runId, knownParentAllocation)
        }
        transaction.execute(
            "UPDATE turns SET state=?,active_run_id=NULL WHERE id=? AND thread_id=? AND active_run_id=?",
            [SqlParameter.Text(turnState), SqlParameter.Text(turnId.value),
             SqlParameter.Text(transition.before.thread.id.value), SqlParameter.Text(runId.value)]
        )
        requireStoreChanged(transaction, "Turn settlement lost its owner")
        let observedAt = if (transition.runTransitionObservedAtMillis > 0) {
            transition.runTransitionObservedAtMillis
        } else {
            transition.finishedAtMillis.getOrDefault({ => 0 })
        }
        let finishedAt = match (transition.finishedAtMillis) {
            case Some(value) => value
            case None => observedAt
        }
        let binding = RunBinding(
            transition.before.thread.id,
            turnId,
            runId,
            transition.before.activeEpoch
        )
        if (terminalRunTransition.sequence == 0 && transition.kind == ThreadTransitionKind.RunCancelled) {
            let stateRows = transaction.query(
                "SELECT state FROM runs WHERE id=? AND thread_id=? AND turn_id=? AND epoch=?",
                [
                    SqlParameter.Text(runId.value),
                    SqlParameter.Text(transition.before.thread.id.value),
                    SqlParameter.Text(turnId.value),
                    SqlParameter.Int64Value(transition.before.activeEpoch)
                ]
            )
            if (stateRows.size != 1) {
                throw IllegalStateException("Run cancellation lost its durable Run binding")
            }
            let currentState = runStateFromName(stateRows[0].required(0))
            let nextSeq = Int64.parse(transaction.query(
                "SELECT COALESCE(MAX(sequence),0)+1 FROM run_journal WHERE run_id=?",
                [SqlParameter.Text(runId.value)]
            )[0].required(0))
            if (currentState == RunState.Cancelling || currentState == RunState.Suspended) {
                persistRunTransition(
                    transaction,
                    binding,
                    RunTransition(nextSeq, currentState, RunState.Cancelled, terminalRunTransition.reason),
                    observedAt,
                    cancellationReason: transition.cancellationReason,
                    finishedAtMillis: Some(finishedAt),
                    finalUsage: transition.finalUsage
                )
            } else {
                persistRunTransition(
                    transaction,
                    binding,
                    RunTransition(nextSeq, currentState, RunState.Cancelling, terminalRunTransition.reason),
                    observedAt
                )
                persistRunTransition(
                    transaction,
                    binding,
                    RunTransition(nextSeq + 1, RunState.Cancelling, RunState.Cancelled, terminalRunTransition.reason),
                    observedAt,
                    cancellationReason: transition.cancellationReason,
                    finishedAtMillis: Some(finishedAt),
                    finalUsage: transition.finalUsage
                )
            }
        } else {
            let journalTransition = if (terminalRunTransition.sequence > 0) {
                terminalRunTransition
            } else {
                let nextSeq = Int64.parse(transaction.query(
                    "SELECT COALESCE(MAX(sequence),0)+1 FROM run_journal WHERE run_id=?",
                    [SqlParameter.Text(runId.value)]
                )[0].required(0))
                RunTransition(nextSeq, terminalRunTransition.from, terminalRunTransition.to, terminalRunTransition.reason)
            }
            persistRunTransition(
                transaction,
                binding,
                journalTransition,
                observedAt,
                cancellationReason: transition.cancellationReason,
                finishedAtMillis: Some(finishedAt),
                finalUsage: transition.finalUsage
            )
        }
        // Tombstone and remove any live continuation pointer on terminal settlement
        // so completed/failed/cancelled/recovery_required Runs never retain an
        // executable continuation in run_continuations across restarts.
        if (!transaction.query(
            "SELECT 1 FROM run_continuations WHERE run_id=?",
            [SqlParameter.Text(runId.value)]
        ).isEmpty()) {
            let _ = removeContinuation(
                transaction,
                transition.before.thread.id,
                runId,
                None,
                observedAt
            )
        }
        transaction.execute(
            "UPDATE step_records SET status=?,settled_at_millis=COALESCE(settled_at_millis," +
                match (transition.finishedAtMillis) {
                    case Some(value) => value.toString()
                    case None => "opened_at_millis"
                } + "),revision=revision+1 WHERE run_id=? AND status='open'",
            [SqlParameter.Text(stepStatusForRun(runState)), SqlParameter.Text(runId.value)]
        )
        transaction.execute(
            "UPDATE lane_inbox_entries SET status='applied',revision=revision+1 " +
                "WHERE claimed_step_id IN (SELECT id FROM step_records WHERE run_id=?) AND status='claimed'",
            [SqlParameter.Text(runId.value)]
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

    let initiatorKind = if (isHostServiceInitiator(item)) { "host_service" }
        else if (isExternalInitiator(item)) { "external" }
        else if (isInternalModelMaintenanceInitiator(item)) { "model_maintenance" }
        else if (isContinuationInitiatorDescription(item)) { "continuation" }
        else if (isManagedJobInitiator(item)) { "managed_job" }
        else { "user" }
    let accepted = sealRunContinuation(RunContinuation(
        runId,
        laneId,
        turn.id,
        0,
        RunExecutionPhase.Accepted(AcceptedPhaseData(initiatorKind: initiatorKind, reason: "turn_started")),
        compositionId,
        laneSnapshotId
    ))
    let _ = persistContinuation(transaction, threadId, Some(0), accepted, item.createdAtMillis)
}

func stepStatusForRun(runState: String): String {
    match (runState) {
        case "completed" => "completed"
        case "cancelled" => "cancelled"
        case "recovery_required" => "quarantined"
        case _ => "failed"
    }
}

func requireCompletedRunHasNoWorkDebt(
    transaction: SqliteTransaction,
    runId: RunId,
    allocate: ?(Int64)->LogicalJsonOwnerReservation
): Unit {
    if (let Some(continuation) <- loadRunContinuation(transaction, runId)) {
        if (!continuation.isSealed() || continuation.hasPendingWork()) {
            throw IllegalStateException("completed Run still owns durable WorkDebt")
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

func requireCanonicalUnstartedExecution204(transaction: SqliteTransaction,
    transition: ThreadTransition, item: ThreadItem, receipt: OperationReceipt,
    allocate: ?(Int64)->LogicalJsonOwnerReservation): Unit {
    let code = receipt.detail.field("code")
    if (code.isNone() || code.getOrThrow().unifiedKind != ValueKind.Text ||
        code.getOrThrow().text != "tool.execution_not_admitted") { return }
    let originalBank = match (allocate) {
        case Some(value) => value
        case None => throw IllegalStateException("unstarted canonical settlement requires its original sink bank") }
    let payment = originalBank(131072)
    try { requireCanonicalUnstartedExecutionFrame204(transaction, transition, item, receipt, payment) }
    finally { payment.close() }
}
func requireCanonicalUnstartedExecutionFrame204(transaction: SqliteTransaction,
    transition: ThreadTransition, item: ThreadItem, receipt: OperationReceipt,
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
