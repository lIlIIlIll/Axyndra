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

func refactorArchitectureVerificationContract(): Unit {
    runStoreContractPhase("resourceLedgerInvariantsContract", { => resourceLedgerInvariantsContract() })
    runStoreContractPhase("p0p1DefectRegressionContract", { => p0p1DefectRegressionContract() })
    runStoreContractPhase("continuationFaultInjectionContract", { => continuationFaultInjectionContract() })
    runStoreContractPhase("crashRecovery16WindowsContract", { => crashRecovery16WindowsContract() })
    runStoreContractPhase("sigkillCrashRecoveryL5L6Contract", { => sigkillCrashRecoveryL5L6Contract() })
    runStoreContractPhase("concurrencyBarrierContract", { => concurrencyBarrierContract() })
    runStoreContractPhase("storageAmplificationMatrixContract", { => storageAmplificationMatrixContract() })
    runStoreContractPhase("performanceAndOptionComparisonBenchmark", { => performanceAndOptionComparisonBenchmark() })
}

func resourceLedgerInvariantsContract(): Unit {
    // 1. Default ResourceBudget has None (unbounded) for all Run totals.
    let defaultBudget = ResourceBudget()
    expect(defaultBudget.maxWorkTurns.isNone() &&
        defaultBudget.maxModelRequests.isNone() &&
        defaultBudget.maxToolCalls.isNone() &&
        defaultBudget.maxInputTokens.isNone() &&
        defaultBudget.maxOutputTokens.isNone() &&
        defaultBudget.maxTotalTokens.isNone() &&
        defaultBudget.maxCostMicros.isNone() &&
        defaultBudget.deadlineMillis.isNone(),
        "default ResourceBudget is strictly unbounded on every Run total dimension")

    // 2. None vs Some(0) vs Some(1) semantics.
    let zeroLedger = ResourceLedger(budget: ResourceBudget(maxWorkTurns: Some(0)))
    expect(zeroLedger.reserve(BudgetCharge(workTurns: 1)).isError(),
        "Some(0) denies even the first work turn")
    let oneLedger = ResourceLedger(budget: ResourceBudget(maxWorkTurns: Some(1)))
    expect(oneLedger.reserve(BudgetCharge(workTurns: 1)).isOk() &&
        oneLedger.reserve(BudgetCharge(workTurns: 1)).isError(),
        "Some(1) allows exactly one work turn")

    // 3. Unknown cost stays None + hasUnknownCost (never fabricated as 0), actual > estimate accepted.
    let usageLedger = ResourceLedger(budget: ResourceBudget(maxInputTokens: Some(500)))
    let r1 = usageLedger.recordObservedUsage(
        ModelUsage(inputTokens: 120, outputTokens: 30, costMicros: None),
        requestKey: "req-unknown-cost"
    ).value().getOrThrow()
    expect(r1.inputTokens == 120 && r1.outputTokens == 30 &&
        r1.costMicros.isNone() && r1.hasUnknownCost,
        "unknown cost remains None with hasUnknownCost=true")
    // Duplicate key is idempotent (no double charge).
    let r1Dup = usageLedger.recordObservedUsage(
        ModelUsage(inputTokens: 120, outputTokens: 30, costMicros: None),
        requestKey: "req-unknown-cost"
    ).value().getOrThrow()
    expect(r1Dup.inputTokens == 120 && r1Dup.outputTokens == 30,
        "duplicate requestKey callback is strictly idempotent")
    // Conflicting sample with same requestKey is rejected.
    expect(usageLedger.recordObservedUsage(
        ModelUsage(inputTokens: 999, outputTokens: 30, costMicros: None),
        requestKey: "req-unknown-cost"
    ).isError() && usageLedger.snapshot().inputTokens == 120,
        "conflicting usage sample for same requestKey is rejected without mutating ledger")
    // Actual usage exceeding cap is recorded truthfully and trips exhaustedViolation.
    // Once an unknown-cost sample has been recorded, cumulative cost remains None + hasUnknownCost=true.
    let r2 = usageLedger.recordObservedUsage(
        ModelUsage(inputTokens: 450, outputTokens: 50, costMicros: Some(25)),
        requestKey: "req-over-cap"
    ).value().getOrThrow()
    expect(r2.inputTokens == 570 && r2.costMicros.isNone() && r2.hasUnknownCost &&
        usageLedger.exhaustedViolation().isSome(),
        "actual usage exceeding cap is recorded accurately and preserves unknown-cost semantics")

    // 4. Budget expansion preserves accumulated usage without reset.
    let expanded = usageLedger.expandBudget(ResourceBudget(maxInputTokens: Some(2000)))
    expect(expanded.isOk() && usageLedger.snapshot().inputTokens == 570 &&
        usageLedger.exhaustedViolation().isNone(),
        "expandBudget raises effective cap without resetting accumulated usage")

    // 5. Reservation release frees active tools without refunding completed consumption.
    let toolLedger = ResourceLedger(budget: ResourceBudget(maxToolCalls: Some(2), maxConcurrentTools: 1))
    expect(toolLedger.reserve(BudgetCharge(toolCalls: 1, toolsStarted: 1)).isOk(), "first tool reserved")
    expect(toolLedger.reserve(BudgetCharge(toolCalls: 1, toolsStarted: 1)).isError(), "concurrency=1 blocks second")
    let _ = toolLedger.releaseTools(count: 1)
    expect(toolLedger.snapshot().activeTools == 0 && toolLedger.snapshot().toolCalls == 1,
        "releasing active tool slot keeps consumed toolCalls count")
    expect(toolLedger.reserve(BudgetCharge(toolCalls: 1, toolsStarted: 1)).isOk(), "second tool admitted after release")
    let _ = toolLedger.releaseTools(count: 1)
    expect(toolLedger.reserve(BudgetCharge(toolCalls: 1, toolsStarted: 1)).isError(),
        "total toolCalls cap still enforced after slot release")

    // 6. Integer overflow saturation (never wraps negative).
    let overflowLedger = ResourceLedger(budget: ResourceBudget())
    let _ = overflowLedger.recordObservedUsage(ModelUsage(inputTokens: Int64.Max - 10, outputTokens: 0), requestKey: "ov-1")
    let ov = overflowLedger.recordObservedUsage(ModelUsage(inputTokens: 100, outputTokens: 0), requestKey: "ov-2").value().getOrThrow()
    expect(ov.inputTokens == Int64.Max && ov.inputTokens > 0,
        "integer overflow saturates safely instead of wrapping negative")

    // 7. Concurrent last-unit contention with synchronization barrier: strictly 1 winner.
    let shared = ResourceLedger(budget: ResourceBudget(maxToolCalls: Some(1), maxConcurrentTools: 8))
    let workers: Int64 = 8
    let ready = AtomicInt64(0)
    let go = AtomicBool(false)
    let winners = AtomicInt64(0)
    let failures = AtomicInt64(0)
    let futures = ArrayList<Future<Unit>>()
    for (_ in 0..workers) {
        futures.add(spawn {
            ready.fetchAdd(1)
            while (!go.load()) { sleep(Duration.microsecond * 50) }
            match (shared.reserve(BudgetCharge(toolCalls: 1))) {
                case Result.Ok(_) => let _ = winners.fetchAdd(1)
                case Result.Err(_) => let _ = failures.fetchAdd(1)
            }
        })
    }
    while (ready.load() < workers) { sleep(Duration.microsecond * 50) }
    go.store(true)
    for (f in futures) { f.get() }
    expect(winners.load() == 1 && failures.load() == workers - 1 && shared.snapshot().toolCalls == 1,
        "concurrent last-unit contention admits strictly one reservation")
    println("ResourceLedger invariants + concurrent barrier contract passed")
}

