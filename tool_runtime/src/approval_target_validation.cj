package tool_runtime

import agent_domain.*

// Opt in to rechecking the already frozen target through the descriptor's
// existing canonicalizer before consuming approval. No executor is invoked,
// and owned canonicalizers keep their original paid copy/frame protocol.
public interface ToolApprovalTargetValidator {
    func requiresFrozenTargetValidation(): Bool
}

public interface ToolApprovalPlanValidator {
    func validateFrozenApprovalPlan(context: ToolInvocationContext, call: ToolCall, plan: NormalizedOperationPlan): Result<Unit>
}
