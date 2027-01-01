package agent_app

import agent_domain.*
import agent_product.*
import std.collection.*
import oros.json.*
import json_support.*

func printToolsHelp(io!: CliIo180 = consoleCliIo180): Unit {
    io.println("axyndra tools list")
    io.println("axyndra tools inspect <tool-name>")
    io.println("axyndra tools invoke <tool-name> '<JSON object>'")
    io.println("Tools use the configured policy and canonical Direct invocation pipeline.")
    io.println("An approval requirement is reported without executing the tool.")
}

func runToolsCli(product: ProductRuntime, session: ApplicationSession, arguments: Array<String>,
    io!: CliIo180 = consoleCliIo180): Int64 {
    if (arguments.isEmpty() || (arguments.size == 1 &&
        (arguments[0] == "--help" || arguments[0] == "-h"))) {
        printToolsHelp(io: io)
        return 0
    }
    if (arguments.size == 1 && arguments[0] == "list") {
        let values = ArrayList<AgentValue>()
        for (tool in session.tools()) {
            values.add(objectValue([
                ValueField("name", textValue(tool.name)),
                ValueField("description", textValue(tool.description))
            ]))
        }
        io.println(stringifyUnifiedJson(listValue(values.toArray())))
        return 0
    }
    if (arguments.size == 2 && arguments[0] == "inspect") {
        for (tool in session.tools() where tool.name == arguments[1]) {
            io.println(stringifyUnifiedJson(objectValue([
                ValueField("name", textValue(tool.name)),
                ValueField("description", textValue(tool.description)),
                ValueField("parameters", tool.inputSchema)
            ])))
            return 0
        }
        printError(AgentError(AgentErrorKind.Configuration, "tool.unavailable",
            "tool is not available in the current contribution catalog",
            fields: [ErrorField("tool", arguments[1])]), io: io)
        return 1
    }
    if (arguments.size != 3 || arguments[0] != "invoke" ||
        arguments[1].size == 0 || arguments[1].size > 256 || arguments[2].size > 65536) {
        io.eprintln("error: expected tools list, inspect <name>, or invoke <name> '<JSON object>' (up to 64 KiB)")
        return 2
    }
    let input = try { parseUnifiedJson(arguments[2], maxBytes: 65536, maxDepth: 32) }
        catch (_: Exception) {
            io.eprintln("error: tool arguments must be bounded valid JSON")
            return 2
        }
    if (input.unifiedKind != ValueKind.Object) {
        io.eprintln("error: tool arguments must be a JSON object")
        return 2
    }
    // This CLI frontend owns a fresh session. Bind it before effects so a
    // later ACP resume can verify its real workspace, never a caller-supplied
    // replacement for an empty binding.
    match (product.setSessionWorkspace(session.id())) {
        case Result.Err(error) => printError(error, io: io); return 1
        case Result.Ok(_) => ()
    }
    match (product.vnext.javascriptPlugins.withCliProcessWorkers180(session.id().value, arguments[1],
        { => invokeCliTool180(session, arguments[1], input, io) })) {
        case Result.Err(error) => printError(error, io: io); 1
        case Result.Ok(status) => status
    }
}

private func invokeCliTool180(session: ApplicationSession, name: String, input: AgentValue, io: CliIo180): Int64 {
    match (session.invokeLocalTool(name, input)) {
        case Result.Err(error) =>
            printError(error, io: io)
            1
        case Result.Ok(result) => try {
            io.println(stringifyUnifiedJson(result.output))
            if (result.isError) { 1 } else { 0 }
        } finally { result.releasePayload() }
    }
}
