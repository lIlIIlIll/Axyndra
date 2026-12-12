package direct_runtime_sandbox_contract

import yjson_support.*

import yjson.*

import agent_domain.*
import agent_product.*
import model_adapters.*
import tool_runtime.*
import model_fixture_runtime.*
import std.collection.*
import std.env.*
import std.fs.*
import std.time.*

var directRegistryDebt196: ?DirectRegistryCopyDebt196 = None<DirectRegistryCopyDebt196>
// A namespace is imported once per settings root; later checks in the same
// Product reuse the real content digest the host requires.
let directPluginDigests = HashMap<String, String>()

main(): Int64 {
    if (!exists(Path("target"))) { Directory.create("target", recursive: true) }
    let root = Directory.createTemp("target").toString()
    setVariable("DIRECT_RUNTIME_PARENT_SECRET", "direct-runtime-secret-9381")
    try {
        prepare(root)
        runFixtureSandboxEnforced(root)
        // Fixture mode is required for the DAP half: the debug plugin owns the
        // reverse runInTerminal request, so the launch must run in a real
        // Product turn, and only fixture mode provides the scripted model port
        // that turn needs. Tool invocation and the sandbox are unaffected.
        let product = openProduct(config: ProductConfig(
            settingsRoot: root + "/config",
            stateRoot: root + "/state",
            workspaceRoot: root + "/workspace",
            fixture: true,
            approvalMode: ApprovalMode.Yolo,
            asyncEnabled: false
        )).value().getOrThrow()
        runLsp(product, root + "/workspace")
        runDebug(product, root + "/workspace")
        installNativeProcessFamily196(product)
        runHub(product, root + "/workspace")
        expect(product.close().isOk(), "product closes owned runtime resources")
        println("direct runtime sandbox contract passed")
        0
    } finally {
        removeVariable("DIRECT_RUNTIME_PARENT_SECRET")
        let _ = removeIfExists(root, recursive: true)
    }
}

func runFixtureSandboxEnforced(root: String): Unit {
    let product = openProduct(config: ProductConfig(
        settingsRoot: root + "/config",
        stateRoot: root + "/disabled-state",
        workspaceRoot: root + "/workspace",
        fixture: true,
        approvalMode: ApprovalMode.Yolo,
        asyncEnabled: false
    )).value().getOrThrow()
    let encoded = pluginLspHover(product, root + "/workspace", "direct-disabled",
        canonicalize(Path("fixtures/fake_lsp.py")).toString(), "fixture-direct-disabled")
    expect(
        encoded.contains("workspace_ro=true") &&
            encoded.contains("ambient_secret_absent=true") &&
            encoded.contains("resources_bounded=true") &&
            !exists(Path(root + "/workspace/lsp-illegal-write")),
        "fixture direct-process runtimes use the same enforced sandbox as production"
    )
    expect(product.close().isOk(), "fixture product closes")
}

func runLsp(product: ProductRuntime, workspace: String): Unit {
    let encoded = pluginLspHover(product, workspace, "direct-lsp",
        canonicalize(Path("fixtures/fake_lsp.py")).toString(), "direct-lsp-hover")
    expect(
        encoded.contains("workspace_ro=true") &&
            encoded.contains("ambient_secret_absent=true") &&
            encoded.contains("resources_bounded=true") &&
            !exists(Path(workspace + "/lsp-illegal-write")),
        "LSP runs read-only with no ambient secret inheritance and finite process resource limits"
    )
}

func runDebug(product: ProductRuntime, workspace: String): Unit {
    // The migrated DAP path: the debug plugin owns the reverse runInTerminal
    // request, so the launch must run inside a real Product turn. A bare
    // executeCanonicalTool outside a run yields thread.incomplete_tool_round.
    let encoded = pluginDapLifecycle(product, workspace, "direct-debug",
        canonicalize(Path("fixtures/fake_dap.py")).toString(), "direct-debug")
    expect(
        encoded.contains("adapter_ambient_secret_absent=true") &&
            encoded.contains("debuggee_ambient_secret_absent=true") &&
            exists(Path(workspace + "/dap-debuggee-proof")) &&
            !exists(Path("/etc/axyndra-dap-debuggee-proof")),
        "DAP adapter and runInTerminal debuggee inherit no ambient secrets " +
            "and the debuggee remains inside the RW workspace sandbox"
    )
    expect(exists(Path(workspace + "/dap-adapter-proof")),
        "DAP adapter and runInTerminal debuggee run in the RW sandbox")
}

