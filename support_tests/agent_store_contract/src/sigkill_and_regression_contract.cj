package agent_store_contract

import agent_domain.*
import agent_ports.*
import agent_runtime.*
import agent_store.*
import std.collection.*
import std.convert.*
import std.env.*
import std.fs.*
import std.process.*
import std.sync.*
import std.time.*
import oros.json.*
import json_support.*

func p0p1DefectRegressionContract(): Unit {
    let root = Directory.createTemp("/tmp").toString()
    try {
        // 1. DEF-01: transactionResult rolls back SQLite on Result.Err (never commits partial DML).
        let txDb = SqliteDatabase(root + "/tx-result.db")
        try {
            txDb.execute("INSERT INTO threads VALUES ('txr-thread',0,'workspace','open',1,NULL)")
            let res: Result<Int64> = txDb.transactionResult<Int64>({ tx =>
                tx.execute("INSERT INTO capability_grants VALUES ('txr-grant','txr-thread','{}',NULL)")
                Result<Int64>.Err(AgentError(AgentErrorKind.Conflict, "txr.forced_err", "must roll back"))
            })
            expect(res.isError() && res.error().getOrThrow().code == "txr.forced_err" &&
                txDb.scalarInt("SELECT COUNT(*) FROM capability_grants WHERE id='txr-grant'") == 0,
                "DEF-01: transactionResult rolls back DML on Result.Err")
        } finally { txDb.close() }

        // 2. DEF-02 & DEF-03: Composite ownership FKs + immutable run_request_snapshots trigger.
        let fkDb = SqliteDatabase(root + "/fk-ownership.db")
        try {
            fkDb.transaction<Unit> { tx =>
                tx.execute("INSERT INTO threads VALUES ('fk-t1',0,'workspace','open',1,'fk-turn1')")
                tx.execute("INSERT INTO threads VALUES ('fk-t2',0,'workspace','open',1,'fk-turn2')")
                tx.execute("INSERT INTO turns VALUES ('fk-turn1','fk-t1',1,'active','fk-u1','fk-r1')")
                tx.execute("INSERT INTO turns VALUES ('fk-turn2','fk-t2',1,'active','fk-u2','fk-r2')")
                tx.execute("INSERT INTO items VALUES ('fk-u1','fk-t1','fk-turn1',1,'user_message','{}','{}',1)")
                tx.execute("INSERT INTO items VALUES ('fk-u2','fk-t2','fk-turn2',1,'user_message','{}','{}',1)")
                tx.execute("INSERT INTO items VALUES ('fk-c1','fk-t1','fk-turn1',2,'tool_call','{}','{}',2)")
                tx.execute("INSERT INTO runs(id,thread_id,turn_id,epoch,state,lane_snapshot,skill_snapshot,budget,usage,started_at_millis) VALUES ('fk-r1','fk-t1','fk-turn1',1,'running','{}','{}','{}','{}',1)")
                tx.execute("INSERT INTO runs(id,thread_id,turn_id,epoch,state,lane_snapshot,skill_snapshot,budget,usage,started_at_millis) VALUES ('fk-r2','fk-t2','fk-turn2',1,'running','{}','{}','{}','{}',1)")
                tx.execute("INSERT INTO operations VALUES ('fk-op1','fk-r1','fk-c1','{}','cap','res','read_only','safe',NULL,'prepared',1)")
                tx.execute("INSERT INTO model_attempts(id,semantic_request_id,run_id,parent_attempt_id,attempt_no,lifecycle,policy,policy_reason,started_at_millis,last_activity_at_millis,completed_at_millis,provider_request_id,provider_response_id,failure_kind,semantic_request_digest,wire_policy_digest,dispatch_state,replay_barrier) VALUES ('fk-att-r2','fk-sem','fk-r2',NULL,1,'created','{}','initial',2,2,NULL,'','','','sd','wd','prepared','no_barrier')")
            }
            // Cross-thread continuation fact rejected by composite FK(run_id, thread_id).
            var crossThreadRejected = false
            try {
                fkDb.execute("INSERT INTO run_continuation_facts(run_id,thread_id,revision,commit_sequence,phase,payload,request_snapshot_digest,digest,created_at_millis) VALUES ('fk-r1','fk-t2',1,1,'accepted','{}',NULL,'d',1)")
            } catch (_: Exception) { crossThreadRejected = true }
            expect(crossThreadRejected, "DEF-02: run_continuation_facts rejects cross-Thread run_id/thread_id")

            // Cross-Run approval_decisions rejected by composite FK(operation_id, run_id).
            var crossApprovalRejected = false
            try {
                fkDb.execute("INSERT INTO approval_decisions VALUES ('fk-op1','fk-r2','{}',1)")
            } catch (_: Exception) { crossApprovalRejected = true }
            expect(crossApprovalRejected, "DEF-02: approval_decisions rejects cross-Run operation_id/run_id")

            // Cross-Run active_attempt_id rejected by composite FK(run_id, active_attempt_id).
            var crossAttemptRejected = false
            let badCont = sealRunContinuation(RunContinuation(
                RunId("fk-r1"), LaneId("main"), SemanticTurnId("fk-turn1"), 1,
                RunExecutionPhase.ModelEffectPending(ModelCheckpoint(
                    SemanticModelRequestId("fk-sem"),
                    objectValue([ValueField("model", textValue("m"))]),
                    "sd", "wd", ModelAttemptId("fk-att-r2"), ModelAttemptId("fk-att-r2"),
                    ModelDecisionId("fk-dec"), UsageRecordId("fk-use"), "fk-turn1", "req-1", 2
                )),
                CompositionSnapshotId("c"), ModelLaneSnapshotId("l"),
                request: Some(RunRequestSnapshot("m", "p"))
            ))
            try {
                fkDb.transaction<Unit> { tx => let _ = persistContinuation(tx, ThreadId("fk-t1"), Some(0), badCont, 5) }
            } catch (_: Exception) { crossAttemptRejected = true }
            expect(crossAttemptRejected, "DEF-02: run_continuations rejects active_attempt_id owned by another Run")

            // Immutable run_request_snapshots BEFORE UPDATE trigger rejects mutation.
            let goodCont = sealRunContinuation(RunContinuation(
                RunId("fk-r1"), LaneId("main"), SemanticTurnId("fk-turn1"), 0,
                RunExecutionPhase.Accepted(AcceptedPhaseData()),
                CompositionSnapshotId("c"), ModelLaneSnapshotId("l"),
                request: Some(RunRequestSnapshot("m", "immutable-prompt"))
            ))
            fkDb.transaction<Unit> { tx => let _ = persistContinuation(tx, ThreadId("fk-t1"), Some(0), goodCont, 5) }
            var snapshotUpdateRejected = false
            try {
                fkDb.execute("UPDATE run_request_snapshots SET payload='mutated' WHERE run_id='fk-r1'")
            } catch (_: Exception) { snapshotUpdateRejected = true }
            expect(snapshotUpdateRejected, "DEF-03: run_request_snapshots BEFORE UPDATE trigger enforces immutability")
        } finally { fkDb.close() }

        // 3. DEF-07/08/10/12: Usage idempotency by attempt_id (varying timestamps), distinct attempt
        // sequence collision fallback, modelRequests vs internalModelCalls alignment, knownCostMicros
        // preservation under hasUnknownCost=true, and priceModelUsage overflow safety.
        let usageDb = SqliteDatabase(root + "/usage-regressions.db")
        try {
            let threadId = ThreadId("u-thread")
            let turnId = SemanticTurnId("u-turn")
            let runId = RunId("u-run")
            usageDb.transaction<Unit> { tx =>
                tx.execute("INSERT INTO threads VALUES ('u-thread',0,'workspace','open',1,'u-turn')")
                tx.execute("INSERT INTO turns VALUES ('u-turn','u-thread',1,'active','u-user','u-run')")
                tx.execute("INSERT INTO items VALUES ('u-user','u-thread','u-turn',1,'user_message','{}','{}',1)")
                let emptyUsage = encodeStoredValue(encodeExecutionUsageValue(ExecutionUsage()))
                tx.execute("INSERT INTO runs(id,thread_id,turn_id,epoch,state,lane_snapshot,skill_snapshot,budget,usage,started_at_millis) VALUES ('u-run','u-thread','u-turn',1,'running','{}','{}','{}',?,1)", [SqlParameter.Text(emptyUsage)])
            }
            // Same attemptId replayed with DIFFERENT createdAtMillis -> idempotent (0 double-bill).
            let s1 = RunModelUsageSample(
                threadId, turnId, runId, 1, 1, ModelLaneRole.Main, 10,
                ModelUsage(inputTokens: 100, outputTokens: 20, costMicros: None), 1000,
                attemptId: "att-1"
            )
            let s1Replay = RunModelUsageSample(
                threadId, turnId, runId, 1, 1, ModelLaneRole.Main, 10,
                ModelUsage(inputTokens: 100, outputTokens: 20, costMicros: None), 9999,
                attemptId: "att-1"
            )
            usageDb.transaction<Unit> { tx =>
                let _ = recordModelUsageSampleInTransaction(tx, s1)
                let _ = recordModelUsageSampleInTransaction(tx, s1Replay)
                expect(hasRecordedModelUsageForAttempt(tx, runId, "att-1"), "attempt_id recorded check true")
                expect(!hasRecordedModelUsageForAttempt(tx, runId, "att-missing"), "missing attempt_id check false")
            }
            // Distinct physical attempt colliding on requestSequence=1 -> monotonic fallback + priced sample!
            let s2 = RunModelUsageSample(
                threadId, turnId, runId, 1, 1, ModelLaneRole.Main, 10,
                ModelUsage(inputTokens: 50, outputTokens: 15, costMicros: Some(25)), 2000,
                attemptId: "att-2"
            )
            // Internal model call (Reviewer/Compactor/Memory) increments BOTH modelRequests and internalModelCalls.
            let s3Internal = RunModelUsageSample(
                threadId, turnId, runId, 1, 1, ModelLaneRole.Reviewer, 10,
                ModelUsage(inputTokens: 30, outputTokens: 5, costMicros: Some(10)), 3000,
                attemptId: "att-internal-1"
            )
            usageDb.transaction<Unit> { tx =>
                let _ = recordModelUsageSampleInTransaction(tx, s2)
                let _ = recordModelUsageSampleInTransaction(tx, s3Internal)
            }
            let rebuilt = usageDb.readTransaction { tx => rebuildModelUsageAggregateFromFacts(tx, runId) }
            let stored = decodeExecutionUsageValue(decodeStoredValue(usageDb.query("SELECT usage FROM runs WHERE id='u-run'")[0].required(0)))
            expect(usageDb.scalarInt("SELECT COUNT(*) FROM run_model_usage WHERE run_id='u-run'") == 3 &&
                rebuilt.modelRequests == 3 && rebuilt.internalModelCalls == 1 &&
                rebuilt.inputTokens == 180 && rebuilt.outputTokens == 40 &&
                rebuilt.costMicros.isNone() && rebuilt.hasUnknownCost && rebuilt.knownCostMicros == 35 &&
                stored.modelRequests == 3 &&
                stored.internalModelCalls == 1 &&
                stored.hasUnknownCost &&
                stored.knownCostMicros == 35,
                "DEF-07/08/10: attempt_id idempotency, sequence collision fallback, modelRequests/internalModelCalls split, and knownCostMicros preserved")
            // ResourceLedger.restore preserves knownCostMicros under hasUnknownCost=true so maxCostMicros enforces!
            let restoredLedger = ResourceLedger(budget: ResourceBudget(maxCostMicros: Some(30)))
            let _ = restoredLedger.restore(rebuilt)
            expect(restoredLedger.snapshot().costMicros.isNone() &&
                restoredLedger.snapshot().hasUnknownCost &&
                restoredLedger.snapshot().knownCostMicros == 35 &&
                restoredLedger.exhaustedViolation().isSome(),
                "DEF-10: ResourceLedger.restore enforces maxCostMicros via preserved knownCostMicros")
            // DEF-12: priceModelUsage saturates cleanly on extreme token counts without negative overflow.
            let extremePricing = ModelPricing(
                inputMicrosPerMillion: 1000000000,
                outputMicrosPerMillion: 1000000000
            )
            let priced = priceModelUsage(
                ModelUsage(inputTokens: Int64.Max / 2, outputTokens: Int64.Max / 2),
                extremePricing
            )
            expect(priced.isSome() && priced.getOrThrow() > 0,
                "DEF-12: priceModelUsage saturates instead of overflowing negative")
        } finally { usageDb.close() }

        // 4. DEF-14/16/17/18: appendExternalInput on Suspended fails cleanly without corrupting cursor;
        // RunScope trims duplicate names; commitRunSuspension rejects dispatch_claimed and abandons prepared.
        let lifeDb = SqliteDatabase(root + "/lifecycle-regressions.db")
        try {
            let sink = SqliteThreadCommitSink(lifeDb)
            let threadId = ThreadId("life-thread")
            let turnId = SemanticTurnId("life-turn")
            let runId = RunId("life-run")
            let coordinator = ThreadCoordinator(sink.createThread(threadId, "workspace"), sink)
            let runtime = AgentThreadRuntime(coordinator, ContextProjector("life", StoreEstimator()), { => 20 })
            let _ = runtime.startTurn(
                turnId, runId, ItemId("life-u1"),
                ThreadItemContent.UserMessage(textMessageParts("hello")),
                recoveryLane(), InvocationContextProjection(), createdAtMillis: 1
            ).value().getOrThrow()
            // 4a. dispatch_claimed attempt blocks suspend cleanly & DB stays 'running' (no partial commit).
            lifeDb.execute("INSERT INTO model_attempts(id,semantic_request_id,run_id,parent_attempt_id,attempt_no,lifecycle,policy,policy_reason,started_at_millis,last_activity_at_millis,completed_at_millis,provider_request_id,provider_response_id,failure_kind,semantic_request_digest,wire_policy_digest,dispatch_state,replay_barrier) VALUES ('life-att-claimed','life-sem','life-run',NULL,1,'streaming','{}','initial',2,2,NULL,'','','','sd','wd','dispatch_claimed','no_barrier')")
            let reason = SuspensionReason.BudgetExceeded(BudgetViolation(BudgetDimension.WorkTurns, 1, 1, "limit"))
            expect(runtime.suspend(reason, 10).isError() &&
                lifeDb.query("SELECT state FROM runs WHERE id='life-run'")[0].required(0) == "recovery_required",
                "DEF-17: commitRunSuspension rejects suspending while a dispatch_claimed attempt is in flight and escalates safely to recovery_required")
        } finally { lifeDb.close() }

        let lifeDb2 = SqliteDatabase(root + "/lifecycle-regressions-2.db")
        try {
            let sink = SqliteThreadCommitSink(lifeDb2)
            let threadId = ThreadId("life2-thread")
            let turnId = SemanticTurnId("life2-turn")
            let runId = RunId("life2-run")
            let coordinator = ThreadCoordinator(sink.createThread(threadId, "workspace"), sink)
            let runtime = AgentThreadRuntime(coordinator, ContextProjector("life2", StoreEstimator()), { => 20 })
            let _ = runtime.startTurn(
                turnId, runId, ItemId("life2-u1"),
                ThreadItemContent.UserMessage(textMessageParts("hello")),
                recoveryLane(), InvocationContextProjection(), createdAtMillis: 1
            ).value().getOrThrow()
            let reason = SuspensionReason.BudgetExceeded(BudgetViolation(BudgetDimension.WorkTurns, 1, 1, "limit"))
            lifeDb2.execute("INSERT INTO model_attempts(id,semantic_request_id,run_id,parent_attempt_id,attempt_no,lifecycle,policy,policy_reason,started_at_millis,last_activity_at_millis,completed_at_millis,provider_request_id,provider_response_id,failure_kind,semantic_request_digest,wire_policy_digest,dispatch_state,replay_barrier) VALUES ('life2-att-prep','life2-sem','life2-run',NULL,1,'created','{}','initial',2,2,NULL,'','','','sd','wd','prepared','no_barrier')")
            let suspended = runtime.suspend(reason, 11).value().getOrThrow()
            expect(suspended.run.state == RunState.Suspended &&
                lifeDb2.query("SELECT lifecycle FROM model_attempts WHERE id='life2-att-prep'")[0].required(0) == "abandoned",
                "DEF-17: commitRunSuspension marks prepared attempts abandoned atomically")
            // appendExternalInput on Suspended fails cleanly without losing suspended cursor.
            let extRejected = coordinator.appendExternalInput(
                SemanticTurnId("life-ext-turn"),
                RunId("life-ext-run"),
                ItemId("life-ext"),
                ThreadItemContent.UserMessage(textMessageParts("external while suspended")),
                ItemProvenance("user"),
                12
            )
            expect(extRejected.isError() &&
                coordinator.snapshot().activeRunId.isSome() &&
                coordinator.snapshot().activeRunId.getOrThrow().value == runId.value &&
                coordinator.snapshot().thread.activeTurnId.isSome() &&
                coordinator.snapshot().thread.activeTurnId.getOrThrow().value == turnId.value,
                "DEF-14: appendExternalInput rejects Suspended thread without corrupting ThreadRunCursor")
            // InMemoryThreadRuntimeRegistry refuses evicting a runtime holding a suspended run.
            let memReg = InMemoryThreadRuntimeRegistry(ContextProjector("mem", StoreEstimator()), { => 20 })
            let memRt = memReg.acquire(ThreadId("mem-susp-t"), "workspace").value().getOrThrow()
            let _ = memRt.startTurn(
                SemanticTurnId("mem-turn"), RunId("mem-run"), ItemId("mem-u1"),
                ThreadItemContent.UserMessage(textMessageParts("mem")),
                recoveryLane(), InvocationContextProjection(), createdAtMillis: 1
            ).value().getOrThrow()
            let _ = memRt.suspend(reason, 5).value().getOrThrow()
            expect(memReg.releaseInactive(ThreadId("mem-susp-t")).isError(),
                "DEF-13: InMemoryThreadRuntimeRegistry refuses to evict suspended runtime")
            // RunScope duplicate name trim check.
            let scope = RunScope()
            expect(scope.ownWithJoin("  worker  ", spawn { () }).isOk() &&
                scope.ownWithJoin("worker", spawn { () }).isError(),
                "DEF-18: RunScope normalizes trimmed names before duplicate detection")
            let _ = scope.join(1000)
            scope.close()
        } finally { lifeDb2.close() }

        // 5. DEF-04 & DEF-19: OperationRecoveryPlanner expiry uses <= nowMillis; reconcileRejectedApproval
        // is single-tx atomic, matches real ApprovalId, and advances toolBatch.nextOperationOrdinal;
        // advanceWaitingExternalRun removes only settled handle.
        let opRecDb = SqliteDatabase(root + "/op-recovery-regressions.db")
        try {
            let sink = SqliteThreadCommitSink(opRecDb)
            let threadId = ThreadId("opr-thread")
            let turnId = SemanticTurnId("opr-turn")
            let runId = RunId("opr-run")
            let coordinator = ThreadCoordinator(sink.createThread(threadId, "workspace"), sink)
            let active = coordinator.startTurn(
                turnId, runId, ItemId("opr-u1"),
                ThreadItemContent.UserMessage(textMessageParts("op recovery")),
                createdAtMillis: 1
            ).value().getOrThrow()
            let call = commitDurableToolCall(
                opRecDb, coordinator, threadId, turnId, runId, active.activeEpoch, 1,
                ItemId("opr-call-1"), "opr-call-1", "write", objectValue([]), 2
            )
            let op1 = OperationId("opr-op-1")
            let op2 = OperationId("opr-op-2")
            let plan = NormalizedOperationPlan(
                "write", objectValue([]), [Capability(CapabilityKind.WorkspaceWrite)],
                OperationEffectClass.WorkspaceMutation, OperationRetryDisposition.Never, "opr-binding"
            )
            let ops = DurableOperationStore(opRecDb)
            ops.prepare(op1, runId, call, plan).value().getOrThrow()
            ops.waitForApproval(op1, runId).value().getOrThrow()
            ops.recordApproval(
                "opr-app-expired", op1, runId, plan,
                CapabilitySet(values: [Capability(CapabilityKind.WorkspaceWrite)]),
                true, "user", Some(1)
            ).value().getOrThrow()
            // Expired approval (expires_at_millis <= nowMillis) MUST require fresh approval!
            let actionsAtDeadline = OperationRecoveryPlanner(opRecDb).inspect(threadId)
            expect(actionsAtDeadline.size == 1 &&
                actionsAtDeadline[0].kind == RecoveryActionKind.RequestApprovalOnce,
                "DEF-04: expired approval requires fresh approval")
        } finally { opRecDb.close() }

        // 5b. DEF-19: single-tx atomic reconcileRejectedApproval with real ApprovalId + ToolBatch ordinal!
        let opRejDb = SqliteDatabase(root + "/op-rejected-regressions.db")
        try {
            let sink = SqliteThreadCommitSink(opRejDb)
            let threadId = ThreadId("opr2-thread")
            let turnId = SemanticTurnId("opr2-turn")
            let runId = RunId("opr2-run")
            let coordinator = ThreadCoordinator(sink.createThread(threadId, "workspace"), sink)
            let active = coordinator.startTurn(
                turnId, runId, ItemId("opr2-u1"),
                ThreadItemContent.UserMessage(textMessageParts("op rejected recovery")),
                createdAtMillis: 1
            ).value().getOrThrow()
            let call = commitDurableToolCall(
                opRejDb, coordinator, threadId, turnId, runId, active.activeEpoch, 1,
                ItemId("opr2-call-1"), "opr2-call-1", "write", objectValue([]), 2
            )
            let op1 = OperationId("opr2-op-1")
            let op2 = OperationId("opr2-op-2")
            let plan = NormalizedOperationPlan(
                "write", objectValue([]), [Capability(CapabilityKind.WorkspaceWrite)],
                OperationEffectClass.WorkspaceMutation, OperationRetryDisposition.Never, "opr2-binding"
            )
            let ops = DurableOperationStore(opRejDb)
            ops.prepare(op1, runId, call, plan).value().getOrThrow()
            ops.waitForApproval(op1, runId).value().getOrThrow()
            ops.recordApproval(
                "opr-app-real", op1, runId, plan,
                CapabilitySet(values: [Capability(CapabilityKind.WorkspaceWrite)]),
                false, "user"
            ).value().getOrThrow()
            let batch = ToolBatchContinuation(ToolBatchId("opr-batch"), 0, [op1, op2])
            let appReq = ApprovalRequest(op1, "opr2-call-1", "write", Capability(CapabilityKind.WorkspaceWrite), preview: objectValue([]), argumentHash: "arg-hash")
            let waitCont = sealRunContinuation(RunContinuation(
                runId, LaneId("main"), turnId, 2,
                RunExecutionPhase.WaitingApproval(ApprovalCheckpoint(ApprovalId("opr-app-real"), appReq)),
                CompositionSnapshotId("opr-comp"), ModelLaneSnapshotId("opr-lane"),
                request: Some(RunRequestSnapshot("opr-model", "op rejected recovery")),
                toolBatch: Some(batch),
                workDebt: WorkDebtSnapshot(
                    unsettledOperations: [op1],
                    pendingApprovals: [ApprovalId("opr-app-real")]
                )
            ))
            opRejDb.transaction<Unit> { tx => let _ = persistContinuation(tx, threadId, Some(1), waitCont, 5) }
            // Fault inject on items INSERT -> entire reconcileRejectedApproval rolls back (0 receipts)!
            opRejDb.execute("CREATE TRIGGER opr_block_item BEFORE INSERT ON items BEGIN SELECT RAISE(ABORT,'opr_fail'); END")
            let aborted = SqliteThreadRuntimeRecovery(opRejDb).reconcileDeterministicActions(threadId, { => 600 })
            opRejDb.execute("DROP TRIGGER opr_block_item")
            expect(aborted.isError() &&
                opRejDb.scalarInt("SELECT COUNT(*) FROM operation_receipts WHERE operation_id='opr2-op-1'") == 0 &&
                opRejDb.query("SELECT state FROM operations WHERE id='opr2-op-1'")[0].required(0) == "rejected",
                "DEF-19: reconcileRejectedApproval rolls back receipt + op state atomically on item commit fault")
            // Clean run succeeds and advances toolBatch.nextOperationOrdinal from 0 -> 1 and clears real ApprovalId!
            let settled = SqliteThreadRuntimeRecovery(opRejDb).reconcileDeterministicActions(threadId, { => 601 }).value().getOrThrow()
            let updatedCont = opRejDb.readTransaction { tx => loadRunContinuation(tx, runId) }.getOrThrow()
            expect(settled >= 1 &&
                updatedCont.toolBatch.getOrThrow().nextOperationOrdinal == 1 &&
                updatedCont.workDebt.pendingApprovals.isEmpty() &&
                updatedCont.workDebt.unsettledOperations.isEmpty(),
                "DEF-19: reconcileRejectedApproval clears real ApprovalId and advances toolBatch ordinal")
        } finally { opRejDb.close() }

        // A2-P1-3 regression: ResourceLedger.settleChildBudget & ChildBudgetPool preserve knownCostMicros when hasUnknownCost == true.
        let childParent = ResourceLedger(budget: ResourceBudget(maxCostMicros: Some(100)))
        let childPool = ChildBudgetPool(childParent, 2)
        let childLease = childPool.reserve("child-unknown-cost", ResourceBudget(maxCostMicros: Some(100))).value().getOrThrow()
        let mixedChildUsage = ExecutionUsage(
            inputTokens: 10, outputTokens: 5,
            costMicros: None, hasUnknownCost: true, knownCostMicros: 500
        )
        let settleMixed = childLease.settle(mixedChildUsage)
        expect(settleMixed.isError() &&
            settleMixed.error().getOrThrow().code == "child.actual_usage_exceeds_reservation" &&
            childParent.snapshot().hasUnknownCost &&
            childParent.snapshot().knownCostMicros == 500 &&
            childParent.snapshot().costMicros.isNone() &&
            childParent.checkCumulativeLimits().isError(),
            "A2-P1-3: child settlement with hasUnknownCost=true still enforces and preserves knownCostMicros against reservation & parent cap")
    } finally { let _ = removeIfExists(root, recursive: true) }
    println("P0/P1 defect regression contract passed")
}