func continuationFaultInjectionContract(): Unit {
    let root = Directory.createTemp("/tmp").toString()
    try {
        let points = [
            "after_sequence_alloc",
            "after_fact_insert",
            "after_register_update",
            "after_active_attempt_update",
            "after_audit_insert",
            "after_tombstone_insert",
            "after_register_delete",
            "before_sqlite_commit",
            "after_commit_before_memory_publish"
        ]
        for (point in points) {
            let dbPath = root + "/fi-" + point + ".db"
            let db = SqliteDatabase(dbPath)
            try {
                let threadId = ThreadId("fi-thread")
                let turnId = SemanticTurnId("fi-turn")
                let runId = RunId("fi-run")
                db.transaction { tx =>
                    tx.execute("INSERT INTO threads VALUES ('fi-thread',0,'workspace','open',1,'fi-turn')")
                    tx.execute("INSERT INTO turns VALUES ('fi-turn','fi-thread',1,'active','fi-user','fi-run')")
                    tx.execute("INSERT INTO items VALUES ('fi-user','fi-thread','fi-turn',1,'user_message','{}','{}',1)")
                    tx.execute("INSERT INTO runs(id,thread_id,turn_id,epoch,state,lane_snapshot,skill_snapshot,budget,usage,started_at_millis) VALUES ('fi-run','fi-thread','fi-turn',1,'running','{}','{}','{}','{}',1)")
                    tx.execute("INSERT INTO model_attempts(id,semantic_request_id,run_id,parent_attempt_id,attempt_no,lifecycle,policy,policy_reason,started_at_millis,last_activity_at_millis,completed_at_millis,provider_request_id,provider_response_id,failure_kind,semantic_request_digest,wire_policy_digest,dispatch_state,replay_barrier) VALUES ('fi-attempt-1','fi-sem','fi-run',NULL,1,'created','{}','initial',20,20,NULL,'','','','fi-sem-digest','fi-wire-digest','prepared','no_barrier')")
                }
                let initial = sealRunContinuation(RunContinuation(
                    runId, LaneId("main"), turnId, 0,
                    RunExecutionPhase.Accepted(AcceptedPhaseData()),
                    CompositionSnapshotId("fi-comp"), ModelLaneSnapshotId("fi-lane"),
                    request: Some(RunRequestSnapshot("fi-model", "fi prompt"))
                ))
                let pos0 = db.transaction { tx => persistContinuation(tx, threadId, Some(0), initial, 10) }
                expect(pos0.revision == 1 && pos0.commitSequence == 1, point + " baseline committed")

                let attemptId = ModelAttemptId("fi-attempt-1")
                let modelCont = sealRunContinuation(RunContinuation(
                    runId, LaneId("main"), turnId, 1,
                    RunExecutionPhase.ModelEffectPending(ModelCheckpoint(
                        SemanticModelRequestId("fi-sem"),
                        objectValue([ValueField("model", textValue("fi-model"))]),
                        "fi-sem-digest", "fi-wire-digest",
                        attemptId, attemptId,
                        ModelDecisionId("fi-dec"), UsageRecordId("fi-usage"),
                        turnId.value, "fi-req-1", 20
                    )),
                    CompositionSnapshotId("fi-comp"), ModelLaneSnapshotId("fi-lane"),
                    request: Some(RunRequestSnapshot("fi-model", "fi prompt"))
                ))

                var failed = false
                match (point) {
                    case "after_sequence_alloc" =>
                        // Aborts strictly after allocateCommitSequence, before run_continuation_facts INSERT.
                        db.execute("CREATE TRIGGER fi_block_fact BEFORE INSERT ON run_continuation_facts BEGIN SELECT RAISE(ABORT,'fi_after_seq'); END")
                        try { db.transaction { tx => let _ = persistContinuation(tx, threadId, Some(1), modelCont, 20) } }
                        catch (_: Exception) { failed = true }
                        db.execute("DROP TRIGGER fi_block_fact")
                    case "after_fact_insert" =>
                        // Aborts strictly after run_continuation_facts INSERT, before run_continuations UPDATE.
                        db.execute("CREATE TRIGGER fi_block_reg BEFORE UPDATE ON run_continuations BEGIN SELECT RAISE(ABORT,'fi_after_fact'); END")
                        try { db.transaction { tx => let _ = persistContinuation(tx, threadId, Some(1), modelCont, 20) } }
                        catch (_: Exception) { failed = true }
                        db.execute("DROP TRIGGER fi_block_reg")
                    case "after_register_update" =>
                        // Aborts strictly after run_continuations pointer register UPDATE completes.
                        db.execute("CREATE TRIGGER fi_after_reg AFTER UPDATE ON run_continuations BEGIN SELECT RAISE(ABORT,'fi_after_reg'); END")
                        try { db.transaction { tx => let _ = persistContinuation(tx, threadId, Some(1), modelCont, 20) } }
                        catch (_: Exception) { failed = true }
                        db.execute("DROP TRIGGER fi_after_reg")
                    case "after_active_attempt_update" =>
                        // Points active_attempt_id at a non-existent attempt so SQLite FK enforcement
                        // aborts AFTER allocateCommitSequence and fact INSERT, verifying zero partial facts.
                        let missingAttempt = ModelAttemptId("fi-attempt-nonexistent")
                        let badAttemptCont = sealRunContinuation(RunContinuation(
                            runId, LaneId("main"), turnId, 1,
                            RunExecutionPhase.ModelEffectPending(ModelCheckpoint(
                                SemanticModelRequestId("fi-sem"),
                                objectValue([ValueField("model", textValue("fi-model"))]),
                                "fi-sem-digest", "fi-wire-digest",
                                missingAttempt, missingAttempt,
                                ModelDecisionId("fi-dec"), UsageRecordId("fi-usage"),
                                turnId.value, "fi-req-missing", 20
                            )),
                            CompositionSnapshotId("fi-comp"), ModelLaneSnapshotId("fi-lane"),
                            request: Some(RunRequestSnapshot("fi-model", "fi prompt"))
                        ))
                        try { db.transaction { tx => let _ = persistContinuation(tx, threadId, Some(1), badAttemptCont, 20) } }
                        catch (_: Exception) { failed = true }
                    case "after_audit_insert" =>
                        // Aborts strictly after insertAuditEvent executes inside the same transaction.
                        db.execute("CREATE TRIGGER fi_after_audit AFTER INSERT ON audit_events BEGIN SELECT RAISE(ABORT,'fi_after_audit'); END")
                        try {
                            db.transaction { tx =>
                                let pos = persistContinuation(tx, threadId, Some(1), modelCont, 20)
                                insertAuditEvent(tx, Some(threadId), Some(runId), None, "fi.audit", encodeStoredValue(objectValue([])), 20, pos.commitSequence)
                            }
                        } catch (_: Exception) { failed = true }
                        db.execute("DROP TRIGGER fi_after_audit")
                    case "before_sqlite_commit" =>
                        // All SQL statements succeed inside transaction, then host aborts before COMMIT.
                        try {
                            db.transaction { tx =>
                                let pos = persistContinuation(tx, threadId, Some(1), modelCont, 20)
                                insertAuditEvent(tx, Some(threadId), Some(runId), None, "fi.audit", encodeStoredValue(objectValue([])), 20, pos.commitSequence)
                                throw IllegalStateException("injected pre-commit failure")
                            }
                        } catch (_: Exception) { failed = true }
                    case "after_register_delete" =>
                        // removeContinuation executes DELETE FROM run_continuations FIRST and tombstone INSERT SECOND.
                        // BEFORE INSERT ON run_continuation_facts aborts strictly BETWEEN register delete and tombstone insert.
                        db.execute("CREATE TRIGGER fi_mid_remove BEFORE INSERT ON run_continuation_facts WHEN NEW.phase='tombstone' BEGIN SELECT RAISE(ABORT,'fi_after_reg_delete'); END")
                        try { db.transaction { tx => let _ = removeContinuation(tx, threadId, runId, Some(1), 20) } }
                        catch (_: Exception) { failed = true }
                        db.execute("DROP TRIGGER fi_mid_remove")
                    case "after_tombstone_insert" =>
                        // Aborts strictly AFTER both DELETE FROM run_continuations and tombstone INSERT complete.
                        db.execute("CREATE TRIGGER fi_after_tombstone AFTER INSERT ON run_continuation_facts WHEN NEW.phase='tombstone' BEGIN SELECT RAISE(ABORT,'fi_after_tombstone'); END")
                        try { db.transaction { tx => let _ = removeContinuation(tx, threadId, runId, Some(1), 20) } }
                        catch (_: Exception) { failed = true }
                        db.execute("DROP TRIGGER fi_after_tombstone")
                    case "after_commit_before_memory_publish" =>
                        let committed = db.transaction { tx => persistContinuation(tx, threadId, Some(1), modelCont, 20) }
                        expect(committed.revision == 2 && committed.commitSequence == 2, "committed before simulated memory loss")
                    case _ => ()
                }

                if (point == "after_commit_before_memory_publish") {
                    db.close()
                    let reopened = SqliteDatabase(dbPath)
                    try {
                        let loaded = reopened.transaction { tx => loadRunContinuation(tx, runId) }.getOrThrow()
                        expect(loaded.digest == modelCont.digest &&
                            loaded.activeAttemptId().getOrThrow().value == attemptId.value &&
                            reopened.scalarInt("SELECT revision FROM run_continuations WHERE run_id='fi-run'") == 2 &&
                            reopened.scalarInt("SELECT COUNT(*) FROM run_continuation_facts WHERE run_id='fi-run'") == 2 &&
                            reopened.query("PRAGMA foreign_key_check").isEmpty(),
                            "post-commit crash before memory publish recovers cleanly from DB")
                    } finally { reopened.close() }
                } else {
                    expect(failed, "fault injection must abort transaction: " + point)
                    let loaded = db.transaction { tx => loadRunContinuation(tx, runId) }.getOrThrow()
                    expect(loaded.digest == initial.digest &&
                        loaded.activeAttemptId().isNone() &&
                        db.scalarInt("SELECT revision FROM run_continuations WHERE run_id='fi-run'") == 1 &&
                        db.scalarInt("SELECT COUNT(*) FROM run_continuation_facts WHERE run_id='fi-run'") == 1 &&
                        db.scalarInt("SELECT last_sequence FROM thread_commit_heads WHERE thread_id='fi-thread'") == 1 &&
                        db.scalarInt("SELECT COUNT(*) FROM audit_events WHERE thread_id='fi-thread'") == 0 &&
                        db.query("PRAGMA foreign_key_check").isEmpty(),
                        "rolled-back fault leaves zero partial facts, sequence drift, or active_attempt_id: " + point)
                }
            } finally {
                if (point != "after_commit_before_memory_publish") { db.close() }
            }
        }
    } finally { let _ = removeIfExists(root, recursive: true) }
    println("Continuation fault injection contract passed: all 9 injection points verified")
}

