package mcp4cj

import oros.bytes.ByteView
import oros.concurrent.{CancellationSource as OrosCancellationSource, ScopeTask, spawnScoped}
import oros.http.{Http1BodyFraming, Http1ChunkException, Http1ConnectionOwnership, Http1FramingException,
    Http1MessageBody, Http1ParseException, Http1Release, Http1ServerConnection, Http1ServerResponse,
    HttpDuplex, HttpHeader as OrosHeader, HttpHeaders as OrosHeaders, HttpHeadersBuilder as OrosHeadersBuilder,
    HttpLimits}
import oros.http.sse.{SseDecoder, SseLimits, SseException, SseErrorCode}
import oros.io.{DirectReader, EngineLimits, IOErrorKind, IOException as OrosIOException, IOOptions}
import oros.json.*
import oros.net.TcpConnection
import oros.time.{Clock, WakeToken}
import oros_linux.LinuxStreamEngine
import oros_linux.net.{LinuxNetworkEngine, LinuxTcpListener}
import json_support.*
import jsonrpc4cj.*
import process4cj.*
import std.collection.*
import std.io.*
import std.net.IPSocketAddress
import std.random.*
import std.sync.*

private func mcpContentType(value: String): String {
    try {
        let fields = OrosHeaders(entries: [OrosHeader("content-type", value)])
        if (fields.hasMediaType("application", "json")) { return "application/json" }
        if (fields.hasMediaType("text", "event-stream")) { return "text/event-stream" }
    } catch (_: IllegalArgumentException) {
        return ""
    }
    ""
}

public class McpHttpHeader {
    public let name: String
    public let value: String
    public init(name: String, value: String) {
        if (!validHttpToken(name) || !validHttpValue(value)) {
            throw IllegalArgumentException("invalid MCP HTTP header")
        }
        this.name = name; this.value = value
    }
}

// Allow a full JSON frame plus "data: " and a terminator for each field,
// and a final blank line. This restriction is specific to HTTP SSE, not stdio.
private const SSE_MAX_FIELDS: Int64 = 65536
private const SSE_FRAMING_BYTES: Int64 = 7 * SSE_MAX_FIELDS + 1
private const SSE_MAX_JSON_BYTES: Int64 = 16 * 1024 * 1024 - SSE_FRAMING_BYTES

public class McpStreamableHttpClientConfig {
    public let url: String
    public let bearerToken: String
    public let headers: Array<McpHttpHeader>
    public let origin: String
    public let preferSse: Bool
    public let proxyUrl: String
    public let framing: McpFramingConfig
    public init(
        url: String,
        bearerToken!: String = "",
        headers!: Array<McpHttpHeader> = [],
        origin!: String = "",
        preferSse!: Bool = false,
        proxyUrl!: String = "",
        framing!: McpFramingConfig = McpFramingConfig()
    ) {
        if (framing.maxFrameBytes > SSE_MAX_JSON_BYTES) {
            throw IllegalArgumentException("MCP HTTP frame limit exceeds SSE capacity")
        }
        if (!secureMcpHttpUrl(url) || !validHttpValue(bearerToken) ||
            (origin != "" && !secureMcpHttpOrigin(origin)) ||
            (proxyUrl != "" && !loopbackMcpProxy(proxyUrl))) {
            throw IllegalArgumentException("invalid MCP Streamable HTTP client configuration")
        }
        for (header in headers where reservedMcpHeader(header.name)) {
            throw IllegalArgumentException("custom header replaces an MCP protocol header")
        }
        this.url = url; this.bearerToken = bearerToken; this.headers = headers
        this.origin = origin; this.preferSse = preferSse; this.proxyUrl = proxyUrl
        this.framing = framing
    }
}

public class McpStreamableHttpServerConfig {
    public let bindHost: String
    public let port: Int64
    public let bearerToken: String
    public let originAllowlist: Array<String>
    public let maxConcurrentRequests: Int64
    public let framing: McpFramingConfig
    public init(
        bindHost!: String = "127.0.0.1",
        port!: Int64 = 0,
        bearerToken!: String = "",
        originAllowlist!: Array<String> = [],
        maxConcurrentRequests!: Int64 = 16,
        framing!: McpFramingConfig = McpFramingConfig()
    ) {
        if (bindHost.trimAscii() == "" || port < 0 || port > 65535 ||
            maxConcurrentRequests <= 0 || !validHttpValue(bearerToken)) {
            throw IllegalArgumentException("invalid MCP Streamable HTTP server configuration")
        }
        if (!loopbackMcpHost(bindHost) && bearerToken == "") {
            throw IllegalArgumentException("non-loopback MCP HTTP requires bearer authentication")
        }
        for (origin in originAllowlist where !secureMcpHttpOrigin(origin)) {
            throw IllegalArgumentException("invalid MCP HTTP origin allowlist")
        }
        this.bindHost = bindHost; this.port = port; this.bearerToken = bearerToken
        this.originAllowlist = originAllowlist; this.maxConcurrentRequests = maxConcurrentRequests
        this.framing = framing
    }
}

class McpHttpActiveRequest {
    let id: ?JsonRpcId
    let client: McpHttpExchange
    var response: ?McpHttpExchangeResponse = None
    var cancelled = false
    init(id: ?JsonRpcId, client: McpHttpExchange) { this.id = id; this.client = client }
}

class McpHttpServerReservation {
    let owner: String
    let id: JsonRpcId
    init(owner: String, id: JsonRpcId) { this.owner = owner; this.id = id }
}

class McpHttpServerSubscription {
    let owner: String
    let id: JsonRpcId
    let stream: McpSubscriptionSseInput
    init(owner: String, id: JsonRpcId, stream: McpSubscriptionSseInput) {
        this.owner = owner; this.id = id; this.stream = stream
    }
}

// MCP 2026-07-28 transport used by the project is request-scoped and
// stateless: every message is a POST and SSE is a response representation.
public class StreamableHttpMcpTransport <: McpTransport {
    private let config: McpStreamableHttpClientConfig
    private let port: McpHttpExchangePort
    private let lifecycle = McpLifecycle()
    private let activeLock = Mutex()
    private let active = ArrayList<McpHttpActiveRequest>()
    private let toolLock = Mutex()
    private let tools = ArrayList<McpTool>()
    private let clientInstanceId = newMcpHttpClientInstanceId()
    private let preparedSeal = McpPreparedHttpSeal()

    public init(config: McpStreamableHttpClientConfig) {
        this.config = config
        this.port = OrosMcpHttpExchangePort(config.proxyUrl)
        let _ = lifecycle.transition(McpLifecycleState.Starting)
        let _ = lifecycle.transition(McpLifecycleState.Ready)
    }
    public init(config: McpStreamableHttpClientConfig, port: McpHttpExchangePort) {
        this.config = config
        this.port = port
        let _ = lifecycle.transition(McpLifecycleState.Starting)
        let _ = lifecycle.transition(McpLifecycleState.Ready)
    }
    public func kind(): McpTransportKind { McpTransportKind.StreamableHttp }
    public func state(): McpLifecycleState { lifecycle.state() }

    public func request(request: JsonRpcRequest): McpResult<JsonRpcResponse> {
        requestWithNotifications(request, {_ =>})
    }

    public func requestWithNotifications(
        request: JsonRpcRequest,
        notificationSink: (JsonRpcNotification) -> Unit
    ): McpResult<JsonRpcResponse> {
        requestExact(request, None, notificationSink)
    }

    public func freezePrepared(prepared: McpPreparedToolCall): McpResult<McpPreparedToolCall> {
        if (state() != McpLifecycleState.Ready) {
            return httpMcpFailure<McpPreparedToolCall>(McpErrorKind.Lifecycle, "mcp.http_not_ready",
                "MCP HTTP transport is not ready", retrySafe: true)
        }
        let request = prepared.request()
        match (buildRequest(JsonRpcEnvelope.Request(request), request.method, request.params,
            exactBody: Some(prepared.rpcJson))) {
            case McpResult.Err(error) => McpResult.Err(error)
            case McpResult.Ok(value) => McpResult.Ok(prepared.withHttp(preparedSeal, value))
        }
    }

    public func requestPrepared(
        prepared: McpPreparedToolCall, notificationSink: (JsonRpcNotification) -> Unit
    ): McpResult<JsonRpcResponse> {
        let frozen = match (prepared.httpFor(preparedSeal)) {
            case Some(value) => value
            case None => return httpMcpFailure<JsonRpcResponse>(McpErrorKind.Lifecycle,
                "mcp.prepared_http_transport_mismatch", "prepared HTTP request belongs to another transport", retrySafe: false)
        }
        requestExact(prepared.request(), Some(prepared.rpcJson), notificationSink, frozen: Some(frozen))
    }

    private func requestExact(
        request: JsonRpcRequest, exactBody: ?String, notificationSink: (JsonRpcNotification) -> Unit,
        frozen!: ?McpHttpExchangeRequest = None
    ): McpResult<JsonRpcResponse> {
        match (post(
            JsonRpcEnvelope.Request(request), request.method, request.params, Some(request.id),
            notificationSink: notificationSink, exactBody: exactBody, frozen: frozen
        )) {
            case McpResult.Ok(Some(response)) => McpResult.Ok(response)
            case McpResult.Ok(None) => httpMcpFailure<JsonRpcResponse>(
                McpErrorKind.Protocol, "mcp.http_response_missing",
                "MCP HTTP request completed without a response", retrySafe: false
            )
            case McpResult.Err(error) => McpResult.Err(error)
        }
    }

    public func openSubscription(request: JsonRpcRequest): McpResult<McpSubscriptionHandle> {
        if (request.method != MCP_METHOD_SUBSCRIPTIONS_LISTEN) {
            return invalidMcp<McpSubscriptionHandle>("mcp.subscription_method_invalid", "subscription request method is invalid")
        }
        let prepared = match (prepare(
            JsonRpcEnvelope.Request(request), request.method, request.params,
            preferSse: true, subscription: true
        )) {
            case McpResult.Ok(value) => value
            case McpResult.Err(error) => return McpResult.Err(error)
        }
        let client = prepared
        let activeRequest = McpHttpActiveRequest(Some(request.id), client)
        if (!addActive(activeRequest)) {
            try { client.close() } catch (_: Exception) {}
            return cancelledHttpMcp<McpSubscriptionHandle>()
        }
        try {
            let response = client.send()
            if (!retainResponse(activeRequest, response)) {
                try { response.close() } catch (_: Exception) {}
                try { client.close() } catch (_: Exception) {}
                removeActive(activeRequest)
                return cancelledHttpMcp<McpSubscriptionHandle>()
            }
            let contentType = mcpContentType(response.contentType)
            if (Int64(response.status) < 200 || Int64(response.status) >= 300 || contentType != "text/event-stream") {
                let details = match (readMcpHttpBody(McpClientResponseInput(response.body), response.bodySize, config.framing.maxFrameBytes)) {
                    case McpResult.Ok(value) => value
                    case McpResult.Err(_) => ""
                }
                try { response.close() } catch (_: Exception) {}; try { client.close() } catch (_: Exception) {}
                removeActive(activeRequest)
                if (contentType == "application/json" && details != "") {
                    match (decodeMcpHttpSubscriptionRejection(details, request.id, config.framing.maxFrameBytes)) {
                        case McpResult.Ok(error) => return McpResult.Err(error)
                        case McpResult.Err(_) => ()
                    }
                }
                return httpMcpFailure<McpSubscriptionHandle>(
                    McpErrorKind.Protocol, "mcp.http_subscription_response_invalid",
                    "subscriptions/listen requires a successful SSE response; status=" +
                        response.status.toString() + " content-type=" + contentType + " body=" + details,
                    retrySafe: true
                )
            }
            let stream = McpSseReader(McpClientResponseInput(response.body), config.framing.maxFrameBytes)
            let first = match (stream.nextEnvelope()) {
                case McpResult.Ok(Some(value)) => value
                case McpResult.Ok(None) =>
                    try { response.close() } catch (_: Exception) {}; try { client.close() } catch (_: Exception) {}
                    removeActive(activeRequest)
                    return httpMcpFailure<McpSubscriptionHandle>(McpErrorKind.Transport, "mcp.http_subscription_eof", "subscription closed before acknowledgement", retrySafe: true)
                case McpResult.Err(error) =>
                    try { response.close() } catch (_: Exception) {}; try { client.close() } catch (_: Exception) {}
                    removeActive(activeRequest); return McpResult.Err(error)
            }
            let acknowledgement = match (first) {
                case JsonRpcEnvelope.Notification(value) => if (value.method == MCP_NOTIFICATION_SUBSCRIPTION_ACKNOWLEDGED) {
                    if (!notificationBelongsToSubscription(value, request.id)) {
                        try { response.close() } catch (_: Exception) {}; try { client.close() } catch (_: Exception) {}
                        removeActive(activeRequest)
                        return invalidMcp<McpSubscriptionHandle>(
                            "mcp.subscription_id_mismatch", "subscription acknowledgement omitted or changed subscriptionId"
                        )
                    }
                    match (decodeMcpSubscriptionFilter(value.params)) {
                        case McpResult.Ok(filter) => filter
                        case McpResult.Err(error) =>
                            try { response.close() } catch (_: Exception) {}; try { client.close() } catch (_: Exception) {}
                            removeActive(activeRequest); return McpResult.Err(error)
                    }
                } else {
                    try { response.close() } catch (_: Exception) {}; try { client.close() } catch (_: Exception) {}
                    removeActive(activeRequest)
                    return invalidMcp<McpSubscriptionHandle>("mcp.subscription_ack_missing", "first subscription event must be acknowledged")
                }
                case _ =>
                    try { response.close() } catch (_: Exception) {}; try { client.close() } catch (_: Exception) {}
                    removeActive(activeRequest)
                    return invalidMcp<McpSubscriptionHandle>("mcp.subscription_ack_missing", "first subscription event must be an acknowledgement notification")
            }
            McpResult.Ok(HttpMcpSubscriptionHandle(
                request.id, acknowledgement, response, client, stream,
                { => removeActive(activeRequest) },
                { => let _ = closeHttpSubscription(request) }
            ))
        } catch (tlsError: McpTlsFailure) {
            try { client.close() } catch (_: Exception) {}; removeActive(activeRequest)
            if (isHttpCancelled(activeRequest)) { return cancelledHttpMcp<McpSubscriptionHandle>() }
            httpMcpFailure<McpSubscriptionHandle>(McpErrorKind.Transport, tlsError.code, tlsError.message, retrySafe: false)
        } catch (_: Exception) {
            try { client.close() } catch (_: Exception) {}; removeActive(activeRequest)
            if (isHttpCancelled(activeRequest)) { return cancelledHttpMcp<McpSubscriptionHandle>() }
            httpMcpFailure<McpSubscriptionHandle>(McpErrorKind.Transport, "mcp.http_subscription_open_failed", "MCP HTTP subscription exchange failed", retrySafe: true)
        }
    }

