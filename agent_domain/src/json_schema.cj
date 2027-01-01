package agent_domain

import oros.json.*
import json_support.*

public func validateAgentValueSchema(
    schema: AgentValue,
    value: AgentValue
): ?UnifiedJsonSchemaViolation {
    validateUnifiedJsonSchema(schema, value)
}