func crashRecovery16WindowsContract(): Unit {
    let root = Directory.createTemp("/tmp").toString()
    try {
        // Window 11: Receipt exists, ToolResult missing -> CLOSED-LOOP reconcileDeterministicActions()!
        let w11Db = SqliteDatabase(root + "/w11.db")
        try {
            let sink = SqliteThreadCommitSink(w11Db)
            let threadId = ThreadId("w11-thread")
            let turnId = SemanticTurnId("w11-turn")
            let runId = RunId("w11-run")
            let coordinator = ThreadCoordinator(sink.createThread(threadId, "workspace"), sink)
            let active = coordinator.startTurn(
                turnId, runId, ItemId("w11-user"),
                ThreadItemContent.UserMessage(textMessageParts("reconcile receipt")),
                createdAtMillis: 1
            ).value().getOrThrow()
            let call = commitDurableToolCall(
                w11Db, coordinator, threadId, turnId, runId, active.activeEpoch, 1,
                ItemId("w11-call"), "w11-call", "write", objectValue([]), 2
            )
            let opId = OperationId("w11-op")
            let plan = NormalizedOperationPlan(
                "write", objectValue([]), [Capability(CapabilityKind.WorkspaceWrite)],
                OperationEffectClass.WorkspaceMutation, OperationRetryDisposition.Never, "w11-binding"
            )
            let ops = DurableOperationStore(w11Db)
            ops.prepare(opId, runId, call, plan).value().getOrThrow()
            ops.markExecuting(opId, runId, plan, 3, false).value().getOrThrow()
            ops.markExecutionHandoff(opId, runId, threadId, 4).value().getOrThrow()
            // Crash window: receipt durably saved, canonical ToolResult NOT yet appended!
            w11Db.transaction { tx =>
                insertOperationReceipt(tx, OperationReceipt(
                    "w11-receipt", opId, OperationOutcome.Completed,
                    objectValue([ValueField("applied", boolValue(true))]), objectValue([]), 5
                ))
            }
            expect(OperationRecoveryPlanner(w11Db).inspect(threadId)[0].kind == RecoveryActionKind.FinalizeFromReceipt,
                "W11 detects FinalizeFromReceipt")
            let reconciled = SqliteThreadRuntimeRecovery(w11Db).reconcileDeterministicActions(threadId, { => 10 }).value().getOrThrow()
            expect(reconciled >= 1 &&
                w11Db.scalarInt("SELECT COUNT(*) FROM items WHERE thread_id='w11-thread' AND kind='tool_result'") == 1 &&
                w11Db.query("SELECT state FROM operations WHERE id='w11-op'")[0].required(0) == "committed" &&
                OperationRecoveryPlanner(w11Db).inspect(threadId).isEmpty(),
                "W11 closed-loop reconcileDeterministicActions commits canonical ToolResult once without re-executing tool")
            // Idempotent repeat does not duplicate ToolResult.
            let repeatReconciled = SqliteThreadRuntimeRecovery(w11Db).reconcileDeterministicActions(threadId, { => 11 }).value().getOrThrow()
            expect(repeatReconciled == 0 &&
                w11Db.scalarInt("SELECT COUNT(*) FROM items WHERE thread_id='w11-thread' AND kind='tool_result'") == 1,
                "W11 repeated reconciliation is strictly idempotent")
        } finally { w11Db.close() }

        // Window 13: ToolResult committed, Run still waiting_external -> CLOSED-LOOP AdvanceRunWithoutDuplicate!
        let w13Db = SqliteDatabase(root + "/w13.db")
        try {
            let sink = SqliteThreadCommitSink(w13Db)
            let threadId = ThreadId("w13-thread")
            let turnId = SemanticTurnId("w13-turn")
            let runId = RunId("w13-run")
            let coordinator = ThreadCoordinator(sink.createThread(threadId, "workspace"), sink)
            let active = coordinator.startTurn(
                turnId, runId, ItemId("w13-user"),
                ThreadItemContent.UserMessage(textMessageParts("advance run")),
                createdAtMillis: 1
            ).value().getOrThrow()
            let call = commitDurableToolCall(
                w13Db, coordinator, threadId, turnId, runId, active.activeEpoch, 1,
                ItemId("w13-call"), "w13-call", "write", objectValue([]), 2
            )
            let opId = OperationId("w13-op")
            let plan = NormalizedOperationPlan(
                "write", objectValue([]), [Capability(CapabilityKind.WorkspaceWrite)],
                OperationEffectClass.WorkspaceMutation, OperationRetryDisposition.Never, "w13-binding"
            )
            let ops = DurableOperationStore(w13Db)
            ops.prepare(opId, runId, call, plan).value().getOrThrow()
            ops.markExecuting(opId, runId, plan, 3, false).value().getOrThrow()
            ops.markExecutionHandoff(opId, runId, threadId, 4).value().getOrThrow()
            let committed = coordinator.commitOperationResult(
                ResultEnvelope(threadId, turnId, runId, active.activeEpoch, 2,
                    ThreadItemDraft(
                        ItemId("w13-result"),
                        ThreadItemContent.ToolResult(CanonicalToolCallId("w13-call"), opId, "w13-receipt",
                            objectValue([ValueField("ok", boolValue(true))]), false),
                        ItemProvenance("operation", runId: Some(runId), operationId: Some(opId)),
                        createdAtMillis: 5
                    )
                ),
                OperationReceipt("w13-receipt", opId, OperationOutcome.Completed,
                    objectValue([ValueField("ok", boolValue(true))]), objectValue([]), 5)
            )
            expect(isStoreCommitted(committed), "W13 result committed")
            w13Db.execute("UPDATE runs SET state='waiting_external' WHERE id='w13-run'")
            expect(OperationRecoveryPlanner(w13Db).inspect(threadId)[0].kind == RecoveryActionKind.AdvanceRunWithoutDuplicate,
                "W13 detects AdvanceRunWithoutDuplicate")
            let reconciled = SqliteThreadRuntimeRecovery(w13Db).reconcileDeterministicActions(threadId, { => 10 }).value().getOrThrow()
            expect(reconciled >= 1 &&
                w13Db.query("SELECT state FROM runs WHERE id='w13-run'")[0].required(0) == "running" &&
                w13Db.scalarInt("SELECT COUNT(*) FROM items WHERE thread_id='w13-thread' AND kind='tool_result'") == 1 &&
                OperationRecoveryPlanner(w13Db).inspect(threadId).isEmpty(),
                "W13 closed-loop reconcileDeterministicActions advances Run to running without duplicating ToolResult")
        } finally { w13Db.close() }

        // Windows 1-6: Accepted, ContextReady, ModelPrepared, ModelDispatched(unknown), ModelSettling, DecisionReady
        // across real SQLite close + reopen and unified interpretRunContinuation dispatch.
        let w16Path = root + "/w1-6.db"
        let w16Db = SqliteDatabase(w16Path)
        try {
            let sink = SqliteThreadCommitSink(w16Db)
            let threadId = ThreadId("w16-thread")
            let turnId = SemanticTurnId("w16-turn")
            let runId = RunId("w16-run")
            let coordinator = ThreadCoordinator(sink.createThread(threadId, "workspace"), sink)
            let _ = coordinator.startTurn(
                turnId, runId, ItemId("w16-user"),
                ThreadItemContent.UserMessage(textMessageParts("windows 1-6")),
                createdAtMillis: 1
            ).value().getOrThrow()
            let attemptId = ModelAttemptId("w16-attempt")
            w16Db.execute("INSERT INTO model_attempts(id,semantic_request_id,run_id,parent_attempt_id,attempt_no,lifecycle,policy,policy_reason,started_at_millis,last_activity_at_millis,completed_at_millis,provider_request_id,provider_response_id,failure_kind,semantic_request_digest,wire_policy_digest,dispatch_state,replay_barrier) VALUES ('w16-attempt','w16-sem','w16-run',NULL,1,'created','{}','initial',2,2,NULL,'','','','w16-sd','w16-wd','dispatch_claimed','no_barrier')")
            let mc = ModelCheckpoint(
                SemanticModelRequestId("w16-sem"),
                objectValue([ValueField("model", textValue("w16-model"))]),
                "w16-sd", "w16-wd", attemptId, attemptId,
                ModelDecisionId("w16-dec"), UsageRecordId("w16-usage"),
                turnId.value, "w16-req", 2
            )
            let phases: Array<(RunExecutionPhase, String)> = [
                (RunExecutionPhase.Accepted(AcceptedPhaseData()), "w1_accepted"),
                (RunExecutionPhase.ContextCompiling(ContextCompilingPhaseData(reason: "initial")), "w2_context_compiling"),
                (RunExecutionPhase.ContextReady(ContextManifestId("w16-manifest"), None), "w3_context_ready"),
                (RunExecutionPhase.ModelEffectPending(mc), "w4_model_dispatched"),
                (RunExecutionPhase.ModelSettling(mc), "w5_model_settling"),
                (RunExecutionPhase.DecisionReady(ModelDecisionId("w16-dec"), [ItemId("w16-call")]), "w6_decision_ready")
            ]
            var rev: Int64 = 1
            for (entry in phases) {
                let expectedRev = rev
                let cont = sealRunContinuation(RunContinuation(
                    runId, LaneId("main"), turnId, expectedRev, entry[0],
                    CompositionSnapshotId("w16-comp"), ModelLaneSnapshotId("w16-lane"),
                    request: Some(RunRequestSnapshot("w16-model", "windows 1-6"))
                ))
                let pos = w16Db.transaction { tx => persistContinuation(tx, threadId, Some(expectedRev), cont, expectedRev + 10) }
                rev = pos.revision
                // Verify each phase cleanly reloads from a fresh DB handle and maps to the exact recovery action.
                let fresh = SqliteDatabase(w16Path)
                try {
                    let loaded = fresh.readTransaction { tx => loadRunContinuation(tx, runId) }.getOrThrow()
                    let action = interpretRunContinuation(loaded).value().getOrThrow()
                    let matched = match ((entry[1], action)) {
                        case ("w1_accepted", ContinuationAction.CompileAcceptedInput(_)) => true
                        case ("w2_context_compiling", ContinuationAction.ResumeContextCompilation(_)) => true
                        case ("w3_context_ready", ContinuationAction.PrepareModelIntent(id, _)) => id.value == "w16-manifest"
                        case ("w4_model_dispatched", ContinuationAction.DispatchModelEffect(cp)) => cp.activeAttemptId.value == attemptId.value
                        case ("w5_model_settling", ContinuationAction.SettleModelEffect(cp)) => cp.activeAttemptId.value == attemptId.value
                        case ("w6_decision_ready", ContinuationAction.CommitModelDecision(id, _)) => id.value == "w16-dec"
                        case _ => false
                    }
                    expect(matched, "Crash window reopen maps exact recovery action: " + entry[1])
                } finally { fresh.close() }
            }
        } finally { w16Db.close() }

        // Window 7 (WaitingApproval + closed-loop reconcileRejectedApproval across crash reopen)
        let w7Path = root + "/w7.db"
        let w7Db = SqliteDatabase(w7Path)
        try {
            let sink = SqliteThreadCommitSink(w7Db)
            let threadId = ThreadId("w7-thread")
            let turnId = SemanticTurnId("w7-turn")
            let runId = RunId("w7-run")
            let coordinator = ThreadCoordinator(sink.createThread(threadId, "workspace"), sink)
            let active = coordinator.startTurn(
                turnId, runId, ItemId("w7-user"),
                ThreadItemContent.UserMessage(textMessageParts("rejected approval recovery")),
                createdAtMillis: 1
            ).value().getOrThrow()
            let call = commitDurableToolCall(
                w7Db, coordinator, threadId, turnId, runId, active.activeEpoch, 1,
                ItemId("w7-call"), "w7-call", "write", objectValue([]), 2
            )
            let opId = OperationId("w7-op")
            let plan = NormalizedOperationPlan(
                "write", objectValue([]), [Capability(CapabilityKind.WorkspaceWrite)],
                OperationEffectClass.WorkspaceMutation, OperationRetryDisposition.Never, "w7-binding"
            )
            let ops = DurableOperationStore(w7Db)
            ops.prepare(opId, runId, call, plan).value().getOrThrow()
            ops.waitForApproval(opId, runId).value().getOrThrow()
            ops.recordApproval(
                "w7-approval", opId, runId, plan,
                CapabilitySet(values: [Capability(CapabilityKind.WorkspaceWrite)]),
                false, "user"
            ).value().getOrThrow()
        } finally { w7Db.close() }
        let w7Reopened = SqliteDatabase(w7Path)
        try {
            let reconciled = SqliteThreadRuntimeRecovery(w7Reopened).reconcileDeterministicActions(
                ThreadId("w7-thread"), { => 10 }
            ).value().getOrThrow()
            expect(reconciled >= 1 &&
                w7Reopened.scalarInt("SELECT COUNT(*) FROM items WHERE thread_id='w7-thread' AND kind='tool_result'") == 1 &&
                w7Reopened.scalarInt("SELECT COUNT(*) FROM operation_receipts WHERE operation_id='w7-op' AND outcome='rejected'") == 1 &&
                w7Reopened.query("SELECT state FROM operations WHERE id='w7-op'")[0].required(0) == "committed" &&
                OperationRecoveryPlanner(w7Reopened).inspect(ThreadId("w7-thread")).isEmpty(),
                "W7 closed-loop reconcileRejectedApproval commits rejected receipt + ToolResult across reopen")
        } finally { w7Reopened.close() }

        // Windows 8-10 (Tool Prepared, Executing without handoff, Handoff occurred with unknown outcome -> RecoveryRequired, NO replay!)
        let w10Path = root + "/w10.db"
        let w10Db = SqliteDatabase(w10Path)
        try {
            let sink = SqliteThreadCommitSink(w10Db)
            let threadId = ThreadId("w10-thread")
            let turnId = SemanticTurnId("w10-turn")
            let runId = RunId("w10-run")
            let coordinator = ThreadCoordinator(sink.createThread(threadId, "workspace"), sink)
            let active = coordinator.startTurn(
                turnId, runId, ItemId("w10-user"),
                ThreadItemContent.UserMessage(textMessageParts("unknown handoff")),
                createdAtMillis: 1
            ).value().getOrThrow()
            let call = commitDurableToolCall(
                w10Db, coordinator, threadId, turnId, runId, active.activeEpoch, 1,
                ItemId("w10-call"), "w10-call", "write", objectValue([]), 2
            )
            let opId = OperationId("w10-op")
            let plan = NormalizedOperationPlan(
                "write", objectValue([]), [Capability(CapabilityKind.WorkspaceWrite)],
                OperationEffectClass.WorkspaceMutation, OperationRetryDisposition.Never, "w10-binding"
            )
            let ops = DurableOperationStore(w10Db)
            ops.prepare(opId, runId, call, plan).value().getOrThrow()
            expect(OperationRecoveryPlanner(w10Db).inspect(threadId)[0].kind == RecoveryActionKind.ExecuteByRetryPolicy,
                "W8 Prepared maps to ExecuteByRetryPolicy")
            ops.markExecuting(opId, runId, plan, 3, false).value().getOrThrow()
            expect(OperationRecoveryPlanner(w10Db).inspect(threadId)[0].kind == RecoveryActionKind.ExecuteByRetryPolicy,
                "W9 Executing without handoff maps to ExecuteByRetryPolicy")
            ops.markExecutionHandoff(opId, runId, threadId, 4).value().getOrThrow()
        } finally { w10Db.close() }
        let w10Reopened = SqliteDatabase(w10Path)
        try {
            let actions = OperationRecoveryPlanner(w10Reopened).inspect(ThreadId("w10-thread"))
            expect(actions.size == 1 && actions[0].kind == RecoveryActionKind.RequireUnknownOutcomeReconciliation,
                "W10 handoff with unknown outcome requires reconciliation without replay")
            let reconciled = SqliteThreadRuntimeRecovery(w10Reopened).reconcileDeterministicActions(
                ThreadId("w10-thread"), { => 10 }
            ).value().getOrThrow()
            expect(reconciled == 0 &&
                w10Reopened.scalarInt("SELECT COUNT(*) FROM items WHERE thread_id='w10-thread' AND kind='tool_result'") == 0 &&
                w10Reopened.scalarInt("SELECT COUNT(*) FROM operation_receipts WHERE operation_id='w10-op'") == 0,
                "W10 closed-loop reconciliation refuses to guess success or fabricate ToolResult for unknown external effect")
        } finally { w10Reopened.close() }

        // Window 12 (ToolBatch partial completion across crash reopen -> resumes at nextOperationOrdinal=1)
        let w12Path = root + "/w12.db"
        let w12Db = SqliteDatabase(w12Path)
        try {
            let sink = SqliteThreadCommitSink(w12Db)
            let threadId = ThreadId("w12-thread")
            let turnId = SemanticTurnId("w12-turn")
            let runId = RunId("w12-run")
            let coordinator = ThreadCoordinator(sink.createThread(threadId, "workspace"), sink)
            let _ = coordinator.startTurn(
                turnId, runId, ItemId("w12-user"),
                ThreadItemContent.UserMessage(textMessageParts("partial batch")),
                createdAtMillis: 1
            ).value().getOrThrow()
            let batch = ToolBatchContinuation(ToolBatchId("w12-batch"), 1, [OperationId("w12-op-1"), OperationId("w12-op-2")])
            let cont = sealRunContinuation(RunContinuation(
                runId, LaneId("main"), turnId, 2,
                RunExecutionPhase.ToolBatchReady(batch),
                CompositionSnapshotId("w12-comp"), ModelLaneSnapshotId("w12-lane"),
                request: Some(RunRequestSnapshot("w12-model", "partial batch")),
                toolBatch: Some(batch)
            ))
            w12Db.transaction<Unit> { tx => let _ = persistContinuation(tx, threadId, Some(1), cont, 5) }
        } finally { w12Db.close() }
        let w12Reopened = SqliteDatabase(w12Path)
        try {
            let loaded = w12Reopened.readTransaction { tx => loadRunContinuation(tx, RunId("w12-run")) }.getOrThrow()
            let nextOp = match (interpretRunContinuation(loaded).value().getOrThrow()) {
                case ContinuationAction.PrepareToolBatch(b) =>
                    if (b.nextOperationOrdinal < b.operationIds.size) { Some(b.operationIds[b.nextOperationOrdinal]) } else { None<OperationId> }
                case _ => None<OperationId>
            }
            expect(nextOp.isSome() && nextOp.getOrThrow().value == "w12-op-2",
                "W12 reopened ToolBatch resumes at ordinal 1 (w12-op-2) without re-executing w12-op-1")
        } finally { w12Reopened.close() }

        // Window 14: Explicit budget Suspended -> REAL CRASH CLOSE + REOPEN -> SqliteThreadRuntimeRecovery.resume -> resumeSuspended!
        let w14Path = root + "/w14.db"
        var w14StartedEpoch: Int64 = 0
        let w14Db = SqliteDatabase(w14Path)
        try {
            let sink = SqliteThreadCommitSink(w14Db)
            let threadId = ThreadId("w14-thread")
            let turnId = SemanticTurnId("w14-turn")
            let runId = RunId("w14-run")
            let coordinator = ThreadCoordinator(sink.createThread(threadId, "workspace"), sink)
            let runtime = AgentThreadRuntime(coordinator, ContextProjector("w14", StoreEstimator()), { => 20 })
            let started = runtime.startTurn(
                turnId, runId, ItemId("w14-user"),
                ThreadItemContent.UserMessage(textMessageParts("suspend and resume across crash")),
                recoveryLane(), InvocationContextProjection(), createdAtMillis: 1
            ).value().getOrThrow()
            w14StartedEpoch = started.epoch
            let initialCont = sealRunContinuation(RunContinuation(
                runId, LaneId("main"), turnId, 1,
                RunExecutionPhase.Checkpoint(CheckpointPhaseData()),
                CompositionSnapshotId("w14-comp"), ModelLaneSnapshotId("w14-lane"),
                request: Some(RunRequestSnapshot("w14-model", "suspend and resume across crash"))
            ))
            w14Db.transaction { tx => let _ = persistContinuation(tx, threadId, Some(1), initialCont, 5) }
            // Record real model usage sample before suspension to prove crash-reopen preserves Usage!
            w14Db.transaction { tx =>
                let _ = recordModelUsageSampleInTransaction(tx, RunModelUsageSample(
                    threadId, turnId, runId, started.epoch, 1, ModelLaneRole.Main, 10,
                    ModelUsage(inputTokens: 42, outputTokens: 13, costMicros: Some(7)), 6
                ))
            }
            let reason = SuspensionReason.BudgetExceeded(
                BudgetViolation(BudgetDimension.WorkTurns, 4, 4, "turn budget reached")
            )
            let suspended = runtime.suspend(reason, 100).value().getOrThrow()
            expect(suspended.run.state == RunState.Suspended &&
                w14Db.query("SELECT state FROM runs WHERE id='w14-run'")[0].required(0) == "suspended",
                "W14 Run persists Suspended state atomically with journal and Suspended continuation")
        } finally { w14Db.close() }
        // Simulate process restart: reopen SQLite fresh and recover via SqliteThreadRuntimeRecovery.resume!
        let w14Reopened = SqliteDatabase(w14Path)
        try {
            let threadId = ThreadId("w14-thread")
            let turnId = SemanticTurnId("w14-turn")
            let runId = RunId("w14-run")
            let cont = w14Reopened.readTransaction { tx => loadRunContinuation(tx, runId) }.getOrThrow()
            expect(match (interpretRunContinuation(cont).value().getOrThrow()) {
                case ContinuationAction.ResumeSuspended(_) => true
                case _ => false
            }, "W14 crash reopen loads Suspended continuation cleanly")
            let recoveredRuntime = SqliteThreadRuntimeRecovery(w14Reopened).resume(
                threadId, ContextProjector("w14", StoreEstimator()), { => 200 },
                reconcile: true
            ).value().getOrThrow()
            let spec = recoveredRuntime.suspendedRunSpec().getOrThrow()
            expect(spec.runId.value == runId.value &&
                spec.restoredUsage.inputTokens == 42 &&
                spec.restoredUsage.outputTokens == 13 &&
                spec.restoredUsage.costMicros == Some(7),
                "W14 SqliteThreadRuntimeRecovery.resume restores SuspendedRunSpec + accumulated Usage after reopen")
            let resumed = recoveredRuntime.resumeSuspended(
                spec,
                expandedBudget: Some(ResourceBudget(maxWorkTurns: Some(12)))
            ).value().getOrThrow()
            expect(resumed.runId.value == runId.value &&
                resumed.state == RunState.Running &&
                resumed.epoch > w14StartedEpoch &&
                w14Reopened.query("SELECT state,epoch FROM runs WHERE id='w14-run'")[0].required(0) == "running",
                "W14 resumeSuspended after crash reopen resumes SAME RunId with bumped epoch and Running state")
            // Stale old epoch result is rejected!
            let staleDecision = recoveredRuntime.commitResult(ResultEnvelope(
                threadId, turnId, runId, w14StartedEpoch, 1,
                ThreadItemDraft(
                    ItemId("w14-stale"),
                    ThreadItemContent.AssistantMessage(textMessageParts("stale")),
                    ItemProvenance("model", runId: Some(runId))
                )
            ))
            expect(match (staleDecision) {
                case SemanticCommitDecision.Stale(_) => true
                case _ => false
            }, "W14 old epoch cannot mutate resumed Run after reopen")
            let _ = recoveredRuntime.finish(RunState.Completed, 1000).value().getOrThrow()
        } finally { w14Reopened.close() }

        // Window 15: Terminal committed in SQLite before memory publish -> reopen sees terminal Run & idle Thread.
        let w15Path = root + "/w15.db"
        let w15Db = SqliteDatabase(w15Path)
        try {
            let sink = SqliteThreadCommitSink(w15Db)
            let threadId = ThreadId("w15-thread")
            let coordinator = ThreadCoordinator(sink.createThread(threadId, "workspace"), sink)
            let runtime = AgentThreadRuntime(coordinator, ContextProjector("w15", StoreEstimator()), { => 20 })
            let _ = runtime.startTurn(
                SemanticTurnId("w15-turn"), RunId("w15-run"), ItemId("w15-user"),
                ThreadItemContent.UserMessage(textMessageParts("finish")),
                recoveryLane(), InvocationContextProjection(), createdAtMillis: 1
            ).value().getOrThrow()
            let _ = runtime.finish(RunState.Completed, 1000).value().getOrThrow()
        } finally { w15Db.close() }
        let w15Reopened = SqliteDatabase(w15Path)
        try {
            let loaded = SqliteThreadCommitSink(w15Reopened).loadThread(ThreadId("w15-thread"))
            expect(loaded.activeRunId.isNone() && loaded.turns[0].state == TurnState.Completed &&
                w15Reopened.query("SELECT state FROM runs WHERE id='w15-run'")[0].required(0) == "completed" &&
                w15Reopened.scalarInt("SELECT COUNT(*) FROM run_journal WHERE run_id='w15-run'") >= 2,
                "W15 reopen observes atomic terminal state + initial/terminal journal entries")
        } finally { w15Reopened.close() }

        // Window 16: Crash DURING recovery -> second recovery after reopen is strictly idempotent with zero duplicates!
        let w16CrashPath = root + "/w16-crash.db"
        let w16CrashDb = SqliteDatabase(w16CrashPath)
        try {
            let sink = SqliteThreadCommitSink(w16CrashDb)
            let threadId = ThreadId("w16c-thread")
            let turnId = SemanticTurnId("w16c-turn")
            let runId = RunId("w16c-run")
            let coordinator = ThreadCoordinator(sink.createThread(threadId, "workspace"), sink)
            let active = coordinator.startTurn(
                turnId, runId, ItemId("w16c-user"),
                ThreadItemContent.UserMessage(textMessageParts("crash during recovery")),
                createdAtMillis: 1
            ).value().getOrThrow()
            let call = commitDurableToolCall(
                w16CrashDb, coordinator, threadId, turnId, runId, active.activeEpoch, 1,
                ItemId("w16c-call"), "w16c-call", "write", objectValue([]), 2
            )
            let opId = OperationId("w16c-op")
            let plan = NormalizedOperationPlan(
                "write", objectValue([]), [Capability(CapabilityKind.WorkspaceWrite)],
                OperationEffectClass.WorkspaceMutation, OperationRetryDisposition.Never, "w16c-binding"
            )
            let ops = DurableOperationStore(w16CrashDb)
            ops.prepare(opId, runId, call, plan).value().getOrThrow()
            ops.markExecuting(opId, runId, plan, 3, false).value().getOrThrow()
            ops.markExecutionHandoff(opId, runId, threadId, 4).value().getOrThrow()
            w16CrashDb.transaction { tx =>
                insertOperationReceipt(tx, OperationReceipt(
                    "w16c-receipt", opId, OperationOutcome.Completed,
                    objectValue([ValueField("done", boolValue(true))]), objectValue([]), 5
                ))
            }
            // Inject crash mid-recovery (after operation update / before item commit)!
            w16CrashDb.execute("CREATE TRIGGER w16_mid_recovery BEFORE INSERT ON items BEGIN SELECT RAISE(ABORT,'crash_mid_recovery'); END")
            let failedAttempt = SqliteThreadRuntimeRecovery(w16CrashDb).reconcileDeterministicActions(threadId, { => 9 })
            expect(failedAttempt.isError(), "W16 injected crash aborts first recovery cleanly")
            w16CrashDb.execute("DROP TRIGGER w16_mid_recovery")
        } finally { w16CrashDb.close() }
        let w16CrashReopened = SqliteDatabase(w16CrashPath)
        try {
            expect(w16CrashReopened.scalarInt("SELECT COUNT(*) FROM items WHERE thread_id='w16c-thread' AND kind='tool_result'") == 0 &&
                w16CrashReopened.query("SELECT state FROM operations WHERE id='w16c-op'")[0].required(0) == "executing",
                "W16 aborted recovery leaves zero partial state")
            let recovered = SqliteThreadRuntimeRecovery(w16CrashReopened).reconcileDeterministicActions(
                ThreadId("w16c-thread"), { => 10 }
            ).value().getOrThrow()
            expect(recovered >= 1 &&
                w16CrashReopened.scalarInt("SELECT COUNT(*) FROM items WHERE thread_id='w16c-thread' AND kind='tool_result'") == 1 &&
                w16CrashReopened.query("SELECT state FROM operations WHERE id='w16c-op'")[0].required(0) == "committed",
                "W16 retry after crash during recovery succeeds atomically with zero duplicates")
        } finally { w16CrashReopened.close() }
    } finally { let _ = removeIfExists(root, recursive: true) }
    println("Crash recovery windows verified (W1-W16: L2-L4 store/runtime; see sigkillCrashRecoveryL5L6Contract for L5/L6)")
}

