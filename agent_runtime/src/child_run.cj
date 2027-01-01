package agent_runtime

import std.collection.*
import std.deriving.*
import std.sync.*
import agent_domain.*

@Derive[Equatable]
public enum ChildWorkspaceMode {
    SharedReadOnly | IsolatedWorktree
}

public class ChildWorkspaceView {
    public let workspaceId: String
    public let root: String
    public let mode: ChildWorkspaceMode

    public init(workspaceId: String, root: String, mode: ChildWorkspaceMode) {
        if (workspaceId.trimAscii() == "" || root.trimAscii() == "") {
            throw IllegalArgumentException("child workspace identity must not be empty")
        }
        this.workspaceId = workspaceId.trimAscii()
        this.root = root.trimAscii()
        this.mode = mode
    }
}

public class ChildRunSpec {
    public let runId: RunId
    public let objective: String
    public let contextProjection: ModelContextProjection
    public let workspace: ChildWorkspaceView
    public let toolSet: ToolSetSnapshot
    public let skillIds: Array<String>
    public let budget: ResourceBudget
    public let capabilityCeiling: CapabilitySet
    public let cancellation: CancellationToken

    public init(
        runId: RunId,
        objective: String,
        contextProjection: ModelContextProjection,
        workspace: ChildWorkspaceView,
        toolSet: ToolSetSnapshot,
        skillIds: Array<String>,
        budget: ResourceBudget,
        capabilityCeiling: CapabilitySet,
        cancellation: CancellationToken
    ) {
        if (objective.trimAscii() == "") {
            throw IllegalArgumentException("child run objective must not be empty")
        }
        if (workspace.mode == ChildWorkspaceMode.SharedReadOnly) {
            for (capability in capabilityCeiling.values where
                capability.kind == CapabilityKind.WorkspaceWrite) {
                throw IllegalArgumentException(
                    "read-only child workspace cannot carry workspace-write capability"
                )
            }
        }
        this.runId = runId
        this.objective = objective.trimAscii()
        this.contextProjection = contextProjection
        this.workspace = workspace
        this.toolSet = toolSet
        this.skillIds = skillIds
        this.budget = budget
        this.capabilityCeiling = capabilityCeiling
        this.cancellation = cancellation
    }
}

// Parent receives a bounded product, never the child transcript or mutable
// runtime. Evidence and changes are durable references.
public class ChildRunResult {
    public let summary: String
    public let artifactReferences: Array<String>
    public let evidence: Array<String>
    public let changeSetReference: String
    public let usage: ExecutionUsage

    public init(
        summary: String,
        artifactReferences!: Array<String> = [],
        evidence!: Array<String> = [],
        changeSetReference!: String = "",
        usage!: ExecutionUsage = ExecutionUsage()
    ) {
        if (summary.trimAscii() == "") {
            throw IllegalArgumentException("child run result summary must not be empty")
        }
        this.summary = summary.trimAscii()
        this.artifactReferences = artifactReferences
        this.evidence = evidence
        this.changeSetReference = changeSetReference
        this.usage = usage
    }
}

public func effectiveChildCapabilities(
    parent: CapabilitySet,
    roleCeiling: CapabilitySet,
    sandboxCeiling: CapabilitySet
): CapabilitySet {
    let output = ArrayList<Capability>()
    for (parentValue in parent.values) {
        for (roleValue in roleCeiling.values where roleValue.kind == parentValue.kind) {
            match (intersectCapability(parentValue, roleValue)) {
                case Some(first) =>
                    for (sandboxValue in sandboxCeiling.values where sandboxValue.kind == first.kind) {
                        match (intersectCapability(first, sandboxValue)) {
                            case Some(value) => if (!containsCapability(output, value)) {
                                output.add(value)
                            }
                            case None => ()
                        }
                    }
                case None => ()
            }
        }
    }
    CapabilitySet(values: output.toArray())
}

func intersectCapability(left: Capability, right: Capability): ?Capability {
    if (left.kind != right.kind) { return None }
    if (left.resource == "") { return Some(Capability(left.kind, resource: right.resource)) }
    if (right.resource == "") { return Some(Capability(left.kind, resource: left.resource)) }
    if (left.resource == right.resource) { return Some(left) }
    None
}

