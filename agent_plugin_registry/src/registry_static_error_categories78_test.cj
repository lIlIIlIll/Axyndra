package agent_plugin_registry

import std.unittest.*
import std.unittest.testmacro.*

@Test
class RegistryStaticErrorCategoryTests {
    @TestCase
    func bubblewrapUnavailableRemainsAValidFixedRegistryCategory(): Unit {
        let error = PluginRegistryOwnedError("sandbox.bubblewrap_unavailable", None)
        try { @Expect(error.code, "sandbox.bubblewrap_unavailable") }
        finally { error.close() }
    }
    @TestCase
    func sandboxRuntimeFailureCodesRemainValidFixedRegistryCategories(): Unit {
        let codes: Array<String> = [
            "sandbox.cwd_outside_write_scope",
            "sandbox.environment_denied",
            "sandbox.environment_secret_denied",
            "sandbox.executable_missing",
            "sandbox.executable_outside_roots",
            "sandbox.execute_failed",
            "sandbox.isolation_unsupported",
            "sandbox.path_escape",
            "sandbox.platform_unsupported",
            "sandbox.prlimit_unavailable",
            "sandbox.runtime_incomplete",
            "sandbox.timeout_unavailable",
            "sandbox.working_directory_invalid",
            "sandbox.working_directory_missing",
            "sandbox.working_directory_not_directory",
            "sandbox.write_scope_changed"
        ]
        for (code in codes) {
            let error = PluginRegistryOwnedError(code, None)
            try { @Expect(error.code, code) }
            finally { error.close() }
        }
    }
}
