package agent_core

import agent_domain.*
import agent_runtime.*
import std.unittest.*
import std.unittest.testmacro.*
import oros.json.*
import json_support.*

// Carrier, codec round-trip, and malformed-input rejection tests for typed
// ContextBoundaryState and ExecutionUsage without duplicate BudgetCounter.
@Test
class ContextBoundaryStateCarrierTests {
    @TestCase
    func contextBoundaryUsageAllFieldsAndUnknownCostRoundTrip(): Unit {
        let usage = ExecutionUsage(
            workTurns: 41,
            modelRequests: 5,
            internalModelCalls: 2,
            toolCalls: 37,
            activeTools: 0,
            inputTokens: 7,
            outputTokens: 11,
            reasoningTokens: 13,
            cacheReadTokens: 17,
            cacheWriteTokens: 19,
            costMicros: None,
            hasUnknownCost: true,
            knownCostMicros: 555
        )
        let encoded = contextBoundaryUsageValue(usage)
        let decoded = contextBoundaryUsage(encoded)
        @Expect(decoded.workTurns, 41)
        @Expect(decoded.modelRequests, 5)
        @Expect(decoded.internalModelCalls, 2)
        @Expect(decoded.toolCalls, 37)
        @Expect(decoded.activeTools, 0)
        @Expect(decoded.inputTokens, 7)
        @Expect(decoded.outputTokens, 11)
        @Expect(decoded.reasoningTokens, 13)
        @Expect(decoded.cacheReadTokens, 17)
        @Expect(decoded.cacheWriteTokens, 19)
        @Expect(decoded.costMicros.isNone())
        @Expect(decoded.hasUnknownCost)
        @Expect(decoded.knownCostMicros, 555)

        let priced = ExecutionUsage(
            workTurns: 2,
            modelRequests: 3,
            toolCalls: 1,
            inputTokens: 100,
            outputTokens: 50,
            costMicros: Some(900),
            hasUnknownCost: false
        )
        let decodedPriced = contextBoundaryUsage(contextBoundaryUsageValue(priced))
        @Expect(decodedPriced.costMicros == Some(900))
        @Expect(!decodedPriced.hasUnknownCost)
        @Expect(decodedPriced.knownCostMicros, 900)

        let boundary = ContextBoundaryState(
            ContextBoundaryPoint.AfterSafeCut,
            ThreadId("thread-1"),
            1,
            "ctx-digest",
            "lane-digest",
            12345,
            decoded,
            recentStats: RecentModelStats(
                lastInputTokens: 23,
                lastOutputTokens: 29,
                lastRequestDurationMillis: 31
            ),
            requestSerial: 5,
            turnSerial: 41,
            batchSerial: 2,
            contextReadSerial: 1
        )
        @Expect(boundary.usage.costMicros.isNone())
        @Expect(boundary.usage.hasUnknownCost)
        @Expect(boundary.usage.knownCostMicros, 555)
        @Expect(boundary.recentStats.lastRequestDurationMillis, 31)
        @Expect(boundary.turnSerial, 41)
    }

    @TestCase
    func malformedContextBoundaryUsageAndInvalidBoundaryInputsAreRejected(): Unit {
        let valid = contextBoundaryUsageValue(ExecutionUsage(workTurns: 1, modelRequests: 1))
        // Extra unknown field must be rejected
        let withExtra = parseUnifiedJson(stringifyUnifiedJson(valid))
        withExtra.put("extra_field", integerValue(1))
        var extraRejected = false
        try { let _ = contextBoundaryUsage(withExtra) } catch (_: Exception) { extraRejected = true }
        @Expect(extraRejected)

        // Negative integer must be rejected
        let negative = parseUnifiedJson(stringifyUnifiedJson(valid))
        negative.put("work_turns", integerValue(-1))
        var negRejected = false
        try { let _ = contextBoundaryUsage(negative) } catch (_: Exception) { negRejected = true }
        @Expect(negRejected)

        // Non-canonical float number (1.0) must be rejected
        let nonCanonical = parseUnifiedJson(stringifyUnifiedJson(valid))
        nonCanonical.put("work_turns", parseUnifiedJson("1.0"))
        var floatRejected = false
        try { let _ = contextBoundaryUsage(nonCanonical) } catch (_: Exception) { floatRejected = true }
        @Expect(floatRejected)

        // Non-boolean has_unknown_cost must be rejected
        let badBool = parseUnifiedJson(stringifyUnifiedJson(valid))
        badBool.put("has_unknown_cost", integerValue(1))
        var boolRejected = false
        try { let _ = contextBoundaryUsage(badBool) } catch (_: Exception) { boolRejected = true }
        @Expect(boolRejected)

        // Active tools != 0 or epoch < 1 in ContextBoundaryState must be rejected
        var activeRejected = false
        try {
            let _ = ContextBoundaryState(
                ContextBoundaryPoint.AfterSafeCut, ThreadId("t"), 1, "c", "l", 1,
                ExecutionUsage(activeTools: 1)
            )
        } catch (_: Exception) { activeRejected = true }
        @Expect(activeRejected)

        var epochRejected = false
        try {
            let _ = ContextBoundaryState(
                ContextBoundaryPoint.AfterSafeCut, ThreadId("t"), 0, "c", "l", 1,
                ExecutionUsage()
            )
        } catch (_: Exception) { epochRejected = true }
        @Expect(epochRejected)
    }

