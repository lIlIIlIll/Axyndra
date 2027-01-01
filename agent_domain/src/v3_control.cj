package agent_domain

import oros.json.*

import json_support.*

import std.collection.*
import std.deriving.*
import std.sync.*
import std.time.*
import process4cj as process

// Strong identifiers keep correlation keys from being accidentally exchanged
// across provider, runtime, tool, and persistence boundaries.
public class TraceId {
    public let value: String
    public init(value: String) {
        this.value = validatedIdentifier("trace", value)
    }
}

public class TurnId {
    public let value: String
    public init(value: String) {
        this.value = validatedIdentifier("turn", value)
    }
}

public class RequestId {
    public let value: String
    public init(value: String) {
        this.value = validatedIdentifier("request", value)
    }
}

public class ToolBatchId {
    public let value: String
    public init(value: String) {
        this.value = validatedIdentifier("tool batch", value)
    }
}

public class ToolCallId {
    public let value: String
    public init(value: String) {
        this.value = validatedIdentifier("tool call", value)
    }
}

func validatedIdentifier(kind: String, value: String): String {
    let normalized = value.trimAscii()
    if (normalized == "") {
        throw IllegalArgumentException(kind + " id must not be empty")
    }
    normalized
}

public struct RunBinding {
    public let threadId: ThreadId
    public let turnId: SemanticTurnId
    public let runId: RunId
    public let epoch: Int64

    public init(
        threadId: ThreadId,
        turnId: SemanticTurnId,
        runId: RunId,
        epoch: Int64
    ) {
        if (epoch < 1) {
            throw IllegalArgumentException("run binding epoch must be positive")
        }
        this.threadId = threadId
        this.turnId = turnId
        this.runId = runId
        this.epoch = epoch
    }

    public func matches(other: RunBinding): Bool {
        threadId.value == other.threadId.value &&
            turnId.value == other.turnId.value &&
            runId.value == other.runId.value &&
            epoch == other.epoch
    }
}

@Derive[Equatable]
public enum RunState {
    Created
    | Running
    | WaitingApproval
    | WaitingExternal
    | Suspended
    | Cancelling
    | Cancelled
    | Completed
    | Failed
    | RecoveryRequired
}

public func runStateName(state: RunState): String {
    match (state) {
        case RunState.Created => "created"
        case RunState.Running => "running"
        case RunState.WaitingApproval => "waiting_approval"
        case RunState.WaitingExternal => "waiting_external"
        case RunState.Suspended => "suspended"
        case RunState.Cancelling => "cancelling"
        case RunState.Cancelled => "cancelled"
        case RunState.Completed => "completed"
        case RunState.Failed => "failed"
        case RunState.RecoveryRequired => "recovery_required"
    }
}

public enum SuspensionReason {
    BudgetExceeded(BudgetViolation)
    | UserRequested(String)
}

public func suspensionReasonCode(reason: SuspensionReason): String {
    match (reason) {
        case SuspensionReason.BudgetExceeded(violation) => violation.code
        case SuspensionReason.UserRequested(_) => "run.suspended_by_user"
    }
}

// BudgetMode is the control-plane view of explicit budget admission, never a
// Run lifecycle state and never a hidden drain phase.
@Derive[Equatable]
public enum BudgetMode {
    Normal
    | Pressure
    | Exhausted
}

public func budgetModeName(mode: BudgetMode): String {
    match (mode) {
        case BudgetMode.Normal => "normal"
        case BudgetMode.Pressure => "pressure"
        case BudgetMode.Exhausted => "exhausted"
    }
}

public func isTerminalRunState(state: RunState): Bool {
    match (state) {
        case RunState.Cancelled | RunState.Completed |
             RunState.Failed | RunState.RecoveryRequired => true
        case _ => false
    }
}

public func isSettledOrSuspendedRunState(state: RunState): Bool {
    isTerminalRunState(state) || state == RunState.Suspended
}

public func runStateFromName(value: String): RunState {
    match (value) {
        case "created" => RunState.Created
        case "running" => RunState.Running
        case "waiting_approval" => RunState.WaitingApproval
        case "waiting_external" => RunState.WaitingExternal
        case "suspended" => RunState.Suspended
        case "cancelling" => RunState.Cancelling
        case "cancelled" => RunState.Cancelled
        case "completed" => RunState.Completed
        case "failed" => RunState.Failed
        case "recovery_required" => RunState.RecoveryRequired
        case _ => throw IllegalStateException("unknown durable Run state: " + value)
    }
}

public class EventMeta {
    public let sequence: Int64
    public let occurredAtMillis: Int64
    public let traceId: TraceId
    public let runId: RunId
    public let turnId: ?TurnId
    public let requestId: ?RequestId
    public let semanticRequestId: ?SemanticModelRequestId
    public let attemptId: ?ModelAttemptId
    public let toolBatchId: ?ToolBatchId
    public let toolCallId: ?ToolCallId
    public let operationId: ?OperationId

    public init(
        sequence: Int64,
        traceId: TraceId,
        runId: RunId,
        occurredAtMillis!: Int64 = 0,
        turnId!: ?TurnId = None,
        requestId!: ?RequestId = None,
        semanticRequestId!: ?SemanticModelRequestId = None,
        attemptId!: ?ModelAttemptId = None,
        toolBatchId!: ?ToolBatchId = None,
        toolCallId!: ?ToolCallId = None,
        operationId!: ?OperationId = None
    ) {
        if (sequence < 1) {
            throw IllegalArgumentException("event sequence must be positive")
        }
        if (occurredAtMillis < 0) {
            throw IllegalArgumentException("event timestamp must not be negative")
        }
        this.sequence = sequence
        this.occurredAtMillis = occurredAtMillis
        this.traceId = traceId
        this.runId = runId
        this.turnId = turnId
        this.requestId = requestId
        this.semanticRequestId = semanticRequestId
        this.attemptId = attemptId
        this.toolBatchId = toolBatchId
        this.toolCallId = toolCallId
        this.operationId = operationId
    }
}

@Derive[Equatable]
public enum ToolOutputChannel {
    Stdout | Stderr | Progress | Artifact | Summary
}

@Derive[Equatable]
public enum ModelRequestOutcome {
    Succeeded | Failed | Cancelled
}

// One record is emitted for every provider wire attempt, including retries
// and auxiliary model calls. Successful attempts carry their final usage;
// failed/cancelled attempts may carry usage observed before the provider
// failure. They must never invent usage or cost when the provider reported
// none.
public class ModelRequestAttempt {
    public let requestId: RequestId
    public let model: String
    public let attempt: Int64
    public let outcome: ModelRequestOutcome
    public let usage: ?ModelUsage
    public let errorCode: String

    public init(
        requestId: RequestId,
        model: String,
        attempt: Int64,
        outcome: ModelRequestOutcome,
        usage!: ?ModelUsage = None,
        errorCode!: String = ""
    ) {
        if (model.trimAscii() == "" || attempt < 1) {
            throw IllegalArgumentException(
                "model request attempt requires a model and positive attempt"
            )
        }
        match (outcome) {
            case ModelRequestOutcome.Succeeded =>
                if (usage.isNone() || errorCode != "") {
                    throw IllegalArgumentException(
                        "successful model request attempt requires usage and no error"
                    )
                }
            case ModelRequestOutcome.Failed | ModelRequestOutcome.Cancelled =>
                if (errorCode.trimAscii() == "") {
                    throw IllegalArgumentException(
                        "unsuccessful model request attempt requires an error"
                    )
                }
        }
        this.requestId = requestId
        this.model = model
        this.attempt = attempt
        this.outcome = outcome
        this.usage = usage
        this.errorCode = errorCode
    }
}

// Typed snapshot behind budget.pressure / budget.exhausted.
// One payload keeps the projection table small; the mode picks the stable
// event code. dimension/limit/used/remaining are provider-neutral facts.
public class BudgetSignalSnapshot {
    public let mode: BudgetMode
    public let dimension: BudgetDimension
    public let limit: Int64
    public let used: Int64
    public let remaining: Int64

    public init(
        mode: BudgetMode,
        dimension: BudgetDimension,
        limit: Int64,
        used: Int64,
        remaining: Int64
    ) {
        this.mode = mode
        this.dimension = dimension
        this.limit = limit
        this.used = used
        this.remaining = remaining
    }
}

// AgentEventPayload is the provider/UI/persistence-neutral event vocabulary.
// Extension is an explicit escape hatch for independently versioned features;
// core lifecycle state never needs to fall back to an untyped payload.
public enum AgentEventPayload {
    RunStarted
    | RunStateChanged(RunState, RunState, String)
    | AssistantStarted(RequestId)
    | TextDelta(String)
    | ReasoningDelta(String)
    | ModelUsageUpdated(ModelUsage)
    | ModelRequestAttemptCompleted(ModelRequestAttempt)
    | ToolStarted(ToolCallId, String, Int64)
    | ToolOutput(ToolCallId, ToolOutputChannel, String)
    | ToolCompleted(ToolCallId, Bool, Int64)
    | ApprovalRequested(OperationId, ToolCallId)
    | BudgetUpdated(ExecutionUsage)
    | BudgetSignal(BudgetSignalSnapshot)
    | ContextCompacted(Int64, Int64)
    | Diagnostic(AgentError)
    | Audit(String, AgentValue)
    | Transcript(AgentValue)
    | StructuredOutputCompleted(AgentValue)
    | TurnCompleted(TurnId)
    | RunCompleted
    | Extension(AgentEventKind, AgentValue)
}

public func eventKind(payload: AgentEventPayload): AgentEventKind {
    match (payload) {
        case AgentEventPayload.RunStarted => AgentEventKind.RunStarted
        case AgentEventPayload.RunStateChanged(_, _, _) => AgentEventKind.RunStateChanged
        case AgentEventPayload.AssistantStarted(_) |
             AgentEventPayload.TextDelta(_) |
             AgentEventPayload.ReasoningDelta(_) |
             AgentEventPayload.ModelUsageUpdated(_) |
             AgentEventPayload.ModelRequestAttemptCompleted(_) => AgentEventKind.Model
        case AgentEventPayload.ToolStarted(_, _, _) |
             AgentEventPayload.ToolOutput(_, _, _) |
             AgentEventPayload.ToolCompleted(_, _, _) => AgentEventKind.Tool
        case AgentEventPayload.ApprovalRequested(_, _) => AgentEventKind.Approval
        case AgentEventPayload.BudgetUpdated(_) |
             AgentEventPayload.BudgetSignal(_) => AgentEventKind.Budget
        case AgentEventPayload.ContextCompacted(_, _) |
             AgentEventPayload.Diagnostic(_) => AgentEventKind.Diagnostic
        case AgentEventPayload.Audit(_, _) => AgentEventKind.Audit
        case AgentEventPayload.Transcript(_) |
             AgentEventPayload.TurnCompleted(_) => AgentEventKind.Transcript
        case AgentEventPayload.StructuredOutputCompleted(_) => AgentEventKind.Model
        case AgentEventPayload.RunCompleted => AgentEventKind.Completed
        case AgentEventPayload.Extension(kind, _) => kind
    }
}

