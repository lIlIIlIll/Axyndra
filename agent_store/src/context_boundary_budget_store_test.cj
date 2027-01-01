package agent_store

import agent_domain.*
import agent_runtime.*
import std.env.*
import std.fs.*
import std.unittest.*
import std.unittest.testmacro.*
import oros.json.*
import json_support.*

// Store-accounting predicate only: no Root, execution grant, or recovery owner
// is constructed. Public App smoke separately supplies real process/Receipts.
func boundaryBudgetStoreAccepts(detail: AgentValue, usage: ExecutionUsage): Bool {
    let root = Directory.createTemp(getVariable("TMPDIR") ?? "/tmp").toString()
    let database = SqliteDatabase(root + "/budget.sqlite")
    try {
        database.execute("INSERT INTO threads(id,revision,workspace_id,status,next_item_ordinal) VALUES ('budget-thread',0,'budget-workspace','active',1)")
        database.execute("INSERT INTO turns(id,thread_id,ordinal,state,user_item_id) VALUES ('budget-turn','budget-thread',1,'active','budget-user')")
        database.execute("INSERT INTO runs(id,thread_id,turn_id,epoch,state,lane_snapshot,skill_snapshot,budget,usage,started_at_millis) " +
            "VALUES ('budget-run','budget-thread','budget-turn',1,'running','n','n','n','n',1)")
        let event = objectValue([ValueField("format_version", integerValue(1)), ValueField("sequence", integerValue(1)),
            ValueField("run_id", textValue("budget-run")), ValueField("kind", textValue("budget")),
            ValueField("timestamp_ms", integerValue(1)), ValueField("trace_id", textValue("budget-trace")),
            ValueField("turn_id", nullValue()), ValueField("request_id", nullValue()), ValueField("tool_batch_id", nullValue()),
            ValueField("tool_call_id", nullValue()), ValueField("operation_id", nullValue()),
            ValueField("payload_type", textValue("budget_updated")), ValueField("detail", detail)])
        database.execute("INSERT INTO app_run_events(run_id,sequence,sequence_start,sequence_end,payload,accounting,event_class,stream_key,delta_count,char_count,created_at_millis) " +
            "VALUES ('budget-run',1,1,1,?,0,'budget','',1,0,1)", [SqlParameter.Text(stringifyUnifiedJson(event))])
        database.transaction<Unit>({ tx => requireContextBoundaryBudget(tx, RunId("budget-run"), usage) })
        true
    } catch (_: Exception) { false }
    finally { database.close(); remove(root, recursive: true) }
}

@Test
class ContextBoundaryStoredBudgetTests {
    @TestCase
    func exactPublicDiscriminatorDoesNotChangeAnyCanonicalUsageDimension(): Unit {
        let expected = ExecutionUsage(toolCalls: 2)
        let usage = contextBoundaryUsageValue(expected)
        let detail = parseUnifiedJson(stringifyUnifiedJson(usage)); detail.put("code", textValue("budget.updated"))
        @Expect(boundaryBudgetStoreAccepts(detail, expected))
        @Expect(boundaryBudgetStoreAccepts(usage, expected))
        for (mismatch in [
            ExecutionUsage(workTurns: 1, toolCalls: 2),
            ExecutionUsage(modelRequests: 1, toolCalls: 2),
            ExecutionUsage(internalModelCalls: 1, toolCalls: 2),
            ExecutionUsage(toolCalls: 3),
            ExecutionUsage(toolCalls: 2, activeTools: 1),
            ExecutionUsage(toolCalls: 2, inputTokens: 1),
            ExecutionUsage(toolCalls: 2, outputTokens: 1),
            ExecutionUsage(toolCalls: 2, costMicros: Some(1))
        ]) {
            @Expect(!boundaryBudgetStoreAccepts(detail, mismatch))
        }
    }

    @TestCase
    func maliciousDiscriminatorAndUnknownDetailFieldRemainHardFailures(): Unit {
        let expected = ExecutionUsage(toolCalls: 2)
        let usage = contextBoundaryUsageValue(expected)
        let wrong = parseUnifiedJson(stringifyUnifiedJson(usage)); wrong.put("code", textValue("budget.signal"))
        @Expect(!boundaryBudgetStoreAccepts(wrong, expected))
        let extra = parseUnifiedJson(stringifyUnifiedJson(usage)); extra.put("code", textValue("budget.updated"))
        extra.put("authority", boolValue(true))
        @Expect(!boundaryBudgetStoreAccepts(extra, expected))
    }

