package mcp4cj

import jsonrpc4cj.*
import json_support.*
import oros.concurrent.CancellationSource as OrosCancellationSource
import oros.io.IOOptions
import oros.json.*
import oros.time.SystemClock
import std.collection.*
import std.io.InputStream
import std.net.*
import std.sync.*
import std.time.*
import std.unittest.*
import std.unittest.testmacro.*

private func rawHttpPost(
    port: Int64,
    target: String,
    body: String,
    method!: String = "POST",
    contentType!: ?String = Some("application/json"),
    extraHeaders!: Array<(String, String)> = []
): String {
    let socket = TcpSocket("127.0.0.1", UInt16(port))
    socket.connect(timeout: Duration.second * 3)
    try {
        let request = StringBuilder()
        request.append("${method} ${target} HTTP/1.1\r\n")
        request.append("Host: 127.0.0.1:${port}\r\n")
        match (contentType) {
            case Some(value) => request.append("Content-Type: ${value}\r\n")
            case None => ()
        }
        for ((name, value) in extraHeaders) {
            request.append("${name}: ${value}\r\n")
        }
        let bodyBytes = body.toArray()
        request.append("Content-Length: ${bodyBytes.size}\r\n")
        request.append("Connection: close\r\n\r\n")
        request.append(body)
        socket.write(request.toString().toArray())
        let response = ArrayList<Byte>()
        let chunk = Array<Byte>(4096, repeat: 0)
        while (true) {
            let count = socket.read(chunk)
            if (count <= 0) { break }
            for (index in 0..count) { response.add(chunk[index]) }
        }
        String.fromUtf8(response.toArray())
    } finally {
        socket.close()
    }
}

private func awaitServerReady(server: StreamableHttpMcpServer): Unit {
    let deadline = MonoTime.now() + Duration.second * 3
    while (server.state() != McpLifecycleState.Ready && MonoTime.now() < deadline) {
        sleep(Duration.millisecond * 5)
    }
    @Expect(server.state() == McpLifecycleState.Ready, true)
}

private func mcpPostHeaders(
    method: String,
    accept!: String = "application/json, text/event-stream",
    origin!: String = "",
    authorization!: String = "",
    extra!: Array<(String, String)> = []
): Array<(String, String)> {
    let headers = ArrayList<(String, String)>()
    headers.add(("Accept", accept))
    headers.add((MCP_HEADER_PROTOCOL_VERSION, MCP_PROTOCOL_VERSION))
    headers.add((MCP_HEADER_METHOD, method))
    if (origin != "") { headers.add(("Origin", origin)) }
    if (authorization != "") { headers.add(("Authorization", authorization)) }
    for (entry in extra) { headers.add(entry) }
    headers.toArray()
}

private func responseStatusLine(raw: String): String {
    match (raw.indexOf("\r\n")) {
        case Some(index) => raw[..index]
        case None => raw
    }
}

@Test
class McpOrosHttpServerTests {
    @TestCase
    func preBindsEphemeralPortAndTracksLifecycleStates() {
        let server = match (openStreamableHttpMcpServer(
            McpStreamableHttpServerConfig(port: 0),
            McpServerBuilder().build()
        )) {
            case McpResult.Ok(value) => value
            case McpResult.Err(error) => throw error
        }
        @Expect(server.state() == McpLifecycleState.Created, true)
        @Expect(server.port() > 0, true)
        let serving = spawn { server.serve() }
        try {
            awaitServerReady(server)
            match (server.serve()) {
                case McpResult.Err(error) => @Expect(error.code, "mcp.http_server_already_started")
                case McpResult.Ok(_) => @Fail("second serve() unexpectedly succeeded")
            }
        } finally {
            @Expect(server.close().isOk(), true)
            @Expect(server.close().isOk(), true)
            @Expect(server.state() == McpLifecycleState.Stopped, true)
            @Expect(serving.get().isOk(), true)
        }
    }

    @TestCase
    func idleConnectionBurstIsBoundedBeforeAnyRequestArrives() {
        let server = match (openStreamableHttpMcpServer(
            McpStreamableHttpServerConfig(port: 0, maxConcurrentRequests: 1), McpServerBuilder().build()
        )) {
            case McpResult.Ok(value) => value
            case McpResult.Err(error) => throw error
        }
        let serving = spawn { server.serve() }
        let sockets = ArrayList<TcpSocket>()
        try {
            awaitServerReady(server)
            for (_ in 0..33) {
                let socket = TcpSocket("127.0.0.1", UInt16(server.port()))
                sockets.add(socket)
                socket.readTimeout = Some(Duration.second * 3)
                socket.connect(timeout: Duration.second * 3)
            }
            let buffer = Array<Byte>(256, repeat: 0)
            @Expect(sockets[32].read(buffer), 0)
            sockets[31].write("GET /missing HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n".toArray())
            @Expect(sockets[31].read(buffer) > 0)
        } finally {
            for (socket in sockets) { socket.close() }
            @Expect(server.close().isOk())
            @Expect(serving.get().isOk())
        }
    }

