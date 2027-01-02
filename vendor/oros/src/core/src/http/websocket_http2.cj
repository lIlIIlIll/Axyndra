/* Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea,
 * src/http/server.cj and src/http/client.cj, Apache-2.0. The existing H2
 * CONNECT state machine owns admission and refusal; WebSocket owns framing. */
package oros.http

import oros.io.{DirectResource, IOOptions}
import oros.time.Clock
import std.collection.ArrayList

private const WebSocketProtocol = "websocket"

/**
 * 扩展 CONNECT 升级结果，调用方须关闭成功会话或被拒绝的响应流。
 */
public enum Http2WebSocketResult {
    /**
     * 通过校验的 WebSocket 会话。
     */
    | Connected(WebSocketSession)
    /**
     * 可继续读取 HTTP 响应的拒绝流。
     */
    | Rejected(Http2Stream)
}

/**
 * 在已经选定的 HTTP/2 连接上发起 RFC 8441 握手，不回退其他协议。
 * @param connection 由调用方为请求源站选定的连接。
 * @param request 目标、子协议和额外字段。
 * @param crypto 只用于帧掩码的提供方。
 * @param limits 默认 WebSocketLimits()。
 * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
 * @return 须关闭的会话或可读拒绝流。
 * @throws WebSocketException 握手响应字段或子协议非法。
 * @throws IllegalArgumentException 期限与时钟域不符。
 * @throws IOException 操作被停止、超时或传输失败。
 */
public func connectWebSocket(connection: Http2Connection, request: WebSocketHandshakeRequest, crypto: WebSocketCrypto,
    limits!: WebSocketLimits = WebSocketLimits(), options!: IOOptions = IOOptions()): Http2WebSocketResult {
    options.checkActive(connection.clock)
    let stream = connection.openPreparedConnect(webSocketConnectHead(request), options)
    awaitWebSocket(stream, request, crypto, limits, options)
}

/**
 * 通过现有 HTTP/2 源站池发起 RFC 8441 握手，成功会话在关闭前占用一个逻辑租约。
 * @param client 持有连接池的客户端。
 * @param request 握手目标与协议提议。
 * @param crypto 仅提供掩码的服务。
 * @param limits 默认 WebSocketLimits()。
 * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
 * @return 须关闭的会话或可读拒绝流。
 * @throws WebSocketException 握手响应字段或子协议非法。
 * @throws IllegalArgumentException 期限与时钟域不符。
 * @throws IOException 操作被停止、超时或传输失败。
 */
public func connectWebSocket(client: Http2Client, request: WebSocketHandshakeRequest, crypto: WebSocketCrypto,
    limits!: WebSocketLimits = WebSocketLimits(), options!: IOOptions = IOOptions()): Http2WebSocketResult {
    options.checkActive(client.clock)
    let stream = client.openPrepared(request.origin, webSocketConnectHead(request), options)
    awaitWebSocket(stream, request, crypto, limits, options)
}

/**
 * 接管已领取的扩展 CONNECT 流，不协商扩展。200 入队前本地校验失败仍可由调用方回复 HTTP；提交后交接失败则重置流，不发送第二个响应。
 * @param connection 本流所属的服务端连接。
 * @param stream 已通过 acceptRequest 领取并已核实来源及认证的流。
 * @param subProtocol 从提议中选择的子协议，默认无。
 * @param limits 默认 WebSocketLimits()。
 * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
 * @return 接管本流的服务端会话。
 * @throws IllegalArgumentException 请求不是有效 RFC 8441 握手或所选子协议未被提议。
 * @throws IllegalArgumentException 期限与时钟域不符。
 * @throws IOException 操作被停止、超时或传输失败。
 */
public func acceptWebSocket(connection: Http2Connection, stream: Http2Stream, subProtocol!: ?String = None,
    limits!: WebSocketLimits = WebSocketLimits(), options!: IOOptions = IOOptions()): WebSocketSession {
    options.checkActive(connection.clock)
    let request = stream.request.getOrThrow({ => IllegalArgumentException("WebSocket requires an inbound request") })
    validateWebSocketConnect(request, subProtocol)
    let fields: Array<(String, String)> =
        if (let Some(name) <- subProtocol) { [("sec-websocket-protocol", name)] } else { [] }
    let session = WebSocketSession(webSocketTunnel(stream), WebSocketRole.Server, None,
        subProtocol: subProtocol, limits: limits)
    connection.commitProtocolHead(stream, fields, options)
    try {
        let _ = stream.awaitFinalHead(options)
        stream.checkAdoptedHandoff(options)
        session
    } catch (failure: Exception) { discardHttp2Connect(stream, adopted: true); throw failure }
      catch (failure: Error) { discardHttp2Connect(stream, adopted: true); throw failure }
}

private func webSocketConnectHead(request: WebSocketHandshakeRequest): Http2OutgoingRequest {
    let fields = ArrayList<(String, String)>()
    fields.add(("sec-websocket-version", "13"))
    if (!request.offeredProtocols.isEmpty()) {
        fields.add(("sec-websocket-protocol", webSocketProtocolOffer(request.offeredProtocols)))
    }
    for (field in request.headers.entries) {
        if (!http1ProxyOwnedHeader(field.name)) { fields.add((field.name, field.value)) }
    }
    http2ExtendedConnectRequest(request.origin, WebSocketProtocol, fields.toArray(), authority: Some(request.authority))
}