public func eventDetail(payload: AgentEventPayload): AgentValue {
    let detail = match (payload) {
        case AgentEventPayload.RunStarted => objectValue([])
        case AgentEventPayload.RunStateChanged(from, to, reason) => objectValue([
            ValueField("from", textValue(runStateName(from))),
            ValueField("to", textValue(runStateName(to))),
            ValueField("reason", textValue(reason))
        ])
        case AgentEventPayload.AssistantStarted(requestId) => objectValue([
            ValueField("request_id", textValue(requestId.value))
        ])
        case AgentEventPayload.TextDelta(delta) => objectValue([
            ValueField("text", textValue(delta))
        ])
        case AgentEventPayload.ReasoningDelta(delta) => objectValue([
            ValueField("reasoning", textValue(delta))
        ])
        case AgentEventPayload.ModelUsageUpdated(usage) => usageValue(usage)
        case AgentEventPayload.ModelRequestAttemptCompleted(attempt) => objectValue([
            ValueField("request_id", textValue(attempt.requestId.value)),
            ValueField("model", textValue(attempt.model)),
            ValueField("attempt", integerValue(attempt.attempt)),
            ValueField(
                "outcome",
                textValue(modelRequestOutcomeName(attempt.outcome))
            ),
            ValueField("usage", match (attempt.usage) {
                case Some(value) => usageValue(value)
                case None => nullValue()
            }),
            ValueField("error_code", textValue(attempt.errorCode))
        ])
        case AgentEventPayload.ToolStarted(callId, name, callIndex) => objectValue([
            ValueField("call_id", textValue(callId.value)),
            ValueField("name", textValue(name)),
            ValueField("call_index", integerValue(callIndex))
        ])
        case AgentEventPayload.ToolOutput(callId, channel, delta) => objectValue([
            ValueField("call_id", textValue(callId.value)),
            ValueField("channel", textValue(toolOutputChannelName(channel))),
            ValueField("delta", textValue(delta))
        ])
        case AgentEventPayload.ToolCompleted(callId, succeeded, callIndex) => objectValue([
            ValueField("call_id", textValue(callId.value)),
            ValueField("succeeded", boolValue(succeeded)),
            ValueField("call_index", integerValue(callIndex))
        ])
        case AgentEventPayload.ApprovalRequested(operationId, callId) => objectValue([
            ValueField("operation_id", textValue(operationId.value)),
            ValueField("call_id", textValue(callId.value))
        ])
        case AgentEventPayload.BudgetUpdated(usage) => executionUsageValue(usage)
        case AgentEventPayload.BudgetSignal(signal) => objectValue([
            ValueField("mode", textValue(budgetModeName(signal.mode))),
            ValueField("dimension", textValue(budgetDimensionName(signal.dimension))),
            ValueField("limit", integerValue(signal.limit)),
            ValueField("used", integerValue(signal.used)),
            ValueField("remaining", integerValue(signal.remaining))
        ])
        case AgentEventPayload.ContextCompacted(beforeTokens, afterTokens) => objectValue([
            ValueField("before_tokens", integerValue(beforeTokens)),
            ValueField("after_tokens", integerValue(afterTokens))
        ])
        case AgentEventPayload.Diagnostic(error) => eventErrorValue(error)
        case AgentEventPayload.Audit(action, detail) => objectValue([
            ValueField("action", textValue(action)),
            ValueField("detail", detail)
        ])
        case AgentEventPayload.Transcript(detail) => detail
        case AgentEventPayload.StructuredOutputCompleted(value) => objectValue([
            ValueField("value", value)
        ])
        case AgentEventPayload.TurnCompleted(turnId) => objectValue([
            ValueField("turn_id", textValue(turnId.value))
        ])
        case AgentEventPayload.RunCompleted => objectValue([])
        case AgentEventPayload.Extension(_, detail) => detail
    }
    match (typedEventCode(payload)) {
        case Some(code) =>
            // Diagnostic and independently versioned semantic payloads may
            // already expose a more specific code. JSON objects are canonical
            // and cannot contain duplicate keys, so preserve that code.
            for (field in detail.fields where field.name == "code") {
                return detail
            }
            let fields = ArrayList<ValueField>()
            fields.add(ValueField("code", textValue(code)))
            fields.add(all: detail.fields)
            objectValue(fields.toArray())
        case None => detail
    }
}

// `code` is part of the stable App Protocol envelope, not provider state.
// Keeping it here gives JSON, ACP, SDK and TUI projections one vocabulary.
// Extension producers already version and encode their own code.
func typedEventCode(payload: AgentEventPayload): ?String {
    match (payload) {
        case AgentEventPayload.RunStarted => Some("run.started")
        case AgentEventPayload.RunStateChanged(_, _, _) => Some("run.state_changed")
        case AgentEventPayload.AssistantStarted(_) => Some("model.started")
        case AgentEventPayload.TextDelta(_) => Some("model.text_delta")
        case AgentEventPayload.ReasoningDelta(_) => Some("model.reasoning_delta")
        case AgentEventPayload.ModelUsageUpdated(_) => Some("model.usage")
        case AgentEventPayload.ModelRequestAttemptCompleted(_) =>
            Some("model.request_attempt_completed")
        case AgentEventPayload.ToolStarted(_, _, _) => Some("tool.execution_started")
        case AgentEventPayload.ToolOutput(_, _, _) => Some("tool.output_delta")
        case AgentEventPayload.ToolCompleted(_, _, _) => Some("tool.execution_completed")
        case AgentEventPayload.ApprovalRequested(_, _) => Some("approval.requested")
        case AgentEventPayload.BudgetUpdated(_) => Some("budget.updated")
        case AgentEventPayload.BudgetSignal(signal) =>
            Some("budget." + budgetModeName(signal.mode))
        case AgentEventPayload.ContextCompacted(_, _) => Some("context.compacted")
        case AgentEventPayload.Diagnostic(_) => Some("diagnostic")
        case AgentEventPayload.Audit(_, _) => Some("audit")
        case AgentEventPayload.Transcript(_) => Some("transcript.item")
        case AgentEventPayload.StructuredOutputCompleted(_) =>
            Some("model.structured_output_completed")
        case AgentEventPayload.TurnCompleted(_) => Some("turn.completed")
        case AgentEventPayload.RunCompleted => Some("run.completed")
        case AgentEventPayload.Extension(_, _) => None
    }
}

// Project a typed event into the stable command/event protocol vocabulary.
// Typed domain payloads deliberately do not carry transport field names, but
// every external event consumer still needs the same non-empty `code`.
public func eventProtocolDetail(event: AgentEvent): AgentValue {
    for (field in event.detail.fields where field.name == "code") {
        return event.detail
    }
    let code = match (event.payload) {
        case AgentEventPayload.RunStarted => "run.started"
        case AgentEventPayload.RunStateChanged(_, _, _) => "run.state_changed"
        case AgentEventPayload.AssistantStarted(_) => "model.started"
        case AgentEventPayload.TextDelta(_) => "model.text_delta"
        case AgentEventPayload.ReasoningDelta(_) => "model.reasoning_delta"
        case AgentEventPayload.ModelUsageUpdated(_) => "model.usage"
        case AgentEventPayload.ModelRequestAttemptCompleted(_) =>
            "model.request_attempt_completed"
        case AgentEventPayload.ToolStarted(_, _, _) => "tool.execution_started"
        case AgentEventPayload.ToolOutput(_, _, _) => "tool.output_delta"
        case AgentEventPayload.ToolCompleted(_, _, _) => "tool.execution_completed"
        case AgentEventPayload.ApprovalRequested(_, _) => "approval.requested"
        case AgentEventPayload.BudgetUpdated(_) => "budget.updated"
        case AgentEventPayload.BudgetSignal(signal) =>
            "budget." + budgetModeName(signal.mode)
        case AgentEventPayload.ContextCompacted(_, _) => "context.compacted"
        case AgentEventPayload.Diagnostic(_) => "diagnostic"
        case AgentEventPayload.Audit(_, _) => "audit"
        case AgentEventPayload.Transcript(_) => "transcript.item"
        case AgentEventPayload.StructuredOutputCompleted(_) =>
            "model.structured_output_completed"
        case AgentEventPayload.TurnCompleted(_) => "turn.completed"
        case AgentEventPayload.RunCompleted => "run.completed"
        case AgentEventPayload.Extension(_, _) => return event.detail
    }
    let fields = ArrayList<ValueField>()
    fields.add(ValueField("code", textValue(code)))
    fields.add(all: event.detail.fields)
    objectValue(fields.toArray())
}

func usageValue(usage: ModelUsage): AgentValue {
    let fields = ArrayList<ValueField>()
    fields.add(ValueField("input_tokens", integerValue(usage.inputTokens)))
    fields.add(ValueField("output_tokens", integerValue(usage.outputTokens)))
    fields.add(ValueField("reasoning_tokens", integerValue(usage.reasoningTokens)))
    fields.add(ValueField("cache_read_tokens", integerValue(usage.cacheReadTokens)))
    fields.add(ValueField("cache_write_tokens", integerValue(usage.cacheWriteTokens)))
    fields.add(ValueField("cost_micros", match (usage.costMicros) {
        case Some(value) => integerValue(value)
        case None => nullValue()
    }))
    fields.add(ValueField("source", textValue(modelUsageSourceName(usage.source))))
    fields.add(ValueField("evidence", match (usage.evidence) {
        case Some(value) => objectValue([
            ValueField("protocol", textValue(value.protocol)),
            ValueField("event_kind", textValue(value.eventKind)),
            ValueField("provider_response_id", textValue(value.providerResponseId))
        ])
        case None => nullValue()
    }))
    objectValue(fields.toArray())
}

public func modelRequestOutcomeName(outcome: ModelRequestOutcome): String {
    match (outcome) {
        case ModelRequestOutcome.Succeeded => "succeeded"
        case ModelRequestOutcome.Failed => "failed"
        case ModelRequestOutcome.Cancelled => "cancelled"
    }
}

func eventErrorValue(error: AgentError): AgentValue {
    let fields = ArrayList<AgentValue>()
    for (field in error.fields) {
        fields.add(objectValue([
            ValueField("name", textValue(field.name)),
            ValueField("value", textValue(field.value))
        ]))
    }
    objectValue([
        ValueField("kind", textValue(eventErrorKindName(error.kind))),
        ValueField("code", textValue(error.code)),
        ValueField("message", textValue(error.message)),
        ValueField("retryable", boolValue(error.retryable)),
        ValueField("fallback_allowed", boolValue(error.fallbackAllowed)),
        ValueField("fields", listValue(fields.toArray()))
    ])
}

