package agent_domain

import std.collection.*
import std.convert.*
import oros.json.*
import json_support.*

// Immutable restart data for a context-cut boundary. Possession never
// supplies a Thread owner, Source, cancellation token, executor, or permission
// to replay an Attempt. Uses typed ContextBoundaryState directly without
// duplicate mutable budget counter fields.
public class RunContextBoundary {
    public let continuation: RunContinuation
    public let state: ContextBoundaryState
    public let request: RunRequestSnapshot

    public init(continuation: RunContinuation) {
        if (continuation.toolBatch.isSome()) {
            throw IllegalArgumentException("context boundary cannot retain a tool batch cursor")
        }
        let boundary = match (continuation.contextBoundary()) {
            case Some(value) => value
            case None => throw IllegalArgumentException("continuation does not carry a context boundary")
        }
        let req = match (continuation.request) {
            case Some(value) => value
            case None => throw IllegalArgumentException("context boundary requires a frozen request snapshot")
        }
        this.continuation = continuation
        this.state = boundary
        this.request = req
    }
}

public func contextBoundaryUsage(value: AgentValue): ExecutionUsage {
    contextBoundaryShape(value, ["work_turns", "model_requests", "internal_model_calls",
        "tool_calls", "active_tools", "input_tokens", "output_tokens",
        "reasoning_tokens", "cache_read_tokens", "cache_write_tokens",
        "cost_micros", "has_unknown_cost", "known_cost_micros"])
    let costField = contextBoundaryField(value, "cost_micros")
    let costMicros: ?Int64 = if (costField.unifiedKind == ValueKind.Null) {
        None
    } else {
        Some(contextBoundaryInteger(value, "cost_micros"))
    }
    let unknownField = contextBoundaryField(value, "has_unknown_cost")
    if (unknownField.unifiedKind != ValueKind.Boolean) {
        throw IllegalArgumentException("context boundary has_unknown_cost must be boolean")
    }
    let knownCost = contextBoundaryInteger(value, "known_cost_micros")
    ExecutionUsage(
        workTurns: contextBoundaryInteger(value, "work_turns"),
        modelRequests: contextBoundaryInteger(value, "model_requests"),
        internalModelCalls: contextBoundaryInteger(value, "internal_model_calls"),
        toolCalls: contextBoundaryInteger(value, "tool_calls"),
        activeTools: contextBoundaryInteger(value, "active_tools"),
        inputTokens: contextBoundaryInteger(value, "input_tokens"),
        outputTokens: contextBoundaryInteger(value, "output_tokens"),
        reasoningTokens: contextBoundaryInteger(value, "reasoning_tokens"),
        cacheReadTokens: contextBoundaryInteger(value, "cache_read_tokens"),
        cacheWriteTokens: contextBoundaryInteger(value, "cache_write_tokens"),
        costMicros: costMicros,
        hasUnknownCost: unknownField.asBool(),
        knownCostMicros: knownCost
    )
}

public func contextBoundaryUsageValue(value: ExecutionUsage): AgentValue {
    objectValue([
        ValueField("work_turns", integerValue(value.workTurns)),
        ValueField("model_requests", integerValue(value.modelRequests)),
        ValueField("internal_model_calls", integerValue(value.internalModelCalls)),
        ValueField("tool_calls", integerValue(value.toolCalls)),
        ValueField("active_tools", integerValue(value.activeTools)),
        ValueField("input_tokens", integerValue(value.inputTokens)),
        ValueField("output_tokens", integerValue(value.outputTokens)),
        ValueField("reasoning_tokens", integerValue(value.reasoningTokens)),
        ValueField("cache_read_tokens", integerValue(value.cacheReadTokens)),
        ValueField("cache_write_tokens", integerValue(value.cacheWriteTokens)),
        ValueField("cost_micros", match (value.costMicros) {
            case Some(cost) => integerValue(cost)
            case None => nullValue()
        }),
        ValueField("has_unknown_cost", boolValue(value.hasUnknownCost)),
        ValueField("known_cost_micros", integerValue(value.knownCostMicros))
    ])
}

public func contextBoundaryField(value: AgentValue, name: String): AgentValue {
    match (value.field(name)) {
        case Some(field) => field
        case None => throw IllegalArgumentException("context boundary field missing: " + name)
    }
}

public func contextBoundaryText(value: AgentValue, name: String): String {
    let field = contextBoundaryField(value, name)
    if (field.unifiedKind != ValueKind.Text) {
        throw IllegalArgumentException("context boundary text invalid")
    }
    field.text
}

public func contextBoundaryInteger(value: AgentValue, name: String): Int64 {
    let field = contextBoundaryField(value, name)
    if (field.unifiedKind != ValueKind.Number) {
        throw IllegalArgumentException("context boundary integer invalid")
    }
    let result = Int64.parse(field.asNumberText())
    if (result < 0 || result.toString() != field.asNumberText()) {
        throw IllegalArgumentException("context boundary integer noncanonical")
    }
    result
}

public func contextBoundaryShape(value: AgentValue, names: Array<String>): Unit {
    if (value.unifiedKind != ValueKind.Object || value.fields.size != names.size) {
        throw IllegalArgumentException("context boundary object shape invalid")
    }
    let seen = HashSet<String>()
    for (field in value.fields) {
        if (!names.contains(field.name) || seen.contains(field.name)) {
            throw IllegalArgumentException("context boundary object field invalid")
        }
        seen.add(field.name)
    }
}
