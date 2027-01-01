package agent_host_runtime

import agent_domain.*
import std.unittest.*
import std.unittest.testmacro.*
import oros.json.*
import json_support.*

private func processObservationSelection197(services: Array<String>, invocation!: String = "workspace.read"): AgentValue {
    objectValue([ValueField("version", integerValue(1)), ValueField("plugins", listValue([objectValue([
        ValueField("namespace", textValue("axyndra:workflow")),
        ValueField("package_digest", textValue("sha256:" + modelPolicySha256Text("observation-package-197"))),
        ValueField("tools", listValue([objectValue([ValueField("name", textValue("observe197")),
            ValueField("profile", textValue("frozen-primitives-v1")), ValueField("preparation_provider", textValue("prepare197")),
            ValueField("services", listValue(services.map { value => textValue(value) })),
            ValueField("invocation_capability", textValue(invocation))])]))])]))])
}
private func processObservationSelectionAccepted197(services: Array<String>, invocation!: String = "workspace.read"): Bool {
    hostPrimitiveSelections111(processObservationSelection197(services, invocation: invocation), "axyndra:workflow",
        "sha256:" + modelPolicySha256Text("observation-package-197")).isOk()
}

@Test
class ActualProcessObservationSelection197Tests {
    @TestCase
    func payloadSelectionRequiresExactObserverAndValidLimits(): Unit {
        let accepted = { service: String, contribution: String, size: Int64 =>
            let selection = processObservationSelection197([service], invocation:
                if (service == "process.observe") { "workspace.read" } else { "process.spawn" })
            let tool = selection.field("plugins").getOrThrow().items[0].field("tools").getOrThrow().items[0]
            let profile = OrdinaryToolPayloadLimits(contribution).value()
            profile.put("max_service_response_bytes", integerValue(size))
            tool.put("tool_payload_limits", profile)
            hostPrimitiveSelections111(selection, "axyndra:workflow",
                "sha256:" + modelPolicySha256Text("observation-package-197")).isOk()
        }
        @Expect(accepted("process.observe", "observe197", 1114112))
        @Expect(!accepted("process.observe", "foreign", 1114112))
        @Expect(!accepted("process.service", "observe197", 1114112))
        @Expect(!accepted("process.observe", "observe197", 1114113))
    }
    @TestCase
    func exactObserverSelectionsRespectClosedServiceInventory(): Unit {
        @Expect(processObservationSelectionAccepted197(["process.observe"]))
        @Expect(processObservationSelectionAccepted197(["process.observe"], invocation: "extension.invoke"))
        @Expect(processObservationSelectionAccepted197(["peer.list", "peer.receive"]))
        @Expect(processObservationSelectionAccepted197(["peer.list", "peer.receive", "job.list"]))
        @Expect(!processObservationSelectionAccepted197(["peer.list", "peer.receive", "peer.list"]))
        @Expect(processObservationSelectionAccepted197(["process.service"], invocation: "process.spawn"))
    }
    @TestCase
    func observersAndWriteServicesRequireTheirOwnExclusiveContribution(): Unit {
        for (other in ["peer.list", "job.wait", "process.service", "child.start", "child.result.write"]) {
            @Expect(!processObservationSelectionAccepted197(["process.observe", other]))
            @Expect(!processObservationSelectionAccepted197([other, "process.observe"]))
        }
        @Expect(!processObservationSelectionAccepted197(["process.observe", "process.observe"]))
        @Expect(!processObservationSelectionAccepted197(["process.service", "peer.list"], invocation: "process.spawn"))
    }
    @TestCase
    func observerMappingCannotClaimSpawnDelegateOrAnUnknownPrimitive(): Unit {
        @Expect(!processObservationSelectionAccepted197(["process.observe"], invocation: "process.spawn"))
        @Expect(!processObservationSelectionAccepted197(["process.observe"], invocation: "delegate"))
        @Expect(!processObservationSelectionAccepted197(["process.observe"], invocation: "peer.message"))
        @Expect(!processObservationSelectionAccepted197(["process.observe.unknown"]))
        @Expect(!processObservationSelectionAccepted197(["process.service"], invocation: "workspace.read"))
    }
}