func eventErrorKindName(kind: AgentErrorKind): String {
    match (kind) {
        case AgentErrorKind.Configuration => "configuration"
        case AgentErrorKind.Authentication => "authentication"
        case AgentErrorKind.PermissionDenied => "permission_denied"
        case AgentErrorKind.InvalidInput => "invalid_input"
        case AgentErrorKind.RateLimited => "rate_limited"
        case AgentErrorKind.Timeout => "timeout"
        case AgentErrorKind.Transport => "transport"
        case AgentErrorKind.Provider => "provider"
        case AgentErrorKind.Protocol => "protocol"
        case AgentErrorKind.Cancelled => "cancelled"
        case AgentErrorKind.BudgetExceeded => "budget_exceeded"
        case AgentErrorKind.Conflict => "conflict"
        case AgentErrorKind.RecoveryRequired => "recovery_required"
        case AgentErrorKind.Internal => "internal"
    }
}

func executionUsageValue(usage: ExecutionUsage): AgentValue {
    objectValue([
        ValueField("work_turns", integerValue(usage.workTurns)),
        ValueField("model_requests", integerValue(usage.modelRequests)),
        ValueField("internal_model_calls", integerValue(usage.internalModelCalls)),
        ValueField("tool_calls", integerValue(usage.toolCalls)),
        ValueField("active_tools", integerValue(usage.activeTools)),
        ValueField("input_tokens", integerValue(usage.inputTokens)),
        ValueField("output_tokens", integerValue(usage.outputTokens)),
        ValueField("reasoning_tokens", integerValue(usage.reasoningTokens)),
        ValueField("cache_read_tokens", integerValue(usage.cacheReadTokens)),
        ValueField("cache_write_tokens", integerValue(usage.cacheWriteTokens)),
        ValueField("cost_micros", match (usage.costMicros) {
            case Some(value) => integerValue(value)
            case None => nullValue()
        }),
        ValueField("has_unknown_cost", boolValue(usage.hasUnknownCost)),
        ValueField("known_cost_micros", integerValue(usage.knownCostMicros))
    ])
}

func toolOutputChannelName(channel: ToolOutputChannel): String {
    match (channel) {
        case ToolOutputChannel.Stdout => "stdout"
        case ToolOutputChannel.Stderr => "stderr"
        case ToolOutputChannel.Progress => "progress"
        case ToolOutputChannel.Artifact => "artifact"
        case ToolOutputChannel.Summary => "summary"
    }
}

@Derive[Equatable]
public enum CancellationReasonKind {
    User | Deadline | Budget | Parent | Shutdown | Failure
}

public class CancellationReason {
    public let kind: CancellationReasonKind
    public let code: String
    public let message: String
    public let cancelledAtMillis: Int64

    public init(
        kind: CancellationReasonKind,
        code: String,
        message: String,
        cancelledAtMillis!: Int64 = 0
    ) {
        if (code.trimAscii() == "" || message.trimAscii() == "") {
            throw IllegalArgumentException("cancellation code and message must not be empty")
        }
        if (cancelledAtMillis < 0) {
            throw IllegalArgumentException("cancellation timestamp must not be negative")
        }
        this.kind = kind
        this.code = code
        this.message = message
        this.cancelledAtMillis = cancelledAtMillis
    }
}

public type CancellationCallback = (CancellationReason) -> Unit

public class CancellationRegistration {
    private let inner: process.CancellationRegistration
    init(inner: process.CancellationRegistration) { this.inner = inner }
    public func dispose(): Unit { inner.dispose() }
    public func callbacksReturned159(): Bool { inner.callbacksReturned159() }
}

public class CancellationToken {
    private let inner: process.CancellationToken
    init(inner: process.CancellationToken) { this.inner = inner }

    public prop deadlineMillis: Int64 {
        get() { inner.deadlineMillis }
    }

    public func isCancelled(nowMillis!: Int64 = agentUtcMillis()): Bool {
        inner.isCancelled(nowMillis: nowMillis)
    }

    public func reason(nowMillis!: Int64 = agentUtcMillis()): ?CancellationReason {
        match (inner.cause(nowMillis: nowMillis)) {
            case Some(value) => Some(agentCancellationReason(value))
            case None => None
        }
    }

    public func check(nowMillis!: Int64 = agentUtcMillis()): Result<Unit> {
        match (reason(nowMillis: nowMillis)) {
            case Some(value) => Result.Err(AgentError(
                AgentErrorKind.Cancelled,
                value.code,
                value.message,
                fields: [
                    ErrorField("reason_kind", cancellationReasonKindName(value.kind)),
                    ErrorField("cancelled_at_millis", value.cancelledAtMillis.toString())
                ]
            ))
            case None => Result.Ok(())
        }
    }

    public func onCancel(
        callback: CancellationCallback,
        nowMillis!: Int64 = agentUtcMillis()
    ): CancellationRegistration {
        CancellationRegistration(inner.onCancel(
            { cause => invokeCancellationCallback(callback, agentCancellationReason(cause)) },
            nowMillis: nowMillis
        ))
    }

    public func onCancelReturning159(callback: CancellationCallback,
        nowMillis!: Int64 = agentUtcMillis()): CancellationRegistration {
        CancellationRegistration(inner.onCancelReturning159(
            { cause => invokeCancellationCallback(callback, agentCancellationReason(cause)) },
            nowMillis: nowMillis))
    }

    func primitive(): process.CancellationToken { inner }
}

public class CancellationSource {
    private let inner: process.CancellationSource
    public let token: CancellationToken

    public init(
        parent!: ?CancellationToken = None,
        deadlineMillis!: Int64 = 0
    ) {
        inner = process.CancellationSource(
            parent: match (parent) {
                case Some(value) => Some(value.primitive())
                case None => None
            },
            deadlineMillis: deadlineMillis
        )
        token = CancellationToken(inner.token)
    }

    public func child(deadlineMillis!: Int64 = 0): CancellationSource {
        CancellationSource(parent: Some(token), deadlineMillis: deadlineMillis)
    }

    public func cancel(reason!: ?CancellationReason = None): Bool {
        let resolved = match (reason) {
            case Some(value) => value
            case None => CancellationReason(
                CancellationReasonKind.User,
                "run.cancelled",
                "execution was cancelled",
                cancelledAtMillis: agentUtcMillis()
            )
        }
        inner.cancel(cause: Some(processCancellationCause(resolved)))
    }

    public func close(): Unit { inner.close() }
}

func invokeCancellationCallback(
    callback: CancellationCallback,
    reason: CancellationReason
): Unit {
    try {
        callback(reason)
    } catch (_: Exception) {
        // Cancellation must remain observable even when one observer fails.
    }
}

func processCancellationCause(reason: CancellationReason): process.CancellationCause {
    process.CancellationCause(
        match (reason.kind) {
            case CancellationReasonKind.User => process.CancellationKind.Explicit
            case CancellationReasonKind.Deadline => process.CancellationKind.Deadline
            case CancellationReasonKind.Budget => process.CancellationKind.Budget
            case CancellationReasonKind.Parent => process.CancellationKind.Parent
            case CancellationReasonKind.Shutdown => process.CancellationKind.Shutdown
            case CancellationReasonKind.Failure => process.CancellationKind.Failure
        },
        reason.code,
        reason.message,
        occurredAtMillis: reason.cancelledAtMillis
    )
}

func agentCancellationReason(cause: process.CancellationCause): CancellationReason {
    CancellationReason(
        match (cause.kind) {
            case process.CancellationKind.Explicit => CancellationReasonKind.User
            case process.CancellationKind.Deadline => CancellationReasonKind.Deadline
            case process.CancellationKind.Budget => CancellationReasonKind.Budget
            case process.CancellationKind.Parent => CancellationReasonKind.Parent
            case process.CancellationKind.Shutdown => CancellationReasonKind.Shutdown
            case process.CancellationKind.Failure => CancellationReasonKind.Failure
            case process.CancellationKind.TransportDisconnect => CancellationReasonKind.Failure
            case process.CancellationKind.ProcessExit => CancellationReasonKind.Failure
            case process.CancellationKind.Remote => CancellationReasonKind.Failure
        },
        if (let process.CancellationKind.Deadline <- cause.kind) {
            "run.deadline_exceeded"
        } else if (let process.CancellationKind.Parent <- cause.kind) {
            "run.parent_cancelled"
        } else {
            cause.code
        },
        cause.message,
        cancelledAtMillis: cause.occurredAtMillis
    )
}

func cancellationReasonKindName(kind: CancellationReasonKind): String {
    match (kind) {
        case CancellationReasonKind.User => "user"
        case CancellationReasonKind.Deadline => "deadline"
        case CancellationReasonKind.Budget => "budget"
        case CancellationReasonKind.Parent => "parent"
        case CancellationReasonKind.Shutdown => "shutdown"
        case CancellationReasonKind.Failure => "failure"
    }
}

public func agentUtcMillis(): Int64 {
    DateTime.nowUTC().toUnixTimeStamp().toMilliseconds()
}

public struct RecentModelStats {
    public let lastInputTokens: Int64
    public let lastOutputTokens: Int64
    public let lastRequestDurationMillis: Int64

    public init(
        lastInputTokens!: Int64 = 0,
        lastOutputTokens!: Int64 = 0,
        lastRequestDurationMillis!: Int64 = 0
    ) {
        if (lastInputTokens < 0 || lastOutputTokens < 0 || lastRequestDurationMillis < 0) {
            throw IllegalArgumentException("recent model stats must not be negative")
        }
        this.lastInputTokens = lastInputTokens
        this.lastOutputTokens = lastOutputTokens
        this.lastRequestDurationMillis = lastRequestDurationMillis
    }
}

public struct RemainingCumulativeBudget {
    public let inputTokens: ?Int64
    public let outputTokens: ?Int64
    public let totalTokens: ?Int64
    public let costMicros: ?Int64

    public init(
        inputTokens!: ?Int64 = None,
        outputTokens!: ?Int64 = None,
        totalTokens!: ?Int64 = None,
        costMicros!: ?Int64 = None
    ) {
        if (isNegativeOptionalLimit(inputTokens) || isNegativeOptionalLimit(outputTokens) ||
            isNegativeOptionalLimit(totalTokens) || isNegativeOptionalLimit(costMicros)) {
            throw IllegalArgumentException("remaining cumulative budget must not be negative")
        }
        this.inputTokens = inputTokens
        this.outputTokens = outputTokens
        this.totalTokens = totalTokens
        this.costMicros = costMicros
    }
}

public struct ChildBudgetReservation {
    public let inputTokens: ?Int64
    public let outputTokens: ?Int64
    public let totalTokens: ?Int64
    public let costMicros: ?Int64

    public init(
        inputTokens!: ?Int64 = None,
        outputTokens!: ?Int64 = None,
        totalTokens!: ?Int64 = None,
        costMicros!: ?Int64 = None
    ) {
        if (isNegativeOptionalLimit(inputTokens) || isNegativeOptionalLimit(outputTokens) ||
            isNegativeOptionalLimit(totalTokens) || isNegativeOptionalLimit(costMicros)) {
            throw IllegalArgumentException("child budget reservation must not be negative")
        }
        this.inputTokens = inputTokens
        this.outputTokens = outputTokens
        this.totalTokens = totalTokens
        this.costMicros = costMicros
    }
}

class LedgerChildReservation {
    let id: String
    let reservation: ChildBudgetReservation