func concurrencyBarrierContract(): Unit {
    let root = Directory.createTemp("/tmp").toString()
    try {
        // 1. Continuation CAS revision race across 2 threads -> strictly 1 winner.
        let casPath = root + "/cas-race.db"
        let db1 = SqliteDatabase(casPath)
        let db2 = SqliteDatabase(casPath)
        try {
            let threadId = ThreadId("race-thread")
            let turnId = SemanticTurnId("race-turn")
            let runId = RunId("race-run")
            db1.transaction { tx =>
                tx.execute("INSERT INTO threads VALUES ('race-thread',0,'workspace','open',1,'race-turn')")
                tx.execute("INSERT INTO turns VALUES ('race-turn','race-thread',1,'active','race-user','race-run')")
                tx.execute("INSERT INTO items VALUES ('race-user','race-thread','race-turn',1,'user_message','{}','{}',1)")
                tx.execute("INSERT INTO runs(id,thread_id,turn_id,epoch,state,lane_snapshot,skill_snapshot,budget,usage,started_at_millis) VALUES ('race-run','race-thread','race-turn',1,'running','{}','{}','{}','{}',1)")
            }
            let c1 = sealRunContinuation(RunContinuation(
                runId, LaneId("main"), turnId, 0,
                RunExecutionPhase.Accepted(AcceptedPhaseData(reason: "branch-1")),
                CompositionSnapshotId("race-comp"), ModelLaneSnapshotId("race-lane"),
                request: Some(RunRequestSnapshot("race-model", "prompt-1"))
            ))
            let c2 = sealRunContinuation(RunContinuation(
                runId, LaneId("main"), turnId, 0,
                RunExecutionPhase.Accepted(AcceptedPhaseData(reason: "branch-2")),
                CompositionSnapshotId("race-comp"), ModelLaneSnapshotId("race-lane"),
                request: Some(RunRequestSnapshot("race-model", "prompt-2"))
            ))
            let ready = AtomicInt64(0)
            let go = AtomicBool(false)
            let wins = AtomicInt64(0)
            let conflicts = AtomicInt64(0)
            let f1 = spawn {
                ready.fetchAdd(1)
                while (!go.load()) { sleep(Duration.microsecond * 50) }
                try {
                    db1.transaction { tx => let _ = persistContinuation(tx, threadId, Some(0), c1, 10) }
                    let _ = wins.fetchAdd(1)
                } catch (_: Exception) { let _ = conflicts.fetchAdd(1) }
            }
            let f2 = spawn {
                ready.fetchAdd(1)
                while (!go.load()) { sleep(Duration.microsecond * 50) }
                try {
                    db2.transaction { tx => let _ = persistContinuation(tx, threadId, Some(0), c2, 11) }
                    let _ = wins.fetchAdd(1)
                } catch (_: Exception) { let _ = conflicts.fetchAdd(1) }
            }
            while (ready.load() < 2) { sleep(Duration.microsecond * 50) }
            go.store(true)
            f1.get(); f2.get()
            expect(wins.load() == 1 && conflicts.load() == 1 &&
                db1.scalarInt("SELECT COUNT(*) FROM run_continuation_facts WHERE run_id='race-run'") == 1,
                "multi-connection Continuation CAS revision race allows strictly one winner")
        } finally { db1.close(); db2.close() }

        // 2. Cancel vs Complete barrier race on AgentThreadRuntime -> strictly 1 terminal settlement wins.
        let termDb = SqliteDatabase(root + "/term-race.db")
        try {
            let sink = SqliteThreadCommitSink(termDb)
            let threadId = ThreadId("term-race-thread")
            let coordinator = ThreadCoordinator(sink.createThread(threadId, "workspace"), sink)
            let runtime = AgentThreadRuntime(coordinator, ContextProjector("term-race", StoreEstimator()), { => 20 })
            let _ = runtime.startTurn(
                SemanticTurnId("term-race-turn"), RunId("term-race-run"), ItemId("term-race-user"),
                ThreadItemContent.UserMessage(textMessageParts("race")),
                recoveryLane(), InvocationContextProjection(), createdAtMillis: 1
            ).value().getOrThrow()
            let ready = AtomicInt64(0)
            let go = AtomicBool(false)
            let wins = AtomicInt64(0)
            let fa = spawn {
                ready.fetchAdd(1)
                while (!go.load()) { sleep(Duration.microsecond * 50) }
                if (runtime.finish(RunState.Completed, 1000).isOk()) { let _ = wins.fetchAdd(1) }
            }
            let fb = spawn {
                ready.fetchAdd(1)
                while (!go.load()) { sleep(Duration.microsecond * 50) }
                if (runtime.cancel(1000).isOk()) { let _ = wins.fetchAdd(1) }
            }
            while (ready.load() < 2) { sleep(Duration.microsecond * 50) }
            go.store(true)
            fa.get(); fb.get()
            expect(wins.load() == 1 && runtime.activeRun().isNone(),
                "Cancel vs Complete race produces strictly one terminal settlement")
        } finally { termDb.close() }

        // 3. Runtime Registry concurrent acquire returns the exact same live instance.
        let regDb = SqliteDatabase(root + "/reg-race.db")
        try {
            let sink = SqliteThreadCommitSink(regDb)
            let _ = sink.createThread(ThreadId("reg-thread"), "workspace")
            let registry = SqliteThreadRuntimeRegistry(regDb, ContextProjector("reg", StoreEstimator()), { => 20 })
            let ready = AtomicInt64(0)
            let go = AtomicBool(false)
            let r1 = spawn {
                ready.fetchAdd(1)
                while (!go.load()) { sleep(Duration.microsecond * 50) }
                registry.acquire(ThreadId("reg-thread"), "workspace").value().getOrThrow()
            }
            let r2 = spawn {
                ready.fetchAdd(1)
                while (!go.load()) { sleep(Duration.microsecond * 50) }
                registry.acquire(ThreadId("reg-thread"), "workspace").value().getOrThrow()
            }
            while (ready.load() < 2) { sleep(Duration.microsecond * 50) }
            go.store(true)
            expect(refEq(r1.get(), r2.get()),
                "concurrent RuntimeRegistry acquire returns the single authoritative AgentThreadRuntime")
        } finally { regDb.close() }
    } finally { let _ = removeIfExists(root, recursive: true) }
    println("Concurrency barrier contract passed (CAS race, Cancel vs Complete, Registry acquire)")
}