    public func notify(notification: JsonRpcNotification): McpResult<Unit> {
        match (post(JsonRpcEnvelope.Notification(notification), notification.method, notification.params, None)) {
            case McpResult.Ok(_) => McpResult.Ok(())
            case McpResult.Err(error) => McpResult.Err(error)
        }
    }

    private func closeHttpSubscription(request: JsonRpcRequest): McpResult<Unit> {
        notify(JsonRpcNotification(MCP_METHOD_CANCELLED, params: jsonObject([
            JsonObjectEntry("requestId", requestIdValue(request.id)),
            JsonObjectEntry("reason", jsonString("subscription closed by caller")),
            JsonObjectEntry("_meta", mcpObject(request.params, "_meta"))
        ])))
    }

    public func cancel(
        requestId: JsonRpcId,
        reason: String,
        meta: McpRequestMeta
    ): McpResult<Unit> {
        let matches = ArrayList<McpHttpActiveRequest>()
        activeLock.lock(); try {
            for (item in active) {
                match (item.id) {
                    case Some(id) => if (sameJsonRpcId(id, requestId)) {
                        item.cancelled = true; matches.add(item)
                    }
                    case None => ()
                }
            }
        } finally { activeLock.unlock() }
        let notified = notify(mcpCancellationNotification(requestId, reason, meta: meta))
        for (item in matches) { closeHttpActive(item) }
        notified
    }

    public func registerTools(values: Array<McpTool>): McpResult<Unit> {
        toolLock.lock()
        try {
            for (tool in values) {
                var found = false
                for (index in 0..tools.size where tools[index].name == tool.name) {
                    tools[index] = tool; found = true; break
                }
                if (!found) { tools.add(tool) }
            }
            McpResult.Ok(())
        } finally { toolLock.unlock() }
    }

    public func close(): McpResult<Unit> {
        let current = state()
        if (current == McpLifecycleState.Stopped) { return McpResult.Ok(()) }
        if (current != McpLifecycleState.Stopping) { let _ = lifecycle.transition(McpLifecycleState.Stopping) }
        let requests = activeSnapshot()
        for (item in requests) { activeLock.lock(); try { item.cancelled = true } finally { activeLock.unlock() }; closeHttpActive(item) }
        let _ = lifecycle.transition(McpLifecycleState.Stopped)
        McpResult.Ok(())
    }

    private func post(
        envelope: JsonRpcEnvelope,
        operation: String,
        params: JsonNode,
        expectedId: ?JsonRpcId,
        notificationSink!: (JsonRpcNotification) -> Unit = { _ => },
        exactBody!: ?String = None,
        frozen!: ?McpHttpExchangeRequest = None
    ): McpResult<?JsonRpcResponse> {
        if (state() != McpLifecycleState.Ready) {
            return httpMcpFailure<?JsonRpcResponse>(McpErrorKind.Lifecycle, "mcp.http_not_ready", "MCP HTTP transport is not ready", retrySafe: true)
        }
        let exchange = match (frozen) {
            case Some(value) => prepareExchange(value)
            case None => prepare(envelope, operation, params, exactBody: exactBody)
        }
        let client = match (exchange) {
            case McpResult.Ok(value) => value
            case McpResult.Err(error) => return McpResult.Err(error)
        }
        // Track notification exchanges too: transport close owns every live I/O.
        let activeRequest = McpHttpActiveRequest(expectedId, client)
        if (!addActive(activeRequest)) {
            try { client.close() } catch (_: Exception) {}
            return cancelledHttpMcp<?JsonRpcResponse>()
        }
        try {
            let response = client.send()
            if (!retainResponse(activeRequest, response)) {
                try { response.close() } catch (_: Exception) {}
                return cancelledHttpMcp<?JsonRpcResponse>()
            }
            let result = try { decodeResponse(
                response, operation, expectedId, notificationSink: notificationSink
            ) } finally { try { response.close() } catch (_: Exception) {} }
            if (isHttpCancelled(activeRequest)) { cancelledHttpMcp<?JsonRpcResponse>() } else { result }
        } catch (tlsError: McpTlsFailure) {
            if (isHttpCancelled(activeRequest)) { return cancelledHttpMcp<?JsonRpcResponse>() }
            httpMcpFailure<?JsonRpcResponse>(McpErrorKind.Transport, tlsError.code, tlsError.message, retrySafe: false)
        } catch (_: Exception) {
            if (isHttpCancelled(activeRequest)) { return cancelledHttpMcp<?JsonRpcResponse>() }
            ambiguousHttpMcp<?JsonRpcResponse>(operation, "HTTP exchange failed")
        } finally {
            try { client.close() } catch (_: Exception) {}
            removeActive(activeRequest)
        }
    }

    private func prepare(
        envelope: JsonRpcEnvelope, operation: String, params: JsonNode,
        preferSse!: Bool = config.preferSse, subscription!: Bool = false,
        exactBody!: ?String = None
    ): McpResult<McpHttpExchange> {
        match (buildRequest(envelope, operation, params, preferSse: preferSse,
            subscription: subscription, exactBody: exactBody)) {
            case McpResult.Err(error) => McpResult.Err(error)
            case McpResult.Ok(value) => prepareExchange(value)
        }
    }

    private func prepareExchange(request: McpHttpExchangeRequest): McpResult<McpHttpExchange> {
        try { McpResult.Ok(port.prepare(request)) }
        catch (_: Exception) {
            httpMcpFailure<McpHttpExchange>(McpErrorKind.Transport, "mcp.http_request_prepare_failed",
                "MCP HTTP exchange could not be prepared", retryable: true, retrySafe: true)
        }
    }

    private func buildRequest(
        envelope: JsonRpcEnvelope,
        operation: String,
        params: JsonNode,
        preferSse!: Bool = config.preferSse,
        subscription!: Bool = false,
        exactBody!: ?String = None
    ): McpResult<McpHttpExchangeRequest> {
        try {
            let protocolVersion = mcpProtocolVersion(params)
            if (protocolVersion == "") {
                return httpMcpFailure<McpHttpExchangeRequest>(McpErrorKind.Protocol, "mcp.http_protocol_metadata_missing", "request omitted protocolVersion", retrySafe: true)
            }
            let headers = ArrayList<McpHttpHeader>()
            headers.add(McpHttpHeader("Content-Type", "application/json"))
            headers.add(McpHttpHeader("Accept", if (preferSse) { "text/event-stream, application/json" } else { "application/json, text/event-stream" }))
            headers.add(McpHttpHeader(MCP_HEADER_PROTOCOL_VERSION, protocolVersion))
            headers.add(McpHttpHeader(MCP_HEADER_METHOD, operation))
            headers.add(McpHttpHeader(MCP_HEADER_CLIENT_INSTANCE_ID, clientInstanceId))
            let name = mcpStandardName(operation, params)
            if (mcpMethodRequiresName(operation)) {
                if (name == "") {
                    return httpMcpFailure<McpHttpExchangeRequest>(McpErrorKind.Protocol, "mcp.http_name_missing",
                        "request omitted the value required for Mcp-Name", retrySafe: true)
                }
                headers.add(McpHttpHeader(MCP_HEADER_NAME, encodeMcpHeader(name)))
            }
            if (operation == MCP_METHOD_TOOLS_CALL) {
                let schema = toolSchema(name)
                if (schema.unifiedKind == UnifiedJsonKind.Null) {
                    return httpMcpFailure<McpHttpExchangeRequest>(McpErrorKind.Lifecycle, "mcp.http_tool_schema_missing",
                        "call listTools or toolDirectory before invoking a Streamable HTTP tool", retrySafe: true)
                }
                match (projectMcpParameterHeaders(schema, mcpObject(params, "arguments"))) {
                    case McpResult.Ok(values) => for (header in values) { headers.add(header) }
                    case McpResult.Err(error) => return McpResult.Err(error)
                }
            }
            if (config.origin != "") { headers.add(McpHttpHeader("Origin", config.origin)) }
            if (config.bearerToken != "") { headers.add(McpHttpHeader("Authorization", "Bearer " + config.bearerToken)) }
            for (header in config.headers) { headers.add(header) }
            let request = McpHttpExchangeRequest(config.url, headers.toArray(),
                match (exactBody) { case Some(value) => value; case None => encodeJsonRpc(envelope) },
                if (subscription) { None } else { Some(config.framing.requestTimeoutMillis) },
                config.framing.requestTimeoutMillis)
            McpResult.Ok(request)
        } catch (_: Exception) {
            httpMcpFailure<McpHttpExchangeRequest>(McpErrorKind.Transport, "mcp.http_request_prepare_failed",
                "MCP HTTP exchange could not be prepared", retryable: true, retrySafe: true)
        }
    }