    init(id: String, reservation: ChildBudgetReservation) {
        this.id = id
        this.reservation = reservation
    }
}

public class RecordedModelUsageEntry {
    public let key: String
    public let usage: ModelUsage

    public init(key: String, usage: ModelUsage) {
        this.key = key
        this.usage = usage
    }
}

private let MAX_LEDGER_DEDUP_WINDOW: Int64 = 256

// Single authoritative live resource ledger for one Run.
// Owns effective ResourceBudget, atomic admission/reservation, irreversible
// accounting, bounded idempotency deduplication, and immutable ExecutionUsage
// snapshots. Never mutates RunState, Thread state, or SQLite transactions.
public class ResourceLedger {
    private let usageLock = Mutex()
    private var effectiveBudget: ResourceBudget
    private let childReservations = ArrayList<LedgerChildReservation>()
    private let recordedUsageKeys = ArrayList<RecordedModelUsageEntry>()
    private var usedWorkTurns: Int64 = 0
    private var usedModelRequests: Int64 = 0
    private var usedInternalModelCalls: Int64 = 0
    private var usedToolCalls: Int64 = 0
    private var activeTools: Int64 = 0
    private var usedInputTokens: Int64 = 0
    private var usedOutputTokens: Int64 = 0
    private var usedReasoningTokens: Int64 = 0
    private var usedCacheReadTokens: Int64 = 0
    private var usedCacheWriteTokens: Int64 = 0
    private var knownCostMicros: Int64 = 0
    private var hasPricedSample: Bool = false
    private var hasUnknownCost: Bool = false
    private var unknownCostSampleCount: Int64 = 0
    private var unknownCostFromNonKeyedSource: Bool = false
    private var recentModelStats: RecentModelStats = RecentModelStats()
    private var reservedChildInputTokens: Int64 = 0
    private var reservedChildOutputTokens: Int64 = 0
    private var reservedChildTotalTokens: Int64 = 0
    private var reservedChildCostMicros: Int64 = 0
    private var settledChildInputTokens: Int64 = 0
    private var settledChildOutputTokens: Int64 = 0
    private var settledChildReasoningTokens: Int64 = 0
    private var settledChildCacheReadTokens: Int64 = 0
    private var settledChildCacheWriteTokens: Int64 = 0
    private var settledChildKnownCostMicros: Int64 = 0
    private var settledChildHasUnknownCost: Bool = false
    private var settledChildHasPricedSample: Bool = false

    public init(budget!: ResourceBudget = ResourceBudget()) {
        this.effectiveBudget = budget
    }

    public func budget(): ResourceBudget {
        usageLock.lock()
        try { effectiveBudget } finally { usageLock.unlock() }
    }

    // Explicit budget expansion never resets already accumulated usage.
    public func expandBudget(next: ResourceBudget): Result<ResourceBudget> {
        usageLock.lock()
        try {
            effectiveBudget = next
            Result.Ok(effectiveBudget)
        } finally {
            usageLock.unlock()
        }
    }

    public func snapshot(): ExecutionUsage {
        usageLock.lock()
        try { usageLocked() } finally { usageLock.unlock() }
    }

    public func recentStats(): RecentModelStats {
        usageLock.lock()
        try { recentModelStats } finally { usageLock.unlock() }
    }

    public func recordedUsageSnapshot(): Array<RecordedModelUsageEntry> {
        usageLock.lock()
        try { recordedUsageKeys.toArray() } finally { usageLock.unlock() }
    }

    public func mode(nowMillis!: Int64 = agentUtcMillis()): BudgetMode {
        usageLock.lock()
        try {
            if (exhaustedViolationLocked(nowMillis).isSome()) {
                return BudgetMode.Exhausted
            }
            if (pressureSignalLocked().isSome()) {
                return BudgetMode.Pressure
            }
            BudgetMode.Normal
        } finally {
            usageLock.unlock()
        }
    }

    // Only returns a pressure signal when an explicit Run-total work budget
    // is configured. Unbounded interactive runs never inject turn pressure.
    public func budgetPressure(): ?BudgetSignalSnapshot {
        usageLock.lock()
        try { pressureSignalLocked() } finally { usageLock.unlock() }
    }

    public func exhaustedViolation(
        nowMillis!: Int64 = agentUtcMillis()
    ): ?BudgetViolation {
        usageLock.lock()
        try { exhaustedViolationLocked(nowMillis) } finally { usageLock.unlock() }
    }

    public func remainingCumulativeBudget(): RemainingCumulativeBudget {
        usageLock.lock()
        try {
            RemainingCumulativeBudget(
                inputTokens: remainingOptionalLimit(
                    effectiveBudget.maxInputTokens, usedInputTokens, reservedChildInputTokens
                ),
                outputTokens: remainingOptionalLimit(
                    effectiveBudget.maxOutputTokens, usedOutputTokens, reservedChildOutputTokens
                ),
                totalTokens: remainingOptionalLimit(
                    effectiveBudget.maxTotalTokens,
                    saturatedBudgetAdd(usedInputTokens, usedOutputTokens),
                    reservedChildTotalTokens
                ),
                costMicros: remainingOptionalLimit(
                    effectiveBudget.maxCostMicros, knownCostMicros, reservedChildCostMicros
                )
            )
        } finally {
            usageLock.unlock()
        }
    }

    public func reserveChildBudget(
        id: String,
        reserved: ChildBudgetReservation,
        nowMillis!: Int64 = agentUtcMillis()
    ): Result<ExecutionUsage> {
        let normalizedId = id.trimAscii()
        if (normalizedId == "") {
            return Result.Err(AgentError(
                AgentErrorKind.InvalidInput,
                "child.budget_id_empty",
                "child budget id must not be empty"
            ))
        }
        usageLock.lock()
        try {
            match (deadlineViolationLocked(nowMillis)) {
                case Some(violation) => return resourceBudgetFailure(violation)
                case None => ()
            }
            for (item in childReservations where item.id == normalizedId) {
                return Result.Err(AgentError(
                    AgentErrorKind.Conflict,
                    "child.duplicate_budget_id",
                    "child budget id is already reserved"
                ))
            }
            if (effectiveBudget.maxInputTokens.isSome() && reserved.inputTokens.isNone()) {
                return childParentBudgetFailure(
                    BudgetDimension.InputTokens, effectiveBudget.maxInputTokens.getOrThrow(), Int64.Max
                )
            }
            if (effectiveBudget.maxOutputTokens.isSome() && reserved.outputTokens.isNone()) {
                return childParentBudgetFailure(
                    BudgetDimension.OutputTokens, effectiveBudget.maxOutputTokens.getOrThrow(), Int64.Max
                )
            }
            if (effectiveBudget.maxTotalTokens.isSome() && reserved.totalTokens.isNone()) {
                return childParentBudgetFailure(
                    BudgetDimension.TotalTokens, effectiveBudget.maxTotalTokens.getOrThrow(), Int64.Max
                )
            }
            if (effectiveBudget.maxCostMicros.isSome() && reserved.costMicros.isNone()) {
                return childParentBudgetFailure(
                    BudgetDimension.Cost, effectiveBudget.maxCostMicros.getOrThrow(), Int64.Max
                )
            }
            let addInput = reserved.inputTokens ?? 0
            let addOutput = reserved.outputTokens ?? 0
            let addTotal = reserved.totalTokens ?? 0
            let addCost = reserved.costMicros ?? 0
            let nextInput = saturatedBudgetAdd(
                saturatedBudgetAdd(usedInputTokens, reservedChildInputTokens), addInput
            )
            let nextOutput = saturatedBudgetAdd(
                saturatedBudgetAdd(usedOutputTokens, reservedChildOutputTokens), addOutput
            )
            let nextTotal = saturatedBudgetAdd(
                saturatedBudgetAdd(
                    saturatedBudgetAdd(usedInputTokens, usedOutputTokens),
                    reservedChildTotalTokens
                ),
                addTotal
            )
            let nextCost = saturatedBudgetAdd(
                saturatedBudgetAdd(knownCostMicros, reservedChildCostMicros), addCost
            )
            if (let Some(limit) <- effectiveBudget.maxInputTokens) {
                if (nextInput > limit) {
                    return childParentBudgetFailure(BudgetDimension.InputTokens, limit, nextInput)
                }
            }
            if (let Some(limit) <- effectiveBudget.maxOutputTokens) {
                if (nextOutput > limit) {
                    return childParentBudgetFailure(BudgetDimension.OutputTokens, limit, nextOutput)
                }
            }
            if (let Some(limit) <- effectiveBudget.maxTotalTokens) {
                if (nextTotal > limit) {
                    return childParentBudgetFailure(BudgetDimension.TotalTokens, limit, nextTotal)
                }
            }
            if (let Some(limit) <- effectiveBudget.maxCostMicros) {
                if (nextCost > limit) {
                    return childParentBudgetFailure(BudgetDimension.Cost, limit, nextCost)
                }
            }
            childReservations.add(LedgerChildReservation(normalizedId, reserved))
            reservedChildInputTokens = saturatedBudgetAdd(reservedChildInputTokens, addInput)
            reservedChildOutputTokens = saturatedBudgetAdd(reservedChildOutputTokens, addOutput)
            reservedChildTotalTokens = saturatedBudgetAdd(reservedChildTotalTokens, addTotal)
            reservedChildCostMicros = saturatedBudgetAdd(reservedChildCostMicros, addCost)
            Result.Ok(usageLocked())
        } finally {
            usageLock.unlock()
        }
    }