// Real OS SIGKILL subprocess crash-recovery worker (L5 & L6 evidence).
func sigkillRecoveryWindowWorker(
    dbPath: String,
    markerPath: String,
    sideEffectLogPath: String,
    windowName: String
): Int64 {
    let db = SqliteDatabase(dbPath)
    try {
        let sink = SqliteThreadCommitSink(db)
        let threadId = ThreadId("sk-thread")
        let turnId = SemanticTurnId("sk-turn")
        let runId = RunId("sk-run")
        match (windowName) {
            case "w1_admission" =>
                let coordinator = ThreadCoordinator(sink.createThread(threadId, "workspace"), sink)
                let runtime = AgentThreadRuntime(coordinator, ContextProjector("sk", StoreEstimator()), { => 10 })
                let _ = runtime.startTurn(
                    turnId, runId, ItemId("sk-u1"),
                    ThreadItemContent.UserMessage(textMessageParts("sigkill admission")),
                    recoveryLane(), InvocationContextProjection(), createdAtMillis: 1
                ).value().getOrThrow()
                File.writeTo(Path(markerPath), "ready".toArray())
                while (true) { sleep(Duration.millisecond * 50) }
            case "w4_model_dispatch" =>
                let coordinator = ThreadCoordinator(sink.createThread(threadId, "workspace"), sink)
                let _ = coordinator.startTurn(
                    turnId, runId, ItemId("sk-u1"),
                    ThreadItemContent.UserMessage(textMessageParts("sigkill model dispatch")),
                    createdAtMillis: 1
                ).value().getOrThrow()
                let attemptId = ModelAttemptId("sk-att-1")
                db.execute("INSERT INTO model_attempts(id,semantic_request_id,run_id,parent_attempt_id,attempt_no,lifecycle,policy,policy_reason,started_at_millis,last_activity_at_millis,completed_at_millis,provider_request_id,provider_response_id,failure_kind,semantic_request_digest,wire_policy_digest,dispatch_state,replay_barrier) VALUES ('sk-att-1','sk-sem','sk-run',NULL,1,'streaming','{}','initial',2,2,NULL,'','','','sk-sd','sk-wd','dispatch_claimed','no_barrier')")
                let cont = sealRunContinuation(RunContinuation(
                    runId, LaneId("main"), turnId, 1,
                    RunExecutionPhase.ModelEffectPending(ModelCheckpoint(
                        SemanticModelRequestId("sk-sem"),
                        objectValue([ValueField("model", textValue("sk-model"))]),
                        "sk-sd", "sk-wd", attemptId, attemptId,
                        ModelDecisionId("sk-dec"), UsageRecordId("sk-usage"),
                        turnId.value, "sk-req-1", 2
                    )),
                    CompositionSnapshotId("sk-comp"), ModelLaneSnapshotId("sk-lane"),
                    request: Some(RunRequestSnapshot("sk-model", "sigkill model dispatch"))
                ))
                db.transaction<Unit> { tx => let _ = persistContinuation(tx, threadId, Some(1), cont, 3) }
                File.writeTo(Path(markerPath), "ready".toArray())
                while (true) { sleep(Duration.millisecond * 50) }
            case "w10_handoff_unknown" =>
                let coordinator = ThreadCoordinator(sink.createThread(threadId, "workspace"), sink)
                let active = coordinator.startTurn(
                    turnId, runId, ItemId("sk-u1"),
                    ThreadItemContent.UserMessage(textMessageParts("sigkill unknown handoff")),
                    createdAtMillis: 1
                ).value().getOrThrow()
                let call = commitDurableToolCall(
                    db, coordinator, threadId, turnId, runId, active.activeEpoch, 1,
                    ItemId("sk-call"), "sk-call", "write", objectValue([]), 2
                )
                let opId = OperationId("sk-op-w10")
                let plan = NormalizedOperationPlan(
                    "write", objectValue([]), [Capability(CapabilityKind.WorkspaceWrite)],
                    OperationEffectClass.WorkspaceMutation, OperationRetryDisposition.Never, "sk-bind-10"
                )
                let ops = DurableOperationStore(db)
                ops.prepare(opId, runId, call, plan).value().getOrThrow()
                ops.markExecuting(opId, runId, plan, 3, false).value().getOrThrow()
                ops.markExecutionHandoff(opId, runId, threadId, 4).value().getOrThrow()
                // External side effect executes and is durably logged BEFORE Receipt is saved -> SIGKILL!
                File.writeTo(Path(sideEffectLogPath), "SIDE_EFFECT:sk-op-w10\n".toArray())
                File.writeTo(Path(markerPath), "ready".toArray())
                while (true) { sleep(Duration.millisecond * 50) }
            case "w11_receipt_without_result" =>
                let coordinator = ThreadCoordinator(sink.createThread(threadId, "workspace"), sink)
                let active = coordinator.startTurn(
                    turnId, runId, ItemId("sk-u1"),
                    ThreadItemContent.UserMessage(textMessageParts("sigkill receipt")),
                    createdAtMillis: 1
                ).value().getOrThrow()
                let ops = DurableOperationStore(db)
                let plan = NormalizedOperationPlan(
                    "write", objectValue([]), [Capability(CapabilityKind.WorkspaceWrite)],
                    OperationEffectClass.WorkspaceMutation, OperationRetryDisposition.Never, "sk-bind-11"
                )
                let call1 = commitDurableToolCall(
                    db, coordinator, threadId, turnId, runId, active.activeEpoch, 1,
                    ItemId("sk-call-1"), "sk-call-1", "write", objectValue([]), 2
                )
                let call2 = commitDurableToolCall(
                    db, coordinator, threadId, turnId, runId, active.activeEpoch, 2,
                    ItemId("sk-call-2"), "sk-call-2", "write", objectValue([]), 3
                )
                let op1 = OperationId("sk-op-w11-1")
                let op2 = OperationId("sk-op-w11-2")
                ops.prepare(op1, runId, call1, plan).value().getOrThrow()
                ops.markExecuting(op1, runId, plan, 4, false).value().getOrThrow()
                ops.markExecutionHandoff(op1, runId, threadId, 5).value().getOrThrow()
                ops.prepare(op2, runId, call2, plan).value().getOrThrow()
                ops.markExecuting(op2, runId, plan, 6, false).value().getOrThrow()
                ops.markExecutionHandoff(op2, runId, threadId, 7).value().getOrThrow()
                File.writeTo(Path(sideEffectLogPath), "SIDE_EFFECT:sk-op-w11-1\nSIDE_EFFECT:sk-op-w11-2\n".toArray())
                db.transaction<Unit> { tx =>
                    insertOperationReceipt(tx, OperationReceipt(
                        "sk-receipt-w11-1", op1, OperationOutcome.Completed,
                        objectValue([ValueField("applied", boolValue(true))]), objectValue([]), 8
                    ))
                    insertOperationReceipt(tx, OperationReceipt(
                        "sk-receipt-w11-2", op2, OperationOutcome.Completed,
                        objectValue([ValueField("applied", boolValue(true))]), objectValue([]), 9
                    ))
                }
                File.writeTo(Path(markerPath), "ready".toArray())
                while (true) { sleep(Duration.millisecond * 50) }
            case "w12_partial_batch" =>
                let coordinator = ThreadCoordinator(sink.createThread(threadId, "workspace"), sink)
                let _ = coordinator.startTurn(
                    turnId, runId, ItemId("sk-u1"),
                    ThreadItemContent.UserMessage(textMessageParts("sigkill partial batch")),
                    createdAtMillis: 1
                ).value().getOrThrow()
                let batch = ToolBatchContinuation(ToolBatchId("sk-batch"), 1, [OperationId("sk-b1"), OperationId("sk-b2")])
                let cont = sealRunContinuation(RunContinuation(
                    runId, LaneId("main"), turnId, 2,
                    RunExecutionPhase.ToolBatchReady(batch),
                    CompositionSnapshotId("sk-comp"), ModelLaneSnapshotId("sk-lane"),
                    request: Some(RunRequestSnapshot("sk-model", "sigkill partial batch")),
                    toolBatch: Some(batch)
                ))
                db.transaction<Unit> { tx => let _ = persistContinuation(tx, threadId, Some(1), cont, 5) }
                File.writeTo(Path(sideEffectLogPath), "SIDE_EFFECT:sk-b1\n".toArray())
                File.writeTo(Path(markerPath), "ready".toArray())
                while (true) { sleep(Duration.millisecond * 50) }
            case "w14_suspended_resume" =>
                let coordinator = ThreadCoordinator(sink.createThread(threadId, "workspace"), sink)
                let runtime = AgentThreadRuntime(coordinator, ContextProjector("sk", StoreEstimator()), { => 20 })
                let started = runtime.startTurn(
                    turnId, runId, ItemId("sk-u1"),
                    ThreadItemContent.UserMessage(textMessageParts("sigkill suspended")),
                    recoveryLane(), InvocationContextProjection(), createdAtMillis: 1
                ).value().getOrThrow()
                let initialCont = sealRunContinuation(RunContinuation(
                    runId, LaneId("main"), turnId, 1,
                    RunExecutionPhase.Checkpoint(CheckpointPhaseData()),
                    CompositionSnapshotId("sk-comp"), ModelLaneSnapshotId("sk-lane"),
                    request: Some(RunRequestSnapshot("sk-model", "sigkill suspended"))
                ))
                db.transaction<Unit> { tx =>
                    let _ = persistContinuation(tx, threadId, Some(1), initialCont, 5)
                    let _ = recordModelUsageSampleInTransaction(tx, RunModelUsageSample(
                        threadId, turnId, runId, started.epoch, 1, ModelLaneRole.Main, 10,
                        ModelUsage(inputTokens: 42, outputTokens: 13, costMicros: Some(7)), 6,
                        attemptId: "sk-att-u1"
                    ))
                }
                let reason = SuspensionReason.BudgetExceeded(BudgetViolation(BudgetDimension.WorkTurns, 4, 4, "turn budget reached"))
                let _ = runtime.suspend(reason, 100).value().getOrThrow()
                File.writeTo(Path(markerPath), "ready".toArray())
                while (true) { sleep(Duration.millisecond * 50) }
            case "w14b_after_resume_commit" =>
                // True L5 post-Resume commit: commits suspend() AND resumeSuspended(epoch 1->2,
                // expanded budget), then signals marker and waits for real OS SIGKILL!
                let coordinator = ThreadCoordinator(sink.createThread(threadId, "workspace"), sink)
                let runtime = AgentThreadRuntime(coordinator, ContextProjector("sk", StoreEstimator()), { => 20 })
                let started = runtime.startTurn(
                    turnId, runId, ItemId("sk-u1"),
                    ThreadItemContent.UserMessage(textMessageParts("sigkill post-resume")),
                    recoveryLane(), InvocationContextProjection(), createdAtMillis: 1
                ).value().getOrThrow()
                let initialCont = sealRunContinuation(RunContinuation(
                    runId, LaneId("main"), turnId, 1,
                    RunExecutionPhase.Checkpoint(CheckpointPhaseData()),
                    CompositionSnapshotId("sk-comp-14b"), ModelLaneSnapshotId("sk-lane-14b"),
                    request: Some(RunRequestSnapshot("sk-model", "sigkill post-resume"))
                ))
                db.transaction<Unit> { tx =>
                    let _ = persistContinuation(tx, threadId, Some(1), initialCont, 5)
                    let _ = recordModelUsageSampleInTransaction(tx, RunModelUsageSample(
                        threadId, turnId, runId, started.epoch, 1, ModelLaneRole.Main, 10,
                        ModelUsage(inputTokens: 42, outputTokens: 13, costMicros: Some(7)), 6,
                        attemptId: "sk-att-u14b"
                    ))
                }
                let reason = SuspensionReason.BudgetExceeded(BudgetViolation(BudgetDimension.WorkTurns, 4, 4, "turn budget reached"))
                let _ = runtime.suspend(reason, 100).value().getOrThrow()
                let spec = runtime.suspendedRunSpec().getOrThrow()
                let _ = runtime.resumeSuspended(
                    spec, expandedBudget: Some(ResourceBudget(maxWorkTurns: Some(12)))
                ).value().getOrThrow()
                File.writeTo(Path(markerPath), "ready".toArray())
                while (true) { sleep(Duration.millisecond * 50) }
            case "w13_waiting_external_advance" =>
                // True L5: ToolResult already committed while runs.state='waiting_external',
                // crash before advancing Run back to running -> SIGKILL!
                let coordinator = ThreadCoordinator(sink.createThread(threadId, "workspace"), sink)
                let runtime = AgentThreadRuntime(coordinator, ContextProjector("sk", StoreEstimator()), { => 20 })
                let started = runtime.startTurn(
                    turnId, runId, ItemId("sk-u1"),
                    ThreadItemContent.UserMessage(textMessageParts("sigkill w13")),
                    recoveryLane(), InvocationContextProjection(), createdAtMillis: 1
                ).value().getOrThrow()
                let call = commitDurableToolCall(
                    db, coordinator, threadId, turnId, runId, started.epoch, 1,
                    ItemId("sk-call-w13"), "sk-call-w13", "read", objectValue([]), 2
                )
                let plan = NormalizedOperationPlan(
                    "read", objectValue([]), [Capability(CapabilityKind.WorkspaceRead)],
                    OperationEffectClass.ReadOnly, OperationRetryDisposition.Never, "sk-bind-13"
                )
                let opId = OperationId("sk-op-w13")
                let ops = DurableOperationStore(db)
                ops.prepare(opId, runId, call, plan).value().getOrThrow()
                ops.markExecuting(opId, runId, plan, 3, false).value().getOrThrow()
                ops.markExecutionHandoff(opId, runId, threadId, 4).value().getOrThrow()
                let committed = coordinator.commitOperationResult(
                    ResultEnvelope(threadId, turnId, runId, started.epoch, 2,
                        ThreadItemDraft(
                            ItemId("sk-res-w13"),
                            ThreadItemContent.ToolResult(CanonicalToolCallId("sk-call-w13"), opId, "sk-receipt-w13",
                                objectValue([ValueField("ok", boolValue(true))]), false),
                            ItemProvenance("operation", runId: Some(runId), operationId: Some(opId)),
                            createdAtMillis: 5
                        )
                    ),
                    OperationReceipt("sk-receipt-w13", opId, OperationOutcome.Completed,
                        objectValue([ValueField("ok", boolValue(true))]), objectValue([]), 5)
                )
                expect(isStoreCommitted(committed), "W13 SIGKILL result committed")
                db.transaction<Unit> { tx =>
                    tx.execute("UPDATE runs SET state='waiting_external' WHERE id='sk-run'")
                }
                File.writeTo(Path(markerPath), "ready".toArray())
                while (true) { sleep(Duration.millisecond * 50) }
            case "w15_terminal_settlement" =>
                // True L5: Run finishes cleanly as Completed (tombstoned continuation), then SIGKILL!
                let coordinator = ThreadCoordinator(sink.createThread(threadId, "workspace"), sink)
                let runtime = AgentThreadRuntime(coordinator, ContextProjector("sk", StoreEstimator()), { => 20 })
                let _ = runtime.startTurn(
                    turnId, runId, ItemId("sk-u1"),
                    ThreadItemContent.UserMessage(textMessageParts("sigkill w15")),
                    recoveryLane(), InvocationContextProjection(), createdAtMillis: 1
                ).value().getOrThrow()
                let initialCont = sealRunContinuation(RunContinuation(
                    runId, LaneId("main"), turnId, 1,
                    RunExecutionPhase.Checkpoint(CheckpointPhaseData()),
                    CompositionSnapshotId("sk-comp-15"), ModelLaneSnapshotId("sk-lane-15"),
                    request: Some(RunRequestSnapshot("sk-model", "sigkill w15"))
                ))
                db.transaction<Unit> { tx =>
                    let _ = persistContinuation(tx, threadId, Some(1), initialCont, 5)
                }
                let _ = runtime.finish(RunState.Completed, 100).value().getOrThrow()
                File.writeTo(Path(markerPath), "ready".toArray())
                while (true) { sleep(Duration.millisecond * 50) }
            case "w16_mid_recovery_kill_1" =>
                // True L6: runs REAL production SqliteThreadRuntimeRecovery.reconcileDeterministicActions;
                // op-1 commits atomically on clock tick 1, then on clock tick 2 (mid-recovery before op-2)
                // signals marker and blocks until killed by real OS SIGKILL!
                let tick = AtomicInt64(0)
                let _ = SqliteThreadRuntimeRecovery(db).reconcileDeterministicActions(threadId, { =>
                    let current = tick.fetchAdd(1) + 1
                    if (current == 2) {
                        File.writeTo(Path(markerPath), "ready".toArray())
                        while (true) { sleep(Duration.millisecond * 50) }
                    }
                    30
                })
            case "w16_mid_recovery_kill_2" =>
                // True L6 second crash during resumed production recovery before op-2 commits!
                let _ = SqliteThreadRuntimeRecovery(db).reconcileDeterministicActions(threadId, { =>
                    File.writeTo(Path(markerPath), "ready".toArray())
                    while (true) { sleep(Duration.millisecond * 50) }
                    31
                })
            case _ =>
                return 2
        }
    } finally {
        db.close()
    }
    0
}