private func awaitWebSocket(stream: Http2Stream, request: WebSocketHandshakeRequest, crypto: WebSocketCrypto,
    limits: WebSocketLimits, options: IOOptions): Http2WebSocketResult {
    handoffHttp2Connect<Http2WebSocketResult>(stream, options, { head =>
        if (head.fields.first("sec-websocket-extensions").isSome() ||
            head.fields.first("sec-websocket-accept").isSome() || head.fields.first("sec-websocket-key").isSome()) {
            throw WebSocketException(WebSocketErrorCode.HandshakeFailed, "unexpected RFC 8441 response field")
        }
        let selected = selectedWebSocketProtocol(request.offeredProtocols, head.fields.all("sec-websocket-protocol"))
        let session = WebSocketSession(webSocketTunnel(stream), WebSocketRole.Client, Some(crypto),
            subProtocol: selected, limits: limits)
        let outcome = Http2WebSocketResult.Connected(session)
        stream.claimProtocol(options)
        outcome
    }, { => Http2WebSocketResult.Rejected(stream) })
}


private func validateWebSocketConnect(request: Http2RequestHead, selection: ?String): Unit {
    let fields = request.fields
    if (request.method != "CONNECT" || request.protocol != Some(WebSocketProtocol)) {
        throw IllegalArgumentException("WebSocket requires RFC 8441 extended CONNECT")
    }
    let versions = fields.all("sec-websocket-version")
    if (versions.size != 1 || versions[0] != "13") {
        throw IllegalArgumentException("WebSocket version 13 is required")
    }
    if (fields.first("sec-websocket-key").isSome() || fields.first("sec-websocket-accept").isSome()) {
        throw IllegalArgumentException("RFC 8441 does not use a WebSocket key or accept digest")
    }
    let protocols = offeredWebSocketTokens(fields.all("sec-websocket-protocol"))
    if (let Some(value) <- selection) {
        validateWebSocketSubProtocol(value)
        if (!protocols.contains(value)) { throw IllegalArgumentException("WebSocket subprotocol was not offered") }
    }
    for (value in fields.all("sec-websocket-extensions")) { WebSocketExtensionOffer(value).validate() }
}

private func offeredWebSocketTokens(fields: Array<String>): ArrayList<String> {
    let values = ArrayList<String>()
    for (field in fields) {
        for (token in field.split(",")) {
            let value = token.trimAscii()
            validateWebSocketSubProtocol(value)
            if (values.size == 32 || values.contains(value)) {
                throw IllegalArgumentException("invalid WebSocket subprotocol offer")
            }
            values.add(value)
        }
    }
    values
}

// RFC 6455 §9.1: ignore supported grammar, not malformed negotiation fields.
// Quoted parameter values are legal only if the unescaped value is a token.
private class WebSocketExtensionOffer {
    private let bytes: Array<Byte>
    private var cursor = 0

    init(value: String) { bytes = value.toArray() }

    func validate(): Unit {
        token()
        while (cursor < bytes.size) {
            let delimiter = bytes[cursor]
            cursor++
            token()
            if (delimiter == b';') {
                if (cursor < bytes.size && bytes[cursor] == b'=') { cursor++; parameter() }
            } else if (delimiter != b',') { malformed() }
        }
    }

    private func spaces(): Unit {
        while (cursor < bytes.size && (bytes[cursor] == b' ' || bytes[cursor] == 9u8)) { cursor++ }
    }

    private func token(): Unit {
        spaces()
        let start = cursor
        while (cursor < bytes.size && isHttpTokenByte(bytes[cursor])) { cursor++ }
        if (start == cursor) { malformed() }
        spaces()
    }

    private func parameter(): Unit {
        spaces()
        if (cursor == bytes.size || bytes[cursor] != b'"') { token(); return }
        cursor++
        let start = cursor
        while (cursor < bytes.size && bytes[cursor] != b'"') {
            if (bytes[cursor] == b'\\') { cursor++ }
            if (cursor == bytes.size || !isHttpTokenByte(bytes[cursor])) { malformed() }
            cursor++
        }
        if (cursor == start || cursor == bytes.size) { malformed() }
        cursor++
        spaces()
    }

    private func malformed(): Nothing { throw IllegalArgumentException("malformed WebSocket extension offer") }
}

private func webSocketTunnel(stream: Http2Stream): HttpDuplex {
    HttpDuplex(stream.adoptedReader(), stream.adoptedWriter(), WebSocketH2Terminal(stream))
}

private class WebSocketH2Terminal <: DirectResource {
    private let stream: Http2Stream
    init(stream: Http2Stream) { this.stream = stream }
    public prop clock: Clock { get() { stream.clock } }
    public func isClosed(): Bool { stream.isClosed() }
    public func abort(): Unit { stream.closeView(IOOptions(), adopted: true) }

    public func close(options!: IOOptions = IOOptions()): Unit {
        stream.endOutput(options, adopted: true)
        if (!stream.awaitPeerEndWithoutData(options)) {
            throw WebSocketException(WebSocketErrorCode.ProtocolViolation, "WebSocket DATA followed Close")
        }
        stream.closeView(options, adopted: true)
    }
}