    public func settleChildBudget(
        id: String,
        actual: ExecutionUsage
    ): Result<ExecutionUsage> {
        let normalizedId = id.trimAscii()
        usageLock.lock()
        try {
            var index: Int64 = -1
            for (candidate in 0..childReservations.size where
                childReservations[candidate].id == normalizedId) {
                index = candidate
                break
            }
            if (index < 0) {
                return Result.Err(AgentError(
                    AgentErrorKind.Conflict,
                    "child.budget_reservation_missing",
                    "child budget reservation is missing"
                ))
            }
            let reservation = childReservations[index].reservation
            childReservations.remove(at: index)
            reservedChildInputTokens = 0
            reservedChildOutputTokens = 0
            reservedChildTotalTokens = 0
            reservedChildCostMicros = 0
            for (remaining in childReservations) {
                reservedChildInputTokens = saturatedBudgetAdd(
                    reservedChildInputTokens, remaining.reservation.inputTokens ?? 0
                )
                reservedChildOutputTokens = saturatedBudgetAdd(
                    reservedChildOutputTokens, remaining.reservation.outputTokens ?? 0
                )
                reservedChildTotalTokens = saturatedBudgetAdd(
                    reservedChildTotalTokens, remaining.reservation.totalTokens ?? 0
                )
                reservedChildCostMicros = saturatedBudgetAdd(
                    reservedChildCostMicros, remaining.reservation.costMicros ?? 0
                )
            }
            usedInputTokens = saturatedBudgetAdd(usedInputTokens, actual.inputTokens)
            usedOutputTokens = saturatedBudgetAdd(usedOutputTokens, actual.outputTokens)
            usedReasoningTokens = saturatedBudgetAdd(usedReasoningTokens, actual.reasoningTokens)
            usedCacheReadTokens = saturatedBudgetAdd(usedCacheReadTokens, actual.cacheReadTokens)
            usedCacheWriteTokens = saturatedBudgetAdd(usedCacheWriteTokens, actual.cacheWriteTokens)
            settledChildInputTokens = saturatedBudgetAdd(settledChildInputTokens, actual.inputTokens)
            settledChildOutputTokens = saturatedBudgetAdd(settledChildOutputTokens, actual.outputTokens)
            settledChildReasoningTokens = saturatedBudgetAdd(settledChildReasoningTokens, actual.reasoningTokens)
            settledChildCacheReadTokens = saturatedBudgetAdd(settledChildCacheReadTokens, actual.cacheReadTokens)
            settledChildCacheWriteTokens = saturatedBudgetAdd(settledChildCacheWriteTokens, actual.cacheWriteTokens)
            if (actual.hasUnknownCost) {
                hasUnknownCost = true
                unknownCostFromNonKeyedSource = true
                settledChildHasUnknownCost = true
            }
            if (actual.knownCostMicros > 0 || actual.costMicros.isSome()) {
                hasPricedSample = true
                knownCostMicros = saturatedBudgetAdd(knownCostMicros, actual.knownCostMicros)
                settledChildHasPricedSample = true
                settledChildKnownCostMicros = saturatedBudgetAdd(settledChildKnownCostMicros, actual.knownCostMicros)
            }
            let actualCost = actual.knownCostMicros
            let exceedsReservation =
                (match (reservation.inputTokens) { case Some(cap) => actual.inputTokens > cap; case None => false }) ||
                (match (reservation.outputTokens) { case Some(cap) => actual.outputTokens > cap; case None => false }) ||
                (match (reservation.totalTokens) { case Some(cap) => actual.totalTokens > cap; case None => false }) ||
                (match (reservation.costMicros) { case Some(cap) => actualCost > cap; case None => false })
            let totalUsed = saturatedBudgetAdd(usedInputTokens, usedOutputTokens)
            let exceedsParent =
                (match (effectiveBudget.maxInputTokens) { case Some(cap) => usedInputTokens > cap; case None => false }) ||
                (match (effectiveBudget.maxOutputTokens) { case Some(cap) => usedOutputTokens > cap; case None => false }) ||
                (match (effectiveBudget.maxTotalTokens) { case Some(cap) => totalUsed > cap; case None => false }) ||
                (match (effectiveBudget.maxCostMicros) { case Some(cap) => knownCostMicros > cap; case None => false })
            if (exceedsReservation) {
                return Result.Err(AgentError(
                    AgentErrorKind.BudgetExceeded,
                    "child.actual_usage_exceeds_reservation",
                    "child actual usage exceeds its reserved cumulative budget"
                ))
            }
            if (exceedsParent) {
                return Result.Err(AgentError(
                    AgentErrorKind.BudgetExceeded,
                    "child.parent_actual_usage_exceeded",
                    "settling child usage exceeds the parent cumulative budget"
                ))
            }
            Result.Ok(usageLocked())
        } finally {
            usageLock.unlock()
        }
    }

    public func reserve(
        charge: BudgetCharge,
        nowMillis!: Int64 = agentUtcMillis()
    ): Result<ExecutionUsage> {
        usageLock.lock()
        try {
            match (deadlineViolationLocked(nowMillis)) {
                case Some(violation) => return resourceBudgetFailure(violation)
                case None => ()
            }
            let nextWorkTurns = saturatedBudgetAdd(usedWorkTurns, charge.workTurns)
            let nextModelRequests = saturatedBudgetAdd(usedModelRequests, charge.modelRequests)
            let nextInternalCalls = saturatedBudgetAdd(usedInternalModelCalls, charge.internalModelCalls)
            let nextToolCalls = saturatedBudgetAdd(usedToolCalls, charge.toolCalls)
            let nextActiveTools = saturatedBudgetAdd(activeTools, charge.toolsStarted)
            let nextInputTokens = saturatedBudgetAdd(usedInputTokens, charge.inputTokens)
            let nextOutputTokens = saturatedBudgetAdd(usedOutputTokens, charge.outputTokens)
            let nextReasoningTokens = saturatedBudgetAdd(usedReasoningTokens, charge.reasoningTokens)
            let nextCacheReadTokens = saturatedBudgetAdd(usedCacheReadTokens, charge.cacheReadTokens)
            let nextCacheWriteTokens = saturatedBudgetAdd(usedCacheWriteTokens, charge.cacheWriteTokens)
            let chargeCost = charge.costMicros ?? 0
            let nextCostMicros = saturatedBudgetAdd(knownCostMicros, chargeCost)
            let admissionInput = saturatedBudgetAdd(nextInputTokens, reservedChildInputTokens)
            let admissionOutput = saturatedBudgetAdd(nextOutputTokens, reservedChildOutputTokens)
            let admissionTotal = saturatedBudgetAdd(
                saturatedBudgetAdd(nextInputTokens, nextOutputTokens),
                reservedChildTotalTokens
            )
            let admissionCost = saturatedBudgetAdd(nextCostMicros, reservedChildCostMicros)
            match (ledgerBudgetViolation(
                effectiveBudget,
                nextWorkTurns,
                nextModelRequests,
                nextToolCalls,
                nextActiveTools,
                admissionInput,
                admissionOutput,
                admissionTotal,
                admissionCost
            )) {
                case Some(violation) => return resourceBudgetFailure(violation)
                case None => ()
            }
            usedWorkTurns = nextWorkTurns
            usedModelRequests = nextModelRequests
            usedInternalModelCalls = nextInternalCalls
            usedToolCalls = nextToolCalls
            activeTools = nextActiveTools
            usedInputTokens = nextInputTokens
            usedOutputTokens = nextOutputTokens
            usedReasoningTokens = nextReasoningTokens
            usedCacheReadTokens = nextCacheReadTokens
            usedCacheWriteTokens = nextCacheWriteTokens
            if (let Some(cost) <- charge.costMicros) {
                if (cost > 0 || charge.inputTokens > 0 || charge.outputTokens > 0) {
                    hasPricedSample = true
                }
                knownCostMicros = nextCostMicros
            }
            Result.Ok(usageLocked())
        } finally {
            usageLock.unlock()
        }
    }

    // Release an unexecuted reservation (e.g. pre-dispatch abort). Already
    // occurred external consumption must never be refunded on cancellation.
    public func releaseReservation(charge: BudgetCharge): Result<ExecutionUsage> {
        usageLock.lock()
        try {
            if (charge.workTurns > usedWorkTurns || charge.modelRequests > usedModelRequests ||
                charge.internalModelCalls > usedInternalModelCalls ||
                charge.toolCalls > usedToolCalls || charge.toolsStarted > activeTools ||
                charge.inputTokens > 0 || charge.outputTokens > 0 ||
                charge.reasoningTokens > 0 || charge.cacheReadTokens > 0 ||
                charge.cacheWriteTokens > 0 || charge.costMicros.isSome()) {
                return Result.Err(AgentError(
                    AgentErrorKind.Conflict,
                    "budget.invalid_reservation_release",
                    "cannot release unreserved or already consumed usage"
                ))
            }
            usedWorkTurns -= charge.workTurns
            usedModelRequests -= charge.modelRequests
            usedInternalModelCalls -= charge.internalModelCalls
            usedToolCalls -= charge.toolCalls
            activeTools -= charge.toolsStarted
            Result.Ok(usageLocked())
        } finally {
            usageLock.unlock()
        }
    }

    public func releaseTools(count!: Int64 = 1): Result<ExecutionUsage> {
        if (count < 1) {
            return Result.Err(AgentError(
                AgentErrorKind.InvalidInput,
                "budget.invalid_release",
                "released tool count must be positive"
            ))
        }
        usageLock.lock()
        try {
            if (count > activeTools) {
                return Result.Err(AgentError(
                    AgentErrorKind.Conflict,
                    "budget.concurrent_release_underflow",
                    "released tool count exceeds active tool count",
                    fields: [
                        ErrorField("active", activeTools.toString()),
                        ErrorField("released", count.toString())
                    ]
                ))
            }
            activeTools -= count
            Result.Ok(usageLocked())
        } finally {
            usageLock.unlock()
        }
    }

    // Crash recovery / resume restores durable usage into the ledger without
    // resetting or duplicating prior consumption. Preserves knownCostMicros
    // even when hasUnknownCost is true so maxCostMicros cannot be bypassed.
    public func restore(
        restored: ExecutionUsage,
        stats!: ?RecentModelStats = None,
        recordedEntries!: Array<RecordedModelUsageEntry> = []
    ): ExecutionUsage {
        usageLock.lock()
        try {
            usedWorkTurns = restored.workTurns
            usedModelRequests = restored.modelRequests
            usedInternalModelCalls = restored.internalModelCalls
            usedToolCalls = restored.toolCalls
            usedInputTokens = restored.inputTokens
            usedOutputTokens = restored.outputTokens
            usedReasoningTokens = restored.reasoningTokens
            usedCacheReadTokens = restored.cacheReadTokens
            usedCacheWriteTokens = restored.cacheWriteTokens
            hasUnknownCost = restored.hasUnknownCost
            match (restored.costMicros) {
                case Some(value) =>
                    knownCostMicros = value
                    hasPricedSample = true
                case None =>
                    knownCostMicros = restored.knownCostMicros
                    hasPricedSample = restored.knownCostMicros > 0
            }
            settledChildInputTokens = restored.settledChild.inputTokens
            settledChildOutputTokens = restored.settledChild.outputTokens
            settledChildReasoningTokens = restored.settledChild.reasoningTokens
            settledChildCacheReadTokens = restored.settledChild.cacheReadTokens
            settledChildCacheWriteTokens = restored.settledChild.cacheWriteTokens
            settledChildKnownCostMicros = restored.settledChild.knownCostMicros
            settledChildHasUnknownCost = restored.settledChild.hasUnknownCost
            settledChildHasPricedSample = restored.settledChild.hasPricedSample
            if (!recordedEntries.isEmpty()) {
                recordedUsageKeys.clear()
                let start = if (recordedEntries.size > MAX_LEDGER_DEDUP_WINDOW) {
                    recordedEntries.size - MAX_LEDGER_DEDUP_WINDOW
                } else { 0 }
                for (index in start..recordedEntries.size) {
                    recordedUsageKeys.add(recordedEntries[index])
                }
            }
            var unknownFromEntries: Int64 = 0
            for (entry in recordedUsageKeys) {
                if (entry.usage.costMicros.isNone()) {
                    unknownFromEntries += 1
                }
            }
            unknownCostSampleCount = unknownFromEntries
            unknownCostFromNonKeyedSource = restored.settledChild.hasUnknownCost ||
                (restored.hasUnknownCost && unknownFromEntries == 0)
            if (let Some(value) <- stats) {
                recentModelStats = value
            }
            usageLocked()
        } finally {
            usageLock.unlock()
        }
    }