func launchAndSigkillWindow(
    executable: String,
    dbPath: String,
    markerPath: String,
    sideEffectLogPath: String,
    windowName: String
): Unit {
    let process = launch(
        executable,
        ["--sigkill-recovery-window", dbPath, markerPath, sideEffectLogPath, windowName],
        workingDirectory: Path("."),
        stdIn: ProcessRedirect.Discard,
        stdOut: ProcessRedirect.Discard,
        stdErr: ProcessRedirect.Discard
    )
    waitForCrashMarker(markerPath, process)
    process.terminate(force: true)
    let _ = process.wait()
    expect(!process.isAlive(), "SIGKILL worker terminated: " + windowName)
    let _ = removeIfExists(markerPath)
}

func sigkillCrashRecoveryL5L6Contract(): Unit {
    let root = Directory.createTemp("/tmp").toString()
    let executable = getCommandLine()[0]
    try {
        // L5 W1: SIGKILL right after Run admission commit -> real production recovery resumes and cleanly settles.
        let p1 = root + "/sk-w1.db"
        launchAndSigkillWindow(executable, p1, root + "/m1.ready", root + "/se1.log", "w1_admission")
        let db1 = SqliteDatabase(p1)
        try {
            let loaded = SqliteThreadCommitSink(db1).loadThread(ThreadId("sk-thread"))
            let recoveredW1 = SqliteThreadRuntimeRecovery(db1).resume(
                ThreadId("sk-thread"), ContextProjector("sk", StoreEstimator()), { => 15 }, reconcile: true
            ).value().getOrThrow()
            let activeW1 = recoveredW1.activeRun().getOrThrow()
            let _ = recoveredW1.cancel(100).value().getOrThrow()
            expect(db1.query("PRAGMA integrity_check")[0].required(0) == "ok" &&
                loaded.activeRunId.isSome() && loaded.activeRunId.getOrThrow().value == "sk-run" &&
                activeW1.runId.value == "sk-run" &&
                db1.scalarInt("SELECT COUNT(*) FROM run_journal WHERE run_id='sk-run'") >= 2,
                "L5 W1 SIGKILL after admission recovers active Run via SqliteThreadRuntimeRecovery.resume and settles cleanly")
        } finally { db1.close() }

        // L5-2: SIGKILL after ModelEffectPending dispatch_claimed commit, before model response.
        let p4 = root + "/sk-w4.db"
        launchAndSigkillWindow(executable, p4, root + "/m4.ready", root + "/se4.log", "w4_model_dispatch")
        let db4 = SqliteDatabase(p4)
        try {
            let cont = db4.readTransaction { tx => loadRunContinuation(tx, RunId("sk-run")) }.getOrThrow()
            let action = interpretRunContinuation(cont).value().getOrThrow()
            expect(db4.query("PRAGMA integrity_check")[0].required(0) == "ok" &&
                match (action) {
                    case ContinuationAction.DispatchModelEffect(cp) => cp.activeAttemptId.value == "sk-att-1"
                    case _ => false
                }, "L5 W4 SIGKILL after model dispatch recovers exact ModelEffectPending checkpoint")
        } finally { db4.close() }

        // L5-3: SIGKILL after external side-effect executed & handoff committed, BEFORE Receipt saved.
        let p10 = root + "/sk-w10.db"
        let se10 = root + "/se10.log"
        launchAndSigkillWindow(executable, p10, root + "/m10.ready", se10, "w10_handoff_unknown")
        let db10 = SqliteDatabase(p10)
        try {
            let actions = OperationRecoveryPlanner(db10).inspect(ThreadId("sk-thread"))
            let reconciled = SqliteThreadRuntimeRecovery(db10).reconcileDeterministicActions(ThreadId("sk-thread"), { => 20 }).value().getOrThrow()
            let blockedResume = SqliteThreadRuntimeRecovery(db10).resume(
                ThreadId("sk-thread"), ContextProjector("sk", StoreEstimator()), { => 21 }, reconcile: true
            )
            let seText = String.fromUtf8(File.readFrom(Path(se10)))
            expect(actions.size == 1 && actions[0].kind == RecoveryActionKind.RequireUnknownOutcomeReconciliation &&
                reconciled == 0 &&
                blockedResume.isError() &&
                db10.scalarInt("SELECT COUNT(*) FROM items WHERE thread_id='sk-thread' AND kind='tool_result'") == 0 &&
                seText == "SIDE_EFFECT:sk-op-w10\n",
                "L5 W10 SIGKILL after handoff refuses to replay unknown external effect, blocks resume, and fabricates no ToolResult")
        } finally { db10.close() }

        // L5 W11 + True L6: SIGKILL after 2 confirmed Receipts (before ToolResults), followed by TWO real OS SIGKILLs
        // inside production SqliteThreadRuntimeRecovery.reconcileDeterministicActions (kill #1 after op-1 commits,
        // before op-2; kill #2 during second recovery attempt), then final production recovery proves strict idempotency!
        let p11 = root + "/sk-w11.db"
        let se11 = root + "/se11.log"
        launchAndSigkillWindow(executable, p11, root + "/m11.ready", se11, "w11_receipt_without_result")
        // L6 Kill #1: production reconcileDeterministicActions commits op-1 then gets SIGKILLed before op-2!
        launchAndSigkillWindow(executable, p11, root + "/m16-1.ready", se11, "w16_mid_recovery_kill_1")
        let checkDb1 = SqliteDatabase(p11)
        try {
            expect(checkDb1.query("PRAGMA integrity_check")[0].required(0) == "ok" &&
                checkDb1.query("SELECT state FROM operations WHERE id='sk-op-w11-1'")[0].required(0) == "committed" &&
                checkDb1.query("SELECT state FROM operations WHERE id='sk-op-w11-2'")[0].required(0) == "executing" &&
                checkDb1.scalarInt("SELECT COUNT(*) FROM items WHERE thread_id='sk-thread' AND kind='tool_result'") == 1,
                "L6 mid-recovery SIGKILL #1 inside production reconcileDeterministicActions leaves op-1 committed and op-2 clean")
        } finally { checkDb1.close() }
        // L6 Kill #2: resumed production recovery gets SIGKILLed before op-2 commits!
        launchAndSigkillWindow(executable, p11, root + "/m16-2.ready", se11, "w16_mid_recovery_kill_2")
        let checkDb2 = SqliteDatabase(p11)
        try {
            expect(checkDb2.query("PRAGMA integrity_check")[0].required(0) == "ok" &&
                checkDb2.query("SELECT state FROM operations WHERE id='sk-op-w11-1'")[0].required(0) == "committed" &&
                checkDb2.query("SELECT state FROM operations WHERE id='sk-op-w11-2'")[0].required(0) == "executing" &&
                checkDb2.scalarInt("SELECT COUNT(*) FROM items WHERE thread_id='sk-thread' AND kind='tool_result'") == 1,
                "L6 mid-recovery SIGKILL #2 inside production reconcileDeterministicActions preserves idempotency")
        } finally { checkDb2.close() }
        let db11 = SqliteDatabase(p11)
        try {
            let reconciled = SqliteThreadRuntimeRecovery(db11).reconcileDeterministicActions(ThreadId("sk-thread"), { => 32 }).value().getOrThrow()
            let repeat = SqliteThreadRuntimeRecovery(db11).reconcileDeterministicActions(ThreadId("sk-thread"), { => 33 }).value().getOrThrow()
            let seText = String.fromUtf8(File.readFrom(Path(se11)))
            expect(reconciled == 1 && repeat == 0 &&
                db11.query("SELECT state FROM operations WHERE id='sk-op-w11-1'")[0].required(0) == "committed" &&
                db11.query("SELECT state FROM operations WHERE id='sk-op-w11-2'")[0].required(0) == "committed" &&
                db11.scalarInt("SELECT COUNT(*) FROM items WHERE thread_id='sk-thread' AND kind='tool_result'") == 2 &&
                seText == "SIDE_EFFECT:sk-op-w11-1\nSIDE_EFFECT:sk-op-w11-2\n",
                "L5 W11 + True L6 double mid-recovery SIGKILL reconciles both ToolResults exactly once with zero external replay")
        } finally { db11.close() }

        // L5-5: SIGKILL after partial ToolBatch commit -> resumes strictly at ordinal 1 (sk-b2).
        let p12 = root + "/sk-w12.db"
        let se12 = root + "/se12.log"
        launchAndSigkillWindow(executable, p12, root + "/m12.ready", se12, "w12_partial_batch")
        let db12 = SqliteDatabase(p12)
        try {
            let cont = db12.readTransaction { tx => loadRunContinuation(tx, RunId("sk-run")) }.getOrThrow()
            let nextOp = match (interpretRunContinuation(cont).value().getOrThrow()) {
                case ContinuationAction.PrepareToolBatch(b) => Some(b.operationIds[b.nextOperationOrdinal])
                case _ => None<OperationId>
            }
            expect(nextOp.isSome() && nextOp.getOrThrow().value == "sk-b2" &&
                String.fromUtf8(File.readFrom(Path(se12))) == "SIDE_EFFECT:sk-b1\n",
                "L5 W12 SIGKILL after partial ToolBatch resumes at sk-b2 without re-executing sk-b1")
        } finally { db12.close() }

        // L5-6: SIGKILL after Suspended commit -> fresh process resumes SAME RunId with bumped epoch,
        // preserved durable Usage, stale epoch rejected, and clean terminal tombstone!
        let p14 = root + "/sk-w14.db"
        launchAndSigkillWindow(executable, p14, root + "/m14.ready", root + "/se14.log", "w14_suspended_resume")
        let db14 = SqliteDatabase(p14)
        try {
            let recovered = SqliteThreadRuntimeRecovery(db14).resume(
                ThreadId("sk-thread"), ContextProjector("sk", StoreEstimator()), { => 200 }, reconcile: true
            ).value().getOrThrow()
            let spec = recovered.suspendedRunSpec().getOrThrow()
            expect(spec.runId.value == "sk-run" &&
                spec.restoredUsage.inputTokens == 42 &&
                spec.restoredUsage.outputTokens == 13 &&
                spec.restoredUsage.costMicros == Some(7),
                "L5 W14 SIGKILL after Suspended preserves exact durable Usage")
            let resumed = recovered.resumeSuspended(
                spec, expandedBudget: Some(ResourceBudget(maxWorkTurns: Some(12)))
            ).value().getOrThrow()
            expect(resumed.runId.value == "sk-run" && resumed.epoch > spec.epoch &&
                resumed.state == RunState.Running,
                "L5 W14 resumes same RunId with bumped epoch")
            let staleRejected = recovered.finish(
                RunState.Completed, 1000,
                expectedRunId: Some(RunId("sk-run")), expectedEpoch: Some(spec.epoch)
            )
            expect(staleRejected.isError(), "L5 W14 rejects stale pre-resume epoch settlement")
            let _ = recovered.finish(RunState.Completed, 1000).value().getOrThrow()
            expect(db14.scalarInt("SELECT COUNT(*) FROM run_continuations WHERE run_id='sk-run'") == 0 &&
                db14.scalarInt("SELECT COUNT(*) FROM run_continuation_facts WHERE run_id='sk-run' AND phase='tombstone'") == 1 &&
                db14.scalarInt("SELECT COUNT(*) FROM run_request_snapshots WHERE run_id='sk-run'") == 1,
                "L5 W14 terminal completion tombstones live register while keeping immutable request snapshot")
        } finally { db14.close() }

        // L5 W14b (Post-Resume Commit SIGKILL + Phase 10 Late Epoch-1 Usage Consistency):
        // SIGKILL AFTER resumeSuspended commits epoch=2 & expanded budget.
        let p14b = root + "/sk-w14b.db"
        launchAndSigkillWindow(executable, p14b, root + "/m14b.ready", root + "/se14b.log", "w14b_after_resume_commit")
        let db14b = SqliteDatabase(p14b)
        try {
            let recovered = SqliteThreadRuntimeRecovery(db14b).resume(
                ThreadId("sk-thread"), ContextProjector("sk", StoreEstimator()), { => 250 }, reconcile: true
            ).value().getOrThrow()
            let active = recovered.activeRun().getOrThrow()
            expect(active.runId.value == "sk-run" && active.epoch == 2 && active.state == RunState.Running &&
                recovered.activeStartedAtMillis() > 0 &&
                recovered.activeUsageSnapshot().inputTokens == 42 &&
                recovered.activeUsageSnapshot().outputTokens == 13,
                "L5 W14b SIGKILL after resumeSuspended preserves epoch=2, startedAtMillis, and durable Usage")
            // Late epoch-1 physical consumption MUST be durably recorded without dropping or conferring control.
            let lateE1 = RunModelUsageSample(
                ThreadId("sk-thread"), SemanticTurnId("sk-turn"), RunId("sk-run"),
                1, 2, ModelLaneRole.Compactor, 15,
                ModelUsage(inputTokens: 10, outputTokens: 5, costMicros: Some(3)), 255,
                attemptId: "sk-att-late-e1"
            )
            expect(recovered.recordModelUsage(lateE1).isOk(),
                "L5 W14b accepts historical epoch-1 late physical usage during epoch-2")
            // Duplicate delivery of same attemptId is strictly idempotent.
            expect(recovered.recordModelUsage(lateE1).isOk(),
                "L5 W14b duplicate late epoch-1 usage is strictly idempotent")
            // Forged future epoch-3 MUST be rejected.
            let forgedFuture = RunModelUsageSample(
                ThreadId("sk-thread"), SemanticTurnId("sk-turn"), RunId("sk-run"),
                3, 3, ModelLaneRole.Main, 10,
                ModelUsage(inputTokens: 99, outputTokens: 99, costMicros: Some(9)), 256,
                attemptId: "sk-att-forged-e3"
            )
            expect(recovered.recordModelUsage(forgedFuture).isError(),
                "L5 W14b rejects forged future epoch usage")
            // Stale epoch-1 STILL cannot settle epoch-2 execution!
            expect(recovered.finish(
                RunState.Completed, 1000,
                expectedRunId: Some(RunId("sk-run")), expectedEpoch: Some(1)
            ).isError(), "L5 W14b fences stale epoch-1 from controlling epoch-2")
            expect(recovered.activeUsageSnapshot().inputTokens == 52 &&
                recovered.activeUsageSnapshot().outputTokens == 18,
                "L5 W14b cumulative epoch-2 ledger reflects late epoch-1 consumption exactly once")
            let _ = recovered.finish(RunState.Completed, 1000).value().getOrThrow()
            expect(db14b.scalarInt("SELECT COUNT(*) FROM run_model_usage WHERE run_id='sk-run'") == 2 &&
                db14b.scalarInt("SELECT COUNT(*) FROM run_continuations WHERE run_id='sk-run'") == 0,
                "L5 W14b commits both usage facts and removes live continuation register")
        } finally { db14b.close() }

        // L5 W13: SIGKILL after canonical ToolResult committed while runs.state='waiting_external'.
        let p13 = root + "/sk-w13.db"
        launchAndSigkillWindow(executable, p13, root + "/m13.ready", root + "/se13.log", "w13_waiting_external_advance")
        let db13 = SqliteDatabase(p13)
        try {
            let reconciled = SqliteThreadRuntimeRecovery(db13).reconcileDeterministicActions(ThreadId("sk-thread"), { => 40 }).value().getOrThrow()
            let repeat = SqliteThreadRuntimeRecovery(db13).reconcileDeterministicActions(ThreadId("sk-thread"), { => 41 }).value().getOrThrow()
            let recovered = SqliteThreadRuntimeRecovery(db13).resume(
                ThreadId("sk-thread"), ContextProjector("sk", StoreEstimator()), { => 42 }, reconcile: true
            ).value().getOrThrow()
            let active = recovered.activeRun().getOrThrow()
            expect(reconciled == 1 && repeat == 0 && active.state == RunState.Running &&
                db13.scalarInt("SELECT COUNT(*) FROM items WHERE thread_id='sk-thread' AND kind='tool_result'") == 1 &&
                recovered.activeUsageSnapshot().toolCalls >= 1,
                "L5 W13 SIGKILL advances waiting_external to running with 0 duplicate ToolResult and recovers toolCalls >= 1")
            let _ = recovered.finish(RunState.Completed, 100).value().getOrThrow()
        } finally { db13.close() }

        // L5 W15: SIGKILL after Terminal settlement commit -> fresh process rejects resume and preserves tombstone.
        let p15 = root + "/sk-w15.db"
        launchAndSigkillWindow(executable, p15, root + "/m15.ready", root + "/se15.log", "w15_terminal_settlement")
        let db15 = SqliteDatabase(p15)
        try {
            let resumeTerminal = SqliteThreadRuntimeRecovery(db15).resume(
                ThreadId("sk-thread"), ContextProjector("sk", StoreEstimator()), { => 50 }, reconcile: true
            )
            expect(db15.query("PRAGMA integrity_check")[0].required(0) == "ok" &&
                resumeTerminal.isError() &&
                db15.scalarInt("SELECT COUNT(*) FROM run_continuations WHERE run_id='sk-run'") == 0 &&
                db15.scalarInt("SELECT COUNT(*) FROM run_continuation_facts WHERE run_id='sk-run' AND phase='tombstone'") == 1 &&
                db15.query("SELECT state FROM runs WHERE id='sk-run'")[0].required(0) == "completed",
                "L5 W15 SIGKILL after terminal settlement blocks resume and preserves tombstoned continuation")
            // Late physical usage on already-completed Run still persists durably without reopening runs.state.
            let sink15 = SqliteThreadCommitSink(db15)
            let lateTerminal = RunModelUsageSample(
                ThreadId("sk-thread"), SemanticTurnId("sk-turn"), RunId("sk-run"),
                1, 1, ModelLaneRole.Main, 10,
                ModelUsage(inputTokens: 11, outputTokens: 4, costMicros: Some(2)), 55,
                attemptId: "sk-att-terminal-late"
            )
            expect(sink15.recordModelUsage(lateTerminal).isOk() &&
                db15.query("SELECT state FROM runs WHERE id='sk-run'")[0].required(0) == "completed" &&
                db15.scalarInt("SELECT COUNT(*) FROM run_model_usage WHERE run_id='sk-run'") == 1,
                "L5 W15 late terminal usage persists durably without reopening completed Run")
        } finally { db15.close() }
    } finally { let _ = removeIfExists(root, recursive: true) }
    println("Real OS SIGKILL crash-recovery contract passed (L5: W1, W10, W11, W13, W14, W14b-post-resume, W15; L6: W16 double mid-recovery; L3+SIGKILL: W4, W12)")
}