    private func decodeResponse(
        response: McpHttpExchangeResponse,
        operation: String,
        expectedId: ?JsonRpcId,
        notificationSink!: (JsonRpcNotification) -> Unit = { _ => }
    ): McpResult<?JsonRpcResponse> {
        let status = Int64(response.status)
        let successful = status >= 200 && status < 300
        match (expectedId) {
            case None => if (successful) {
                McpResult.Ok(None)
            } else {
                httpStatusMcpFailure<?JsonRpcResponse>(operation, status)
            }
            case Some(id) =>
                let contentType = mcpContentType(response.contentType)
                let envelope = if (contentType == "text/event-stream") {
                    match (readMcpSseResponse(
                        McpClientResponseInput(response.body), id, config.framing.maxFrameBytes,
                        notificationSink: notificationSink
                    )) {
                        case McpResult.Ok(value) => JsonRpcEnvelope.Response(value)
                        case McpResult.Err(error) => return if (!successful) {
                            httpStatusMcpFailure<?JsonRpcResponse>(operation, status)
                        } else if (operation == MCP_METHOD_TOOLS_CALL) {
                            ambiguousHttpMcp<?JsonRpcResponse>(operation, error.message)
                        } else { McpResult.Err(error) }
                    }
                } else if (contentType == "application/json") {
                    let body = match (readMcpHttpBody(McpClientResponseInput(response.body), response.bodySize, config.framing.maxFrameBytes)) {
                        case McpResult.Ok(value) => value
                        case McpResult.Err(error) => return if (!successful) {
                            httpStatusMcpFailure<?JsonRpcResponse>(operation, status)
                        } else if (operation == MCP_METHOD_TOOLS_CALL) {
                            ambiguousHttpMcp<?JsonRpcResponse>(operation, error.message)
                        } else { McpResult.Err(error) }
                    }
                    match (decodeJsonRpc(body, maxBytes: config.framing.maxFrameBytes)) {
                        case JsonRpcResult.Ok(value) => value
                        case JsonRpcResult.Err(error) => return if (successful) {
                            invalidMcp<?JsonRpcResponse>(error.code, error.message)
                        } else { httpStatusMcpFailure<?JsonRpcResponse>(operation, status) }
                    }
                } else { return if (successful) {
                    httpMcpFailure<?JsonRpcResponse>(McpErrorKind.Protocol, "mcp.http_content_type_invalid", "response must be JSON or SSE", retrySafe: false)
                } else { httpStatusMcpFailure<?JsonRpcResponse>(operation, status) } }
                if (!successful) {
                    return httpStatusMcpFailure<?JsonRpcResponse>(operation, status)
                }
                match (envelope) {
                    case JsonRpcEnvelope.Response(value) => if (sameJsonRpcId(value.id, id)) { McpResult.Ok(Some(value)) } else { invalidMcp<?JsonRpcResponse>("mcp.http_response_id_mismatch", "response id mismatch") }
                    case _ => invalidMcp<?JsonRpcResponse>("mcp.http_response_envelope_invalid", "response envelope is not JSON-RPC response")
                }
        }
    }

    private func addActive(item: McpHttpActiveRequest): Bool {
        activeLock.lock()
        try {
            if (state() != McpLifecycleState.Ready) { item.cancelled = true; return false }
            active.add(item); true
        } finally { activeLock.unlock() }
    }
    private func retainResponse(item: McpHttpActiveRequest, response: McpHttpExchangeResponse): Bool {
        activeLock.lock()
        try {
            if (item.cancelled) { return false }
            item.response = Some(response); true
        } finally { activeLock.unlock() }
    }
    private func removeActive(item: McpHttpActiveRequest): Unit {
        activeLock.lock()
        try {
            for (index in 0..active.size where refEq(active[index], item)) {
                active.remove(at: index); return
            }
        } finally { activeLock.unlock() }
    }
    private func activeSnapshot(): Array<McpHttpActiveRequest> { activeLock.lock(); try { active.toArray() } finally { activeLock.unlock() } }
    private func isHttpCancelled(item: McpHttpActiveRequest): Bool { activeLock.lock(); try { item.cancelled } finally { activeLock.unlock() } }
    private func closeHttpActive(item: McpHttpActiveRequest): Unit {
        var response: ?McpHttpExchangeResponse = None
        activeLock.lock(); try { response = item.response } finally { activeLock.unlock() }
        match (response) { case Some(value) => try { value.close() } catch (_: Exception) {}; case None => () }
        try { item.client.close() } catch (_: Exception) {}
    }
    private func toolSchema(name: String): JsonNode {
        toolLock.lock(); try {
            for (tool in tools where tool.name == name) { return tool.inputSchema }
            jsonNull()
        } finally { toolLock.unlock() }
    }
}

class HttpMcpSubscriptionHandle <: McpSubscriptionHandle {
    private let id: JsonRpcId
    private let accepted: McpSubscriptionFilter
    private let response: McpHttpExchangeResponse
    private let input: McpSseReader
    private let client: McpHttpExchange
    private let onDone: () -> Unit
    private let closeAction: () -> Unit
    private let lock = Mutex()
    private let queued = ArrayList<JsonRpcNotification>()
    private var stopped = false
    private var failure: ?McpError = None
    private var reader: ?Future<Unit> = None
    private var closeRequested = false
    private var resourcesClosed = false

    init(
        id: JsonRpcId, accepted: McpSubscriptionFilter,
        response: McpHttpExchangeResponse, client: McpHttpExchange, input: McpSseReader,
        onDone: () -> Unit, closeAction: () -> Unit
    ) {
        this.id = id; this.accepted = accepted; this.response = response
        this.input = input
        this.client = client; this.onDone = onDone
        this.closeAction = closeAction
        reader = Some(spawn { pump() })
    }

    public func subscriptionId(): JsonRpcId { id }
    public func acknowledged(): McpSubscriptionFilter { accepted }
    public func next(): McpResult<?JsonRpcNotification> {
        while (true) {
            lock.lock()
            try {
                if (!queued.isEmpty()) {
                    let value = queued[0]; queued.remove(at: 0); return McpResult.Ok(Some(value))
                }
                match (failure) { case Some(error) => return McpResult.Err(error); case None => () }
                if (stopped) { return McpResult.Ok(None) }
            } finally { lock.unlock() }
            sleep(Duration.millisecond * 5)
        }
        McpResult.Ok(None)
    }
    public func close(): McpResult<Unit> {
        var notify = false
        lock.lock(); try {
            if (!closeRequested) { closeRequested = true; notify = true }
        } finally { lock.unlock() }
        if (notify) { closeAction() }
        finish(None)
        McpResult.Ok(())
    }

    private func pump(): Unit {
        while (true) {
            let envelope = match (input.nextEnvelope()) {
                case McpResult.Ok(Some(value)) => value
                case McpResult.Ok(None) => finish(None); return
                case McpResult.Err(error) => finish(Some(error)); return
            }
            match (envelope) {
                case JsonRpcEnvelope.Notification(notification) =>
                    if (!notificationBelongsToSubscription(notification, id)) {
                        finish(Some(McpError(
                            McpErrorKind.Protocol, "mcp.subscription_id_mismatch",
                            "subscription notification omitted or changed subscriptionId"
                        ))); return
                    }
                    var overflow = false
                    lock.lock(); try {
                        if (!stopped) {
                            if (queued.size >= MCP_SUBSCRIPTION_QUEUE_LIMIT) {
                                queued.clear()
                                overflow = true
                            } else { queued.add(notification) }
                        }
                    } finally { lock.unlock() }
                    if (overflow) {
                        finish(Some(McpError(
                            McpErrorKind.Protocol, "mcp.subscription_queue_overflow",
                            "MCP subscription consumer did not keep up with notifications"
                        )))
                        return
                    }
                case JsonRpcEnvelope.Response(value) =>
                    if (sameJsonRpcId(value.id, id)) {
                        match (value.payload) {
                            case JsonRpcResponsePayload.Success(_) => finish(None)
                            case JsonRpcResponsePayload.Failure(error) => match (remoteMcpError<Unit>(error)) {
                                case McpResult.Err(value) => finish(Some(value))
                                case McpResult.Ok(_) => finish(Some(McpError(
                                    McpErrorKind.Protocol, "mcp.http_subscription_terminal_invalid",
                                    "subscription terminal response did not contain an error"
                                )))
                            }
                        }
                        return
                    }
                    finish(Some(McpError(McpErrorKind.Protocol, "mcp.subscription_response_id_mismatch", "subscription close response id mismatch"))); return
                case JsonRpcEnvelope.Request(_) =>
                    finish(Some(McpError(McpErrorKind.Protocol, "mcp.subscription_reverse_request", "subscription stream contained a request"))); return
            }
        }
    }

    private func finish(error: ?McpError): Unit {
        var notify = false
        var cleanup = false
        lock.lock(); try {
            if (!stopped) { stopped = true; failure = error; notify = true }
            if (!resourcesClosed) { resourcesClosed = true; cleanup = true }
        } finally { lock.unlock() }
        if (notify) { onDone() }
        if (cleanup) {
            input.close()
            try { response.close() } catch (_: Exception) {}
            try { client.close() } catch (_: Exception) {}
        }
    }
}

public func openStreamableHttpMcpTransport(
    config: McpStreamableHttpClientConfig
): McpResult<StreamableHttpMcpTransport> {
    try { McpResult.Ok(StreamableHttpMcpTransport(config)) }
    catch (error: Exception) { httpMcpFailure<StreamableHttpMcpTransport>(McpErrorKind.Transport, "mcp.http_prepare_failed", error.message, retrySafe: true) }
}

// The injected port owns effect authorization and its own host lease.
public func attachStreamableHttpMcpTransport(
    config: McpStreamableHttpClientConfig,
    port: McpHttpExchangePort
): McpResult<StreamableHttpMcpTransport> {
    try { McpResult.Ok(StreamableHttpMcpTransport(config, port)) }
    catch (_: Exception) {
        httpMcpFailure<StreamableHttpMcpTransport>(McpErrorKind.Transport, "mcp.http_prepare_failed",
            "MCP HTTP exchange port could not be attached", retrySafe: true)
    }
}

// One decoder per response: acknowledgement and subsequent events may share a read.
class McpSseReader {
    private let input: InputStream
    private let decoder: SseDecoder
    private let maximum: Int64
    private let buffer = Array<Byte>(8192, repeat: 0)
    private var offset: Int64 = 0
    private var end: Int64 = 0
    private var eof = false

    init(input: InputStream, maximum: Int64) {
        this.input = input
        this.maximum = maximum
        // Frame quota applies to JSON, not the SSE field prefix or separators.
        decoder = SseDecoder(strictUtf8: true, maximumDataBytes: Some(maximum), limits: SseLimits(
            maximumLineBytes: maximum + 6, maximumEventBytes: maximum + SSE_FRAMING_BYTES,
            maximumFieldsPerEvent: SSE_MAX_FIELDS, maximumBytesWithoutEvent: 64 * 1024 * 1024,
            maximumIdBytes: 65536))
    }

    func close(): Unit { decoder.close() }

    func nextEnvelope(): McpResult<?JsonRpcEnvelope> {
        if (eof) { return McpResult.Ok(None) }
        while (true) {
            if (offset == end) {
                end = try { input.read(buffer) } catch (error: Exception) {
                    return McpResult.Err(McpError(McpErrorKind.Transport, "mcp.http_sse_read_failed", error.message))
                }
                offset = 0
                if (end == 0) { eof = true; decoder.finish(); return McpResult.Ok(None) }
            }
            let step = try {
                decoder.decode(buffer, offset: offset, length: Some(end - offset))
            } catch (error: SseException) {
                if (error.code == SseErrorCode.InvalidMetadata || error.code == SseErrorCode.Closed) {
                    return McpResult.Err(McpError(McpErrorKind.Transport, "mcp.http_sse_read_failed", error.message))
                }
                return invalidMcp<?JsonRpcEnvelope>("mcp.http_sse_event_too_large", error.message)
            }
            offset += step.consumed
            if (let Some(event) <- step.event) {
                return match (decodeJsonRpc(event.data, maxBytes: maximum)) {
                    case JsonRpcResult.Ok(value) => McpResult.Ok(Some(value))
                    case JsonRpcResult.Err(error) => McpResult.Err(McpError(
                        McpErrorKind.Protocol, error.code, error.message, rpcCode: Some(error.rpcCode)
                    ))
                }
            }
        }
        McpResult.Ok(None)
    }
}

func readMcpSseResponse(
    stream: InputStream,
    expectedId: JsonRpcId,
    maxEventBytes: Int64,
    notificationSink!: (JsonRpcNotification) -> Unit = { _ => }
): McpResult<JsonRpcResponse> {
    if (maxEventBytes < 1 || maxEventBytes > SSE_MAX_JSON_BYTES) {
        return invalidMcp<JsonRpcResponse>(
            "mcp.http_sse_limit_invalid", "MCP SSE event limit is outside the supported range"
        )
    }
    let events = McpSseReader(stream, maxEventBytes)
    while (true) {
        match (events.nextEnvelope()) {
            case McpResult.Err(error) => return McpResult.Err(error)
            case McpResult.Ok(None) => return invalidMcp<JsonRpcResponse>(
                "mcp.http_sse_response_missing",
                "MCP SSE stream ended without the matching JSON-RPC response"
            )
            case McpResult.Ok(Some(JsonRpcEnvelope.Response(response))) =>
                if (sameJsonRpcId(response.id, expectedId)) { return McpResult.Ok(response) }
            case McpResult.Ok(Some(JsonRpcEnvelope.Notification(notification))) => notificationSink(notification)
            case McpResult.Ok(Some(JsonRpcEnvelope.Request(_))) => return invalidMcp<JsonRpcResponse>(
                "mcp.http_sse_reverse_request_unsupported",
                "MCP SSE response contained an unsupported reverse request"
            )
        }
    }
    invalidMcp<JsonRpcResponse>("mcp.http_sse_response_missing", "MCP SSE response was not found")
}

