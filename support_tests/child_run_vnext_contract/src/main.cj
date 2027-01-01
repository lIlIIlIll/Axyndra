package child_run_vnext_contract

import json_support.*

import oros.json.*

import agent_domain.*
import agent_runtime.*

main(): Int64 {
    capabilityCeilingContract()
    budgetReservationContract()
    isolatedResultContract()
    remoteExecutionRealmContract()
    println("vNext child run contract passed")
    0
}

func remoteExecutionRealmContract(): Unit {
    let realm = RemoteExecutionRealm(
        "worker-eu-1", "https://worker.example/rpc", "worker-key-1",
        "remote-fs-1", "remote-process-1",
        services: [RemoteServiceKind.FileSystem, RemoteServiceKind.Process,
            RemoteServiceKind.Terminal, RemoteServiceKind.Lsp]
    )
    expect(realm.supports(RemoteServiceKind.FileSystem) && realm.supports(RemoteServiceKind.Process) &&
        realm.fileSystemServiceIdentity == "remote-fs-1" &&
        realm.processServiceIdentity == "remote-process-1",
        "filesystem and process services are co-located in one Remote Execution Realm")
    let capabilities = CapabilitySet(values: [
        Capability(CapabilityKind.WorkspaceRead, resource: "/repo"),
        Capability(CapabilityKind.ProcessSpawn, resource: "sandbox")
    ])
    let envelope = sealRemoteCapabilityEnvelope(SignedRemoteCapabilityEnvelope(
        "route-envelope-1", RunId("remote-run"), LaneId("remote-lane"), realm.id,
        capabilities, 100, 200, "nonce-1"
    ), "signature-1")
    let transport = RecordingRemoteTransport()
    let router = RemoteExecutionRouter(realm, capabilities, FixedRemoteVerifier(true), transport)
    let result = router.route(envelope, RemoteExecutionRequest(
        OperationId("remote-operation"), RemoteServiceKind.Process,
        objectValue([ValueField("command", textValue("cjc --version"))]), "lane:remote-lane"
    ), 150)
    expect(result.isOk() && result.value().getOrThrow().field("realm").getOrThrow().text == realm.id &&
        transport.dispatches == 1,
        "distributed router dispatches a signed request through the selected Realm")
    expect(RemoteExecutionRouter(
        realm, capabilities, FixedRemoteVerifier(false), transport
    ).route(envelope, RemoteExecutionRequest(
        OperationId("bad-signature"), RemoteServiceKind.Process, objectValue([]), "lane:remote-lane"
    ), 150).isError(), "invalid remote signature fails before transport")
    expect(router.route(envelope, RemoteExecutionRequest(
        OperationId("expired"), RemoteServiceKind.Process, objectValue([]), "lane:remote-lane"
    ), 200).isError(), "expired distributed authority cannot be routed")
    let expanded = sealRemoteCapabilityEnvelope(SignedRemoteCapabilityEnvelope(
        "route-envelope-expanded", RunId("remote-run"), LaneId("remote-lane"), realm.id,
        CapabilitySet(values: [Capability(CapabilityKind.NetworkAccess)]),
        100, 200, "nonce-2"
    ), "signature-2")
    expect(router.route(expanded, RemoteExecutionRequest(
        OperationId("expanded"), RemoteServiceKind.Process, objectValue([]), "lane:remote-lane"
    ), 150).isError(), "remote worker authority cannot exceed the frozen parent ceiling")
    expect(router.route(envelope, RemoteExecutionRequest(
        OperationId("unbound"), RemoteServiceKind.Dap, objectValue([]), "lane:remote-lane"
    ), 150).isError() && transport.dispatches == 1,
        "unbound remote services fail closed without transport dispatch")
}

