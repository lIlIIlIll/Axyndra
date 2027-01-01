package agent_runtime

import agent_domain.*

public enum ContinuationAction {
    CompileAcceptedInput(AcceptedPhaseData)
    | ResumeContextCompilation(ContextCompilingPhaseData)
    | PrepareModelIntent(ContextManifestId, ?ContextBoundaryState)
    | DispatchModelEffect(ModelCheckpoint)
    | SettleModelEffect(ModelCheckpoint)
    | CommitModelDecision(ModelDecisionId, Array<ItemId>)
    | PrepareToolBatch(ToolBatchContinuation)
    | AwaitApproval(ApprovalCheckpoint)
    | DispatchToolEffect(OperationId)
    | SettleToolEffect(OperationId)
    | PollExternalEffect(ExternalWaitState)
    | ResumeSuspended(SuspensionReason)
    | CommitCheckpoint(CheckpointPhaseData)
    | FinalizeRun
}

// Single pure recovery decision function over the sole sealed RunContinuation.
// Typed RunExecutionPhase variants already guarantee required phase identities.
public func interpretRunContinuation(
    continuation: RunContinuation
): Result<ContinuationAction> {
    if (!continuation.isSealed()) {
        return continuationRecovery("Run continuation is not sealed")
    }
    match (continuation.phase) {
        case RunExecutionPhase.Accepted(data) =>
            Result.Ok(ContinuationAction.CompileAcceptedInput(data))
        case RunExecutionPhase.ContextCompiling(data) =>
            Result.Ok(ContinuationAction.ResumeContextCompilation(data))
        case RunExecutionPhase.ContextReady(manifestId, boundary) =>
            Result.Ok(ContinuationAction.PrepareModelIntent(manifestId, boundary))
        case RunExecutionPhase.ModelEffectPending(checkpoint) =>
            Result.Ok(ContinuationAction.DispatchModelEffect(checkpoint))
        case RunExecutionPhase.ModelSettling(checkpoint) =>
            Result.Ok(ContinuationAction.SettleModelEffect(checkpoint))
        case RunExecutionPhase.DecisionReady(decisionId, itemIds) =>
            Result.Ok(ContinuationAction.CommitModelDecision(decisionId, itemIds))
        case RunExecutionPhase.ToolBatchReady(batch) =>
            Result.Ok(ContinuationAction.PrepareToolBatch(batch))
        case RunExecutionPhase.WaitingApproval(checkpoint) =>
            Result.Ok(ContinuationAction.AwaitApproval(checkpoint))
        case RunExecutionPhase.ToolEffectPending(operationId) =>
            Result.Ok(ContinuationAction.DispatchToolEffect(operationId))
        case RunExecutionPhase.ToolSettling(operationId) =>
            Result.Ok(ContinuationAction.SettleToolEffect(operationId))
        case RunExecutionPhase.WaitingExternal(wait) =>
            Result.Ok(ContinuationAction.PollExternalEffect(wait))
        case RunExecutionPhase.Suspended(reason) =>
            Result.Ok(ContinuationAction.ResumeSuspended(reason))
        case RunExecutionPhase.Checkpoint(data) =>
            Result.Ok(ContinuationAction.CommitCheckpoint(data))
        case RunExecutionPhase.Terminalizing =>
            if (continuation.hasPendingWork()) {
                continuationRecovery("Terminalizing continuation still owns WorkDebt")
            } else {
                Result.Ok(ContinuationAction.FinalizeRun)
            }
    }
}

func continuationRecovery<T>(message: String): Result<T> {
    Result.Err(AgentError(
        AgentErrorKind.RecoveryRequired,
        "continuation.recovery_required",
        message
    ))
}