func notificationBelongsToSubscription(notification: JsonRpcNotification, id: JsonRpcId): Bool {
    let meta = mcpObject(notification.params, "_meta")
    match (meta.field(MCP_META_SUBSCRIPTION_ID)) {
        case Some(value) => match (decodeMcpRequestId(value)) {
            case McpResult.Ok(found) => sameJsonRpcId(found, id)
            case McpResult.Err(_) => false
        }
        case None => false
    }
}

private class OrosBodyInputStream <: InputStream {
    private let source: DirectReader
    private let options: IOOptions
    init(source: DirectReader, options: IOOptions) {
        this.source = source
        this.options = options
    }
    public func read(buffer: Array<Byte>): Int64 {
        source.read(buffer, options: options)
    }
}

class McpSseDirectReader <: DirectReader {
    private let source: InputStream
    private let closeAction: () -> Unit
    private let clockValue: Clock
    init(source: InputStream, closeAction: () -> Unit, clock: Clock) {
        this.source = source
        this.closeAction = closeAction
        this.clockValue = clock
    }
    public prop clock: Clock { get() { clockValue } }
    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        if (options.token.isCancellationRequested) {
            closeAction()
            throw OrosIOException(IOErrorKind.Cancelled, 0)
        }
        let reg = options.token.subscribe({ => closeAction() })
        let wake: ?WakeToken = match (options.deadline) {
            case Some(limit) =>
                if (clockValue.now() >= limit) {
                    reg.unsubscribe()
                    closeAction()
                    throw OrosIOException(IOErrorKind.TimedOut, 0)
                }
                Some(clockValue.scheduleWake(limit, { => closeAction() }))
            case None => Option<WakeToken>.None
        }
        try {
            source.read(destination)
        } finally {
            match (wake) {
                case Some(token) => token.cancelWake()
                case None => ()
            }
            reg.unsubscribe()
        }
    }
}

private func declaredRequestBodySize(framing: Http1BodyFraming): ?Int64 {
    match (framing) {
        case Http1BodyFraming.Empty => Some(0)
        case Http1BodyFraming.ContentLength(value) => Some(value)
        case _ => None
    }
}

private func mcpRequestPath(target: String): String {
    match (target.indexOf("?")) {
        case Some(index) => target[..index]
        case None => target
    }
}

private func isReusableRelease(release: Http1Release): Bool {
    match (release) {
        case Http1Release.Reusable => true
        case Http1Release.Discarded => false
    }
}

private func resolveMcpBindAddress(host: String, port: Int64): IPSocketAddress {
    let trimmed = host.trimAscii()
    let normalized = if (trimmed == "localhost") {
        "127.0.0.1"
    } else if (trimmed.startsWith("[") && trimmed.endsWith("]") && trimmed.size > 2) {
        trimmed[1..trimmed.size - 1]
    } else {
        trimmed
    }
    IPSocketAddress(normalized, UInt16(port))
}

private func httpReasonPhrase(status: UInt16): String {
    if (status == 200) { "OK" }
    else if (status == 202) { "Accepted" }
    else if (status == 400) { "Bad Request" }
    else if (status == 401) { "Unauthorized" }
    else if (status == 403) { "Forbidden" }
    else if (status == 404) { "Not Found" }
    else if (status == 405) { "Method Not Allowed" }
    else if (status == 406) { "Not Acceptable" }
    else if (status == 413) { "Payload Too Large" }
    else if (status == 415) { "Unsupported Media Type" }
    else if (status == 500) { "Internal Server Error" }
    else if (status == 503) { "Service Unavailable" }
    else { "" }
}

func singleMcpContentType(headers: OrosHeaders): String {
    let values = headers.getAll("content-type")
    if (values.size != 1) { return "" }
    values[0]
}

public class StreamableHttpMcpServer {
    private let config: McpStreamableHttpServerConfig
    private let mcp: McpServer
    private let streams: LinuxStreamEngine
    private let net: LinuxNetworkEngine
    private let listener: LinuxTcpListener
    private let httpLimits: HttpLimits
    private let lifecycle = McpLifecycle()
    private let stopSource = OrosCancellationSource()
    private let serveGate = Monitor()
    private var serveStarted = false
    private var serveFinished = false
    private let shutdownLock = Mutex()
    private var shutdownDone = false
    private let connectionLock = Mutex()
    private let activeConnections = ArrayList<Http1ServerConnection>()
    private let connectionTasks = ArrayList<ScopeTask<Unit>>()
    private let maxActiveConnections: Int64
    private let requestLock = Mutex()
    private let activeStreams = ArrayList<McpHttpServerReservation>()
    private let activeSubscriptions = ArrayList<McpHttpServerSubscription>()
    private let activeOperations = ArrayList<McpOperationSseInput>()
    private let notificationLock = Mutex()
    private var activeNotifications: Int64 = 0

    init(
        config: McpStreamableHttpServerConfig,
        mcp: McpServer,
        streams: LinuxStreamEngine,
        net: LinuxNetworkEngine,
        listener: LinuxTcpListener,
        maxActiveConnections: Int64
    ) {
        this.config = config
        this.mcp = mcp
        this.streams = streams
        this.net = net
        this.listener = listener
        this.httpLimits = HttpLimits()
        this.maxActiveConnections = maxActiveConnections
    }

    public func state(): McpLifecycleState { lifecycle.state() }
    public func port(): Int64 { Int64(listener.localAddress.port) }

    public func serve(): McpResult<Unit> {
        if (state() != McpLifecycleState.Created) {
            return lifecycleFailure<Unit>("mcp.http_server_already_started", "HTTP server can only be served once")
        }
        let _ = lifecycle.transition(McpLifecycleState.Starting)
        synchronized(serveGate) { serveStarted = true }
        try {
            markReady()
            spawnScoped { acceptLoop() }.await()
            if (state() == McpLifecycleState.Ready) { let _ = lifecycle.transition(McpLifecycleState.Stopping) }
            if (state() == McpLifecycleState.Stopping) { let _ = lifecycle.transition(McpLifecycleState.Stopped) }
            McpResult.Ok(())
        } catch (error: Exception) {
            if (state() == McpLifecycleState.Starting || state() == McpLifecycleState.Ready) {
                let _ = lifecycle.transition(McpLifecycleState.Failed)
            }
            httpMcpFailure<Unit>(McpErrorKind.Transport, "mcp.http_server_failed", error.message, retryable: true, retrySafe: true)
        } finally {
            stopSource.cancel()
            closeActiveSseStreams()
            abortActiveConnections()
            awaitConnectionTasks()
            shutdownResources()
            synchronized(serveGate) {
                serveFinished = true
                serveGate.notifyAll()
            }
        }
    }

    public func close(): McpResult<Unit> {
        let current = state()
        if (current == McpLifecycleState.Stopped) { return McpResult.Ok(()) }
        if (current == McpLifecycleState.Created) {
            let _ = lifecycle.transition(McpLifecycleState.Stopped)
            shutdownResources()
            let _ = mcp.close()
            return McpResult.Ok(())
        }
        if (current != McpLifecycleState.Stopping) { let _ = lifecycle.transition(McpLifecycleState.Stopping) }
        try {
            stopSource.cancel()
            closeActiveSseStreams()
            abortActiveConnections()
            try { listener.close() } catch (_: Exception) {}
            synchronized(serveGate) {
                while (serveStarted && !serveFinished) { serveGate.wait() }
            }
            shutdownResources()
            let _ = mcp.close()
            let _ = lifecycle.transition(McpLifecycleState.Stopped)
            McpResult.Ok(())
        } catch (error: Exception) {
            httpMcpFailure<Unit>(McpErrorKind.Transport, "mcp.http_server_close_failed", error.message, retrySafe: true)
        }
    }

    func markReady(): Unit {
        if (state() == McpLifecycleState.Starting) { let _ = lifecycle.transition(McpLifecycleState.Ready) }
    }

    private func shutdownResources(): Unit {
        shutdownLock.lock()
        try {
            if (shutdownDone) { return }
            shutdownDone = true
        } finally { shutdownLock.unlock() }
        try { listener.close() } catch (_: Exception) {}
        try { net.shutdown() } catch (_: Exception) {}
        try { streams.shutdown() } catch (_: Exception) {}
    }

    private func acceptLoop(): Unit {
        while (!stopSource.token.isCancellationRequested) {
            pruneFinishedTasks()
            let incoming = try {
                listener.accept(options: IOOptions(token: stopSource.token))
            } catch (error: OrosIOException) {
                if (error.kind == IOErrorKind.Closed || error.kind == IOErrorKind.Cancelled || stopSource.token.isCancellationRequested) {
                    return
                }
                continue
            }
            let connection = acceptedConnection(incoming)
            var handedOff = false
            try {
                if (!registerConnection(connection)) { continue }
                let task = spawnScoped<Unit> { serveConnection(connection) }
                handedOff = true
                connectionLock.lock()
                try { connectionTasks.add(task) }
                finally { connectionLock.unlock() }
            } finally {
                if (!handedOff) {
                    try { connection.abort() } finally { unregisterConnection(connection) }
                }
            }
        }
    }

    private func pruneFinishedTasks(): Unit {
        connectionLock.lock()
        try {
            var index: Int64 = connectionTasks.size - 1
            while (index >= 0) {
                if (connectionTasks[index].tryAwait().isSome()) {
                    connectionTasks.remove(at: index)
                }
                index--
            }
        } finally { connectionLock.unlock() }
    }

    private func awaitConnectionTasks(): Unit {
        while (true) {
            let pending = ArrayList<ScopeTask<Unit>>()
            connectionLock.lock()
            try {
                for (task in connectionTasks) { pending.add(task) }
                connectionTasks.clear()
            } finally { connectionLock.unlock() }
            if (pending.isEmpty()) { return }
            for (task in pending) {
                try { task.await() } catch (_: Exception) {}
            }
        }
    }

    private func registerConnection(connection: Http1ServerConnection): Bool {
        connectionLock.lock()
        try {
            if (stopSource.token.isCancellationRequested || activeConnections.size >= maxActiveConnections) {
                return false
            }
            activeConnections.add(connection)
            true
        } finally { connectionLock.unlock() }
    }

    private func unregisterConnection(connection: Http1ServerConnection): Unit {
        connectionLock.lock()
        try {
            for (index in 0..activeConnections.size where refEq(activeConnections[index], connection)) {
                activeConnections.remove(at: index)
                return
            }
        } finally { connectionLock.unlock() }
    }

    private func abortActiveConnections(): Unit {
        let snapshot = ArrayList<Http1ServerConnection>()
        connectionLock.lock()
        try {
            for (connection in activeConnections) { snapshot.add(connection) }
        } finally { connectionLock.unlock() }
        for (connection in snapshot) {
            try { connection.sealRequests() } catch (_: Exception) {}
            try { connection.abort() } catch (_: Exception) {}
        }
    }

    private func closeActiveSseStreams(): Unit {
        let subscriptions = ArrayList<McpSubscriptionSseInput>()
        let operations = ArrayList<McpOperationSseInput>()
        requestLock.lock()
        try {
            for (item in activeSubscriptions) { subscriptions.add(item.stream) }
            for (item in activeOperations) { operations.add(item) }
        } finally { requestLock.unlock() }
        for (stream in subscriptions) { try { stream.close() } catch (_: Exception) {} }
        for (stream in operations) { try { stream.close() } catch (_: Exception) {} }
    }

    private func acceptedConnection(incoming: TcpConnection): Http1ServerConnection {
        let direct = incoming.views.direct
        var owned = false
        try {
            let duplex = HttpDuplex(direct.reader.getOrThrow(), direct.writer.getOrThrow(), direct)
            let connection = Http1ServerConnection(duplex, ownership: Http1ConnectionOwnership.Owned,
                limits: httpLimits, readSize: 8192)
            owned = true
            connection
        } finally {
            if (!owned) { direct.close() }
        }
    }

