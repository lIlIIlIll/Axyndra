package agent_store_contract

import agent_domain.*
import agent_runtime.*
import agent_store.*
import std.collection.*
import oros.json.*
import json_support.*

func initialStoreRequest(f: ModelLaneCutFixture,
    model!: ?String = None,
    prompt!: ?String = None,
    system!: String = "initial system",
    budget!: ?ResourceBudget = None,
    contextPayload!: ?AgentValue = None,
    planContextFacts!: AgentValue = objectValue([])
): RunRequestSnapshot {
    let active = f.runtime.activeRun().getOrThrow()
    let storedBudget = decodeRunBudgetColumnValue(decodeStoredValue(f.database.query("SELECT budget FROM runs")[0].required(0)))
    RunRequestSnapshot(
        model.getOrDefault({ => active.lane.modelId }),
        prompt.getOrDefault({ => "refresh catalog" }),
        system: system,
        initialBudget: budget.getOrDefault({ => storedBudget }),
        contextSnapshotPayload: contextPayload.getOrDefault({ => contextSnapshotValue(active.contextSnapshot) }),
        planContextFacts: planContextFacts
    )
}
func initialStoreBind(f: ModelLaneCutFixture, value: RunRequestSnapshot,
    run!: RunId = RunId("cut-run"), thread!: SessionId = SessionId("cut-thread"), epoch!: Int64 = 1,
    lane!: LaneId = LaneId("main"),
    input!: ThreadItemContent = ThreadItemContent.UserMessage(textMessageParts("refresh catalog")),
    observedAt!: Int64 = 30): Bool {
    try {
        f.database.transaction { tx =>
            bindAcceptedContextRequestInTransaction(tx, run, thread, epoch, input, value, lane, observedAt)
        }
        true
    } catch (_: Exception) { false }
}

func initialContextStoreContracts(): Unit {
    let f = ModelLaneCutFixture()
    try {
        let original = f.continuation()
        let request = initialStoreRequest(f)
        let epoch = f.runtime.activeRun().getOrThrow().epoch
        expect(initialStoreBind(f, request, epoch: epoch), "Accepted data binds only to the actual running user turn")
        let bound = f.continuation()
        let revision = f.database.scalarInt("SELECT revision FROM run_continuations")
        expect(bound.modelLaneSnapshotId.value == original.modelLaneSnapshotId.value &&
            bound.compositionSnapshotId.value == original.compositionSnapshotId.value &&
            bound.request.isSome() &&
            encodeStoredValue(encodeRunRequestSnapshot(bound.request.getOrThrow())) == encodeStoredValue(encodeRunRequestSnapshot(request)) &&
            f.database.scalarInt("SELECT COUNT(*) FROM operations") == 0 &&
            f.database.scalarInt("SELECT COUNT(*) FROM model_attempts") == 0 &&
            f.database.scalarInt("SELECT COUNT(*) FROM items") == 1,
            "the typed RunRequestSnapshot creates no effect, model Attempt, fake approval or extra initiator")
        expect(initialStoreBind(f, request, epoch: epoch) && f.continuation().digest == bound.digest &&
            f.database.scalarInt("SELECT revision FROM run_continuations") == revision &&
            f.database.scalarInt("SELECT COUNT(*) FROM audit_events WHERE kind='initial_context_request_bound'") == 1,
            "identical Accepted data is idempotent without another revision or audit")
        expect(!initialStoreBind(f, initialStoreRequest(f, system: "changed"), epoch: epoch) &&
            f.continuation().digest == bound.digest, "a primitive Run id cannot replace the initial request")
        let next = InvocationContextProjection(contributions: [InvocationContextContribution("host", "observed", "host:observed", "frozen content",
            ContextContentTrust.UntrustedData)])
        f.runtime.queueContextSnapshot(f.run, epoch, contextReadProjectionDigest(InvocationContextProjection()), next).value().getOrThrow()
        expect(f.runtime.applyContextSnapshotAtSafeCut(f.run, epoch).isOk(), "the same existing model-lane CAS accepts a seeded request")
        let after = f.continuation()
        let projected = after.request.getOrThrow()
        expect(encodeStoredValue(projected.contextSnapshotPayload) == encodeStoredValue(contextSnapshotValue(next)) &&
            projected.prompt == "refresh catalog" && after.activeAttemptId().isNone() &&
            f.database.scalarInt("SELECT COUNT(*) FROM audit_events WHERE kind='context_snapshot_safe_cut'") == 1,
            "initial context changes preserve request data and use the existing persisted composition cut")
        expect(!initialStoreBind(f, request, epoch: epoch) && f.continuation().digest == after.digest,
            "the Accepted-only binding cannot overwrite a later canonical context checkpoint")
    } finally { f.close() }
    initialContextPlanFactsContracts()
    initialContextStoreRollback()
    for (scenario in ["run", "thread", "epoch", "model",
        "prompt", "user-item", "budget", "projection", "lane", "before-start", "cancelled", "pending-call", "work-debt", "phase"]) {
        initialContextStoreFence(scenario)
    }
    println("Store initial context request contract passed (persistence, rollback, immutable plan facts, 14 fences)")
}

