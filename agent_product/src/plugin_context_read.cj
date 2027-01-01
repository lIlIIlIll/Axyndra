package agent_product

import agent_host_runtime
import agent_host_runtime.*

import agent_domain.*
import agent_runtime.*
import tool_runtime.*
import std.collection.*
import std.convert.*
import std.fs.*
import std.sync.*
import oros.json.*
import json_support.*

func prepareProductContextRead(host: ProductJavaScriptPluginHost, context: ToolInvocationContext,
    call: ToolCall): Result<AgentValue> {
    agent_host_runtime.hostPrepareContextRead(host, context, call)
}

func productContextReadCapabilities(call: ToolCall): Array<Capability> {
    withToolResolverInput(call, resolverContextReadCapabilities)
}

func productContextReadApproval(call: ToolCall): ToolApprovalMetadata {
    withToolResolverInput(call, resolverContextReadApproval)
}

func registerProductContextRead(catalog: ToolCatalog, host: ProductJavaScriptPluginHost,
    operations: OperationRuntimePort, documentObserver!: ?PluginDocumentReadObserver = None,
    payloadArtifacts!: ?ProductArtifactStore = None): Result<Unit> {
    agent_host_runtime.hostRegisterContextRead(catalog, host, operations, documentObserver: documentObserver, payloadArtifacts: payloadArtifacts)
}