    private func serveConnection(connection: Http1ServerConnection): Unit {
        try {
            let options = IOOptions(token: stopSource.token)
            while (!stopSource.token.isCancellationRequested) {
                let next = connection.nextRequest(options: options)
                match (next) {
                    case None => return
                    case Some(request) =>
                        if (!handleRequest(connection, request.head.method.value, request.head.target,
                            request.head.headers, request.body, request.head.framing, options)) {
                            return
                        }
                }
            }
        } catch (_: Http1ParseException) {
            return
        } catch (_: Http1FramingException) {
            return
        } catch (_: Http1ChunkException) {
            return
        } catch (error: OrosIOException) {
            if (error.kind != IOErrorKind.UnexpectedEof &&
                error.kind != IOErrorKind.TimedOut &&
                error.kind != IOErrorKind.Cancelled &&
                error.kind != IOErrorKind.Closed &&
                error.kind != IOErrorKind.BrokenPipe &&
                !(error.kind == IOErrorKind.Other && (error.nativeStatus == 104 || error.nativeStatus == 32))) {
                return
            }
        } finally {
            try {
                if (stopSource.token.isCancellationRequested) { connection.abort() }
                else { connection.close(options: IOOptions()) }
            } catch (_: Exception) {
                try { connection.abort() } catch (_: Exception) {}
            } finally { unregisterConnection(connection) }
        }
    }

    private func sendSseStream(
        connection: Http1ServerConnection,
        stream: InputStream,
        closeAction: () -> Unit,
        options: IOOptions
    ): Bool {
        let headers = OrosHeadersBuilder()
            .add("Content-Type", "text/event-stream; charset=utf-8")
            .add("Cache-Control", "no-store")
            .build()
        try {
            let _ = connection.sendResponse(
                Http1ServerResponse(
                    200,
                    reason: httpReasonPhrase(200),
                    headers: headers,
                    body: Some(Http1MessageBody(None, { => McpSseDirectReader(stream, closeAction, net.clock) }))
                ),
                options: options
            )
        } finally {
            closeAction()
        }
        false
    }

    private func handleRequest(
        connection: Http1ServerConnection,
        method: String,
        target: String,
        headers: OrosHeaders,
        rawBody: DirectReader,
        framing: Http1BodyFraming,
        options: IOOptions
    ): Bool {
        if (mcpRequestPath(target) != "/mcp") {
            return writeHttpProblem(connection, 404, "MCP endpoint not found", options)
        }
        if (method != "POST") {
            return writeHttpProblem(connection, 405, "MCP endpoint only accepts POST", options)
        }
        if (mcpContentType(singleMcpContentType(headers)) != "application/json") {
            return writeHttpProblem(connection, 415, "MCP request must be application/json", options)
        }
        let accept = (headers.getFirst("accept") ?? "").toAsciiLower()
        if (!accept.contains("application/json") || !accept.contains("text/event-stream")) {
            return writeHttpProblem(connection, 406, "MCP client must accept JSON and SSE", options)
        }
        let origin = headers.getFirst("origin") ?? ""
        if (!originAllowed(config.originAllowlist, origin)) {
            return writeHttpProblem(connection, 403, "MCP request Origin is not allowed", options)
        }
        if (!bearerAuthorized(headers.getFirst("authorization") ?? "", config.bearerToken)) {
            return writeHttpProblem(
                connection,
                401,
                "MCP bearer authorization failed",
                options,
                extraHeaders: [OrosHeader("WWW-Authenticate", "Bearer")]
            )
        }
        let body = match (readMcpHttpBody(
            OrosBodyInputStream(rawBody, options),
            declaredRequestBodySize(framing),
            config.framing.maxFrameBytes
        )) {
            case McpResult.Ok(value) => value
            case McpResult.Err(error) => return writeHttpProblem(connection, 413, error.message, options)
        }
        let envelope = match (decodeJsonRpc(body, maxBytes: config.framing.maxFrameBytes)) {
            case JsonRpcResult.Ok(value) => value
            case JsonRpcResult.Err(error) => return writeMcpHttpEnvelope(
                connection, 400,
                JsonRpcEnvelope.Response(mcpFailureResponse(jsonRpcNullId(), error.rpcCode, error.message)),
                options
            )
        }
        let requestOwner = headers.getFirst(MCP_HEADER_CLIENT_INSTANCE_ID) ?? ""
        if (requestOwner != "" && !validMcpHttpClientInstanceId(requestOwner)) {
            return writeHttpProblem(connection, 400, "MCP client instance identifier is invalid", options)
        }
        match (envelope) {
            case JsonRpcEnvelope.Request(value) => if (!reserveStream(requestOwner, value.id)) {
                return writeHttpProblem(connection, 503, "MCP HTTP server is at its concurrent request limit", options)
            }
            case _ => ()
        }
        match (validateHttpMetadata(headers, envelope, mcp)) {
            case McpResult.Ok(_) => ()
            case McpResult.Err(error) =>
                match (envelope) {
                    case JsonRpcEnvelope.Request(value) => releaseStream(requestOwner, value.id)
                    case _ => ()
                }
                return writeMcpHttpEnvelope(
                    connection,
                    400,
                    JsonRpcEnvelope.Response(mcpFailureResponse(
                        envelopeId(envelope),
                        if (error.code == "mcp.version_unsupported") {
                            MCP_UNSUPPORTED_PROTOCOL_VERSION
                        } else {
                            MCP_HEADER_MISMATCH
                        },
                        error.message,
                        data: if (error.code == "mcp.version_unsupported") {
                            jsonObject([
                                JsonObjectEntry("supported", jsonArray([jsonString(MCP_PROTOCOL_VERSION)])),
                                JsonObjectEntry("requested", jsonString(headers.getFirst(MCP_HEADER_PROTOCOL_VERSION) ?? ""))
                            ])
                        } else { jsonNull() }
                    )),
                    options
                )
        }
        match (envelope) {
            case JsonRpcEnvelope.Request(value) => if (value.method == MCP_METHOD_SUBSCRIPTIONS_LISTEN) {
                match (mcp.openSubscription(value)) {
                    case McpResult.Ok(source) =>
                        let stream = McpSubscriptionSseInput(
                            value.id, source, config.framing.maxFrameBytes,
                            releaseAction: { => releaseStream(requestOwner, value.id) }
                        )
                        markSubscription(requestOwner, value.id, stream)
                        return sendSseStream(connection, stream, { => stream.close() }, options)
                    case McpResult.Err(error) =>
                        releaseStream(requestOwner, value.id)
                        return writeMcpHttpEnvelope(
                            connection, 400, JsonRpcEnvelope.Response(mcpFailureResponse(
                                value.id,
                                if (error.code == "mcp.subscription_tasks_capability_missing") {
                                    MCP_MISSING_REQUIRED_CLIENT_CAPABILITY
                                } else { JSON_RPC_INVALID_PARAMS },
                                error.message
                            )),
                            options
                        )
                }
            }
            case _ => ()
        }
        match (envelope) {
            case JsonRpcEnvelope.Request(value) =>
                let progressToken = mcpField(mcpObject(value.params, "_meta"), "progressToken", jsonNull())
                if (accept.trimAscii().startsWith("text/event-stream") ||
                    progressToken.unifiedKind != UnifiedJsonKind.Null) {
                    let stream = McpOperationSseInput(
                        value.id, config.framing.maxFrameBytes,
                        { notificationSink =>
                            projectMcpHttpResponse(
                                envelope,
                                JsonRpcEnvelope.Response(mcp.handleRequest(
                                    value, notificationSink: notificationSink,
                                    requestOwner: requestOwner
                                ))
                            )
                        },
                        cancelAction: { =>
                            let _ = mcp.handleNotification(mcpCancellationNotification(
                                value.id, "HTTP SSE client disconnected"
                            ), requestOwner: requestOwner)
                        },
                        releaseAction: { => releaseStream(requestOwner, value.id) }
                    )
                    markOperation(stream)
                    try {
                        return sendSseStream(connection, stream, { => stream.close() }, options)
                    } finally {
                        unmarkOperation(stream)
                    }
                }
            case _ => ()
        }
        let notificationReserved = match (envelope) {
            case JsonRpcEnvelope.Notification(_) => if (reserveNotification()) { true } else {
                return writeHttpProblem(connection, 503, "MCP HTTP notification limit reached", options)
            }
            case _ => false
        }
        let progressNotifications = ArrayList<JsonRpcNotification>()
        try {
            let handled: McpResult<?JsonRpcEnvelope> = match (envelope) {
                case JsonRpcEnvelope.Request(value) => McpResult.Ok(Some(JsonRpcEnvelope.Response(
                    mcp.handleRequest(
                        value,
                        notificationSink: { notification => progressNotifications.add(notification) },
                        requestOwner: requestOwner
                    )
                )))
                case JsonRpcEnvelope.Notification(value) => handleHttpNotification(value, requestOwner)
                case JsonRpcEnvelope.Response(_) => mcp.handle(envelope)
            }
            match (handled) {
                case McpResult.Err(error) => writeMcpHttpEnvelope(
                    connection, 500,
                    JsonRpcEnvelope.Response(mcpFailureResponse(envelopeId(envelope), JSON_RPC_INTERNAL_ERROR, error.message)),
                    options
                )
                case McpResult.Ok(None) => isReusableRelease(connection.sendResponse(
                    Http1ServerResponse(
                        202,
                        reason: httpReasonPhrase(202),
                        headers: OrosHeadersBuilder().add("Cache-Control", "no-store").build()
                    ),
                    options: options
                ))
                case McpResult.Ok(Some(rawResponse)) =>
                    let response = projectMcpHttpResponse(envelope, rawResponse)
                    let asSse = accept.trimAscii().startsWith("text/event-stream") || !progressNotifications.isEmpty()
                    if (asSse && responseStatus(response) == 200) {
                        var body = ""
                        for (notification in progressNotifications) {
                            body += "event: message\ndata: " + encodeJsonRpc(JsonRpcEnvelope.Notification(notification)) + "\n\n"
                        }
                        body += "event: message\ndata: " + encodeJsonRpc(response) + "\n\n"
                        isReusableRelease(connection.sendResponse(
                            Http1ServerResponse(
                                200,
                                reason: httpReasonPhrase(200),
                                headers: OrosHeadersBuilder()
                                    .add("Content-Type", "text/event-stream; charset=utf-8")
                                    .add("Cache-Control", "no-store")
                                    .build(),
                                body: Some(Http1MessageBody.bytes(ByteView(body.toArray())))
                            ),
                            options: options
                        ))
                    } else {
                        let bounded = boundedMcpHttpOperationResponse(
                            response, envelopeId(envelope), config.framing.maxFrameBytes
                        )
                        writeMcpHttpEnvelope(connection, responseStatus(bounded), bounded, options)
                    }
            }
        } finally {
            if (notificationReserved) { releaseNotification() }
            match (envelope) {
                case JsonRpcEnvelope.Request(value) => releaseStream(requestOwner, value.id)
                case _ => ()
            }
        }
    }

    private func handleHttpNotification(
        notification: JsonRpcNotification,
        requestOwner: String
    ): McpResult<?JsonRpcEnvelope> {
        let cancelledSubscription = if (notification.method == MCP_METHOD_CANCELLED) {
            match (notification.params.field("requestId")) {
                case Some(rawId) => match (decodeMcpRequestId(rawId)) {
                    case McpResult.Ok(id) => cancelSubscription(requestOwner, id)
                    case McpResult.Err(_) => false
                }
                case None => false
            }
        } else { false }
        match (mcp.handleNotification(notification, requestOwner: requestOwner)) {
            case McpResult.Ok(_) =>
                let _ = cancelledSubscription
                McpResult.Ok(None)
            case McpResult.Err(error) => McpResult.Err(error)
        }
    }

    private func reserveStream(owner: String, id: JsonRpcId): Bool {
        requestLock.lock(); try {
            if (activeStreams.size >= config.maxConcurrentRequests) { false }
            else { activeStreams.add(McpHttpServerReservation(owner, id)); true }
        } finally { requestLock.unlock() }
    }

    private func reserveNotification(): Bool {
        notificationLock.lock()
        try {
            if (activeNotifications >= config.maxConcurrentRequests) { false }
            else { activeNotifications++; true }
        } finally { notificationLock.unlock() }
    }

    private func releaseNotification(): Unit {
        notificationLock.lock()
        try { if (activeNotifications > 0) { activeNotifications-- } }
        finally { notificationLock.unlock() }
    }

    private func releaseStream(owner: String, id: JsonRpcId): Unit {
        requestLock.lock(); try {
            for (index in 0..activeSubscriptions.size where
                activeSubscriptions[index].owner == owner &&
                sameJsonRpcId(activeSubscriptions[index].id, id)) {
                activeSubscriptions.remove(at: index)
                break
            }
            for (index in 0..activeStreams.size where
                activeStreams[index].owner == owner && sameJsonRpcId(activeStreams[index].id, id)) {
                activeStreams.remove(at: index)
                return
            }
        }
        finally { requestLock.unlock() }
    }