func initialContextStoreRollback(): Unit {
    let f = ModelLaneCutFixture()
    try {
        let request = initialStoreRequest(f); let before = f.continuation().digest
        let revision = f.database.scalarInt("SELECT revision FROM run_continuations")
        f.database.execute("CREATE TRIGGER reject_initial_context_audit BEFORE INSERT ON audit_events " +
            "WHEN NEW.kind='initial_context_request_bound' BEGIN SELECT RAISE(ABORT,'initial fault'); END")
        expect(!initialStoreBind(f, request, epoch: f.runtime.activeRun().getOrThrow().epoch) &&
            f.continuation().digest == before && f.database.scalarInt("SELECT revision FROM run_continuations") == revision &&
            f.continuation().request.isNone(),
            "an audit failure rolls back the entire Accepted projection, revision and witness")
        f.database.execute("DROP TRIGGER reject_initial_context_audit")
        expect(initialStoreBind(f, request, epoch: f.runtime.activeRun().getOrThrow().epoch), "a rolled-back seed may be retried without hidden work")
    } finally { f.close() }
}

func initialContextStoreFence(scenario: String): Unit {
    let f = ModelLaneCutFixture()
    try {
        let epoch = f.runtime.activeRun().getOrThrow().epoch
        var runArg = RunId("cut-run")
        var threadArg = SessionId("cut-thread")
        var epochArg = epoch
        var laneArg = LaneId("main")
        var request = initialStoreRequest(f)
        match (scenario) {
            case "run" => runArg = RunId("other-run")
            case "thread" => threadArg = SessionId("other-thread")
            case "epoch" => epochArg = epoch + 1
            case "model" => request = initialStoreRequest(f, model: Some("different-model"))
            case "prompt" => request = initialStoreRequest(f, prompt: Some("different user prompt"))
            case "budget" => request = initialStoreRequest(f, budget: Some(ResourceBudget(maxWorkTurns: Some(999))))
            case "projection" => request = initialStoreRequest(f, contextPayload: Some(contextSnapshotValue(persistedContextFixture())))
            case "lane" => laneArg = LaneId("other-lane")
            case "cancelled" => let _ = f.runtime.cancel(0).value().getOrThrow()
            case "pending-call" => expect(isStoreCommitted(f.runtime.commitResult(ResultEnvelope(f.thread, f.turn, f.run, epoch, 1,
                ThreadItemDraft(ItemId("initial-pending"), ThreadItemContent.ToolCall(CanonicalToolCallId("initial-call"), "read", objectValue([])),
                    ItemProvenance("direct_tool", runId: Some(f.run), operationId: Some(OperationId("initial-operation"))))))),
                "fixture commits a real pending Direct call before attempting the initial seed")
            case "work-debt" => f.setDebt(WorkDebtSnapshot(ownedTasks: [OwnedTaskId("still-owned")]))
            case "phase" => let _ = f.cut().value().getOrThrow()
            case _ => ()
        }
        if (scenario == "cancelled") {
            let factsBefore = f.database.scalarInt("SELECT COUNT(*) FROM run_continuation_facts")
            expect(f.database.scalarInt("SELECT COUNT(*) FROM run_continuations") == 0,
                "cancelled Run tombstones its live run_continuations pointer")
            let accepted = initialStoreBind(f, request, run: runArg, thread: threadArg, epoch: epochArg, lane: laneArg,
                input: ThreadItemContent.UserMessage(textMessageParts("refresh catalog")),
                observedAt: 30)
            expect(!accepted && f.database.scalarInt("SELECT COUNT(*) FROM run_continuations") == 0 &&
                f.database.scalarInt("SELECT COUNT(*) FROM run_continuation_facts") == factsBefore &&
                f.database.scalarInt("SELECT COUNT(*) FROM audit_events WHERE kind='initial_context_request_bound'") == 0,
                "initial context rejects cancelled Run without resurrecting its tombstoned continuation")
            return
        }
        let before = f.continuation().digest
        let revision = f.database.scalarInt("SELECT revision FROM run_continuations")
        let accepted = initialStoreBind(f, request, run: runArg, thread: threadArg, epoch: epochArg, lane: laneArg,
            input: if (scenario == "user-item") { ThreadItemContent.UserMessage(textMessageParts("forged canonical input")) }
                else { ThreadItemContent.UserMessage(textMessageParts("refresh catalog")) },
            observedAt: if (scenario == "before-start") { 0 } else { 30 })
        expect(!accepted && f.continuation().digest == before &&
            f.database.scalarInt("SELECT revision FROM run_continuations") == revision &&
            f.database.scalarInt("SELECT COUNT(*) FROM audit_events WHERE kind='initial_context_request_bound'") == 0,
            "initial context rejects " + scenario + " without overwriting its existing durable witness")
    } finally { f.close() }
}