    @TestCase
    func closeBeforeServeReleasesPreBoundServer() {
        let server = match (openStreamableHttpMcpServer(
            McpStreamableHttpServerConfig(port: 0),
            McpServerBuilder().build()
        )) {
            case McpResult.Ok(value) => value
            case McpResult.Err(error) => throw error
        }
        @Expect(server.port() > 0, true)
        @Expect(server.close().isOk(), true)
        @Expect(server.state() == McpLifecycleState.Stopped, true)
        match (server.serve()) {
            case McpResult.Err(error) => @Expect(error.code, "mcp.http_server_already_started")
            case McpResult.Ok(_) => @Fail("serve() succeeded after close()")
        }
    }

    @TestCase
    func validatesPathMethodHeadersOriginTokenAndBodyLimit() {
        let server = match (openStreamableHttpMcpServer(
            McpStreamableHttpServerConfig(
                port: 0,
                bearerToken: "oros-secret-token",
                originAllowlist: ["https://allowed.example"],
                framing: McpFramingConfig(maxFrameBytes: 1024)
            ),
            McpServerBuilder().build()
        )) {
            case McpResult.Ok(value) => value
            case McpResult.Err(error) => throw error
        }
        let serving = spawn { server.serve() }
        try {
            awaitServerReady(server)
            let p = server.port()
            let validBody = encodeJsonRpc(JsonRpcEnvelope.Request(
                JsonRpcRequest(jsonRpcNumberId(1), MCP_METHOD_DISCOVER, params: withMcpRequestMeta(jsonObject([]), McpRequestMeta()))
            ))
            let validHeaders = mcpPostHeaders(
                MCP_METHOD_DISCOVER,
                origin: "https://allowed.example",
                authorization: "Bearer oros-secret-token"
            )

            @Expect(responseStatusLine(rawHttpPost(p, "/other", validBody, extraHeaders: validHeaders)).contains(" 404 "), true)
            @Expect(responseStatusLine(rawHttpPost(p, "/mcp", "", method: "GET", contentType: None, extraHeaders: validHeaders)).contains(" 405 "), true)
            @Expect(responseStatusLine(rawHttpPost(p, "/mcp", validBody, contentType: Some("text/plain"), extraHeaders: validHeaders)).contains(" 415 "), true)
            @Expect(responseStatusLine(rawHttpPost(p, "/mcp", validBody, contentType: Some("application/json"), extraHeaders: mcpPostHeaders(
                MCP_METHOD_DISCOVER, origin: "https://allowed.example", authorization: "Bearer oros-secret-token",
                extra: [("Content-Type", "application/json")]
            ))).contains(" 415 "), true)
            @Expect(responseStatusLine(rawHttpPost(p, "/mcp", validBody, extraHeaders: mcpPostHeaders(
                MCP_METHOD_DISCOVER, accept: "application/json", origin: "https://allowed.example", authorization: "Bearer oros-secret-token"
            ))).contains(" 406 "), true)
            @Expect(responseStatusLine(rawHttpPost(p, "/mcp", validBody, extraHeaders: mcpPostHeaders(
                MCP_METHOD_DISCOVER, origin: "https://denied.example", authorization: "Bearer oros-secret-token"
            ))).contains(" 403 "), true)
            let unauthorized = rawHttpPost(p, "/mcp", validBody, extraHeaders: mcpPostHeaders(
                MCP_METHOD_DISCOVER, origin: "https://allowed.example", authorization: "Bearer wrong"
            ))
            @Expect(responseStatusLine(unauthorized).contains(" 401 "), true)
            @Expect(unauthorized.toAsciiLower().contains("www-authenticate: bearer"), true)
            let oversized = String(Array<Rune>(1100, repeat: r'x'))
            @Expect(responseStatusLine(rawHttpPost(p, "/mcp", oversized, extraHeaders: validHeaders)).contains(" 413 "), true)
            @Expect(responseStatusLine(rawHttpPost(p, "/mcp", "{bad json", extraHeaders: validHeaders)).contains(" 400 "), true)
            let ok = rawHttpPost(p, "/mcp", validBody, extraHeaders: validHeaders)
            @Expect(responseStatusLine(ok).contains(" 200 "), true)
            @Expect(ok.toAsciiLower().contains("content-type: application/json; charset=utf-8"), true)
            @Expect(ok.toAsciiLower().contains("cache-control: no-store"), true)
        } finally {
            let _ = server.close()
            let _ = serving.get()
        }
    }