    private func markSubscription(
        owner: String, id: JsonRpcId, stream: McpSubscriptionSseInput
    ): Unit {
        requestLock.lock()
        try { activeSubscriptions.add(McpHttpServerSubscription(owner, id, stream)) }
        finally { requestLock.unlock() }
    }

    private func markOperation(stream: McpOperationSseInput): Unit {
        requestLock.lock()
        try { activeOperations.add(stream) }
        finally { requestLock.unlock() }
    }

    private func unmarkOperation(stream: McpOperationSseInput): Unit {
        requestLock.lock()
        try {
            for (index in 0..activeOperations.size where refEq(activeOperations[index], stream)) {
                activeOperations.remove(at: index)
                return
            }
        } finally { requestLock.unlock() }
    }

    private func cancelSubscription(owner: String, id: JsonRpcId): Bool {
        if (owner == "") { return false }
        var stream: ?McpSubscriptionSseInput = None
        requestLock.lock()
        try {
            for (active in activeSubscriptions where
                active.owner == owner && sameJsonRpcId(active.id, id)) {
                stream = Some(active.stream)
                break
            }
        } finally { requestLock.unlock() }
        match (stream) {
            case Some(value) => value.close(); true
            case None => false
        }
    }
}

let MCP_OPERATION_PROGRESS_QUEUE_LIMIT: Int64 = 256

class McpOperationSseInput <: InputStream & Resource {
    private let id: JsonRpcId
    private let maxFrameBytes: Int64
    private let lock = Mutex()
    private let queued = ArrayList<Array<Byte>>()
    private var pending: Array<Byte> = []
    private var offset: Int64 = 0
    private var done = false
    private var closed = false
    private var overflowed = false
    private var cancellationRequested = false
    private var worker: ?Future<Unit> = None
    private let cancelAction: () -> Unit
    private let releaseAction: () -> Unit

    init(
        id: JsonRpcId,
        maxFrameBytes: Int64,
        operation: ((JsonRpcNotification) -> Unit) -> JsonRpcEnvelope,
        cancelAction!: () -> Unit = { => },
        releaseAction!: () -> Unit = { => }
    ) {
        this.id = id
        this.maxFrameBytes = maxFrameBytes
        this.cancelAction = cancelAction
        this.releaseAction = releaseAction
        let running = spawn {
            let response = try {
                operation({ notification => enqueueProgress(JsonRpcEnvelope.Notification(notification)) })
            } catch (error: Exception) {
                JsonRpcEnvelope.Response(mcpFailureResponse(
                    id, JSON_RPC_INTERNAL_ERROR, error.message
                ))
            }
            enqueueFinal(response)
        }
        worker = Some(running)
        spawn {
            try { let _ = running.get() } finally { releaseAction() }
        }
    }

    public func read(buffer: Array<Byte>): Int64 {
        if (buffer.isEmpty()) { return 0 }
        while (offset >= pending.size) {
            var finished = false
            lock.lock()
            try {
                if (closed) { return 0 }
                if (!queued.isEmpty()) {
                    pending = queued[0]
                    queued.remove(at: 0)
                    offset = 0
                    break
                }
                if (done) { finished = true }
            } finally { lock.unlock() }
            if (finished) { close(); return 0 }
            sleep(Duration.millisecond * 5)
        }
        let count = min(buffer.size, pending.size - offset)
        for (index in 0..count) { buffer[index] = pending[offset + index] }
        offset += count
        count
    }

    public func close(): Unit {
        var cancel = false
        lock.lock(); try {
            if (!closed) {
                closed = true; queued.clear(); pending = []
                cancel = !done && !cancellationRequested
                if (cancel) { cancellationRequested = true }
            }
        } finally { lock.unlock() }
        if (cancel) { cancelAction() }
    }
    public func isClosed(): Bool { lock.lock(); try { closed } finally { lock.unlock() } }

    private func encodedEnvelope(envelope: JsonRpcEnvelope): Array<Byte> {
        ("event: message\ndata: " + encodeJsonRpc(envelope) + "\n\n").toArray()
    }

    private func enqueueProgress(envelope: JsonRpcEnvelope): Unit {
        let bytes = encodedEnvelope(envelope)
        var cancel = false
        lock.lock(); try {
            if (!closed && !overflowed) {
                if (bytes.size > maxFrameBytes) {
                    queued.clear()
                    queued.add(encodedEnvelope(JsonRpcEnvelope.Response(mcpFailureResponse(
                        id, JSON_RPC_INTERNAL_ERROR,
                        "MCP operation progress notification exceeded the frame limit"
                    ))))
                    overflowed = true
                    done = true
                    if (!cancellationRequested) { cancellationRequested = true; cancel = true }
                } else if (queued.size >= MCP_OPERATION_PROGRESS_QUEUE_LIMIT) {
                    queued.clear()
                    queued.add(encodedEnvelope(JsonRpcEnvelope.Response(mcpFailureResponse(
                        id, JSON_RPC_INTERNAL_ERROR,
                        "MCP operation progress consumer did not keep up with notifications"
                    ))))
                    overflowed = true
                    done = true
                    if (!cancellationRequested) { cancellationRequested = true; cancel = true }
                } else { queued.add(bytes) }
            }
        } finally { lock.unlock() }
        if (cancel) { cancelAction() }
    }

    private func enqueueFinal(envelope: JsonRpcEnvelope): Unit {
        let bytes = encodedEnvelope(envelope)
        lock.lock(); try {
            if (!closed && !overflowed) {
                if (bytes.size > maxFrameBytes) {
                    queued.add(encodedEnvelope(JsonRpcEnvelope.Response(mcpFailureResponse(
                        id, JSON_RPC_INTERNAL_ERROR,
                        "MCP operation response exceeded the frame limit"
                    ))))
                    overflowed = true
                } else { queued.add(bytes) }
            }
            done = true
        } finally { lock.unlock() }
    }
}

class McpSubscriptionSseInput <: InputStream & Resource {
    private let id: JsonRpcId
    private let source: McpSubscriptionSource
    private let maxFrameBytes: Int64
    private let releaseAction: () -> Unit
    private let lock = Mutex()
    private var pending: Array<Byte> = []
    private var offset: Int64 = 0
    private var first = true
    private var closed = false
    private var finishAfterPending = false
    init(
        id: JsonRpcId, source: McpSubscriptionSource, maxFrameBytes: Int64,
        releaseAction!: () -> Unit = { => }
    ) {
        this.id = id; this.source = source; this.maxFrameBytes = maxFrameBytes
        this.releaseAction = releaseAction
    }

    public func read(buffer: Array<Byte>): Int64 {
        if (isClosed() || buffer.isEmpty()) { return 0 }
        while (offset >= pending.size) {
            if (finishAfterPending) { close(); return 0 }
            let envelope: JsonRpcEnvelope = if (first) {
                first = false
                JsonRpcEnvelope.Notification(tagMcpSubscriptionNotification(JsonRpcNotification(
                    MCP_NOTIFICATION_SUBSCRIPTION_ACKNOWLEDGED,
                    params: source.acknowledged().toValue()
                ), id))
            } else {
                match (source.next()) {
                    case McpResult.Ok(Some(notification)) => JsonRpcEnvelope.Notification(
                        tagMcpSubscriptionNotification(notification, id)
                    )
                    case McpResult.Ok(None) =>
                        finishAfterPending = true
                        JsonRpcEnvelope.Response(mcpSuccessResponse(id, jsonObject([]), None))
                    case McpResult.Err(error) =>
                        finishAfterPending = true
                        JsonRpcEnvelope.Response(mcpHostFailure(id, error))
                }
            }
            if (isClosed()) { return 0 }
            let bytes = ("event: message\ndata: " + encodeJsonRpc(envelope) + "\n\n").toArray()
            if (bytes.size > maxFrameBytes) {
                pending = ("event: message\ndata: " + encodeJsonRpc(JsonRpcEnvelope.Response(
                    mcpFailureResponse(id, JSON_RPC_INTERNAL_ERROR, "MCP subscription event exceeded the frame limit")
                )) + "\n\n").toArray()
                finishAfterPending = true
            } else { pending = bytes }
            offset = 0
        }
        let count = min(buffer.size, pending.size - offset)
        for (index in 0..count) { buffer[index] = pending[offset + index] }
        offset += count; count
    }
    public func close(): Unit {
        var shouldClose = false
        lock.lock()
        try { if (!closed) { closed = true; shouldClose = true } }
        finally { lock.unlock() }
        if (shouldClose) { let _ = source.close(); releaseAction() }
    }
    public func isClosed(): Bool { lock.lock(); try { closed } finally { lock.unlock() } }
}

func tagMcpSubscriptionNotification(
    notification: JsonRpcNotification, id: JsonRpcId
): JsonRpcNotification {
    let params = ArrayList<JsonObjectEntry>(); var metadata = jsonObject([])
    for (field in notification.params.fields) {
        if (field.name == "_meta" && field.value.unifiedKind == UnifiedJsonKind.Object) { metadata = field.value }
        else { params.add(field) }
    }
    let meta = ArrayList<JsonObjectEntry>()
    for (field in metadata.fields where field.name != MCP_META_SUBSCRIPTION_ID) { meta.add(field) }
    meta.add(JsonObjectEntry(MCP_META_SUBSCRIPTION_ID, requestIdValue(id)))
    params.add(JsonObjectEntry("_meta", jsonObject(meta.toArray())))
    JsonRpcNotification(notification.method, params: jsonObject(params.toArray()))
}

public func openStreamableHttpMcpServer(
    config: McpStreamableHttpServerConfig,
    mcp: McpServer
): McpResult<StreamableHttpMcpServer> {
    let address = try {
        resolveMcpBindAddress(config.bindHost, config.port)
    } catch (error: Exception) {
        return httpMcpFailure<StreamableHttpMcpServer>(
            McpErrorKind.Transport, "mcp.http_server_prepare_failed", error.message, retrySafe: true
        )
    }
    // Bound eager engine allocation even for very large request limits. Each
    // duplex needs two 8 KiB I/O slots; one spare binding accepts overflow for rejection.
    let capacity = max(32, min(config.maxConcurrentRequests, 252) * 4 + 16)
    let bindings = capacity + 1
    let streams = try {
        LinuxStreamEngine(limits: EngineLimits(bindings * 16384, bindings * 2, bindings))
    } catch (error: Exception) {
        return httpMcpFailure<StreamableHttpMcpServer>(
            McpErrorKind.Transport, "mcp.http_server_prepare_failed", error.message, retrySafe: true
        )
    }
    let net = try {
        LinuxNetworkEngine(streams: streams, requestCapacity: bindings + 2)
    } catch (error: Exception) {
        try { streams.shutdown() } catch (_: Exception) {}
        return httpMcpFailure<StreamableHttpMcpServer>(
            McpErrorKind.Transport, "mcp.http_server_prepare_failed", error.message, retrySafe: true
        )
    }
    try {
        let listener = net.listen(address)
        McpResult.Ok(StreamableHttpMcpServer(config, mcp, streams, net, listener, capacity))
    } catch (error: Exception) {
        try { net.shutdown() } catch (_: Exception) {}
        try { streams.shutdown() } catch (_: Exception) {}
        httpMcpFailure<StreamableHttpMcpServer>(
            McpErrorKind.Transport, "mcp.http_server_prepare_failed", error.message, retrySafe: true
        )
    }
}