    @TestCase
    func boundEpochFencesStaleControlAndSuspendedLateUsagePreservesWallStart(): Unit {
        let threadId = ThreadId("epoch-fence-thread")
        let runId = RunId("epoch-fence-run")
        let turnId = SemanticTurnId("epoch-fence-turn")
        let runtime = AgentThreadRuntime(
            ThreadCoordinator(threadId, "epoch-ws", InMemoryThreadCommitSink()),
            ContextProjector("epoch-proj", ConservativeThreadTokenEstimator()),
            { => 1000 }
        )
        let lane = ModelLane(
            ModelLaneRole.Main, "test-model", "test-provider", "test-wire",
            ModelLaneCapabilitiesSnapshot(), 8192, 1024, 128, "prompt-v1", "auto", "off",
            ToolSetSnapshot("tools-v1", []), "policy-v1"
        )
        let budget = ResourceBudget(maxWorkTurns: Some(1), maxWallMillis: Some(5000))
        let control1 = CoreRunControl(runId, budget, runtime)
        @Expect(control1.boundEpoch.isNone())
        let started = runtime.startTurn(
            turnId, runId, ItemId("user-1"),
            ThreadItemContent.UserMessage(textMessageParts("hello")),
            lane, InvocationContextProjection(),
            createdAtMillis: 1000, budget: budget, ledger: Some(control1.ledger)
        ).value().getOrThrow()
        control1.bindEpoch(started.epoch)
        @Expect(control1.boundEpoch == Some(1))
        @Expect(control1.state() == RunState.Running)
        let m1Sample = RunModelUsageSample(
            threadId, turnId, runId, 1, 1, ModelLaneRole.Main, 0,
            ModelUsage(inputTokens: 100, outputTokens: 50, costMicros: Some(1000)), 1100, attemptId: "m1"
        )
        let _ = runtime.recordModelUsage(m1Sample).value().getOrThrow()
        let _ = control1.ledger.reserveChildBudget("c1", ChildBudgetReservation(inputTokens: Some(300), outputTokens: Some(150), costMicros: Some(3000)))
        let _ = control1.ledger.settleChildBudget("c1", ExecutionUsage(inputTokens: 200, outputTokens: 80, costMicros: Some(2000)))

        let _ = control1.suspend(SuspensionReason.BudgetExceeded(
            BudgetViolation(BudgetDimension.WorkTurns, 1, 2, "budget.turns_exceeded")
        )).value().getOrThrow()
        @Expect(runtime.activeStartedAtMillis(), 1000)

        // Idempotent redelivery of pre-suspend attemptId "m1" while Suspended
        // must be a no-op (zero double-counting).
        @Expect(runtime.recordModelUsage(m1Sample).isOk())
        let afterM1Replay = runtime.activeUsageSnapshot()
        @Expect(afterM1Replay.inputTokens, 300)
        @Expect(afterM1Replay.outputTokens, 130)
        @Expect(afterM1Replay.knownCostMicros, 3000)

        // Late historical-epoch usage arriving while Suspended must update
        // pendingSuspendedSpec.restoredUsage idempotently.
        let lateSample = RunModelUsageSample(
            threadId, turnId, runId, 1, 2, ModelLaneRole.Compactor, 0,
            ModelUsage(inputTokens: 50, outputTokens: 20, costMicros: Some(500)), 1200, attemptId: "l1-late"
        )
        @Expect(runtime.recordModelUsage(lateSample).isOk())
        @Expect(runtime.recordModelUsage(lateSample).isOk())
        let suspendedSnap = runtime.activeUsageSnapshot()
        @Expect(suspendedSnap.inputTokens, 350)
        @Expect(suspendedSnap.outputTokens, 150)
        @Expect(suspendedSnap.knownCostMicros, 3500)
        @Expect(suspendedSnap.settledChild.inputTokens, 200)

        // Resume into epoch 2 preserving wall start, accumulated usage, and dedup keys.
        let expanded = ResourceBudget(maxWorkTurns: Some(2), maxWallMillis: Some(5000))
        let resumed = runtime.resumeSuspended(
            RecoveredRunSpec(
                turnId, runId, 1, RunState.Suspended,
                runtime.lastTransitionSequence(), lane, InvocationContextProjection(),
                budget: expanded,
                restoredUsage: suspendedSnap,
                startedAtMillis: runtime.activeStartedAtMillis()
            ),
            expandedBudget: Some(expanded)
        ).value().getOrThrow()
        @Expect(resumed.epoch, 2)
        @Expect(runtime.activeStartedAtMillis(), 1000)
        @Expect(runtime.activeStateFor(runId, expectedEpoch: Some(1)).isNone())
        @Expect(runtime.activeStateFor(runId, expectedEpoch: Some(2)) == Some(RunState.Running))
        // Post-resume idempotent redelivery of pre-suspend "m1" and suspended "l1-late"
        // must also be no-ops in epoch 2's live ResourceLedger.
        @Expect(runtime.recordModelUsage(m1Sample).isOk())
        @Expect(runtime.recordModelUsage(lateSample).isOk())
        let postResumeSnap = runtime.activeUsageSnapshot()
        @Expect(postResumeSnap.inputTokens, 350)
        @Expect(postResumeSnap.outputTokens, 150)
        @Expect(postResumeSnap.knownCostMicros, 3500)
        // Stale epoch-1 control must be rejected when attempting to mutate epoch 2.
        @Expect(control1.finish(RunState.Failed, reason: "stale").isError())
        @Expect(control1.suspend(SuspensionReason.UserRequested("stale")).isError())
        @Expect(runtime.activeStateFor(runId, expectedEpoch: Some(2)) == Some(RunState.Running))
        control1.close()
    }