    @TestCase
    func persistRunTransitionDecomposesDirectModelFactsAndSettledChildWithoutDroppingDisjointUsage(): Unit {
        let root = Directory.createTemp(getVariable("TMPDIR") ?? "/tmp").toString()
        let database = SqliteDatabase(root + "/disjoint-usage.sqlite")
        try {
            let threadId = ThreadId("disjoint-thread")
            let turnId = SemanticTurnId("disjoint-turn")
            let runId = RunId("disjoint-run")
            let binding = RunBinding(threadId, turnId, runId, 2)
            database.execute("INSERT INTO threads(id,revision,workspace_id,status,next_item_ordinal) VALUES ('disjoint-thread',0,'ws','active',1)")
            database.execute("INSERT INTO turns(id,thread_id,ordinal,state,user_item_id,active_run_id) VALUES ('disjoint-turn','disjoint-thread',1,'active','u1','disjoint-run')")
            database.execute("INSERT INTO runs(id,thread_id,turn_id,epoch,state,lane_snapshot,skill_snapshot,budget,usage,started_at_millis) " +
                "VALUES ('disjoint-run','disjoint-thread','disjoint-turn',2,'running','n','n','n','o0:',1000)")
            let ledger = ResourceLedger(budget: ResourceBudget())
            let _ = ledger.recordObservedUsage(ModelUsage(inputTokens: 100, outputTokens: 50, costMicros: Some(1000)), requestKey: "m1")
            let _ = ledger.reserveChildBudget("c1", ChildBudgetReservation(inputTokens: Some(300), outputTokens: Some(150), costMicros: Some(3000)))
            let _ = ledger.settleChildBudget("c1", ExecutionUsage(inputTokens: 200, outputTokens: 80, costMicros: Some(2000)))
            let _ = ledger.recordObservedUsage(ModelUsage(inputTokens: 100, outputTokens: 50, costMicros: Some(1000)), requestKey: "m2")
            let _ = ledger.reserveChildBudget("c2", ChildBudgetReservation(inputTokens: Some(300), outputTokens: Some(150), costMicros: Some(3000)))
            let _ = ledger.settleChildBudget("c2", ExecutionUsage(inputTokens: 100, outputTokens: 50, costMicros: Some(1000)))
            let incoming = ledger.snapshot()

            database.transaction<Unit> { tx =>
                let _ = recordModelUsageSampleInTransaction(tx, RunModelUsageSample(
                    threadId, turnId, runId, 1, 1, ModelLaneRole.Main, 0,
                    ModelUsage(inputTokens: 100, outputTokens: 50, costMicros: Some(1000)), 1100, attemptId: "m1"
                ))
                let _ = recordModelUsageSampleInTransaction(tx, RunModelUsageSample(
                    threadId, turnId, runId, 1, 2, ModelLaneRole.Compactor, 0,
                    ModelUsage(inputTokens: 50, outputTokens: 20, costMicros: Some(500)), 1200, attemptId: "l1-late"
                ))
                let _ = recordModelUsageSampleInTransaction(tx, RunModelUsageSample(
                    threadId, turnId, runId, 2, 3, ModelLaneRole.Main, 0,
                    ModelUsage(inputTokens: 100, outputTokens: 50, costMicros: Some(1000)), 1300, attemptId: "m2"
                ))
                persistRunTransition(
                    tx, binding,
                    RunTransition(1, RunState.Running, RunState.Completed, "completed"),
                    1400,
                    finishedAtMillis: Some(1400),
                    finalUsage: Some(incoming)
                )
            }
            let raw = database.query("SELECT usage FROM runs WHERE id='disjoint-run'")[0].required(0)
            let persisted = decodeExecutionUsageValue(decodeStoredValue(raw))
            @Expect(persisted.modelRequests, 3)
            @Expect(persisted.internalModelCalls, 1)
            @Expect(persisted.inputTokens, 550)
            @Expect(persisted.outputTokens, 250)
            @Expect(persisted.knownCostMicros, 5500)
            @Expect(persisted.costMicros == Some(5500))
            @Expect(persisted.settledChild.inputTokens, 300)
            @Expect(persisted.settledChild.outputTokens, 130)
            @Expect(persisted.settledChild.knownCostMicros, 3000)
        } finally { database.close(); remove(root, recursive: true) }
    }
}