func validateHttpMetadata(headers: OrosHeaders, envelope: JsonRpcEnvelope, mcp: McpServer): McpResult<Unit> {
    let method = headers.getFirst(MCP_HEADER_METHOD) ?? ""
    let protocol = headers.getFirst(MCP_HEADER_PROTOCOL_VERSION) ?? ""
    let (bodyMethod, params) = match (envelope) {
        case JsonRpcEnvelope.Request(value) => (value.method, value.params)
        case JsonRpcEnvelope.Notification(value) => (value.method, value.params)
        case JsonRpcEnvelope.Response(_) => return invalidMcp<Unit>("mcp.http_client_response_unexpected", "server does not accept client responses")
    }
    let bodyProtocol = mcpProtocolVersion(params)
    if (protocol == "" || method == "" || (bodyProtocol != "" && protocol != bodyProtocol) || method != bodyMethod) {
        return invalidMcp<Unit>("mcp.http_header_mismatch", "MCP headers do not match request body")
    }
    if (protocol != MCP_PROTOCOL_VERSION) {
        return invalidMcp<Unit>("mcp.version_unsupported", "unsupported MCP protocol version")
    }
    if (mcpMethodRequiresName(bodyMethod)) {
        let name = match (decodeMcpHeader(headers.getFirst(MCP_HEADER_NAME) ?? "")) {
            case McpResult.Ok(value) => value
            case McpResult.Err(error) => return McpResult.Err(error)
        }
        if (name == "" || name != mcpStandardName(bodyMethod, params)) {
            return invalidMcp<Unit>("mcp.http_header_mismatch", "Mcp-Name header does not match request body")
        }
    }
    if (bodyMethod == MCP_METHOD_TOOLS_CALL) {
        let name = mcpText(params, "name")
        let tool = match (mcp.tool(name)) {
            case McpResult.Ok(Some(value)) => value
            case McpResult.Ok(None) => return invalidMcp<Unit>("mcp.http_header_mismatch", "tool is unavailable for header validation")
            case McpResult.Err(error) => return McpResult.Err(error)
        }
        let expected = match (projectMcpParameterHeaders(tool.inputSchema, mcpObject(params, "arguments"))) {
            case McpResult.Ok(value) => value
            case McpResult.Err(error) => return McpResult.Err(error)
        }
        match (validateDeclaredMcpParameterHeaders(headers, expected)) {
            case McpResult.Ok(_) => ()
            case McpResult.Err(error) => return McpResult.Err(error)
        }
        for (header in expected) {
            let actual = headers.getFirst(header.name) ?? ""
            let decoded = match (decodeMcpHeader(actual)) {
                case McpResult.Ok(value) => value
                case McpResult.Err(error) => return McpResult.Err(error)
            }
            let wanted = match (decodeMcpHeader(header.value)) {
                case McpResult.Ok(value) => value
                case McpResult.Err(error) => return McpResult.Err(error)
            }
            if (decoded != wanted) {
                return invalidMcp<Unit>("mcp.http_header_mismatch", header.name + " does not match tools/call arguments")
            }
        }
    }
    McpResult.Ok(())
}

func httpMcpFailure<T>(kind: McpErrorKind, code: String, message: String, retryable!: Bool = false, retrySafe!: Bool = false, status!: ?Int64 = None): McpResult<T> {
    McpResult.Err(McpError(kind, code, message, retryable: retryable, retrySafe: retrySafe, httpStatus: status))
}

func decodeMcpHttpSubscriptionRejection(
    body: String, expectedId: JsonRpcId, maxBytes: Int64
): McpResult<McpError> {
    let response = match (decodeJsonRpc(body, maxBytes: maxBytes)) {
        case JsonRpcResult.Ok(JsonRpcEnvelope.Response(value)) => value
        case _ => return invalidMcp<McpError>(
            "mcp.http_subscription_rejection_invalid", "subscription rejection was not a JSON-RPC response"
        )
    }
    if (!sameJsonRpcId(response.id, expectedId)) {
        return invalidMcp<McpError>(
            "mcp.subscription_response_id_mismatch", "subscription rejection response id mismatch"
        )
    }
    match (response.payload) {
        case JsonRpcResponsePayload.Failure(error) => match (remoteMcpError<Unit>(error)) {
            case McpResult.Err(value) => McpResult.Ok(value)
            case McpResult.Ok(_) => invalidMcp<McpError>(
                "mcp.http_subscription_rejection_invalid", "subscription rejection did not contain an error"
            )
        }
        case JsonRpcResponsePayload.Success(_) => invalidMcp<McpError>(
            "mcp.http_subscription_rejection_invalid", "non-SSE subscription response was not an error"
        )
    }
}
func httpStatusMcpFailure<T>(operation: String, status: Int64): McpResult<T> {
    if (operation == MCP_METHOD_TOOLS_CALL && status >= 500) {
        return httpMcpFailure<T>(
            McpErrorKind.Transport,
            "mcp.http_call_response_lost",
            "MCP tools/call may have executed before the server returned an error",
            retrySafe: false,
            status: Some(status)
        )
    }
    let retrySafe = operation != MCP_METHOD_TOOLS_CALL || (status >= 400 && status < 500 && status != 408)
    let kind = if (status == 401) { McpErrorKind.Authentication }
        else if (status == 403) { McpErrorKind.Authorization }
        else if (status == 408 || status == 504) { McpErrorKind.Deadline }
        else if (status >= 500) { McpErrorKind.Transport } else { McpErrorKind.Protocol }
    httpMcpFailure<T>(kind, "mcp.http_status_error", "MCP HTTP server returned status " + status.toString(), retryable: retrySafe && (status == 408 || status == 429 || status >= 500), retrySafe: retrySafe, status: Some(status))
}
func ambiguousHttpMcp<T>(operation: String, message: String): McpResult<T> {
    let call = operation == MCP_METHOD_TOOLS_CALL
    httpMcpFailure<T>(McpErrorKind.Transport, if (call) { "mcp.http_call_response_lost" } else { "mcp.http_response_lost" }, if (call) { "MCP tools/call may have executed before its response was lost" } else { "MCP HTTP response was lost: " + message }, retrySafe: false)
}
func cancelledHttpMcp<T>(): McpResult<T> { httpMcpFailure<T>(McpErrorKind.Cancelled, "mcp.http_request_cancelled", "MCP HTTP request was cancelled", retrySafe: false) }
func mcpProtocolVersion(params: JsonNode): String { match (params.field("_meta")) { case Some(meta) => if (meta.unifiedKind == UnifiedJsonKind.Object) { mcpText(meta, MCP_META_PROTOCOL_VERSION) } else { "" }; case None => "" } }
func envelopeId(envelope: JsonRpcEnvelope): JsonRpcId { match (envelope) { case JsonRpcEnvelope.Request(value) => value.id; case JsonRpcEnvelope.Response(value) => value.id; case JsonRpcEnvelope.Notification(_) => jsonRpcNullId() } }
func responseStatus(envelope: JsonRpcEnvelope): UInt16 { match (envelope) {
    case JsonRpcEnvelope.Response(value) => match (value.payload) {
        case JsonRpcResponsePayload.Failure(error) =>
            if (error.code == JSON_RPC_METHOD_NOT_FOUND) { 404 }
            else if (error.code == JSON_RPC_INVALID_PARAMS || error.code == MCP_HEADER_MISMATCH ||
                error.code == MCP_MISSING_REQUIRED_CLIENT_CAPABILITY || error.code == MCP_UNSUPPORTED_PROTOCOL_VERSION) { 400 }
            else { 200 }
        case _ => 200
    }
    case _ => 200
} }
func writeHttpProblem(
    connection: Http1ServerConnection,
    status: UInt16,
    message: String,
    options: IOOptions,
    extraHeaders!: Array<OrosHeader> = []
): Bool {
    let builder = OrosHeadersBuilder()
        .add("Content-Type", "text/plain; charset=utf-8")
        .add("Cache-Control", "no-store")
    for (header in extraHeaders) { builder.add(header.name, header.value) }
    isReusableRelease(connection.sendResponse(
        Http1ServerResponse(
            status,
            reason: httpReasonPhrase(status),
            headers: builder.build(),
            body: Some(Http1MessageBody.bytes(ByteView(message.toArray())))
        ),
        options: options
    ))
}
func writeMcpHttpEnvelope(
    connection: Http1ServerConnection,
    status: UInt16,
    envelope: JsonRpcEnvelope,
    options: IOOptions
): Bool {
    let headers = OrosHeadersBuilder()
        .add("Content-Type", "application/json; charset=utf-8")
        .add("Cache-Control", "no-store")
        .build()
    let encoded = encodeJsonRpc(envelope)
    isReusableRelease(connection.sendResponse(
        Http1ServerResponse(
            status,
            reason: httpReasonPhrase(status),
            headers: headers,
            body: Some(Http1MessageBody.bytes(ByteView(encoded.toArray())))
        ),
        options: options
    ))
}
func boundedMcpHttpOperationResponse(
    envelope: JsonRpcEnvelope, id: JsonRpcId, maxFrameBytes: Int64
): JsonRpcEnvelope {
    if (encodeJsonRpc(envelope).toArray().size <= maxFrameBytes) { return envelope }
    JsonRpcEnvelope.Response(mcpFailureResponse(
        id, JSON_RPC_INTERNAL_ERROR, "MCP HTTP operation response exceeded the frame limit"
    ))
}
func originAllowed(allowed: Array<String>, origin: String): Bool {
    if (origin == "") { return true }
    for (value in allowed where value == origin) { return true }
    if (!allowed.isEmpty() || !secureMcpHttpOrigin(origin)) { return false }
    loopbackMcpAuthority(mcpHttpAuthority(
        origin, if (origin.startsWith("https://")) { "https://" } else { "http://" }
    ))
}
func bearerAuthorized(value: String, token: String): Bool { if (token == "") { return value == "" }; value == "Bearer " + token }
func validHttpToken(value: String): Bool { if (value == "") { return false }; for (byte in unsafe { value.rawData() }) { if (!((byte >= b'a' && byte <= b'z') || (byte >= b'A' && byte <= b'Z') || (byte >= b'0' && byte <= b'9') || byte == b'-')) { return false } }; true }
func validHttpValue(value: String): Bool { for (byte in unsafe { value.rawData() }) { if (byte != b'\t' && (byte < 32 || byte > 126)) { return false } }; true }
func reservedMcpHeader(value: String): Bool {
    let lower = value.toAsciiLower()
    lower == "authorization" || lower == "content-type" || lower == "accept" ||
        lower == "origin" || lower == MCP_HEADER_PROTOCOL_VERSION.toAsciiLower() ||
        lower == MCP_HEADER_METHOD.toAsciiLower() || lower == MCP_HEADER_NAME.toAsciiLower() ||
        lower == MCP_HEADER_CLIENT_INSTANCE_ID.toAsciiLower() ||
        lower.startsWith(MCP_HEADER_PARAM_PREFIX.toAsciiLower())
}
func validMcpHttpClientInstanceId(value: String): Bool {
    if (value.size < 16 || value.size > 200) { return false }
    validHttpToken(value)
}
func newMcpHttpClientInstanceId(): String {
    let random = Random()
    "mcp4cj-" + random.nextInt64().toString() + "-" + random.nextInt64().toString() +
        "-" + random.nextInt64().toString() + "-" + random.nextInt64().toString()
}
func loopbackMcpHost(value: String): Bool { value == "127.0.0.1" || value == "localhost" || value == "::1" }
func secureMcpHttpUrl(value: String): Bool {
    if (value.startsWith("https://")) {
        let authority = mcpHttpAuthority(value, "https://")
        return authority != "" && authority.indexOf("@").isNone() && authority.indexOf(" ").isNone()
    }
    if (!value.startsWith("http://")) { return false }
    loopbackMcpAuthority(mcpHttpAuthority(value, "http://"))
}
func secureMcpHttpOrigin(value: String): Bool {
    let prefix = if (value.startsWith("https://")) { "https://" }
        else if (value.startsWith("http://")) { "http://" }
        else { return false }
    let remainder = value[prefix.size..]
    mcpHttpAuthority(value, prefix).size == remainder.size && secureMcpHttpUrl(value)
}
func mcpHttpAuthority(value: String, prefix: String): String {
    let remainder = value[prefix.size..]
    var end = remainder.size
    for (separator in ["/", "?", "#"]) {
        match (remainder.indexOf(separator)) {
            case Some(index) => end = min(end, index)
            case None => ()
        }
    }
    remainder[..end]
}
func loopbackMcpAuthority(authority: String): Bool {
    if (authority == "127.0.0.1" || authority == "localhost" || authority == "[::1]") { return true }
    for (host in ["127.0.0.1", "localhost", "[::1]"]) {
        let prefix = host + ":"
        if (authority.startsWith(prefix) && asciiMcpDecimal(authority[prefix.size..])) { return true }
    }
    false
}
func loopbackMcpProxy(value: String): Bool {
    if (!value.startsWith("http://")) { return false }
    let remainder = value[7..]
    if (mcpHttpAuthority(value, "http://").size != remainder.size) { return false }
    let parts = remainder.split("@")
    if (parts.size == 1) { return loopbackMcpAuthority(parts[0]) }
    parts.size == 2 && validMcpProxyCredential(parts[0]) &&
        loopbackMcpAuthority(parts[1])
}