func runHub(product: ProductRuntime, workspace: String): Unit {
    let secret = "direct-runtime-secret-9381"
    let started = requireTool(product.invokeLocalTool(
        SessionId("direct-hub"),
        "plugin.axyndra:workflow.hub_process",
        objectValue([
            ValueField("op", textValue("start")),
            ValueField("name", textValue("sandbox-contract")),
            ValueField("application", textValue("/bin/sh")),
            ValueField("args", listValue([
                textValue("-c"),
                textValue(
                    "printf 'direct-runtime-'; sleep 0.1; " +
                    "printf 'secret-9381\\n'; " +
                    "touch hub-workspace-proof; " +
                    "touch /etc/axyndra-direct-runtime-proof 2>/dev/null || true"
                )
            ])),
            ValueField("secret_env", objectValue([
                ValueField(
                    "APP_TOKEN",
                    textValue("DIRECT_RUNTIME_PARENT_SECRET")
                )
            ])),
            ValueField("pty", boolValue(false)),
            ValueField("network", objectValue([
                ValueField("mode", textValue("denied"))
            ]))
        ])
        ),
        "Hub start"
    )
    expect(
        encodeAgentValue(started.output).contains("sandbox-contract"),
        "Hub starts the sandboxed process"
    )
    sleep(Duration.millisecond * 300)
    let logs = requireTool(product.invokeLocalTool(
        SessionId("direct-hub"),
        "plugin.axyndra:workflow.hub_process_read",
        objectValue([
            ValueField("op", textValue("logs")),
            ValueField("name", textValue("sandbox-contract"))
        ])
        ),
        "Hub logs"
    ).output
    let encodedLogs = encodeAgentValue(logs)
    expect(
        encodedLogs.contains("[REDACTED]") && !encodedLogs.contains(secret) &&
            exists(Path(workspace + "/hub-workspace-proof")) &&
            !exists(Path("/etc/axyndra-direct-runtime-proof")),
        "Hub allows workspace writes, blocks host writes, and redacts split-safe secrets"
    )
    let described = requireTool(product.invokeLocalTool(
        SessionId("direct-hub"),
        "plugin.axyndra:workflow.hub_process_read",
        objectValue([
            ValueField("op", textValue("describe")),
            ValueField("name", textValue("sandbox-contract"))
        ])
        ),
        "Hub describe"
    ).output
    let encodedDescription = encodeAgentValue(described)
    expect(
        encodedDescription.contains("DIRECT_RUNTIME_PARENT_SECRET") &&
            !encodedDescription.contains(secret),
        "Hub persists only secret source bindings, never resolved values"
    )
}

