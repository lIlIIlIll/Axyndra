package agent_core

import agent_domain.*
import agent_runtime.*
import oros.json.*
import json_support.*

class CoreBoundaryTurnReservation { var turn: ?TurnId = None }

func coreContextBoundaryToolState(state: ToolLoopState): CoreToolLoopState {
    let result = CoreToolLoopState()
    result.consecutiveCapabilityDenials = state.consecutiveCapabilityDenials
    result.lastCapabilityDeniedTool = state.lastCapabilityDeniedTool
    result
}

func coreContextBoundaryCapture(
    request: AgentRunRequest,
    control: CoreRunControl,
    epoch: Int64,
    laneDigest: String
): AgentValue {
    let state = control.captureContextBoundaryState(
        ContextBoundaryPoint.AfterSafeCut,
        ThreadId(request.sessionId.value),
        epoch,
        contextReadProjectionDigest(request.contextSnapshot),
        laneDigest,
        control.wallStartedAtMillis()
    )
    coreContextBoundaryStateValue(state)
}

func coreContextBoundaryStateValue(state: ContextBoundaryState): AgentValue {
    objectValue([
        ValueField("point", textValue(contextBoundaryPointName(state.point))),
        ValueField("thread_id", textValue(state.threadId.value)),
        ValueField("epoch", integerValue(state.epoch)),
        ValueField("context_digest", textValue(state.contextDigest)),
        ValueField("lane_digest", textValue(state.laneDigest)),
        ValueField("wall_start_millis", integerValue(state.wallStartMillis)),
        ValueField("usage", contextBoundaryUsageValue(state.usage)),
        ValueField("recent_stats", objectValue([
            ValueField("last_input_tokens", integerValue(state.recentStats.lastInputTokens)),
            ValueField("last_output_tokens", integerValue(state.recentStats.lastOutputTokens)),
            ValueField("last_request_duration_millis", integerValue(state.recentStats.lastRequestDurationMillis))
        ])),
        ValueField("request_serial", integerValue(state.requestSerial)),
        ValueField("turn_serial", integerValue(state.turnSerial)),
        ValueField("batch_serial", integerValue(state.batchSerial)),
        ValueField("context_read_serial", integerValue(state.contextReadSerial)),
        ValueField("active_turn_id", match (state.activeTurnId) {
            case Some(t) => textValue(t)
            case None => nullValue()
        })
    ])
}

func coreContextBoundaryReservedState(
    before: ContextBoundaryState,
    control: CoreRunControl,
    usage: ExecutionUsage
): ContextBoundaryState {
    control.captureContextBoundaryState(
        ContextBoundaryPoint.TurnReserved,
        before.threadId,
        before.epoch,
        before.contextDigest,
        before.laneDigest,
        before.wallStartMillis,
        usageOverride: Some(usage)
    )
}

func coreContextBoundaryError(message: String): AgentError {
    AgentError(AgentErrorKind.RecoveryRequired, "context.boundary_recovery_required", message, retryable: false)
}