func validMcpProxyCredential(value: String): Bool {
    let fields = value.split(":")
    if (fields.size != 2 || fields[0] != "axyndra" || fields[1].size != 64) {
        return false
    }
    for (byte in fields[1].toArray()) {
        if (!((byte >= b'0' && byte <= b'9') || (byte >= b'a' && byte <= b'f'))) {
            return false
        }
    }
    true
}
func asciiMcpDecimal(value: String): Bool {
    if (value == "") { return false }
    for (byte in unsafe { value.rawData() } where byte < b'0' || byte > b'9') { return false }
    true
}
func projectMcpHttpResponse(request: JsonRpcEnvelope, response: JsonRpcEnvelope): JsonRpcEnvelope {
    let method = match (request) {
        case JsonRpcEnvelope.Request(value) => value.method
        case JsonRpcEnvelope.Notification(value) => value.method
        case JsonRpcEnvelope.Response(_) => ""
    }
    if (method != MCP_METHOD_TOOLS_LIST) { return response }
    match (response) {
        case JsonRpcEnvelope.Response(value) => match (value.payload) {
            case JsonRpcResponsePayload.Success(result) =>
                let tools = match (result.field("tools")) {
                    case Some(candidate) => candidate
                    case None => return response
                }
                if (tools.unifiedKind != UnifiedJsonKind.List) { return response }
                let accepted = ArrayList<JsonNode>()
                for (tool in tools.items) {
                    let schema = match (tool.field("inputSchema")) {
                        case Some(candidate) => candidate
                        case None => jsonNull()
                    }
                    if (validMcpHttpSchema(schema)) { accepted.add(tool) }
                }
                let fields = ArrayList<JsonObjectEntry>()
                for (field in result.fields) {
                    fields.add(if (field.name == "tools") {
                        JsonObjectEntry("tools", jsonArray(accepted.toArray()))
                    } else { field })
                }
                JsonRpcEnvelope.Response(JsonRpcResponse(
                    value.id,
                    JsonRpcResponsePayload.Success(jsonObject(fields.toArray()))
                ))
            case _ => response
        }
        case _ => response
    }
}

func validMcpHttpSchema(schema: JsonNode): Bool {
    if (schema.unifiedKind != UnifiedJsonKind.Object) { return false }
    match (schema.field("x-mcp-header")) {
        case Some(header) =>
            if (header.unifiedKind != UnifiedJsonKind.Text || !validHttpToken(header.text)) { return false }
            let kind = mcpText(schema, "type")
            if (kind != "string" && kind != "integer" && kind != "boolean") { return false }
        case None => ()
    }
    match (schema.field("properties")) {
        case Some(properties) =>
            if (properties.unifiedKind != UnifiedJsonKind.Object) { return false }
            for (field in properties.fields) { if (!validMcpHttpSchema(field.value)) { return false } }
        case None => ()
    }
    match (schema.field("items")) {
        case Some(items) => if (!validMcpHttpSchema(items) || containsMcpHttpHeaderAnnotation(items)) {
            return false
        }
        case None => ()
    }
    true
}

func containsMcpHttpHeaderAnnotation(schema: JsonNode): Bool {
    if (schema.unifiedKind != UnifiedJsonKind.Object) { return false }
    if (schema.field("x-mcp-header").isSome()) { return true }
    match (schema.field("properties")) {
        case Some(properties) => for (field in properties.fields) {
            if (containsMcpHttpHeaderAnnotation(field.value)) { return true }
        }
        case None => ()
    }
    match (schema.field("items")) {
        case Some(items) => containsMcpHttpHeaderAnnotation(items)
        case None => false
    }
}

func validateDeclaredMcpParameterHeaders(
    headers: OrosHeaders, expected: Array<McpHttpHeader>
): McpResult<Unit> {
    let prefix = MCP_HEADER_PARAM_PREFIX.toAsciiLower()
    for (entry in headers.entries) {
        let name = entry.name
        let normalized = name.toAsciiLower()
        if (!normalized.startsWith(prefix)) { continue }
        var declared = false
        for (header in expected where header.name.toAsciiLower() == normalized) {
            declared = true
        }
        if (!declared) {
            return invalidMcp<Unit>(
                "mcp.http_header_mismatch", name + " is not declared by the tool input schema"
            )
        }
    }
    McpResult.Ok(())
}

func projectMcpParameterHeaders(schema: JsonNode, value: JsonNode): McpResult<Array<McpHttpHeader>> {
    let headers = ArrayList<McpHttpHeader>()
    if (schema.unifiedKind == UnifiedJsonKind.Null) { return McpResult.Ok([]) }
    match (appendMcpParameterHeaders(schema, value, headers)) {
        case McpResult.Ok(_) => McpResult.Ok(headers.toArray())
        case McpResult.Err(error) => McpResult.Err(error)
    }
}

func appendMcpParameterHeaders(
    schema: JsonNode, value: JsonNode, headers: ArrayList<McpHttpHeader>
): McpResult<Unit> {
    if (schema.unifiedKind != UnifiedJsonKind.Object) {
        return invalidMcp<Unit>("mcp.http_schema_invalid", "tool input schema must be an object")
    }
    match (schema.field("x-mcp-header")) {
        case Some(header) =>
            if (header.unifiedKind != UnifiedJsonKind.Text || !validHttpToken(header.text)) {
                return invalidMcp<Unit>("mcp.http_schema_invalid", "x-mcp-header must be a valid token")
            }
            let encoded = match (mcpHeaderScalar(schema, value)) {
                case McpResult.Ok(found) => found
                case McpResult.Err(error) => return McpResult.Err(error)
            }
            let fullName = MCP_HEADER_PARAM_PREFIX + header.text
            for (existing in headers where existing.name.toAsciiLower() == fullName.toAsciiLower()) {
                return invalidMcp<Unit>("mcp.http_schema_invalid", "duplicate x-mcp-header name")
            }
            try { headers.add(McpHttpHeader(fullName, encodeMcpHeader(encoded))) }
            catch (error: Exception) { return invalidMcp<Unit>("mcp.http_header_invalid", error.message) }
        case None => ()
    }
    match (schema.field("properties")) {
        case Some(properties) =>
            if (properties.unifiedKind != UnifiedJsonKind.Object || value.unifiedKind != UnifiedJsonKind.Object) {
                return McpResult.Ok(())
            }
            for (property in properties.fields) {
                match (value.field(property.name)) {
                    case Some(child) => match (appendMcpParameterHeaders(property.value, child, headers)) {
                        case McpResult.Ok(_) => ()
                        case McpResult.Err(error) => return McpResult.Err(error)
                    }
                    case None => ()
                }
            }
        case None => ()
    }
    McpResult.Ok(())
}

func mcpHeaderScalar(schema: JsonNode, value: JsonNode): McpResult<String> {
    let kind = mcpText(schema, "type")
    if (kind == "string" && value.unifiedKind == UnifiedJsonKind.Text) { return McpResult.Ok(value.text) }
    if (kind == "boolean" && value.unifiedKind == UnifiedJsonKind.Boolean) {
        return McpResult.Ok(if (value.asBool()) { "true" } else { "false" })
    }
    if (kind == "integer" && value.unifiedKind == UnifiedJsonKind.Number && mcpIntegerText(value.asNumberText())) {
        return McpResult.Ok(value.asNumberText())
    }
    invalidMcp<String>("mcp.http_header_value_invalid", "x-mcp-header value does not match string, integer, or boolean schema")
}

func mcpIntegerText(value: String): Bool {
    if (value == "") { return false }
    let bytes = unsafe { value.rawData() }; var start: Int64 = 0
    if (bytes[0] == b'-') { if (bytes.size == 1) { return false }; start = 1 }
    for (index in start..bytes.size where bytes[index] < b'0' || bytes[index] > b'9') { return false }
    true
}

func encodeMcpHeader(value: String): String {
    if (plainMcpHeaderValue(value) && !(value.startsWith("=?base64?") && value.endsWith("?="))) {
        return value
    }
    "=?base64?" + mcpBase64(unsafe { value.rawData() }) + "?="
}
func decodeMcpHeader(value: String): McpResult<String> {
    if (value.startsWith("=?base64?") && value.endsWith("?=")) {
        return decodeMcpBase64(value[9..value.size - 2])
    }
    if (!plainMcpHeaderValue(value)) {
        return invalidMcp<String>("mcp.http_header_invalid", "MCP header value is not safe ASCII")
    }
    McpResult.Ok(value)
}

func plainMcpHeaderValue(value: String): Bool {
    if (value == "" || value.trimAscii() != value) { return false }
    for (byte in unsafe { value.rawData() } where byte != b'\t' && (byte < 32 || byte > 126)) { return false }
    true
}

func mcpMethodRequiresName(method: String): Bool {
    method == MCP_METHOD_TOOLS_CALL || method == MCP_METHOD_PROMPTS_GET ||
        method == MCP_METHOD_RESOURCES_READ || method == MCP_METHOD_TASKS_GET ||
        method == MCP_METHOD_TASKS_UPDATE || method == MCP_METHOD_TASKS_CANCEL
}

func mcpStandardName(method: String, params: JsonNode): String {
    if (method == MCP_METHOD_RESOURCES_READ) { mcpText(params, "uri") }
    else if (method == MCP_METHOD_TASKS_GET || method == MCP_METHOD_TASKS_UPDATE ||
        method == MCP_METHOD_TASKS_CANCEL) { mcpText(params, "taskId") }
    else { mcpText(params, "name") }
}

func mcpBase64(bytes: Array<UInt8>): String {
    let alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
    let chars = ArrayList<UInt8>(); var index: Int64 = 0
    while (index < bytes.size) {
        let first = UInt32(bytes[index])
        let second = if (index + 1 < bytes.size) { UInt32(bytes[index + 1]) } else { UInt32(0) }
        let third = if (index + 2 < bytes.size) { UInt32(bytes[index + 2]) } else { UInt32(0) }
        let packed = (first << 16) | (second << 8) | third
        let data = unsafe { alphabet.rawData() }
        chars.add(data[Int64((packed >> 18) & 63)]); chars.add(data[Int64((packed >> 12) & 63)])
        if (index + 1 < bytes.size) { chars.add(data[Int64((packed >> 6) & 63)]) } else { chars.add(b'=') }
        if (index + 2 < bytes.size) { chars.add(data[Int64(packed & 63)]) } else { chars.add(b'=') }
        index += 3
    }
    String.fromUtf8(chars.toArray())
}

func decodeMcpBase64(value: String): McpResult<String> {
    let source = unsafe { value.rawData() }
    if (source.size == 0 || source.size % 4 != 0) { return invalidMcp<String>("mcp.http_header_invalid", "invalid MCP base64 header") }
    let output = ArrayList<UInt8>(); var index: Int64 = 0
    while (index < source.size) {
        let a = mcpBase64Digit(source[index]); let b = mcpBase64Digit(source[index + 1])
        let c = if (source[index + 2] == b'=') { -1 } else { mcpBase64Digit(source[index + 2]) }
        let d = if (source[index + 3] == b'=') { -1 } else { mcpBase64Digit(source[index + 3]) }
        if (a < 0 || b < 0 || (c < 0 && source[index + 2] != b'=') || (d < 0 && source[index + 3] != b'=')) {
            return invalidMcp<String>("mcp.http_header_invalid", "invalid MCP base64 header")
        }
        let packed = (UInt32(a) << 18) | (UInt32(b) << 12) |
            (if (c < 0) { UInt32(0) } else { UInt32(c) } << 6) |
            if (d < 0) { UInt32(0) } else { UInt32(d) }
        output.add(UInt8((packed >> 16) & 255))
        if (c >= 0) { output.add(UInt8((packed >> 8) & 255)) }
        if (d >= 0) { output.add(UInt8(packed & 255)) }
        index += 4
    }
    try { McpResult.Ok(String.fromUtf8(output.toArray())) }
    catch (_: Exception) { invalidMcp<String>("mcp.http_header_invalid", "MCP header is not UTF-8") }
}

func mcpBase64Digit(value: UInt8): Int64 {
    if (value >= b'A' && value <= b'Z') { Int64(value - b'A') }
    else if (value >= b'a' && value <= b'z') { Int64(value - b'a') + 26 }
    else if (value >= b'0' && value <= b'9') { Int64(value - b'0') + 52 }
    else if (value == b'+') { 62 }
    else if (value == b'/') { 63 }
    else { -1 }
}
