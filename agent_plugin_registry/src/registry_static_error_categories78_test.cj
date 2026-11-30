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
}