    // Records observed model usage irreversibly with optional idempotency key.
    // Duplicate identical callbacks are no-ops; conflicting usage for the same
    // requestKey is rejected with Conflict. Unknown cost is preserved as None
    // and never disguised as zero.
    public func recordObservedUsage(
        observed: ModelUsage,
        requestKey!: String = "",
        durationMillis!: Int64 = 0,
        isInternal!: Bool = false
    ): Result<ExecutionUsage> {
        if (durationMillis < 0) {
            return Result.Err(AgentError(
                AgentErrorKind.InvalidInput,
                "budget.invalid_duration",
                "model request duration must not be negative"
            ))
        }
        let normalizedKey = requestKey.trimAscii()
        usageLock.lock()
        try {
            if (normalizedKey != "") {
                for (entry in recordedUsageKeys where entry.key == normalizedKey) {
                    if (sameModelUsageFacts(entry.usage, observed)) {
                        return Result.Ok(usageLocked())
                    }
                    return Result.Err(AgentError(
                        AgentErrorKind.Conflict,
                        "budget.usage_conflict",
                        "conflicting model usage reported for the same request identity",
                        fields: [ErrorField("request_key", normalizedKey)]
                    ))
                }
            }
            usedInputTokens = saturatedBudgetAdd(usedInputTokens, observed.inputTokens)
            usedOutputTokens = saturatedBudgetAdd(usedOutputTokens, observed.outputTokens)
            usedReasoningTokens = saturatedBudgetAdd(usedReasoningTokens, observed.reasoningTokens)
            usedCacheReadTokens = saturatedBudgetAdd(usedCacheReadTokens, observed.cacheReadTokens)
            usedCacheWriteTokens = saturatedBudgetAdd(usedCacheWriteTokens, observed.cacheWriteTokens)
            match (observed.costMicros) {
                case Some(value) =>
                    knownCostMicros = saturatedBudgetAdd(knownCostMicros, value)
                    hasPricedSample = true
                case None =>
                    hasUnknownCost = true
                    if (normalizedKey != "") {
                        unknownCostSampleCount += 1
                    } else {
                        unknownCostFromNonKeyedSource = true
                    }
            }
            if (!isInternal) {
                recentModelStats = RecentModelStats(
                    lastInputTokens: observed.inputTokens,
                    lastOutputTokens: observed.outputTokens,
                    lastRequestDurationMillis: durationMillis
                )
            }
            if (normalizedKey != "") {
                if (recordedUsageKeys.size >= MAX_LEDGER_DEDUP_WINDOW) {
                    recordedUsageKeys.remove(at: 0)
                }
                recordedUsageKeys.add(RecordedModelUsageEntry(normalizedKey, observed))
            }
            Result.Ok(usageLocked())
        } finally {
            usageLock.unlock()
        }
    }

    // Reconciles an authoritative durably-persisted model usage sample against
    // the live ledger. Unlike recordObservedUsage (which rejects any differing
    // report under the same requestKey), this allows a strictly monotonic
    // partial-to-terminal upgrade (e.g. a timed-out internal call whose partial
    // stream usage was charged earlier and whose full terminal sample was now
    // committed to SQLite) while still rejecting non-monotonic conflicts.
    public func reconcileObservedUsage(
        observed: ModelUsage,
        requestKey: String,
        durationMillis!: Int64 = 0,
        isInternal!: Bool = false
    ): Result<ExecutionUsage> {
        if (durationMillis < 0) {
            return Result.Err(AgentError(
                AgentErrorKind.InvalidInput,
                "budget.invalid_duration",
                "model request duration must not be negative"
            ))
        }
        let normalizedKey = requestKey.trimAscii()
        if (normalizedKey == "") {
            return recordObservedUsage(
                observed, requestKey: "", durationMillis: durationMillis, isInternal: isInternal
            )
        }
        usageLock.lock()
        try {
            var existingIndex: ?Int64 = None
            for (index in 0..recordedUsageKeys.size) {
                if (recordedUsageKeys[index].key == normalizedKey) {
                    existingIndex = Some(index)
                    break
                }
            }
            match (existingIndex) {
                case None =>
                    usedInputTokens = saturatedBudgetAdd(usedInputTokens, observed.inputTokens)
                    usedOutputTokens = saturatedBudgetAdd(usedOutputTokens, observed.outputTokens)
                    usedReasoningTokens = saturatedBudgetAdd(usedReasoningTokens, observed.reasoningTokens)
                    usedCacheReadTokens = saturatedBudgetAdd(usedCacheReadTokens, observed.cacheReadTokens)
                    usedCacheWriteTokens = saturatedBudgetAdd(usedCacheWriteTokens, observed.cacheWriteTokens)
                    match (observed.costMicros) {
                        case Some(value) =>
                            knownCostMicros = saturatedBudgetAdd(knownCostMicros, value)
                            hasPricedSample = true
                        case None =>
                            hasUnknownCost = true
                            unknownCostSampleCount += 1
                    }
                    if (!isInternal) {
                        recentModelStats = RecentModelStats(
                            lastInputTokens: observed.inputTokens,
                            lastOutputTokens: observed.outputTokens,
                            lastRequestDurationMillis: durationMillis
                        )
                    }
                    if (recordedUsageKeys.size >= MAX_LEDGER_DEDUP_WINDOW) {
                        recordedUsageKeys.remove(at: 0)
                    }
                    recordedUsageKeys.add(RecordedModelUsageEntry(normalizedKey, observed))
                    Result.Ok(usageLocked())
                case Some(index) =>
                    let prior = recordedUsageKeys[index].usage
                    if (sameModelUsageFacts(prior, observed)) {
                        return Result.Ok(usageLocked())
                    }
                    let monotonicTokens =
                        observed.inputTokens >= prior.inputTokens &&
                        observed.outputTokens >= prior.outputTokens &&
                        observed.reasoningTokens >= prior.reasoningTokens &&
                        observed.cacheReadTokens >= prior.cacheReadTokens &&
                        observed.cacheWriteTokens >= prior.cacheWriteTokens
                    let monotonicCost = match ((prior.costMicros, observed.costMicros)) {
                        case (Some(oldCost), Some(newCost)) => newCost >= oldCost
                        case _ => true
                    }
                    if (!monotonicTokens || !monotonicCost) {
                        return Result.Err(AgentError(
                            AgentErrorKind.Conflict,
                            "budget.usage_conflict",
                            "conflicting model usage reported for the same request identity",
                            fields: [ErrorField("request_key", normalizedKey)]
                        ))
                    }
                    usedInputTokens = saturatedBudgetAdd(usedInputTokens, observed.inputTokens - prior.inputTokens)
                    usedOutputTokens = saturatedBudgetAdd(usedOutputTokens, observed.outputTokens - prior.outputTokens)
                    usedReasoningTokens = saturatedBudgetAdd(usedReasoningTokens, observed.reasoningTokens - prior.reasoningTokens)
                    usedCacheReadTokens = saturatedBudgetAdd(usedCacheReadTokens, observed.cacheReadTokens - prior.cacheReadTokens)
                    usedCacheWriteTokens = saturatedBudgetAdd(usedCacheWriteTokens, observed.cacheWriteTokens - prior.cacheWriteTokens)
                    match ((prior.costMicros, observed.costMicros)) {
                        case (Some(oldCost), Some(newCost)) =>
                            knownCostMicros = saturatedBudgetAdd(knownCostMicros, newCost - oldCost)
                            hasPricedSample = true
                        case (None, Some(newCost)) =>
                            knownCostMicros = saturatedBudgetAdd(knownCostMicros, newCost)
                            hasPricedSample = true
                            if (unknownCostSampleCount > 0) {
                                unknownCostSampleCount -= 1
                            }
                            hasUnknownCost = unknownCostFromNonKeyedSource || unknownCostSampleCount > 0
                        case (Some(_), None) =>
                            hasUnknownCost = true
                            unknownCostSampleCount += 1
                        case (None, None) =>
                            hasUnknownCost = true
                    }
                    if (!isInternal) {
                        recentModelStats = RecentModelStats(
                            lastInputTokens: observed.inputTokens,
                            lastOutputTokens: observed.outputTokens,
                            lastRequestDurationMillis: durationMillis
                        )
                    }
                    recordedUsageKeys[index] = RecordedModelUsageEntry(normalizedKey, observed)
                    Result.Ok(usageLocked())
            }
        } finally {
            usageLock.unlock()
        }
    }

    public func checkCumulativeLimits(
        nowMillis!: Int64 = agentUtcMillis()
    ): Result<ExecutionUsage> {
        usageLock.lock()
        try {
            match (exhaustedViolationLocked(nowMillis)) {
                case Some(violation) => resourceBudgetFailure(violation)
                case None => Result.Ok(usageLocked())
            }
        } finally {
            usageLock.unlock()
        }
    }

    public func checkDeadline(
        nowMillis!: Int64 = agentUtcMillis()
    ): Result<ExecutionUsage> {
        usageLock.lock()
        try {
            match (deadlineViolationLocked(nowMillis)) {
                case Some(violation) => resourceBudgetFailure(violation)
                case None => Result.Ok(usageLocked())
            }
        } finally {
            usageLock.unlock()
        }
    }

    private func deadlineViolationLocked(nowMillis: Int64): ?BudgetViolation {
        match (effectiveBudget.deadlineMillis) {
            case Some(deadline) =>
                if (nowMillis >= deadline) {
                    Some(BudgetViolation(
                        BudgetDimension.Deadline,
                        deadline,
                        nowMillis,
                        "budget.deadline_exceeded"
                    ))
                } else { None }
            case None => None
        }
    }

    private func exhaustedViolationLocked(nowMillis: Int64): ?BudgetViolation {
        match (deadlineViolationLocked(nowMillis)) {
            case Some(violation) => return Some(violation)
            case None => ()
        }
        let admissionInput = saturatedBudgetAdd(usedInputTokens, reservedChildInputTokens)
        let admissionOutput = saturatedBudgetAdd(usedOutputTokens, reservedChildOutputTokens)
        let admissionTotal = saturatedBudgetAdd(
            saturatedBudgetAdd(usedInputTokens, usedOutputTokens),
            reservedChildTotalTokens
        )
        let admissionCost = saturatedBudgetAdd(knownCostMicros, reservedChildCostMicros)
        ledgerBudgetViolation(
            effectiveBudget,
            usedWorkTurns,
            usedModelRequests,
            usedToolCalls,
            activeTools,
            admissionInput,
            admissionOutput,
            admissionTotal,
            admissionCost
        )
    }