    @TestCase
    func partialInternalUsageReconcilesMonotonicallyOnLateTerminalSample(): Unit {
        let threadId = ThreadId("partial-reconcile-thread")
        let runId = RunId("partial-reconcile-run")
        let turnId = SemanticTurnId("partial-reconcile-turn")
        let runtime = AgentThreadRuntime(
            ThreadCoordinator(threadId, "reconcile-ws", InMemoryThreadCommitSink()),
            ContextProjector("reconcile-proj", ConservativeThreadTokenEstimator()),
            { => 1000 }
        )
        let lane = ModelLane(
            ModelLaneRole.Main, "test-model", "test-provider", "test-wire",
            ModelLaneCapabilitiesSnapshot(), 8192, 1024, 128, "prompt-v1", "auto", "off",
            ToolSetSnapshot("tools-v1", []), "policy-v1"
        )
        let budget = ResourceBudget(maxInputTokens: Some(500), maxOutputTokens: Some(200), maxCostMicros: Some(1000))
        let control = CoreRunControl(runId, budget, runtime)
        let started = runtime.startTurn(
            turnId, runId, ItemId("user-reconcile-1"),
            ThreadItemContent.UserMessage(textMessageParts("hello")),
            lane, InvocationContextProjection(),
            createdAtMillis: 1000, budget: budget, ledger: Some(control.ledger)
        ).value().getOrThrow()
        control.bindEpoch(started.epoch)

        // Simulate timeout path charging partial internal usage under attempt key.
        let key = "internal-" + runId.value + "-1"
        let partial = ModelUsage(inputTokens: 100, outputTokens: 20, costMicros: Some(200))
        let _ = control.ledger.recordObservedUsage(partial, requestKey: key, isInternal: true).value().getOrThrow()
        @Expect(control.ledger.snapshot().inputTokens, 100)
        @Expect(control.ledger.snapshot().outputTokens, 20)
        @Expect(control.ledger.snapshot().knownCostMicros, 200)

        // Strict recordObservedUsage still rejects differing usage under the same key.
        let terminal = ModelUsage(inputTokens: 100, outputTokens: 80, costMicros: Some(500))
        let conflict = control.ledger.recordObservedUsage(terminal, requestKey: key, isInternal: true)
        @Expect(conflict.isError())
        @Expect(conflict.error().getOrThrow().code, "budget.usage_conflict")

        // Authoritative durable sample persisted through AgentThreadRuntime.recordModelUsage
        // monotonically reconciles partial -> terminal (adding only the delta) in the live ledger.
        let sample = RunModelUsageSample(
            threadId, turnId, runId, 1, 1, ModelLaneRole.Reviewer, 0,
            terminal, 1100, attemptId: key
        )
        @Expect(runtime.recordModelUsage(sample).isOk())
        let reconciled = control.ledger.snapshot()
        @Expect(reconciled.inputTokens, 100)
        @Expect(reconciled.outputTokens, 80)
        @Expect(reconciled.knownCostMicros, 500)

        // Idempotent replay of the reconciled terminal sample is a no-op.
        @Expect(runtime.recordModelUsage(sample).isOk())
        @Expect(control.ledger.snapshot().outputTokens, 80)
        @Expect(control.ledger.snapshot().knownCostMicros, 500)

        // Non-monotonic downgrade under the same key is still rejected as conflict.
        let regressed = ModelUsage(inputTokens: 90, outputTokens: 80, costMicros: Some(500))
        let downgrade = control.ledger.reconcileObservedUsage(regressed, key, isInternal: true)
        @Expect(downgrade.isError())
        @Expect(downgrade.error().getOrThrow().code, "budget.usage_conflict")

        // Suspended path: unpriced partial stream chunk charged before suspend,
        // then priced terminal sample arrives while Suspended and clears
        // unknown-cost status cleanly.
        let key2 = "internal-" + runId.value + "-2"
        let partial2 = ModelUsage(inputTokens: 50, outputTokens: 10, costMicros: None)
        let _ = control.ledger.recordObservedUsage(partial2, requestKey: key2, isInternal: true).value().getOrThrow()
        @Expect(control.ledger.snapshot().hasUnknownCost, true)
        let _ = control.suspend(SuspensionReason.UserRequested("pause")).value().getOrThrow()
        let terminal2 = ModelUsage(inputTokens: 50, outputTokens: 40, costMicros: Some(250))
        @Expect(runtime.recordModelUsage(RunModelUsageSample(
            threadId, turnId, runId, 1, 2, ModelLaneRole.Reviewer, 0,
            terminal2, 1200, attemptId: key2
        )).isOk())
        let suspendedSnap = runtime.activeUsageSnapshot()
        @Expect(suspendedSnap.inputTokens, 150)
        @Expect(suspendedSnap.outputTokens, 120)
        @Expect(suspendedSnap.knownCostMicros, 750)
        @Expect(suspendedSnap.hasUnknownCost, false)
        @Expect(suspendedSnap.costMicros, Some(750))
        control.close()
    }

    @TestCase
    func pressureEventAndModelNoticeMarkersAreIndependent(): Unit {
        let runtime = AgentThreadRuntime(
            ThreadCoordinator(ThreadId("pressure-marker-thread"), "pressure-ws", InMemoryThreadCommitSink()),
            ContextProjector("pressure-proj", ConservativeThreadTokenEstimator()),
            { => 1000 }
        )
        let control = CoreRunControl(RunId("pressure-marker-run"), ResourceBudget(maxTotalTokens: Some(1000)), runtime)
        // Emitting the frontend BudgetSignal after a reply must not consume
        // the model-facing notice marker.
        @Expect(control.markPressureEventEmitted(), true)
        @Expect(control.markPressureEventEmitted(), false)
        @Expect(control.isPressureNoticeCommitted(), false)
        control.markPressureNoticeCommitted()
        @Expect(control.isPressureNoticeCommitted(), true)
        control.close()
    }
}