func benchPercentile(sorted: Array<Int64>, pct: Int64): Int64 {
    if (sorted.isEmpty()) { return 0 }
    let idx = min(sorted.size - 1, (sorted.size * pct) / 100)
    sorted[idx]
}

func sortInt64Array(values: ArrayList<Int64>): Array<Int64> {
    let arr = values.toArray()
    // Simple insertion/selection sort for small benchmark sample arrays (<=10000).
    var i: Int64 = 1
    while (i < arr.size) {
        let key = arr[i]
        var j = i - 1
        while (j >= 0 && arr[j] > key) {
            arr[j + 1] = arr[j]
            j -= 1
        }
        arr[j + 1] = key
        i += 1
    }
    arr
}

func countTableScans(db: SqliteDatabase, sql: String): Int64 {
    let rows = db.query("EXPLAIN QUERY PLAN " + sql)
    var scans: Int64 = 0
    for (row in rows) {
        let detail = row.required(row.size - 1)
        if (detail.startsWith("SCAN ")) { scans += 1 }
    }
    scans
}

func performanceAndOptionComparisonBenchmark(): Unit {
    let root = Directory.createTemp("/tmp").toString()
    try {
        // 1. Constant-SQL (zero table scan, O(log N + log R) B-tree) Incremental Model Usage Benchmark:
        // Default CI runs N={100, 1000}; set AXYNDRA_FULL_BENCH=1 to include N=10000.
        let fullBench = getVariable("AXYNDRA_FULL_BENCH") == Some("1")
        let usageCounts: Array<Int64> = if (fullBench) { [100, 1000, 10000] } else { [100, 1000] }
        for (count in usageCounts) {
            let path = root + "/usage-" + count.toString() + ".db"
            let db = SqliteDatabase(path)
            try {
                let threadId = ThreadId("bench-usage-thread")
                let turnId = SemanticTurnId("bench-usage-turn")
                let runId = RunId("bench-usage-run")
                db.transaction { tx =>
                    tx.execute("INSERT INTO threads VALUES ('bench-usage-thread',0,'workspace','open',1,'bench-usage-turn')")
                    tx.execute("INSERT INTO turns VALUES ('bench-usage-turn','bench-usage-thread',1,'active','bench-usage-user','bench-usage-run')")
                    tx.execute("INSERT INTO items VALUES ('bench-usage-user','bench-usage-thread','bench-usage-turn',1,'user_message','{}','{}',1)")
                    let emptyUsage = encodeStoredValue(encodeExecutionUsageValue(ExecutionUsage()))
                    tx.execute("INSERT INTO runs(id,thread_id,turn_id,epoch,state,lane_snapshot,skill_snapshot,budget,usage,started_at_millis) VALUES ('bench-usage-run','bench-usage-thread','bench-usage-turn',1,'running','{}','{}','{}',?,1)", [SqlParameter.Text(emptyUsage)])
                }
                let latenciesUs = ArrayList<Int64>()
                let started = MonoTime.now()
                for (seq in 1..(count + 1)) {
                    let sample = RunModelUsageSample(
                        threadId, turnId, runId, 1, seq, ModelLaneRole.Main, 10,
                        ModelUsage(inputTokens: 100, outputTokens: 25, cacheReadTokens: 10, costMicros: Some(3)),
                        seq,
                        attemptId: "bench-attempt-" + seq.toString()
                    )
                    let t0 = MonoTime.now()
                    db.transaction { tx =>
                        let _ = recordModelUsageSampleInTransaction(tx, sample)
                    }
                    latenciesUs.add((MonoTime.now() - t0).toMicroseconds())
                }
                let elapsedMs = (MonoTime.now() - started).toMilliseconds()
                let sorted = sortInt64Array(latenciesUs)
                // Dynamically verify zero full-table scans AND exact partial-index usage via EXPLAIN QUERY PLAN.
                let attemptPlanRows = db.query("EXPLAIN QUERY PLAN SELECT actual_input_tokens FROM run_model_usage WHERE run_id='bench-usage-run' AND attempt_id='bench-attempt-1' AND attempt_id<>''")
                var usesAttemptIndex = false
                for (row in attemptPlanRows) {
                    if (row.required(3).contains("run_model_usage_attempt")) { usesAttemptIndex = true }
                }
                expect(usesAttemptIndex, "run_model_usage attempt lookup must use partial unique index run_model_usage_attempt")
                let providerPlanRows = db.query("EXPLAIN QUERY PLAN SELECT id FROM model_attempts WHERE provider_request_id='prov-1' AND provider_request_id<>''")
                var usesProviderIndex = false
                for (row in providerPlanRows) {
                    if (row.required(3).contains("model_attempts_provider_request")) { usesProviderIndex = true }
                }
                expect(usesProviderIndex, "model_attempts provider_request_id lookup must use partial index model_attempts_provider_request")
                let fullScans =
                    countTableScans(db, "SELECT actual_input_tokens FROM run_model_usage WHERE run_id='bench-usage-run' AND request_sequence=1") +
                    countTableScans(db, "SELECT actual_input_tokens FROM run_model_usage WHERE run_id='bench-usage-run' AND attempt_id='bench-attempt-1' AND attempt_id<>''") +
                    countTableScans(db, "SELECT id FROM model_attempts WHERE provider_request_id='prov-1' AND provider_request_id<>''") +
                    countTableScans(db, "SELECT COALESCE(MAX(request_sequence),0) FROM run_model_usage WHERE run_id='bench-usage-run'") +
                    countTableScans(db, "SELECT usage FROM runs WHERE id='bench-usage-run'") +
                    countTableScans(db, "SELECT f.payload,f.request_snapshot_digest,s.payload FROM run_continuations c JOIN run_continuation_facts f ON f.run_id=c.run_id AND f.revision=c.revision LEFT JOIN run_request_snapshots s ON s.run_id=f.run_id AND s.snapshot_digest=f.request_snapshot_digest WHERE c.run_id='bench-usage-run'") +
                    countTableScans(db, "SELECT id FROM approvals WHERE operation_id='op-1'") +
                    countTableScans(db, "SELECT id FROM audit_events WHERE operation_id='op-1' AND kind='effect_handoff'")
                expect(fullScans == 0, "hot production SQL queries must have zero full-table scans")
                let rebuilt = db.transaction { tx => rebuildModelUsageAggregateFromFacts(tx, runId) }
                let storedUsage = decodeStoredValue(db.query("SELECT usage FROM runs WHERE id='bench-usage-run'")[0].required(0))
                expect(rebuilt.inputTokens == count * 100 &&
                    rebuilt.outputTokens == count * 25 &&
                    rebuilt.costMicros == Some(count * 3) &&
                    storedUsage.field("input_tokens").getOrThrow().asInt64() == count * 100 &&
                    storedUsage.field("model_requests").getOrThrow().asInt64() == count,
                    "Constant-SQL incremental runs.usage (O(log N) B-tree) matches full rebuild for N=" + count.toString())
                db.execute("PRAGMA wal_checkpoint(TRUNCATE)")
                let dbSize = FileInfo(Path(path)).size
                println("BENCH_USAGE count=" + count.toString() + " total_ms=" + elapsedMs.toString() +
                    " p50_us=" + benchPercentile(sorted, 50).toString() +
                    " p95_us=" + benchPercentile(sorted, 95).toString() +
                    " p99_us=" + benchPercentile(sorted, 99).toString() +
                    " db_bytes=" + dbSize.toString() + " full_scans=" + fullScans.toString())
            } finally { db.close() }
        }

        // 2. Strictly apples-to-apples Option A (full Register duplicating payload) vs
        // Option B (production pointer Register with FK) on identical inputs, identical FKs,
        // identical CAS/sequence/previous-row foreground verification, and identical readTransaction reads.
        let largeImageData = String.fromUtf8(Array<Byte>(32768, repeat: b'A'))
        let largePrompt = String.fromUtf8(Array<Byte>(32768, repeat: b'P'))
        for (sizeLabel in ["small_1kb", "large_64kb"]) {
            let promptText = if (sizeLabel == "large_64kb") { largePrompt } else { "small prompt" }
            let images: Array<ModelImage> = if (sizeLabel == "large_64kb") {
                [ModelImage(ModelImageSourceKind.Base64, largeImageData, mediaType: "image/png")]
            } else { [] }
            let iterations: Int64 = 300

            // Option B (production pointer Register with FK -> run_continuation_facts + normalized run_request_snapshots)
            let pathB = root + "/optB-" + sizeLabel + ".db"
            let dbB = SqliteDatabase(pathB)
            var writeMsB: Int64 = 0
            var readMsB: Int64 = 0
            var dbBytesB: Int64 = 0
            var optBWriteP50: Int64 = 0
            var optBWriteP95: Int64 = 0
            var optBReadP50: Int64 = 0
            var optBReadP95: Int64 = 0
            try {
                let threadId = ThreadId("bench-opt-thread")
                let turnId = SemanticTurnId("bench-opt-turn")
                let runId = RunId("bench-opt-run")
                dbB.transaction { tx =>
                    tx.execute("INSERT INTO threads VALUES ('bench-opt-thread',0,'workspace','open',1,'bench-opt-turn')")
                    tx.execute("INSERT INTO turns VALUES ('bench-opt-turn','bench-opt-thread',1,'active','bench-opt-user','bench-opt-run')")
                    tx.execute("INSERT INTO items VALUES ('bench-opt-user','bench-opt-thread','bench-opt-turn',1,'user_message','{}','{}',1)")
                    tx.execute("INSERT INTO runs(id,thread_id,turn_id,epoch,state,lane_snapshot,skill_snapshot,budget,usage,started_at_millis) VALUES ('bench-opt-run','bench-opt-thread','bench-opt-turn',1,'running','{}','{}','{}','{}',1)")
                }
                let warmup: Int64 = 10
                for (w in 0..warmup) {
                    let cont = sealRunContinuation(RunContinuation(
                        runId, LaneId("main"), turnId, w,
                        RunExecutionPhase.Accepted(AcceptedPhaseData(reason: "warmup-" + w.toString())),
                        CompositionSnapshotId("bench-comp"), ModelLaneSnapshotId("bench-lane"),
                        request: Some(RunRequestSnapshot("bench-model", promptText, imageInputs: images))
                    ))
                    dbB.transaction { tx => let _ = persistContinuation(tx, threadId, Some(w), cont, w + 1) }
                }
                let writeLatsB = ArrayList<Int64>()
                let tWrite = MonoTime.now()
                for (i in 0..iterations) {
                    let rev = warmup + i
                    let cont = sealRunContinuation(RunContinuation(
                        runId, LaneId("main"), turnId, rev,
                        RunExecutionPhase.Accepted(AcceptedPhaseData(reason: "step-" + i.toString())),
                        CompositionSnapshotId("bench-comp"), ModelLaneSnapshotId("bench-lane"),
                        request: Some(RunRequestSnapshot("bench-model", promptText, imageInputs: images))
                    ))
                    let t0 = MonoTime.now()
                    dbB.transaction { tx => let _ = persistContinuation(tx, threadId, Some(rev), cont, rev + 1) }
                    writeLatsB.add((MonoTime.now() - t0).toMicroseconds())
                }
                writeMsB = (MonoTime.now() - tWrite).toMilliseconds()
                let sortedWriteB = sortInt64Array(writeLatsB)
                optBWriteP50 = benchPercentile(sortedWriteB, 50)
                optBWriteP95 = benchPercentile(sortedWriteB, 95)

                for (_ in 0..warmup) {
                    let _ = dbB.readTransaction { tx => loadRunContinuation(tx, runId) }.getOrThrow()
                }
                let readLatsB = ArrayList<Int64>()
                let tRead = MonoTime.now()
                for (_ in 0..iterations) {
                    let t0 = MonoTime.now()
                    let loaded = dbB.readTransaction { tx => loadRunContinuation(tx, runId) }.getOrThrow()
                    readLatsB.add((MonoTime.now() - t0).toMicroseconds())
                    expect(loaded.request.getOrThrow().prompt.size == promptText.size, "Option B restore intact")
                }
                readMsB = (MonoTime.now() - tRead).toMilliseconds()
                let sortedReadB = sortInt64Array(readLatsB)
                optBReadP50 = benchPercentile(sortedReadB, 50)
                optBReadP95 = benchPercentile(sortedReadB, 95)
                let optBReadScans = countTableScans(dbB,
                    "SELECT c.revision,f.payload,f.request_snapshot_digest,s.payload FROM run_continuations c JOIN run_continuation_facts f ON f.run_id=c.run_id AND f.revision=c.revision LEFT JOIN run_request_snapshots s ON s.run_id=f.run_id AND s.snapshot_digest=f.request_snapshot_digest WHERE c.run_id='bench-opt-run'")
                expect(optBReadScans == 0, "Option B 3-table register->fact->snapshot JOIN uses primary-key index with zero scans")
                expect(dbB.scalarInt("SELECT COUNT(*) FROM run_request_snapshots WHERE run_id='bench-opt-run'") == 1,
                    "Option B stores immutable RunRequestSnapshot exactly once across all revisions")
                dbB.execute("PRAGMA wal_checkpoint(TRUNCATE)")
                dbBytesB = FileInfo(Path(pathB)).size
            } finally { dbB.close() }

            // Option A (full Register duplicating lean fact payload alongside facts, WITH identical FKs,
            // normalized run_request_snapshots, sequence allocation, CAS revision check, previous-row decode
            // + foreground guard, and readTransaction!)
            let pathA = root + "/optA-" + sizeLabel + ".db"
            let dbA = SqliteDatabase(pathA)
            var writeMsA: Int64 = 0
            var readMsA: Int64 = 0
            var dbBytesA: Int64 = 0
            var optAWriteP50: Int64 = 0
            var optAWriteP95: Int64 = 0
            var optAReadP50: Int64 = 0
            var optAReadP95: Int64 = 0
            try {
                let threadId = ThreadId("bench-opt-thread")
                let turnId = SemanticTurnId("bench-opt-turn")
                let runId = RunId("bench-opt-run")
                dbA.transaction { tx =>
                    tx.execute("INSERT INTO threads VALUES ('bench-opt-thread',0,'workspace','open',1,'bench-opt-turn')")
                    tx.execute("INSERT INTO turns VALUES ('bench-opt-turn','bench-opt-thread',1,'active','bench-opt-user','bench-opt-run')")
                    tx.execute("INSERT INTO items VALUES ('bench-opt-user','bench-opt-thread','bench-opt-turn',1,'user_message','{}','{}',1)")
                    tx.execute("INSERT INTO runs(id,thread_id,turn_id,epoch,state,lane_snapshot,skill_snapshot,budget,usage,started_at_millis) VALUES ('bench-opt-run','bench-opt-thread','bench-opt-turn',1,'running','{}','{}','{}','{}',1)")
                    tx.execute("CREATE TABLE opt_a_register(run_id TEXT PRIMARY KEY REFERENCES runs(id) ON DELETE CASCADE, schema_version INTEGER NOT NULL, revision INTEGER NOT NULL, phase TEXT NOT NULL, payload TEXT NOT NULL, request_snapshot_digest TEXT, digest TEXT NOT NULL, updated_commit_sequence INTEGER NOT NULL, active_attempt_id TEXT, FOREIGN KEY(run_id, revision) REFERENCES run_continuation_facts(run_id, revision))")
                }
                let warmup: Int64 = 10
                let runOptAWrite = { rev: Int64, label: String =>
                    let cont = sealRunContinuation(RunContinuation(
                        runId, LaneId("main"), turnId, rev,
                        RunExecutionPhase.Accepted(AcceptedPhaseData(reason: label)),
                        CompositionSnapshotId("bench-comp"), ModelLaneSnapshotId("bench-lane"),
                        request: Some(RunRequestSnapshot("bench-model", promptText, imageInputs: images))
                    ))
                    let t0 = MonoTime.now()
                    dbA.transaction { tx =>
                        let liveRows = tx.query(
                            "SELECT r.revision,r.payload,r.request_snapshot_digest,s.payload FROM opt_a_register r LEFT JOIN run_request_snapshots s ON s.run_id=r.run_id AND s.snapshot_digest=r.request_snapshot_digest WHERE r.run_id=?",
                            [SqlParameter.Text(runId.value)]
                        )
                        let currentMax = if (!liveRows.isEmpty()) {
                            let prev = decodeRunContinuationFact(
                                liveRows[0].required(1),
                                requestPayload: liveRows[0][3],
                                expectedRequestDigest: liveRows[0][2]
                            )
                            requireContinuationForegroundSettled(tx, prev, cont)
                            Int64.parse(liveRows[0].required(0))
                        } else { 0 }
                        expect(currentMax == rev, "Option A CAS revision check")
                        let seq = allocateCommitSequence(tx, threadId)
                        let (payload, reqPayloadOpt, reqDigestOpt) = encodeRunContinuationFact(cont)
                        let existingReqDigest: ?String = if (!liveRows.isEmpty()) { liveRows[0][2] } else { None }
                        let existingReqPayload: ?String = if (!liveRows.isEmpty()) { liveRows[0][3] } else { None }
                        if (let (Some(rp), Some(rd)) <- (reqPayloadOpt, reqDigestOpt)) {
                            if (existingReqDigest != Some(rd) || existingReqPayload != Some(rp)) {
                                tx.execute(
                                    "INSERT OR IGNORE INTO run_request_snapshots(run_id,snapshot_digest,payload,created_at_millis) VALUES (?,?,?,?)",
                                    [SqlParameter.Text(runId.value), SqlParameter.Text(rd), SqlParameter.Text(rp), SqlParameter.Int64Value(rev + 1)]
                                )
                            }
                        }
                        let reqDigestParam = match (reqDigestOpt) { case Some(v) => SqlParameter.Text(v); case None => SqlParameter.Null }
                        let nextRev = currentMax + 1
                        tx.execute("INSERT INTO run_continuation_facts(run_id,thread_id,revision,commit_sequence,phase,payload,request_snapshot_digest,digest,created_at_millis) VALUES (?,?,?,?,?,?,?,?,?)",
                            [SqlParameter.Text(runId.value), SqlParameter.Text(threadId.value), SqlParameter.Int64Value(nextRev), SqlParameter.Int64Value(seq), SqlParameter.Text(runExecutionPhaseName(cont.phase)), SqlParameter.Text(payload), reqDigestParam, SqlParameter.Text(cont.digest), SqlParameter.Int64Value(rev + 1)])
                        tx.execute("INSERT INTO opt_a_register(run_id,schema_version,revision,phase,payload,request_snapshot_digest,digest,updated_commit_sequence,active_attempt_id) VALUES (?,?,?,?,?,?,?,?,NULL) ON CONFLICT(run_id) DO UPDATE SET schema_version=excluded.schema_version,revision=excluded.revision,phase=excluded.phase,payload=excluded.payload,request_snapshot_digest=excluded.request_snapshot_digest,digest=excluded.digest,updated_commit_sequence=excluded.updated_commit_sequence,active_attempt_id=excluded.active_attempt_id",
                            [SqlParameter.Text(runId.value), SqlParameter.Int64Value(RUN_CONTINUATION_SCHEMA_VERSION), SqlParameter.Int64Value(nextRev), SqlParameter.Text(runExecutionPhaseName(cont.phase)), SqlParameter.Text(payload), reqDigestParam, SqlParameter.Text(cont.digest), SqlParameter.Int64Value(seq)])
                    }
                    (MonoTime.now() - t0).toMicroseconds()
                }
                for (w in 0..warmup) { let _ = runOptAWrite(w, "warmup-" + w.toString()) }
                let writeLatsA = ArrayList<Int64>()
                let tWrite = MonoTime.now()
                for (i in 0..iterations) {
                    writeLatsA.add(runOptAWrite(warmup + i, "step-" + i.toString()))
                }
                writeMsA = (MonoTime.now() - tWrite).toMilliseconds()
                let sortedWriteA = sortInt64Array(writeLatsA)
                optAWriteP50 = benchPercentile(sortedWriteA, 50)
                optAWriteP95 = benchPercentile(sortedWriteA, 95)

                for (_ in 0..warmup) {
                    let _ = dbA.readTransaction { tx =>
                        let row = tx.query("SELECT r.payload,r.digest,r.active_attempt_id,r.request_snapshot_digest,s.payload FROM opt_a_register r LEFT JOIN run_request_snapshots s ON s.run_id=r.run_id AND s.snapshot_digest=r.request_snapshot_digest WHERE r.run_id=?", [SqlParameter.Text(runId.value)])[0]
                        decodeRunContinuationFact(row.required(0), requestPayload: row[4], expectedRequestDigest: row[3])
                    }
                }
                let readLatsA = ArrayList<Int64>()
                let tRead = MonoTime.now()
                for (_ in 0..iterations) {
                    let t0 = MonoTime.now()
                    let loaded = dbA.readTransaction { tx =>
                        let row = tx.query("SELECT r.payload,r.digest,r.active_attempt_id,r.request_snapshot_digest,s.payload FROM opt_a_register r LEFT JOIN run_request_snapshots s ON s.run_id=r.run_id AND s.snapshot_digest=r.request_snapshot_digest WHERE r.run_id=?", [SqlParameter.Text(runId.value)])[0]
                        let decoded = decodeRunContinuationFact(row.required(0), requestPayload: row[4], expectedRequestDigest: row[3])
                        expect(decoded.digest == row.required(1) && decoded.activeAttemptId().isNone() == row[2].isNone(), "Option A integrity verified")
                        decoded
                    }
                    readLatsA.add((MonoTime.now() - t0).toMicroseconds())
                    expect(loaded.request.getOrThrow().prompt.size == promptText.size, "Option A restore intact")
                }
                readMsA = (MonoTime.now() - tRead).toMilliseconds()
                let sortedReadA = sortInt64Array(readLatsA)
                optAReadP50 = benchPercentile(sortedReadA, 50)
                optAReadP95 = benchPercentile(sortedReadA, 95)
                dbA.execute("PRAGMA wal_checkpoint(TRUNCATE)")
                dbBytesA = FileInfo(Path(pathA)).size
            } finally { dbA.close() }

            println("BENCH_CONTINUATION_REGISTER size=" + sizeLabel + " iterations=" + iterations.toString() +
                " optA_write_ms=" + writeMsA.toString() + " optB_write_ms=" + writeMsB.toString() +
                " optA_write_p50_us=" + optAWriteP50.toString() + " optB_write_p50_us=" + optBWriteP50.toString() +
                " optA_write_p95_us=" + optAWriteP95.toString() + " optB_write_p95_us=" + optBWriteP95.toString() +
                " optA_read_ms=" + readMsA.toString() + " optB_read_ms=" + readMsB.toString() +
                " optA_read_p50_us=" + optAReadP50.toString() + " optB_read_p50_us=" + optBReadP50.toString() +
                " optA_read_p95_us=" + optAReadP95.toString() + " optB_read_p95_us=" + optBReadP95.toString() +
                " optA_db_bytes=" + dbBytesA.toString() + " optB_db_bytes=" + dbBytesB.toString() +
                " encodes_per_write=1 prev_decodes_per_update=1 decodes_per_read=1")
        }

        // 3. Operation single-table state update benchmark (1000 updates, 0 mirror writes).
        let opPath = root + "/op-updates.db"
        let opDb = SqliteDatabase(opPath)
        try {
            opDb.transaction { tx =>
                tx.execute("INSERT INTO threads VALUES ('op-bench-thread',0,'workspace','open',1,'op-bench-turn')")
                tx.execute("INSERT INTO turns VALUES ('op-bench-turn','op-bench-thread',1,'active','op-bench-user','op-bench-run')")
                tx.execute("INSERT INTO items VALUES ('op-bench-user','op-bench-thread','op-bench-turn',1,'user_message','{}','{}',1)")
                tx.execute("INSERT INTO items VALUES ('op-bench-call','op-bench-thread','op-bench-turn',2,'tool_call','{}','{}',2)")
                tx.execute("INSERT INTO runs(id,thread_id,turn_id,epoch,state,lane_snapshot,skill_snapshot,budget,usage,started_at_millis) VALUES ('op-bench-run','op-bench-thread','op-bench-turn',1,'running','{}','{}','{}','{}',1)")
                tx.execute("INSERT INTO operations VALUES ('op-bench-1','op-bench-run','op-bench-call','{}','cap','res','read_only','safe',NULL,'prepared',1)")
            }
            let opScans = countTableScans(opDb, "UPDATE operations SET state='waiting_approval',revision=revision+1 WHERE id='op-bench-1' AND state='prepared' AND revision=1")
            expect(opScans == 0, "operation state CAS update uses primary key index")
            let opLats = ArrayList<Int64>()
            let started = MonoTime.now()
            for (step in 1..1001) {
                let fromState = if (step % 2 == 1) { OperationState.Prepared } else { OperationState.WaitingApproval }
                let toState = if (step % 2 == 1) { OperationState.WaitingApproval } else { OperationState.Prepared }
                let t0 = MonoTime.now()
                opDb.transaction { tx =>
                    let _ = updateOperationState(tx, OperationId("op-bench-1"), fromState, toState, expectedRevision: Some(step))
                }
                opLats.add((MonoTime.now() - t0).toMicroseconds())
            }
            let opMs = (MonoTime.now() - started).toMilliseconds()
            let sortedOps = sortInt64Array(opLats)
            expect(opDb.scalarInt("SELECT revision FROM operations WHERE id='op-bench-1'") == 1001 &&
                opDb.scalarInt("SELECT COUNT(*) FROM sqlite_master WHERE name='operation_state_registers'") == 0,
                "single-table operation state updates advance revision atomically with zero mirror table")
            println("BENCH_OPERATION_UPDATE count=1000 total_ms=" + opMs.toString() +
                " p50_us=" + benchPercentile(sortedOps, 50).toString() +
                " p95_us=" + benchPercentile(sortedOps, 95).toString() +
                " full_scans=" + opScans.toString() + " mirror_tables=0")
        } finally { opDb.close() }
    } finally { let _ = removeIfExists(root, recursive: true) }
}