func initialContextPlanFactsContracts(): Unit {
    let fixture = ModelLaneCutFixture()
    try {
        let facts = objectValue([ValueField("approval_hash", textValue("approved-plan")),
            ValueField("target_roots", listValue([textValue("/workspace/approved")]))])
        let request = initialStoreRequest(fixture, planContextFacts: facts)
        let original = encodeStoredValue(encodeRunRequestSnapshot(request))
        expect(initialStoreBind(fixture, request,
            epoch: fixture.runtime.activeRun().getOrThrow().epoch),
            "nonempty structured plan facts bind through the real Accepted request transaction")
        let bound = fixture.continuation()
        let revision = fixture.database.scalarInt("SELECT revision FROM run_continuations")
        expect(encodeStoredValue(encodeRunRequestSnapshot(bound.request.getOrThrow())) == original,
            "the complete plan-facts Object is frozen in the durable request projection")
        facts.put("approval_hash", textValue("caller-mutated"))
        expect(encodeStoredValue(encodeRunRequestSnapshot(fixture.continuation().request.getOrThrow())) == original &&
            !initialStoreBind(fixture, request, epoch: fixture.runtime.activeRun().getOrThrow().epoch) &&
            fixture.continuation().digest == bound.digest && fixture.database.scalarInt("SELECT revision FROM run_continuations") == revision,
            "caller mutation cannot alias or replace the original persisted approval facts")
        expect(fixture.database.scalarInt("SELECT COUNT(*) FROM operations") == 0 &&
            fixture.database.scalarInt("SELECT COUNT(*) FROM model_attempts") == 0,
            "initial plan facts remain request data and manufacture no Operation or model Attempt")
    } finally { fixture.close() }
    // Verify non-Object planContextFacts are strictly rejected at RunRequestSnapshot construction.
    for (invalid in [nullValue(), boolValue(false), textValue("approved"), listValue([])]) {
        var rejected = false
        try {
            let _ = RunRequestSnapshot("cut-model", "invalid plan facts", planContextFacts: invalid)
        } catch (_: IllegalArgumentException) {
            rejected = true
        }
        expect(rejected, "RunRequestSnapshot must reject non-Object planContextFacts")
    }
}