func containsCapability(values: ArrayList<Capability>, candidate: Capability): Bool {
    for (value in values where value.kind == candidate.kind &&
        value.resource == candidate.resource) { return true }
    false
}

public class ChildBudgetPoolSnapshot {
    public let totalChildrenStarted: Int64
    public let activeReservations: Int64
    public let reserved: ExecutionUsage
    public let consumed: ExecutionUsage

    public init(
        totalChildrenStarted: Int64,
        activeReservations: Int64,
        reserved: ExecutionUsage,
        consumed: ExecutionUsage
    ) {
        this.totalChildrenStarted = totalChildrenStarted
        this.activeReservations = activeReservations
        this.reserved = reserved
        this.consumed = consumed
    }
}

class ChildBudgetReservationRecord {
    let id: String
    let budget: ResourceBudget
    init(id: String, budget: ResourceBudget) { this.id = id; this.budget = budget }
}

public class ChildBudgetLease {
    public let id: String
    public let budget: ResourceBudget
    private let settleFn: (String, ExecutionUsage) -> Result<ChildBudgetPoolSnapshot>
    private let lock = Mutex()
    private var settled: Bool = false

    public init(
        id: String,
        budget: ResourceBudget,
        settleFn: (String, ExecutionUsage) -> Result<ChildBudgetPoolSnapshot>
    ) {
        this.id = id
        this.budget = budget
        this.settleFn = settleFn
    }

    public func settle(actual: ExecutionUsage): Result<ChildBudgetPoolSnapshot> {
        lock.lock()
        try {
            if (settled) {
                return Result.Err(AgentError(
                    AgentErrorKind.Conflict,
                    "child.budget_lease_settled",
                    "child budget lease was already settled"
                ))
            }
            let result = settleFn(id, actual)
            match (result) {
                case Result.Ok(_) => settled = true
                case Result.Err(error) =>
                    if (error.code == "child.actual_usage_exceeds_reservation" ||
                        error.code == "child.parent_actual_usage_exceeded") {
                        settled = true
                    }
            }
            result
        } finally {
            lock.unlock()
        }
    }
}

// Per-parent child lifecycle, count, and concurrency authority. Cumulative
// token/cost holds and actual usage are recorded in the parent's
// ResourceLedger, which also charges the parent Run's own model usage.
// Work turns, model requests, and tool calls remain per-Run dimensions.
public class ChildBudgetPool {
    private let lock = Mutex()
    private let parent: ResourceLedger
    private let maxChildren: Int64
    private let maxConcurrentChildren: Int64
    private let reservations = ArrayList<ChildBudgetReservationRecord>()
    private var consumed = ExecutionUsage()
    private var totalChildrenStarted: Int64 = 0

    public init(
        parent: ResourceLedger,
        maxChildren: Int64,
        maxConcurrentChildren!: Int64 = 4
    ) {
        if (maxChildren < 0 || maxConcurrentChildren < 1) {
            throw IllegalArgumentException("maximum child count must not be negative")
        }
        this.parent = parent
        this.maxChildren = maxChildren
        this.maxConcurrentChildren = maxConcurrentChildren
    }