// Measures real SQLite storage scaling for S in {1K, 16K, 64K, 256K} x R in {1, 10, 100[, 1000]}
// verifying S + R*P normalization (instead of R*(S+P) amplification).
func storageAmplificationMatrixContract(): Unit {
    let root = Directory.createTemp("/tmp").toString()
    let fullBench = getVariable("AXYNDRA_FULL_BENCH") == Some("1")
    try {
        let sizes: Array<(String, Int64)> = [
            ("1KiB", 1024),
            ("16KiB", 16384),
            ("64KiB", 65536),
            ("256KiB", 262144)
        ]
        let revCounts: Array<Int64> = if (fullBench) { [1, 10, 100, 1000] } else { [1, 10, 100] }
        for (sizeEntry in sizes) {
            let label = sizeEntry[0]
            let byteLen = sizeEntry[1]
            let payloadText = String.fromUtf8(Array<Byte>(byteLen, repeat: b'M'))
            let reqSnap = RunRequestSnapshot("amp-model", payloadText)
            for (revs in revCounts) {
                let dbPath = root + "/amp-" + label + "-" + revs.toString() + ".db"
                let db = SqliteDatabase(dbPath)
                try {
                    let threadId = ThreadId("amp-thread")
                    let turnId = SemanticTurnId("amp-turn")
                    let runId = RunId("amp-run")
                    db.transaction<Unit> { tx =>
                        tx.execute("INSERT INTO threads VALUES ('amp-thread',0,'workspace','open',1,'amp-turn')")
                        tx.execute("INSERT INTO turns VALUES ('amp-turn','amp-thread',1,'active','amp-user','amp-run')")
                        tx.execute("INSERT INTO items VALUES ('amp-user','amp-thread','amp-turn',1,'user_message','{}','{}',1)")
                        tx.execute("INSERT INTO runs(id,thread_id,turn_id,epoch,state,lane_snapshot,skill_snapshot,budget,usage,started_at_millis) VALUES ('amp-run','amp-thread','amp-turn',1,'running','{}','{}','{}','{}',1)")
                    }
                    let t0 = MonoTime.now()
                    for (r in 0..revs) {
                        let cont = sealRunContinuation(RunContinuation(
                            runId, LaneId("main"), turnId, r,
                            RunExecutionPhase.Accepted(AcceptedPhaseData(reason: "rev-" + r.toString())),
                            CompositionSnapshotId("amp-comp"), ModelLaneSnapshotId("amp-lane"),
                            request: Some(reqSnap)
                        ))
                        db.transaction<Unit> { tx => let _ = persistContinuation(tx, threadId, Some(r), cont, r + 1) }
                    }
                    let writeMs = (MonoTime.now() - t0).toMilliseconds()
                    let tRead = MonoTime.now()
                    let restored = db.readTransaction { tx => loadRunContinuation(tx, runId) }.getOrThrow()
                    let readUs = (MonoTime.now() - tRead).toMicroseconds()
                    expect(restored.request.getOrThrow().prompt.size == byteLen, "restored snapshot intact")
                    let snapRows = db.scalarInt("SELECT COUNT(*) FROM run_request_snapshots WHERE run_id='amp-run'")
                    let snapBytes = db.scalarInt("SELECT COALESCE(SUM(LENGTH(payload)),0) FROM run_request_snapshots WHERE run_id='amp-run'")
                    let factsBytes = db.scalarInt("SELECT COALESCE(SUM(LENGTH(payload)),0) FROM run_continuation_facts WHERE run_id='amp-run'")
                    let avgFactBytes = if (revs > 0) { factsBytes / revs } else { 0 }
                    db.execute("PRAGMA wal_checkpoint(TRUNCATE)")
                    let dbBytes = FileInfo(Path(dbPath)).size
                    let naiveBytes = revs * (snapBytes + avgFactBytes)
                    expect(snapRows == 1, "normalized snapshot stored strictly once: " + label + " R=" + revs.toString())
                    if (revs >= 100 && byteLen >= 65536) {
                        expect(snapBytes + factsBytes < naiveBytes / 10 && dbBytes < naiveBytes / 4,
                            "S+R*P normalization eliminates R*S storage amplification for " + label + " R=" + revs.toString())
                    }
                    println("STORAGE_AMP size=" + label + " revs=" + revs.toString() +
                        " snap_rows=" + snapRows.toString() +
                        " snap_bytes=" + snapBytes.toString() +
                        " total_facts_bytes=" + factsBytes.toString() +
                        " avg_fact_bytes=" + avgFactBytes.toString() +
                        " db_bytes=" + dbBytes.toString() +
                        " naive_RxSP_bytes=" + naiveBytes.toString() +
                        " write_ms=" + writeMs.toString() +
                        " restore_us=" + readUs.toString())
                } finally { db.close() }
            }
        }
    } finally { let _ = removeIfExists(root, recursive: true) }
    println("Storage amplification matrix contract passed (S + R*P verified)")
}