class FixedRemoteVerifier <: RemoteCapabilitySignatureVerifier {
    private let valid: Bool
    init(valid: Bool) { this.valid = valid }
    public func verify(_envelope: SignedRemoteCapabilityEnvelope, transportIdentity: String): Bool {
        let _ = _envelope
        valid && transportIdentity == "worker-key-1"
    }
}

class RecordingRemoteTransport <: RemoteWorkerTransport {
    var dispatches: Int64 = 0
    public func dispatch(realm: RemoteExecutionRealm, _envelope: SignedRemoteCapabilityEnvelope, request: RemoteExecutionRequest): Result<AgentValue> {
        let _ = _envelope
        dispatches += 1
        Result.Ok(objectValue([
            ValueField("realm", textValue(realm.id)),
            ValueField("route", textValue(request.routeKey))
        ]))
    }
}

func capabilityCeilingContract(): Unit {
    let parent = CapabilitySet(values: [
        Capability(CapabilityKind.WorkspaceRead),
        Capability(CapabilityKind.WorkspaceWrite, resource: "/repo"),
        Capability(CapabilityKind.NetworkAccess, resource: "api.example")
    ])
    let role = CapabilitySet(values: [
        Capability(CapabilityKind.WorkspaceRead),
        Capability(CapabilityKind.WorkspaceWrite),
        Capability(CapabilityKind.NetworkAccess, resource: "other.example")
    ])
    let sandbox = CapabilitySet(values: [
        Capability(CapabilityKind.WorkspaceRead),
        Capability(CapabilityKind.WorkspaceWrite, resource: "/repo")
    ])
    let effective = effectiveChildCapabilities(parent, role, sandbox)
    expect(effective.allows(CapabilityKind.WorkspaceRead) &&
        effective.allows(CapabilityKind.WorkspaceWrite, resource: "/repo") &&
        !effective.allows(CapabilityKind.NetworkAccess, resource: "api.example"),
        "child authority is parent intersect role intersect sandbox")
}