    public func reserve(id: String, budget: ResourceBudget): Result<ChildBudgetLease> {
        let normalizedId = id.trimAscii()
        if (normalizedId == "") {
            return childBudgetError("child.budget_id_empty", "child budget id must not be empty")
        }
        lock.lock()
        try {
            if (totalChildrenStarted >= maxChildren) {
                return childBudgetError(
                    "child.max_children_exceeded", "parent total child budget is exhausted"
                )
            }
            if (reservations.size >= maxConcurrentChildren) {
                return childBudgetError(
                    "child.max_concurrent_children_exceeded",
                    "parent concurrent child budget is exhausted"
                )
            }
            for (item in reservations where item.id == normalizedId) {
                return childBudgetError(
                    "child.duplicate_budget_id", "child budget id is already reserved"
                )
            }
            let parentBudget = parent.budget()
            if (parentBudget.maxInputTokens.isSome() && budget.maxInputTokens.isNone()) {
                return childBudgetError(
                    "child.unbounded_input_token_reservation",
                    "unbounded child input tokens cannot be reserved from a bounded parent"
                )
            }
            if (parentBudget.maxOutputTokens.isSome() && budget.maxOutputTokens.isNone()) {
                return childBudgetError(
                    "child.unbounded_output_token_reservation",
                    "unbounded child output tokens cannot be reserved from a bounded parent"
                )
            }
            if (parentBudget.maxTotalTokens.isSome() && budget.maxTotalTokens.isNone()) {
                return childBudgetError(
                    "child.unbounded_token_reservation",
                    "unbounded child tokens cannot be reserved from a bounded parent"
                )
            }
            if (parentBudget.maxCostMicros.isSome() && budget.maxCostMicros.isNone()) {
                return childBudgetError(
                    "child.unbounded_cost_reservation",
                    "unbounded child cost cannot be reserved from a bounded parent"
                )
            }
            let hold = ChildBudgetReservation(
                inputTokens: budget.maxInputTokens,
                outputTokens: budget.maxOutputTokens,
                totalTokens: budget.maxTotalTokens,
                costMicros: budget.maxCostMicros
            )
            match (parent.reserveChildBudget(normalizedId, hold)) {
                case Result.Ok(_) => ()
                case Result.Err(error) => return Result.Err(error)
            }
            reservations.add(ChildBudgetReservationRecord(normalizedId, budget))
            totalChildrenStarted += 1
            Result.Ok(ChildBudgetLease(
                normalizedId, budget,
                { leaseId, actual => settleReservation(leaseId, actual) }
            ))
        } finally {
            lock.unlock()
        }
    }

    public func snapshot(): ChildBudgetPoolSnapshot {
        lock.lock()
        try {
            ChildBudgetPoolSnapshot(
                totalChildrenStarted, reservations.size, reservedUsageLocked(), consumed
            )
        } finally {
            lock.unlock()
        }
    }

    private func settleReservation(
        id: String,
        actual: ExecutionUsage
    ): Result<ChildBudgetPoolSnapshot> {
        lock.lock()
        try {
            var index: Int64 = -1
            for (candidate in 0..reservations.size where reservations[candidate].id == id) {
                index = candidate
                break
            }
            if (index < 0) {
                return childBudgetError(
                    "child.budget_reservation_missing", "child budget reservation is missing"
                )
            }
            let reservation = reservations[index]
            let exceedsReservation = !usageFits(reservation.budget, actual)
            let nextConsumed = addConsumedUsage(consumed, actual)
            let parentSettlement = parent.settleChildBudget(id, actual)
            let terminalParentError: ?AgentError = match (parentSettlement) {
                case Result.Ok(_) => None
                case Result.Err(error) =>
                    if (error.code == "child.actual_usage_exceeds_reservation" ||
                        error.code == "child.parent_actual_usage_exceeded") {
                        Some(error)
                    } else {
                        return Result.Err(error)
                    }
            }
            reservations.remove(at: index)
            consumed = nextConsumed
            match (terminalParentError) {
                case Some(error) => return Result.Err(error)
                case None => ()
            }
            if (exceedsReservation) {
                return childBudgetError(
                    "child.actual_usage_exceeds_reservation",
                    "child actual usage exceeds its reserved budget"
                )
            }
            Result.Ok(ChildBudgetPoolSnapshot(
                totalChildrenStarted, reservations.size, reservedUsageLocked(), consumed
            ))
        } finally {
            lock.unlock()
        }
    }

    private func reservedUsageLocked(): ExecutionUsage {
        var usage = ExecutionUsage()
        for (item in reservations) { usage = addUsage(usage, budgetReservedUsage(item.budget)) }
        usage
    }
}

func budgetReservedUsage(value: ResourceBudget): ExecutionUsage {
    ExecutionUsage(
        workTurns: 0,
        toolCalls: 0,
        activeTools: value.maxConcurrentTools,
        inputTokens: value.maxInputTokens ?? 0,
        outputTokens: value.maxOutputTokens ?? 0,
        costMicros: value.maxCostMicros
    )
}

