package agent_app

import agent_domain.*
import std.unittest.*
import std.unittest.testmacro.*

@Test
class ProviderFailureCliTests {
    @TestCase
    func plainOutputClassifiesWithoutTrustingPluginText(): Unit {
        let prefix = "error[model.plugin_failure]: provider plugin reported failure"
        let display = { kind: AgentErrorKind, code: String =>
            plainCliFailure(AgentError(kind, "model.plugin_failure", "provider plugin reported failure",
                fields: [ErrorField("provider_code", code)]))
        }
        @Expect(display(AgentErrorKind.RateLimited, "untrusted\ntext"), prefix + " (model.rate_limited)")
        @Expect(display(AgentErrorKind.Authentication, "model.timeout"), prefix + " (model.authentication)")
        @Expect(display(AgentErrorKind.Provider, "model.timeout"), prefix + " (model.provider_error)")
        @Expect(display(AgentErrorKind.Timeout, ""), prefix + " (model.timeout)")
        @Expect(display(AgentErrorKind.Transport, "model.http_interrupted"), prefix + " (model.transport)")
        @Expect(display(AgentErrorKind.BudgetExceeded, "model.context_exceeded"), prefix + " (model.context_exceeded)")
        @Expect(display(AgentErrorKind.BudgetExceeded, "model.rate_limited"), prefix)
        @Expect(display(AgentErrorKind.Protocol, "model.authentication"), prefix)
        @Expect(plainCliFailure(AgentError(AgentErrorKind.Timeout, "other.timeout", "expired")),
            "error[other.timeout]: expired")
    }
}