func prepare(root: String): Unit {
    let workspace = root + "/workspace"
    let settings = root + "/config"
    Directory.create(workspace + "/.omp", recursive: true)
    Directory.create(settings, recursive: true)
    let lsp = workspace + "/fake_lsp.py"
    let dap = workspace + "/fake_dap.py"
    File.writeTo(lsp, File.readFrom("fixtures/fake_lsp.py"))
    File.writeTo(dap, File.readFrom("fixtures/fake_dap.py"))
    File.writeTo(workspace + "/sample.resource", "resource\n".toArray())
    File.writeTo(workspace + "/debug-target", "debug\n".toArray())
    File.writeTo(
        workspace + "/lsp.json",
        ("{\"servers\":{\"contract\":{" +
            "\"command\":\"/usr/bin/python3\"," +
            "\"args\":[\"" + lsp + "\"]," +
            "\"fileTypes\":[\".resource\"]," +
            "\"languageId\":\"resource\"," +
            "\"rootMarkers\":[\".\"]}}}").toArray()
    )
    File.writeTo(
        workspace + "/.omp/dap.json",
        ("{\"adapters\":{\"contract\":{" +
            "\"command\":\"/usr/bin/python3\"," +
            "\"args\":[\"" + dap + "\"]," +
            "\"fileTypes\":[\".contract\"]," +
            "\"launchDefaults\":{\"stopOnEntry\":true}," +
            "\"attachDefaults\":{}}}}").toArray()
    )
    File.writeTo(
        settings + "/config.yml",
        "schema_version: 1\ndefault_model: local/product-contract\nasync:\n  enabled: false\n".toArray()
    )
    File.writeTo(
        settings + "/models.yml",
        ("models:\n" +
            "  - id: product-contract\n" +
            "    provider: local\n" +
            "    context_window: 200000\n" +
            "    max_output_tokens: 8192\n" +
            "    thinking:\n" +
            "      mode: none\n").toArray()
    )
    File.writeTo(
        settings + "/providers.yml",
        ("providers:\n" +
            "  - id: local\n" +
            "    provider: custom\n" +
            "    protocol: completions\n" +
            "    dialect: generic_chat\n" +
            "    base_url: http://127.0.0.1:11434\n" +
            "    api_key_env: DIRECT_RUNTIME_UNUSED_PROVIDER_KEY\n").toArray()
    )
}

func expect(condition: Bool, message: String): Unit {
    if (!condition) { throw IllegalStateException(message) }
}

func requireTool(result: Result<ToolResult>, operation: String): ToolResult {
    match (result) {
        case Result.Ok(value) => value
        case Result.Err(error) => throw IllegalStateException(
            operation + " failed: " + error.describe()
        )
    }
}


class DirectRegistryCopyDebt196 {
    let payment: LogicalJsonOwnerReservation
    let previous: ?DirectRegistryCopyDebt196
    init(payment: LogicalJsonOwnerReservation, previous: ?DirectRegistryCopyDebt196) {
        this.payment=payment; this.previous=previous
    }
}
func directRegistryText196(result: PluginRegistryResult<OwnedRegistryUtf8>): String {
    let source=match(result){case PluginRegistryResult.Ok(value)=>value
        case PluginRegistryResult.Err(error)=>error.close();throw IllegalStateException("actual Workflow fixture maintenance failed")}
    try {
        let size=source.byteCount
        if(size<0 || size>(134217728-8192)/64){throw LogicalJsonPayloadError("fixture registry copy exceeds the original shared capacity")}
        let payment=source.deriveCopiedDataPayment(size*64+8192)
        directRegistryDebt196=Some(DirectRegistryCopyDebt196(payment,directRegistryDebt196))
        String.fromUtf8(Array<UInt8>(size,{index=>source.byteAt(index)}))
    } finally {source.close()}
}
func installNativeProcessFamily196(product: ProductRuntime): Unit {
    let record=match(product.importLocalPlugin(getVariable("AXYNDRA_WORKFLOW_PLUGIN_PACKAGE").getOrThrow())){
        case PluginRegistryResult.Ok(value)=>value
        case PluginRegistryResult.Err(error)=>error.close();throw IllegalStateException("actual Workflow fixture maintenance failed")}
    try {
        let namespace=directRegistryText196(record.descriptor.copyText(PluginDescriptorText.Namespace))
        let digest=directRegistryText196(record.descriptor.copyText(PluginDescriptorText.ContentDigest))
        let directory=product.settingsRoot+"/plugins"
        if(!exists(Path(directory))){Directory.create(directory,recursive:true)}
        File.writeTo(directory+"/primitives.json",encodeAgentValue(objectValue([
            ValueField("version",integerValue(1)),ValueField("plugins",listValue([objectValue([
                ValueField("namespace",textValue(namespace)),ValueField("package_digest",textValue(digest)),
                ValueField("tools",listValue([objectValue([ValueField("name",textValue("hub_process_read")),
                    ValueField("profile",textValue("frozen-primitives-v1")),ValueField("services",listValue([textValue("process.observe")])),
                    ValueField("preparation_provider",textValue("prepare_child")),ValueField("invocation_capability",textValue("workspace.read"))]),
                    objectValue([ValueField("name",textValue("hub_process")),
                    ValueField("profile",textValue("frozen-primitives-v1")),ValueField("services",listValue([textValue("process.service")])),
                    ValueField("preparation_provider",textValue("prepare_child")),ValueField("invocation_capability",textValue("process.spawn"))])]))])]))])).toArray())
        match(product.setPluginEnabled(namespace,true)){
            case PluginRegistryResult.Ok(value)=>value.close()
            case PluginRegistryResult.Err(error)=>error.close();throw IllegalStateException("actual Workflow fixture maintenance failed")}
    }finally{record.close()}
}