    private func pressureSignalLocked(): ?BudgetSignalSnapshot {
        if (let Some(limit) <- effectiveBudget.maxWorkTurns) {
            if (limit > 0) {
                let lead = clampPressureLead(limit)
                let threshold = if (limit > lead) { limit - lead } else { 1 }
                if (usedWorkTurns >= threshold) {
                    let remaining = if (usedWorkTurns >= limit) { 0 } else { limit - usedWorkTurns }
                    return Some(BudgetSignalSnapshot(
                        BudgetMode.Pressure, BudgetDimension.WorkTurns, limit, usedWorkTurns, remaining
                    ))
                }
            }
        }
        if (let Some(limit) <- effectiveBudget.maxModelRequests) {
            if (limit > 0) {
                let threshold = pressureThreshold80(limit)
                if (usedModelRequests >= threshold) {
                    let remaining = if (usedModelRequests >= limit) { 0 } else { limit - usedModelRequests }
                    return Some(BudgetSignalSnapshot(
                        BudgetMode.Pressure, BudgetDimension.ModelRequests, limit, usedModelRequests, remaining
                    ))
                }
            }
        }
        if (let Some(limit) <- effectiveBudget.maxTotalTokens) {
            if (limit > 0) {
                let used = saturatedBudgetAdd(usedInputTokens, usedOutputTokens)
                if (used >= pressureThreshold80(limit)) {
                    let remaining = if (used >= limit) { 0 } else { limit - used }
                    return Some(BudgetSignalSnapshot(
                        BudgetMode.Pressure, BudgetDimension.TotalTokens, limit, used, remaining
                    ))
                }
            }
        }
        if (let Some(limit) <- effectiveBudget.maxCostMicros) {
            if (limit > 0 && knownCostMicros >= pressureThreshold80(limit)) {
                let remaining = if (knownCostMicros >= limit) { 0 } else { limit - knownCostMicros }
                return Some(BudgetSignalSnapshot(
                    BudgetMode.Pressure, BudgetDimension.Cost, limit, knownCostMicros, remaining
                ))
            }
        }
        None
    }

    private func usageLocked(): ExecutionUsage {
        let effectiveCost: ?Int64 = if (hasUnknownCost || !hasPricedSample) {
            None
        } else {
            Some(knownCostMicros)
        }
        ExecutionUsage(
            workTurns: usedWorkTurns,
            modelRequests: usedModelRequests,
            internalModelCalls: usedInternalModelCalls,
            toolCalls: usedToolCalls,
            activeTools: activeTools,
            inputTokens: usedInputTokens,
            outputTokens: usedOutputTokens,
            reasoningTokens: usedReasoningTokens,
            cacheReadTokens: usedCacheReadTokens,
            cacheWriteTokens: usedCacheWriteTokens,
            costMicros: effectiveCost,
            hasUnknownCost: hasUnknownCost,
            knownCostMicros: knownCostMicros,
            settledChild: SettledChildUsage(
                inputTokens: settledChildInputTokens,
                outputTokens: settledChildOutputTokens,
                reasoningTokens: settledChildReasoningTokens,
                cacheReadTokens: settledChildCacheReadTokens,
                cacheWriteTokens: settledChildCacheWriteTokens,
                knownCostMicros: settledChildKnownCostMicros,
                hasUnknownCost: settledChildHasUnknownCost,
                hasPricedSample: settledChildHasPricedSample
            )
        )
    }
}

func sameModelUsageFacts(left: ModelUsage, right: ModelUsage): Bool {
    left.inputTokens == right.inputTokens &&
        left.outputTokens == right.outputTokens &&
        left.reasoningTokens == right.reasoningTokens &&
        left.cacheReadTokens == right.cacheReadTokens &&
        left.cacheWriteTokens == right.cacheWriteTokens &&
        left.costMicros == right.costMicros
}

func clampPressureLead(limit: Int64): Int64 {
    let raw = limit / 8
    if (raw < 1) { 1 } else if (raw > 4) { 4 } else { raw }
}

func pressureThreshold80(limit: Int64): Int64 {
    let threshold = (limit / 5) * 4 + ((limit % 5) * 4) / 5
    if (threshold < 1) { 1 } else { threshold }
}

func remainingOptionalLimit(limit: ?Int64, used: Int64, reserved: Int64): ?Int64 {
    match (limit) {
        case None => None
        case Some(cap) =>
            let consumed = saturatedBudgetAdd(used, reserved)
            Some(if (consumed >= cap) { 0 } else { cap - consumed })
    }
}

func childParentBudgetFailure(
    dimension: BudgetDimension,
    limit: Int64,
    observed: Int64
): Result<ExecutionUsage> {
    Result.Err(AgentError(
        AgentErrorKind.BudgetExceeded,
        "child.parent_budget_exceeded",
        "child budget reservation exceeds remaining parent cumulative budget",
        fields: [
            ErrorField("dimension", budgetDimensionName(dimension)),
            ErrorField("limit", limit.toString()),
            ErrorField("observed", observed.toString())
        ]
    ))
}

public struct SettledChildUsage {
    public let inputTokens: Int64
    public let outputTokens: Int64
    public let reasoningTokens: Int64
    public let cacheReadTokens: Int64
    public let cacheWriteTokens: Int64
    public let knownCostMicros: Int64
    public let hasUnknownCost: Bool
    public let hasPricedSample: Bool

    public init(
        inputTokens!: Int64 = 0,
        outputTokens!: Int64 = 0,
        reasoningTokens!: Int64 = 0,
        cacheReadTokens!: Int64 = 0,
        cacheWriteTokens!: Int64 = 0,
        knownCostMicros!: Int64 = 0,
        hasUnknownCost!: Bool = false,
        hasPricedSample!: Bool = false
    ) {
        if (inputTokens < 0 || outputTokens < 0 || reasoningTokens < 0 ||
            cacheReadTokens < 0 || cacheWriteTokens < 0 || knownCostMicros < 0) {
            throw IllegalArgumentException("settled child usage values must not be negative")
        }
        this.inputTokens = inputTokens
        this.outputTokens = outputTokens
        this.reasoningTokens = reasoningTokens
        this.cacheReadTokens = cacheReadTokens
        this.cacheWriteTokens = cacheWriteTokens
        this.knownCostMicros = knownCostMicros
        this.hasUnknownCost = hasUnknownCost
        this.hasPricedSample = hasPricedSample || knownCostMicros > 0
    }

    public func isEmpty(): Bool {
        inputTokens == 0 && outputTokens == 0 && reasoningTokens == 0 &&
            cacheReadTokens == 0 && cacheWriteTokens == 0 &&
            knownCostMicros == 0 && !hasUnknownCost && !hasPricedSample
    }
}

public class ExecutionUsage {
    public let workTurns: Int64
    public let modelRequests: Int64
    public let internalModelCalls: Int64
    public let toolCalls: Int64
    public let activeTools: Int64
    public let inputTokens: Int64
    public let outputTokens: Int64
    public let reasoningTokens: Int64
    public let cacheReadTokens: Int64
    public let cacheWriteTokens: Int64
    public let costMicros: ?Int64
    public let hasUnknownCost: Bool
    public let knownCostMicros: Int64
    public let settledChild: SettledChildUsage

    public prop totalTokens: Int64 {
        get() { saturatedBudgetAdd(inputTokens, outputTokens) }
    }

    public init(
        workTurns!: Int64 = 0,
        modelRequests!: Int64 = 0,
        internalModelCalls!: Int64 = 0,
        toolCalls!: Int64 = 0,
        activeTools!: Int64 = 0,
        inputTokens!: Int64 = 0,
        outputTokens!: Int64 = 0,
        reasoningTokens!: Int64 = 0,
        cacheReadTokens!: Int64 = 0,
        cacheWriteTokens!: Int64 = 0,
        costMicros!: ?Int64 = None,
        hasUnknownCost!: Bool = false,
        knownCostMicros!: Int64 = 0,
        settledChild!: SettledChildUsage = SettledChildUsage()
    ) {
        if (workTurns < 0 || modelRequests < 0 || internalModelCalls < 0 ||
            toolCalls < 0 || activeTools < 0 || inputTokens < 0 ||
            outputTokens < 0 || reasoningTokens < 0 || cacheReadTokens < 0 ||
            cacheWriteTokens < 0 || knownCostMicros < 0 || isNegativeOptionalLimit(costMicros)) {
            throw IllegalArgumentException("execution usage values must not be negative")
        }
        this.workTurns = workTurns
        this.modelRequests = modelRequests
        this.internalModelCalls = internalModelCalls
        this.toolCalls = toolCalls
        this.activeTools = activeTools
        this.inputTokens = inputTokens
        this.outputTokens = outputTokens
        this.reasoningTokens = reasoningTokens
        this.cacheReadTokens = cacheReadTokens
        this.cacheWriteTokens = cacheWriteTokens
        this.costMicros = if (hasUnknownCost) { None } else { costMicros }
        this.hasUnknownCost = hasUnknownCost
        this.knownCostMicros = if (hasUnknownCost) {
            max(knownCostMicros, costMicros ?? 0)
        } else {
            costMicros ?? knownCostMicros
        }
        this.settledChild = settledChild
    }

    public func toModelUsage(): ModelUsage {
        ModelUsage(
            inputTokens: inputTokens,
            outputTokens: outputTokens,
            reasoningTokens: reasoningTokens,
            cacheReadTokens: cacheReadTokens,
            cacheWriteTokens: cacheWriteTokens,
            costMicros: costMicros
        )
    }
}

public class BudgetCharge {
    public let workTurns: Int64
    public let modelRequests: Int64
    public let internalModelCalls: Int64
    public let toolCalls: Int64
    public let toolsStarted: Int64
    public let inputTokens: Int64
    public let outputTokens: Int64
    public let reasoningTokens: Int64
    public let cacheReadTokens: Int64
    public let cacheWriteTokens: Int64
    public let costMicros: ?Int64

    public init(
        workTurns!: Int64 = 0,
        modelRequests!: Int64 = 0,
        internalModelCalls!: Int64 = 0,
        toolCalls!: Int64 = 0,
        toolsStarted!: Int64 = 0,
        inputTokens!: Int64 = 0,
        outputTokens!: Int64 = 0,
        reasoningTokens!: Int64 = 0,
        cacheReadTokens!: Int64 = 0,
        cacheWriteTokens!: Int64 = 0,
        costMicros!: ?Int64 = None
    ) {
        if (workTurns < 0 || modelRequests < 0 || internalModelCalls < 0 ||
            toolCalls < 0 || toolsStarted < 0 || inputTokens < 0 ||
            outputTokens < 0 || reasoningTokens < 0 || cacheReadTokens < 0 ||
            cacheWriteTokens < 0 || isNegativeOptionalLimit(costMicros)) {
            throw IllegalArgumentException("budget charge values must not be negative")
        }
        this.workTurns = workTurns
        this.modelRequests = modelRequests
        this.internalModelCalls = internalModelCalls
        this.toolCalls = toolCalls
        this.toolsStarted = toolsStarted
        this.inputTokens = inputTokens
        this.outputTokens = outputTokens
        this.reasoningTokens = reasoningTokens
        this.cacheReadTokens = cacheReadTokens
        this.cacheWriteTokens = cacheWriteTokens
        this.costMicros = costMicros
    }
}