func budgetReservationContract(): Unit {
    let tokenParent = ChildBudgetPool(ResourceLedger(budget: ResourceBudget(maxInputTokens: Some(100), maxOutputTokens: Some(100))), 2)
    expect(tokenParent.reserve("unbounded-input", ResourceBudget(maxOutputTokens: Some(10))).isError(),
        "bounded input parent rejects unbounded child input")
    expect(tokenParent.reserve("unbounded-output", ResourceBudget(maxInputTokens: Some(10))).isError(),
        "bounded output parent rejects unbounded child output")

    let pool = ChildBudgetPool(ResourceLedger(budget: ResourceBudget(
        maxWorkTurns: Some(10), maxToolCalls: Some(20), maxConcurrentTools: 4,
        maxRequestInputTokens: 1000, maxRequestOutputTokens: 500,
        maxInputTokens: Some(1000), maxOutputTokens: Some(500), maxCostMicros: Some(100)
    )), 2)
    let child = ResourceBudget(
        maxWorkTurns: Some(4), maxToolCalls: Some(8), maxConcurrentTools: 2,
        maxRequestInputTokens: 400, maxRequestOutputTokens: 200,
        maxInputTokens: Some(400), maxOutputTokens: Some(200), maxCostMicros: Some(40)
    )
    let first = pool.reserve("first", child).value().getOrThrow()
    let second = pool.reserve("second", child).value().getOrThrow()
    expect(pool.reserve("third", child).isError(), "child concurrency is reserved up front")
    let boundedParent = ChildBudgetPool(ResourceLedger(budget: ResourceBudget(maxCostMicros: Some(10))), 1)
    expect(boundedParent.reserve("unbounded", ResourceBudget()).isError(),
        "bounded parent rejects an unbounded child cost reservation")
    let inputBoundedParent = ChildBudgetPool(
        ResourceLedger(budget: ResourceBudget(maxInputTokens: Some(10))), 1
    )
    expect(inputBoundedParent.reserve("unbounded-input", ResourceBudget()).isError(),
        "bounded parent rejects an unbounded child cumulative input reservation")
    let outputBoundedParent = ChildBudgetPool(
        ResourceLedger(budget: ResourceBudget(maxOutputTokens: Some(10))), 1
    )
    expect(outputBoundedParent.reserve("unbounded-output", ResourceBudget()).isError(),
        "bounded parent rejects an unbounded child cumulative output reservation")
    let settled = first.settle(ExecutionUsage(
        workTurns: 2, toolCalls: 3, inputTokens: 100, outputTokens: 50, costMicros: Some(10)
    )).value().getOrThrow()
    expect(settled.totalChildrenStarted == 2 && settled.activeReservations == 1 &&
        settled.consumed.workTurns == 2 &&
        settled.reserved.workTurns == 0 && settled.reserved.inputTokens == 400,
        "actual usage is consumed and unused aggregate budget is released")
    expect(first.settle(ExecutionUsage()).isError(), "budget lease settles exactly once")
    second.settle(ExecutionUsage()).value().getOrThrow()
    expect(pool.reserve("after-settle", child).isError(),
        "maxChildren is a lifetime Run limit, not only active child concurrency")
    let sharedBudget = ResourceLedger(budget: ResourceBudget(maxInputTokens: Some(100)))
    let _ = sharedBudget.reserve(BudgetCharge(inputTokens: 80)).value().getOrThrow()
    let sharedPool = ChildBudgetPool(sharedBudget, 2)
    let parentLimited = sharedPool.reserve(
        "uses-remaining-parent", ResourceBudget(maxInputTokens: Some(30))
    )
    expect(parentLimited.isError() &&
        parentLimited.error().getOrThrow().code == "child.parent_budget_exceeded",
        "child reservation includes cumulative usage already charged to its parent")

    let settleBudget = ResourceLedger(budget: ResourceBudget(maxInputTokens: Some(100)))
    let _ = settleBudget.reserve(BudgetCharge(inputTokens: 20)).value().getOrThrow()
    let settlePool = ChildBudgetPool(settleBudget, 1)
    let childLease = settlePool.reserve(
        "settles-to-parent", ResourceBudget(maxInputTokens: Some(60))
    ).value().getOrThrow()
    let _ = childLease.settle(ExecutionUsage(inputTokens: 25)).value().getOrThrow()
    let parentAfterChild = settleBudget.snapshot()
    let parentOverspend = settleBudget.reserve(BudgetCharge(inputTokens: 56))
    expect(parentAfterChild.inputTokens == 45 && parentOverspend.isError() &&
        settleBudget.snapshot().inputTokens == 45,
        "settled child usage is charged once to the shared parent budget")


    let concurrencyPool = ChildBudgetPool(ResourceLedger(budget: ResourceBudget(
        maxWorkTurns: Some(20), maxToolCalls: Some(30), maxConcurrentTools: 4,
        maxInputTokens: Some(2000), maxOutputTokens: Some(1000)
    )), 3, maxConcurrentChildren: 2)
    let twoTools = ResourceBudget(
        maxWorkTurns: Some(2), maxToolCalls: Some(4), maxConcurrentTools: 2,
        maxInputTokens: Some(100), maxOutputTokens: Some(100)
    )
    let _ = concurrencyPool.reserve("tools-a", twoTools).value().getOrThrow()
    let _ = concurrencyPool.reserve("tools-b", twoTools).value().getOrThrow()
    expect(concurrencyPool.reserve("tools-c", ResourceBudget(
        maxWorkTurns: Some(1), maxToolCalls: Some(1), maxConcurrentTools: 1,
        maxInputTokens: Some(1), maxOutputTokens: Some(1)
    )).isError(), "child reservations cannot exceed parent child concurrency")

    let normalizedIds = ChildBudgetPool(ResourceLedger(), 2, maxConcurrentChildren: 2)
    let normalizedLease = normalizedIds.reserve("same", ResourceBudget())
        .value().getOrThrow()
    let duplicate = normalizedIds.reserve(" same ", ResourceBudget())
    expect(duplicate.isError() && duplicate.error().getOrThrow().code ==
        "child.duplicate_budget_id",
        "child reservation identity is normalized before duplicate detection")
    normalizedLease.settle(ExecutionUsage()).value().getOrThrow()

    let overspendParent = ResourceLedger(budget: ResourceBudget(maxInputTokens: Some(100)))
    let overspendPool = ChildBudgetPool(overspendParent, 1)
    let overspendLease = overspendPool.reserve(
        "overspend", ResourceBudget(maxInputTokens: Some(100))
    ).value().getOrThrow()
    let overspend = overspendLease.settle(ExecutionUsage(inputTokens: 101))
    let overspendSnapshot = overspendPool.snapshot()
    expect(overspend.isError() && overspend.error().getOrThrow().code ==
        "child.actual_usage_exceeds_reservation" &&
        overspendSnapshot.activeReservations == 0 &&
        overspendSnapshot.consumed.inputTokens == 101 &&
        overspendParent.snapshot().inputTokens == 101,
        "actual overspend remains accounted in both child evidence and parent ledger")
    let repeatedOverspend = overspendLease.settle(ExecutionUsage(inputTokens: 101))
    expect(repeatedOverspend.isError() && repeatedOverspend.error().getOrThrow().code ==
        "child.budget_lease_settled",
        "an overspent child lease is terminal and cannot be settled repeatedly")
    let deadlineParent = ResourceLedger(budget: ResourceBudget(deadlineMillis: Some(1)))
    let deadlinePool = ChildBudgetPool(deadlineParent, 1)
    let expiredChild = deadlinePool.reserve("expired-parent", ResourceBudget())
    expect(expiredChild.isError() &&
        expiredChild.error().getOrThrow().code == "budget.deadline_exceeded" &&
        deadlinePool.snapshot().activeReservations == 0,
        "expired parent deadlines reject child work before reservation")

    let unboundedParent = ResourceLedger()
    let unboundedPool = ChildBudgetPool(unboundedParent, 1)
    let unboundedLease = unboundedPool.reserve(
        "unbounded-parent", ResourceBudget()
    ).value().getOrThrow()
    let unboundedSettlement = unboundedLease.settle(ExecutionUsage(
        inputTokens: 12, outputTokens: 4, costMicros: Some(5)
    ))
    let unboundedUsage = unboundedParent.snapshot()
    expect(unboundedSettlement.isOk() && unboundedUsage.inputTokens == 12 &&
        unboundedUsage.outputTokens == 4 && unboundedUsage.costMicros == Some(5),
        "None child reservation remains unbounded while actual usage is charged")
}

func isolatedResultContract(): Unit {
    let result = ChildRunResult(
        "researched", artifactReferences: ["sha256:abc"],
        evidence: ["test:passed"], changeSetReference: "changeset:1"
    )
    expect(result.summary == "researched" && result.artifactReferences.size == 1,
        "parent receives summary, artifacts, evidence and changes only")
    var rejected = false
    let source = CancellationSource()
    try {
        let _ = ChildRunSpec(
            RunId("child"), "edit", emptyProjection(),
            ChildWorkspaceView("workspace", "/repo", ChildWorkspaceMode.SharedReadOnly),
            ToolSetSnapshot("tools", []), [], ResourceBudget(),
            CapabilitySet(values: [Capability(CapabilityKind.WorkspaceWrite, resource: "/repo/file")]),
            source.token
        )
    } catch (_: Exception) { rejected = true }
    source.close()
    expect(rejected, "shared read-only child cannot inherit write authority")
}

func emptyProjection(): ModelContextProjection {
    ModelContextProjection(0, None, [], objectValue([]), 0, false)
}

func expect(condition: Bool, message: String): Unit {
    if (!condition) { throw IllegalStateException(message) }
}