// Shared lifecycle document writer: preserve every other operator namespace.
class DirectPluginLifecycle {
    static func write(product: ProductRuntime, entry: AgentValue): Unit {
        let namespace = httpIntentText(entry, "namespace")
        let directory = product.settingsRoot + "/plugins"
        if (!exists(Path(directory))) { Directory.create(directory, recursive: true) }
        let document = objectValue([ValueField("version", integerValue(1)),
            ValueField("plugins", listValue([entry]))])
        let path = directory + "/lifecycle.json"
        if (exists(Path(path))) {
            let original = parseUnifiedJson(String.fromUtf8(File.readFrom(path)), maxBytes: 1048576)
            expect(original.field("version").getOrThrow().asNumberText() == "1" &&
                original.field("plugins").getOrThrow().unifiedKind == ValueKind.List,
                "actual operator lifecycle shape")
            let retained = ArrayList<AgentValue>()
            for (candidate in original.field("plugins").getOrThrow().items
                where httpIntentText(candidate, "namespace") != namespace) { retained.add(candidate) }
            retained.add(entry)
            document.put("plugins", listValue(retained.toArray()))
        }
        File.writeTo(path, stringifyUnifiedJson(document).toArray())
    }
    static func service(id: String, adapter: String, workspaceMode: String,
        outputBytes: Int64): AgentValue {
        objectValue([
            ValueField("id", textValue(id)), ValueField("executable", textValue("/usr/bin/python3")),
            ValueField("arguments", listValue([textValue("-u"), textValue(adapter)])),
            ValueField("read_only_mounts", listValue([textValue(Path(adapter).parent.toString())])),
            ValueField("workspace_mode", textValue(workspaceMode)),
            ValueField("network", networkPolicyCanonicalValue(NetworkPolicy(NetworkPolicyMode.Denied))),
            ValueField("resources", objectValue([
                ValueField("max_output_bytes", integerValue(outputBytes)),
                ValueField("address_space_bytes", integerValue(536870912)),
                ValueField("file_size_bytes", integerValue(16777216)),
                ValueField("open_files", integerValue(64)), ValueField("processes", integerValue(8)),
                ValueField("cpu_seconds", integerValue(10))])),
            ValueField("lifetime_ms", integerValue(180000)),
            ValueField("max_input_bytes", integerValue(16777216)),
            ValueField("max_output_bytes", integerValue(outputBytes)),
            ValueField("startup", objectValue([
                ValueField("timeout_ms", integerValue(30000)),
                ValueField("max_input_bytes", integerValue(65536)),
                ValueField("max_output_bytes", integerValue(65536)),
                ValueField("max_writes", integerValue(8))])),
            ValueField("environment", objectValue([])), ValueField("credential_refs", listValue([]))])
    }
    static func capabilities(): CapabilitySet {
        CapabilitySet(values: [
            Capability(CapabilityKind.WorkspaceRead), Capability(CapabilityKind.WorkspaceWrite),
            Capability(CapabilityKind.ProcessSpawn), Capability(CapabilityKind.NetworkAccess),
            Capability(CapabilityKind.ExtensionInvoke), Capability(CapabilityKind.PeerMessage),
            Capability(CapabilityKind.Delegate)])
    }
    static func install(product: ProductRuntime, variable: String, namespace: String): String {
        let digest = match (product.importLocalPlugin(getVariable(variable).getOrThrow())) {
            case PluginRegistryResult.Ok(record) =>
                try {
                    expect(directRegistryText196(record.descriptor.copyText(PluginDescriptorText.Namespace)) == namespace,
                        "installed standalone " + namespace + " artifact required")
                    directRegistryText196(record.descriptor.copyText(PluginDescriptorText.ContentDigest))
                } finally { record.close() }
            case PluginRegistryResult.Err(error) =>
                let code = error.code; error.close()
                if (code != "plugin.duplicate_namespace") { throw IllegalStateException(code) }
                match (directPluginDigests.get(namespace)) {
                    case Some(value) => value
                    case None => throw IllegalStateException("installed " + namespace + " digest is unavailable")
                }
        }
        directPluginDigests[namespace] = digest
        match (product.setPluginEnabled(namespace, true)) {
            case PluginRegistryResult.Ok(value) => value.close()
            case PluginRegistryResult.Err(error) =>
                let code = error.code; error.close(); throw IllegalStateException(code)
        }
        digest
    }
    static func start(product: ProductRuntime, thread: String, namespace: String): Unit {
        match (product.startPluginService(SessionId(thread), namespace, "stdio", "session",
            approvalDecision: ApprovalDecision.Approve,
            budget: ExecutionBudget(maxToolCalls: 1, maxConcurrentTools: 1))) {
            case Result.Ok(ToolInvocationResult.Completed(value)) =>
                try { if (value.isError) { throw IllegalStateException("actual " + namespace + " service startup failed") } }
                finally { value.releasePayload() }
            case Result.Ok(_) => throw IllegalStateException("actual " + namespace + " service startup did not complete")
            case Result.Err(error) => throw IllegalStateException(error.code)
        }
    }
    static func stop(product: ProductRuntime, thread: String, namespace: String): Unit {
        let _ = product.stopPluginService(SessionId(thread), namespace, "stdio")
        let deadline = MonoTime.now() + Duration.second * 15
        while (MonoTime.now() < deadline) {
            var held = false
            for (status in product.pluginServiceStatuses() where !status.field("cleanup_acknowledged").getOrThrow().asBool()) { held = true }
            if (!held) { return }
            sleep(Duration.millisecond * 10)
        }
        throw IllegalStateException(namespace + " service retains actual cleanup ownership")
    }
    static func call(product: ProductRuntime, thread: String, tool: String, callId: String,
        input: AgentValue): AgentValue {
        match (product.vnext.executeCanonicalTool(SessionId(thread), capabilities(),
            ToolCall(callId, tool, input), budget: ExecutionBudget(maxToolCalls: 32, maxConcurrentTools: 1))) {
            case Result.Ok(ToolInvocationResult.Completed(value)) =>
                try {
                    if (value.isError) { throw IllegalStateException(tool + " reported an error") }
                    value.output
                } finally { value.releasePayload() }
            case Result.Ok(_) => throw IllegalStateException(tool + " did not complete")
            case Result.Err(error) => throw IllegalStateException(tool + " failed: " + error.describe())
        }
    }
}

