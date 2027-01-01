package agent_host_runtime

import agent_domain.*
import agent_store.*
import std.unittest.*
import std.unittest.testmacro.*
import oros.json.*
import json_support.*

@Test
class ManagedCanonicalOutputTests {
    @TestCase
    func independentOutputStaysPaidAfterDescriptorRetirement(): Unit {
        let bank = LogicalJsonOwnerBudget(maximumCharged: 16777216)
        let descriptor = bank.acquire(65536)
        let backing = descriptor.deriveRetainedLease()
        let pressure = descriptor.deriveRetainedLease()
        try {
            let output = parseUnifiedJson("{\"nested\":[{\"value\":\"雪\\u0000tail\",\"n\":1.25e-6}],\"ok\":true}")
            let expected = encodeStoredValue(output)
            // Leave less than the scalar writer's temporary 1 MiB.
            pressure.ensureRetainedPeak(15500000)
            var refused = false
            try { let _ = copyManagedCanonicalOutput(output, backing) }
            catch (_: LogicalJsonPayloadError) { refused = true }
            @Expect(refused)
            pressure.close()
            let copied = copyManagedCanonicalOutput(output, backing)
            output.field("nested").getOrThrow().items[0].put("value", textValue("changed"))
            descriptor.close()
            @Expect(encodeStoredValue(copied), expected)
            @Expect(bank.usage()[0], 1)
            @Expect(bank.usage()[1], 16777216)
        } finally { pressure.close(); descriptor.close(); backing.close() }
        @Expect(bank.usage()[0], 0)
        @Expect(bank.usage()[1], 0)
    }
}