@Derive[Equatable]
public enum BudgetDimension {
    WorkTurns
    | ModelRequests
    | ToolCalls
    | ConcurrentTools
    | InputTokens
    | OutputTokens
    | TotalTokens
    | Cost
    | Deadline
}

public class BudgetViolation {
    public let dimension: BudgetDimension
    public let limit: Int64
    public let observed: Int64
    public let code: String

    public init(
        dimension: BudgetDimension,
        limit: Int64,
        observed: Int64,
        code: String
    ) {
        this.dimension = dimension
        this.limit = limit
        this.observed = observed
        this.code = code
    }
}

public enum BudgetDecision {
    Accepted(ExecutionUsage) | Rejected(BudgetViolation)
}

func ledgerBudgetViolation(
    budget: ResourceBudget,
    workTurns: Int64,
    modelRequests: Int64,
    toolCalls: Int64,
    activeTools: Int64,
    inputTokens: Int64,
    outputTokens: Int64,
    totalTokens: Int64,
    costMicros: Int64
): ?BudgetViolation {
    if (let Some(limit) <- budget.maxWorkTurns) {
        if (workTurns > limit) {
            return Some(BudgetViolation(
                BudgetDimension.WorkTurns, limit, workTurns, "budget.turns_exceeded"
            ))
        }
    }
    if (let Some(limit) <- budget.maxModelRequests) {
        if (modelRequests > limit) {
            return Some(BudgetViolation(
                BudgetDimension.ModelRequests, limit, modelRequests, "budget.model_requests_exceeded"
            ))
        }
    }
    if (let Some(limit) <- budget.maxToolCalls) {
        if (toolCalls > limit) {
            return Some(BudgetViolation(
                BudgetDimension.ToolCalls, limit, toolCalls, "budget.tool_calls_exceeded"
            ))
        }
    }
    if (activeTools > budget.maxConcurrentTools) {
        return Some(BudgetViolation(
            BudgetDimension.ConcurrentTools, budget.maxConcurrentTools, activeTools,
            "budget.concurrent_tools_exceeded"
        ))
    }
    if (let Some(limit) <- budget.maxInputTokens) {
        if (inputTokens > limit) {
            return Some(BudgetViolation(
                BudgetDimension.InputTokens, limit, inputTokens, "budget.total_input_tokens_exceeded"
            ))
        }
    }
    if (let Some(limit) <- budget.maxOutputTokens) {
        if (outputTokens > limit) {
            return Some(BudgetViolation(
                BudgetDimension.OutputTokens, limit, outputTokens, "budget.total_output_tokens_exceeded"
            ))
        }
    }
    if (let Some(limit) <- budget.maxTotalTokens) {
        if (totalTokens > limit) {
            return Some(BudgetViolation(
                BudgetDimension.TotalTokens, limit, totalTokens, "budget.total_tokens_exceeded"
            ))
        }
    }
    if (let Some(limit) <- budget.maxCostMicros) {
        if (costMicros > limit) {
            return Some(BudgetViolation(
                BudgetDimension.Cost, limit, costMicros, "budget.cost_exceeded"
            ))
        }
    }
    None
}

func resourceBudgetFailure<T>(violation: BudgetViolation): Result<T> {
    Result.Err(AgentError(
        AgentErrorKind.BudgetExceeded,
        violation.code,
        "execution budget exceeded",
        fields: [
            ErrorField("dimension", budgetDimensionName(violation.dimension)),
            ErrorField("limit", violation.limit.toString()),
            ErrorField("observed", violation.observed.toString())
        ]
    ))
}

public func budgetDimensionName(value: BudgetDimension): String {
    match (value) {
        case BudgetDimension.WorkTurns => "work_turns"
        case BudgetDimension.ModelRequests => "model_requests"
        case BudgetDimension.ToolCalls => "tool_calls"
        case BudgetDimension.ConcurrentTools => "concurrent_tools"
        case BudgetDimension.InputTokens => "input_tokens"
        case BudgetDimension.OutputTokens => "output_tokens"
        case BudgetDimension.TotalTokens => "total_tokens"
        case BudgetDimension.Cost => "cost"
        case BudgetDimension.Deadline => "deadline"
    }
}

public func budgetDimensionFromName(value: String): BudgetDimension {
    match (value) {
        case "work_turns" => BudgetDimension.WorkTurns
        case "model_requests" => BudgetDimension.ModelRequests
        case "tool_calls" => BudgetDimension.ToolCalls
        case "concurrent_tools" => BudgetDimension.ConcurrentTools
        case "input_tokens" => BudgetDimension.InputTokens
        case "output_tokens" => BudgetDimension.OutputTokens
        case "total_tokens" => BudgetDimension.TotalTokens
        case "cost" => BudgetDimension.Cost
        case "deadline" => BudgetDimension.Deadline
        case _ => throw IllegalArgumentException("unknown budget dimension: " + value)
    }
}

public func saturatedBudgetAdd(left: Int64, right: Int64): Int64 {
    if (right > Int64.Max - left) { Int64.Max } else { left + right }
}

@Derive[Equatable]
public enum ModelFeature {
    ToolCalling | ParallelToolCalling | Reasoning | Vision | StructuredOutput | PromptCache
}

public class ModelCapabilities {
    public let toolCalling: Bool
    public let parallelToolCalling: Bool
    public let reasoning: Bool
    public let vision: Bool
    public let structuredOutput: Bool
    public let promptCache: Bool
    public let contextWindowTokens: Int64
    public let maxOutputTokens: Int64
    public let thinking: ThinkingCapabilities

    public init(
        toolCalling!: Bool = false,
        parallelToolCalling!: Bool = false,
        reasoning!: Bool = false,
        vision!: Bool = false,
        structuredOutput!: Bool = false,
        promptCache!: Bool = false,
        contextWindowTokens!: Int64 = 1,
        maxOutputTokens!: Int64 = 1,
        thinking!: ?ThinkingCapabilities = None
    ) {
        if (parallelToolCalling && !toolCalling) {
            throw IllegalArgumentException("parallel tool calling requires tool calling")
        }
        if (contextWindowTokens < 1 || maxOutputTokens < 1 ||
            maxOutputTokens > contextWindowTokens) {
            throw IllegalArgumentException("model token capabilities are out of range")
        }
        this.toolCalling = toolCalling
        this.parallelToolCalling = parallelToolCalling
        this.reasoning = reasoning
        this.vision = vision
        this.structuredOutput = structuredOutput
        this.promptCache = promptCache
        this.contextWindowTokens = contextWindowTokens
        this.maxOutputTokens = maxOutputTokens
        this.thinking = match (thinking) {
            case Some(value) => value
            case None => if (reasoning) {
                ThinkingCapabilities(
                    ThinkingControlMode.Effort,
                    supportedLevels: canonicalNonOffThinkingLevels()
                )
            } else {
                ThinkingCapabilities(ThinkingControlMode.NoThinking)
            }
        }
    }

    public func supports(feature: ModelFeature): Bool {
        match (feature) {
            case ModelFeature.ToolCalling => toolCalling
            case ModelFeature.ParallelToolCalling => parallelToolCalling
            case ModelFeature.Reasoning => reasoning
            case ModelFeature.Vision => vision
            case ModelFeature.StructuredOutput => structuredOutput
            case ModelFeature.PromptCache => promptCache
        }
    }

    public func require(feature: ModelFeature): Result<Unit> {
        if (supports(feature)) {
            return Result.Ok(())
        }
        Result.Err(AgentError(
            AgentErrorKind.InvalidInput,
            "model.capability_unsupported",
            "model does not support the requested capability",
            fields: [ErrorField("feature", modelFeatureName(feature))]
        ))
    }

    public func validate(request: ModelRequest): Result<Unit> {
        validateInputShape159(requestContainsImages(request), request.structuredOutput.isSome(),
            !request.tools.isEmpty(), request.parallelToolCalls, request.thinking,
            request.cachePolicy, request.cacheKey, request.maxOutputTokens)
    }

    // Closed DATA shape used by SDK preflight. The original validate body below
    // retains every original branch/error and its original evaluation order.
    public func validateInputShape159(hasImages: Bool, hasStructuredOutput: Bool,
        hasTools: Bool, parallelToolCalls: Bool, thinking: ThinkingLevel,
        cachePolicy: ModelCachePolicy, cacheKey: String, requestedOutputTokens: Int64): Result<Unit> {
        if (hasImages) {
            match (require(ModelFeature.Vision)) {
                case Result.Err(error) => return Result.Err(error)
                case Result.Ok(_) => ()
            }
        }
        if (hasStructuredOutput) {
            match (require(ModelFeature.StructuredOutput)) {
                case Result.Err(error) => return Result.Err(error)
                case Result.Ok(_) => ()
            }
        }
        if (hasTools) {
            match (require(ModelFeature.ToolCalling)) {
                case Result.Err(error) => return Result.Err(error)
                case Result.Ok(_) => ()
            }
        }
        if (parallelToolCalls && hasTools) {
            match (require(ModelFeature.ParallelToolCalling)) {
                case Result.Err(error) => return Result.Err(error)
                case Result.Ok(_) => ()
            }
        }
        if (thinking != ThinkingLevel.Off) {
            match (require(ModelFeature.Reasoning)) {
                case Result.Err(error) => return Result.Err(error)
                case Result.Ok(_) => ()
            }
        }
        match (cachePolicy) {
            case ModelCachePolicy.StablePrefix =>
                if (cacheKey == "") {
                    return Result.Err(AgentError(
                        AgentErrorKind.InvalidInput,
                        "model.cache_key_required",
                        "stable-prefix prompt caching requires a non-empty cache key"
                    ))
                }
                match (require(ModelFeature.PromptCache)) {
                    case Result.Err(error) => return Result.Err(error)
                    case Result.Ok(_) => ()
                }
            case _ => ()
        }
        if (requestedOutputTokens > maxOutputTokens) {
            return Result.Err(AgentError(
                AgentErrorKind.InvalidInput,
                "model.output_limit_exceeded",
                "requested output tokens exceed model capability",
                fields: [
                    ErrorField("requested", requestedOutputTokens.toString()),
                    ErrorField("limit", maxOutputTokens.toString())
                ]
            ))
        }
        Result.Ok(())
    }
}

func requestContainsImages(request: ModelRequest): Bool {
    for (message in request.messages) {
        for (block in message.blocks) {
            if (block.kind == ModelBlockKind.Image) {
                return true
            }
        }
    }
    false
}

func modelFeatureName(feature: ModelFeature): String {
    match (feature) {
        case ModelFeature.ToolCalling => "tool_calling"
        case ModelFeature.ParallelToolCalling => "parallel_tool_calling"
        case ModelFeature.Reasoning => "reasoning"
        case ModelFeature.Vision => "vision"
        case ModelFeature.StructuredOutput => "structured_output"
        case ModelFeature.PromptCache => "prompt_cache"
    }
}

// Borrow a read-only view of an existing process token. This cannot create a
// cancellation source, cancel a token, or create any invocation/Grant identity.
public func borrowProcessCancellationToken(token: process.CancellationToken): CancellationToken {
    CancellationToken(token)
}