    @TestCase
    func streamsProgressSseIncrementallyBeforeToolCompletes() {
        let release = AtomicBool(false)
        let host = MemoryMcpToolHost([
            McpTool("slow_progress", "slow", jsonObject([JsonObjectEntry("type", jsonString("object"))]))
        ], { _: String, _: JsonNode, continuation: McpToolCallContinuation =>
            continuation.reportProgress(0.5)
            let deadline = MonoTime.now() + Duration.second * 3
            while (!release.load() && MonoTime.now() < deadline) {
                sleep(Duration.millisecond * 5)
            }
            McpResult.Ok(McpCallToolOutcome.Complete(McpCallToolResult([
                jsonObject([JsonObjectEntry("type", jsonString("text")), JsonObjectEntry("text", jsonString("done"))])
            ])))
        })
        let server = match (openStreamableHttpMcpServer(
            McpStreamableHttpServerConfig(port: 0),
            McpServerBuilder().toolProvider(host).build()
        )) {
            case McpResult.Ok(value) => value
            case McpResult.Err(error) => throw error
        }
        let serving = spawn { server.serve() }
        try {
            awaitServerReady(server)
            let p = server.port()
            let callParams = withMcpRequestMeta(
                jsonObject([
                    JsonObjectEntry("name", jsonString("slow_progress")),
                    JsonObjectEntry("arguments", jsonObject([])),
                    JsonObjectEntry("_meta", jsonObject([JsonObjectEntry("progressToken", jsonString("tok-1"))]))
                ]),
                McpRequestMeta()
            )
            let body = encodeJsonRpc(JsonRpcEnvelope.Request(
                JsonRpcRequest(jsonRpcNumberId(9), MCP_METHOD_TOOLS_CALL, params: callParams)
            ))
            let socket = TcpSocket("127.0.0.1", UInt16(p))
            socket.connect(timeout: Duration.second * 3)
            try {
                let req = "POST /mcp HTTP/1.1\r\n" +
                    "Host: 127.0.0.1:${p}\r\n" +
                    "Content-Type: application/json\r\n" +
                    "Accept: text/event-stream, application/json\r\n" +
                    "${MCP_HEADER_PROTOCOL_VERSION}: ${MCP_PROTOCOL_VERSION}\r\n" +
                    "${MCP_HEADER_METHOD}: ${MCP_METHOD_TOOLS_CALL}\r\n" +
                    "${MCP_HEADER_NAME}: slow_progress\r\n" +
                    "Content-Length: ${body.toArray().size}\r\n" +
                    "Connection: close\r\n\r\n" + body
                socket.write(req.toArray())
                let buf = Array<Byte>(4096, repeat: 0)
                var received = ""
                let deadline = MonoTime.now() + Duration.second * 3
                while (!received.contains("notifications/progress") && MonoTime.now() < deadline) {
                    let count = socket.read(buf)
                    if (count <= 0) { break }
                    received += String.fromUtf8(buf[0..count])
                }
                @Expect(received.toAsciiLower().contains("text/event-stream"), true)
                @Expect(received.contains("notifications/progress"), true)
                release.store(true)
                while (!received.contains("\"done\"") && MonoTime.now() < deadline) {
                    let count = socket.read(buf)
                    if (count <= 0) { break }
                    received += String.fromUtf8(buf[0..count])
                }
                @Expect(received.contains("\"done\""), true)
            } finally {
                release.store(true)
                socket.close()
            }
        } finally {
            release.store(true)
            let _ = server.close()
            let _ = serving.get()
        }
    }