func addOptionalCost(left: ?Int64, leftUnknown: Bool, right: ?Int64, rightUnknown: Bool): (?Int64, Bool) {
    if (leftUnknown || rightUnknown) { return (None, true) }
    match ((left, right)) {
        case (Some(a), Some(b)) => (Some(saturatedBudgetAdd(a, b)), false)
        case (Some(a), None) => (Some(a), false)
        case (None, Some(b)) => (Some(b), false)
        case (None, None) => (None, false)
    }
}

func addConsumedUsage(left: ExecutionUsage, right: ExecutionUsage): ExecutionUsage {
    let (cost, unknown) = addOptionalCost(left.costMicros, left.hasUnknownCost, right.costMicros, right.hasUnknownCost)
    ExecutionUsage(
        workTurns: saturatedBudgetAdd(left.workTurns, right.workTurns),
        modelRequests: saturatedBudgetAdd(left.modelRequests, right.modelRequests),
        internalModelCalls: saturatedBudgetAdd(left.internalModelCalls, right.internalModelCalls),
        toolCalls: saturatedBudgetAdd(left.toolCalls, right.toolCalls),
        activeTools: 0,
        inputTokens: saturatedBudgetAdd(left.inputTokens, right.inputTokens),
        outputTokens: saturatedBudgetAdd(left.outputTokens, right.outputTokens),
        reasoningTokens: saturatedBudgetAdd(left.reasoningTokens, right.reasoningTokens),
        cacheReadTokens: saturatedBudgetAdd(left.cacheReadTokens, right.cacheReadTokens),
        cacheWriteTokens: saturatedBudgetAdd(left.cacheWriteTokens, right.cacheWriteTokens),
        costMicros: cost,
        hasUnknownCost: unknown,
        knownCostMicros: saturatedBudgetAdd(left.knownCostMicros, right.knownCostMicros)
    )
}

func addUsage(left: ExecutionUsage, right: ExecutionUsage): ExecutionUsage {
    let (cost, unknown) = addOptionalCost(left.costMicros, left.hasUnknownCost, right.costMicros, right.hasUnknownCost)
    ExecutionUsage(
        workTurns: saturatedBudgetAdd(left.workTurns, right.workTurns),
        modelRequests: saturatedBudgetAdd(left.modelRequests, right.modelRequests),
        internalModelCalls: saturatedBudgetAdd(left.internalModelCalls, right.internalModelCalls),
        toolCalls: saturatedBudgetAdd(left.toolCalls, right.toolCalls),
        activeTools: saturatedBudgetAdd(left.activeTools, right.activeTools),
        inputTokens: saturatedBudgetAdd(left.inputTokens, right.inputTokens),
        outputTokens: saturatedBudgetAdd(left.outputTokens, right.outputTokens),
        reasoningTokens: saturatedBudgetAdd(left.reasoningTokens, right.reasoningTokens),
        cacheReadTokens: saturatedBudgetAdd(left.cacheReadTokens, right.cacheReadTokens),
        cacheWriteTokens: saturatedBudgetAdd(left.cacheWriteTokens, right.cacheWriteTokens),
        costMicros: cost,
        hasUnknownCost: unknown,
        knownCostMicros: saturatedBudgetAdd(left.knownCostMicros, right.knownCostMicros)
    )
}

func fitsOptional(limit: ?Int64, observed: Int64): Bool {
    match (limit) {
        case None => true
        case Some(cap) => observed <= cap
    }
}

func usageFits(budget: ResourceBudget, usage: ExecutionUsage): Bool {
    fitsOptional(budget.maxWorkTurns, usage.workTurns) &&
        fitsOptional(budget.maxModelRequests, usage.modelRequests) &&
        fitsOptional(budget.maxToolCalls, usage.toolCalls) &&
        usage.activeTools <= budget.maxConcurrentTools &&
        fitsOptional(budget.maxInputTokens, usage.inputTokens) &&
        fitsOptional(budget.maxOutputTokens, usage.outputTokens) &&
        fitsOptional(budget.maxTotalTokens, usage.totalTokens) &&
        fitsOptional(budget.maxCostMicros, usage.knownCostMicros)
}

func childBudgetError<T>(code: String, message: String): Result<T> {
    Result.Err(AgentError(AgentErrorKind.InvalidInput, code, message))
}