// One installed Native LSP service, one hover call (read-only workspace).
func pluginLspHover(product: ProductRuntime, workspace: String, thread: String,
    adapter: String, callId: String): String {
    let namespace = "axyndra:lsp"
    let digest = DirectPluginLifecycle.install(product, "AXYNDRA_LSP_PLUGIN_PACKAGE", namespace)
    DirectPluginLifecycle.write(product, objectValue([
        ValueField("namespace", textValue(namespace)), ValueField("package_digest", textValue(digest)),
        ValueField("configuration", objectValue([ValueField("version", integerValue(1)),
            ValueField("root_uri", textValue("file://" + workspace)), ValueField("language_id", textValue("resource")),
            ValueField("initialization_options", objectValue([])), ValueField("settings", objectValue([])),
            ValueField("request_timeout_ms", integerValue(10000))])),
        ValueField("max_instances", integerValue(2)),
        ValueField("services", listValue([DirectPluginLifecycle.service("stdio", adapter, "workspace_readonly", 16777216)]))]))
    DirectPluginLifecycle.start(product, thread, namespace)
    let uri = "file://" + workspace + "/sample.resource"
    let input = objectValue([
        ValueField("documents", listValue([objectValue([ValueField("uri", textValue(uri)),
            ValueField("version", integerValue(1)), ValueField("text", textValue("resource\n"))])])),
        ValueField("params", objectValue([ValueField("textDocument", objectValue([ValueField("uri", textValue(uri))])),
            ValueField("position", objectValue([ValueField("line", integerValue(0)), ValueField("character", integerValue(0))]))])),
        ValueField("method", textValue(""))])
    let output = DirectPluginLifecycle.call(product, thread, "plugin." + namespace + ".service.stdio.hover", callId, input)
    DirectPluginLifecycle.stop(product, thread, namespace)
    encodeAgentValue(output)
}