    @TestCase
    func cancelsAndClosesSubscriptionStreamWithConcurrencyLimit() {
        let notifications = HoldingNotificationProvider()
        let server = match (openStreamableHttpMcpServer(
            McpStreamableHttpServerConfig(port: 0, maxConcurrentRequests: 1),
            McpServerBuilder().notificationProvider(notifications).build()
        )) {
            case McpResult.Ok(value) => value
            case McpResult.Err(error) => throw error
        }
        let serving = spawn { server.serve() }
        try {
            awaitServerReady(server)
            let p = server.port()
            let owner = "oros-http-server-test-client-123456"
            let subBody = encodeJsonRpc(JsonRpcEnvelope.Request(
                JsonRpcRequest(jsonRpcNumberId(42), MCP_METHOD_SUBSCRIPTIONS_LISTEN, params: withMcpRequestMeta(jsonObject([
                    JsonObjectEntry("notifications", jsonObject([JsonObjectEntry("toolsListChanged", jsonBool(true))]))
                ]), McpRequestMeta()))
            ))
            let socket = TcpSocket("127.0.0.1", UInt16(p))
            socket.connect(timeout: Duration.second * 3)
            try {
                let req = "POST /mcp HTTP/1.1\r\n" +
                    "Host: 127.0.0.1:${p}\r\n" +
                    "Content-Type: application/json\r\n" +
                    "Accept: text/event-stream, application/json\r\n" +
                    "${MCP_HEADER_PROTOCOL_VERSION}: ${MCP_PROTOCOL_VERSION}\r\n" +
                    "${MCP_HEADER_METHOD}: ${MCP_METHOD_SUBSCRIPTIONS_LISTEN}\r\n" +
                    "${MCP_HEADER_CLIENT_INSTANCE_ID}: ${owner}\r\n" +
                    "Content-Length: ${subBody.toArray().size}\r\n" +
                    "Connection: close\r\n\r\n" + subBody
                socket.write(req.toArray())
                let buf = Array<Byte>(4096, repeat: 0)
                var received = ""
                let deadline = MonoTime.now() + Duration.second * 3
                while (!received.contains("subscriptions/acknowledged") && MonoTime.now() < deadline) {
                    let count = socket.read(buf)
                    if (count <= 0) { break }
                    received += String.fromUtf8(buf[0..count])
                }
                @Expect(received.contains("subscriptions/acknowledged"), true)

                let rejected = rawHttpPost(p, "/mcp", subBody, extraHeaders: mcpPostHeaders(
                    MCP_METHOD_SUBSCRIPTIONS_LISTEN,
                    extra: [(MCP_HEADER_CLIENT_INSTANCE_ID, "oros-http-server-test-client-999999")]
                ))
                @Expect(responseStatusLine(rejected).contains(" 503 "), true)

                let cancelBody = encodeJsonRpc(JsonRpcEnvelope.Notification(
                    JsonRpcNotification(MCP_METHOD_CANCELLED, params: withMcpRequestMeta(jsonObject([
                        JsonObjectEntry("requestId", requestIdValue(jsonRpcNumberId(42))),
                        JsonObjectEntry("reason", jsonString("cancel active subscription"))
                    ]), McpRequestMeta()))
                ))
                let cancelResp = rawHttpPost(p, "/mcp", cancelBody, extraHeaders: mcpPostHeaders(
                    MCP_METHOD_CANCELLED,
                    extra: [(MCP_HEADER_CLIENT_INSTANCE_ID, owner)]
                ))
                @Expect(responseStatusLine(cancelResp).contains(" 202 "), true)
                let closeDeadline = MonoTime.now() + Duration.second * 2
                while (notifications.closedSources() != 1 && MonoTime.now() < closeDeadline) {
                    sleep(Duration.millisecond * 5)
                }
                @Expect(notifications.closedSources(), 1)
            } finally {
                socket.close()
            }
        } finally {
            let _ = server.close()
            let _ = serving.get()
        }
    }

    @TestCase
    func sseDirectReaderWakesBlockedReadOnCancellationAndTimeout() {
        let cancelSource = OrosCancellationSource()
        let cancelClosed = AtomicBool(false)
        let cancelStream = BlockingSseTestStream(cancelClosed)
        let cancelReader = McpSseDirectReader(cancelStream, { => cancelClosed.store(true) }, SystemClock())
        let cancelTask = spawn {
            cancelReader.read(Array<Byte>(64, repeat: 0), options: IOOptions(token: cancelSource.token))
        }
        sleep(Duration.millisecond * 20)
        cancelSource.cancel()
        @Expect(cancelTask.get(), 0)
        @Expect(cancelClosed.load(), true)

        let timeoutClosed = AtomicBool(false)
        let timeoutStream = BlockingSseTestStream(timeoutClosed)
        let clock = SystemClock()
        let timeoutReader = McpSseDirectReader(timeoutStream, { => timeoutClosed.store(true) }, clock)
        let count = timeoutReader.read(
            Array<Byte>(64, repeat: 0),
            options: IOOptions(deadline: Some(clock.now() + Duration.millisecond * 30))
        )
        @Expect(count, 0)
        @Expect(timeoutClosed.load(), true)
    }
}

private class BlockingSseTestStream <: InputStream {
    private let closed: AtomicBool
    init(closed: AtomicBool) { this.closed = closed }
    public func read(_: Array<Byte>): Int64 {
        let deadline = MonoTime.now() + Duration.second * 3
        while (!closed.load() && MonoTime.now() < deadline) {
            sleep(Duration.millisecond * 5)
        }
        0
    }
}