// The DAP launch must run inside a real Product turn: the debug plugin owns the
// reverse runInTerminal request, which the plain session path refuses.
func pluginDapLifecycle(product: ProductRuntime, workspace: String, thread: String,
    adapter: String, callId: String): String {
    let namespace = "axyndra:dap"
    let digest = DirectPluginLifecycle.install(product, "AXYNDRA_DAP_PLUGIN_PACKAGE", namespace)
    DirectPluginLifecycle.write(product, objectValue([
        ValueField("namespace", textValue(namespace)), ValueField("package_digest", textValue(digest)),
        ValueField("configuration", objectValue([
            ValueField("transport", textValue("managed_channel_owned")),
            ValueField("adapter", textValue("contract")),
            ValueField("launch", objectValue([ValueField("stopOnEntry", boolValue(true))])),
            ValueField("attach", objectValue([]))])),
        ValueField("max_instances", integerValue(2)),
        ValueField("services", listValue([DirectPluginLifecycle.service("stdio", adapter, "workspace_readwrite", 16777216)]))]))
    DirectPluginLifecycle.start(product, thread, namespace)
    let tool = "plugin." + namespace + ".service.stdio.debug"
    let session = product.applicationSession(sessionId: Some(SessionId(thread)))
    product.fixtureProbe.getOrThrow().enqueueToolCallReply(callId, tool, objectValue([
        ValueField("action", textValue("launch")),
        ValueField("program", textValue("debug-target")),
        ValueField("adapter", textValue("contract")),
        ValueField("timeout", integerValue(10))]))
    let waiting = match (session.submit("Launch the declared DAP debug target.")) {
        case Result.Ok(value) => value
        case Result.Err(error) => throw IllegalStateException("DAP submit failed: " + error.code + " " + error.message)
    }
    let approval = match (waiting.approval) {
        case Some(_) => session.approval().getOrThrow()
        case None => throw IllegalStateException("debug launch did not request approval")
    }
    let completed = match (session.decide(approval.operationId.value, ApprovalDecision.Approve)) {
        case Result.Ok(value) => value
        case Result.Err(error) => throw IllegalStateException("DAP approval failed: " + error.code + " " + error.message)
    }
    expect(completed.snapshot.isSome() && completed.snapshot.getOrThrow().status == RunState.Completed,
        "approved DAP launch runs through the real Product process host")
    let output = DirectPluginLifecycle.call(product, thread, tool, callId + "-output",
        objectValue([ValueField("action", textValue("output"))]))
    let encoded = encodeAgentValue(output)
    let _ = DirectPluginLifecycle.call(product, thread, tool, callId + "-terminate",
        objectValue([ValueField("action", textValue("terminate")), ValueField("timeout", integerValue(5))]))
    DirectPluginLifecycle.stop(product, thread, namespace)
    encoded
}
