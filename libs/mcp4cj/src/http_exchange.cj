package mcp4cj

import std.io.*
import http_transport.OrosExchange
import oros.bytes.ByteView
import oros.http.{Http1BodyFraming, Http1ResponseHead, HttpHeaders}
import oros.tls.{TlsException, TlsContextException}

// Generic HTTP bytes only. The library owns protocol headers and framing.
// An injected broker port must obtain authority separately and clamp these
// requested timeouts to its host-owned lease/deadline.
public class McpHttpExchangeRequest {
    public let url: String
    public let method: String
    public let body: String
    public let readTimeoutMillis: ?Int64
    public let writeTimeoutMillis: Int64
    private let headerValues: Array<McpHttpHeader>
    public prop headers: Array<McpHttpHeader> { get() { headerValues.clone() } }

    public init(url: String, headers: Array<McpHttpHeader>, body: String,
        readTimeoutMillis: ?Int64, writeTimeoutMillis: Int64) {
        if (!secureMcpHttpUrl(url) || writeTimeoutMillis <= 0) {
            throw IllegalArgumentException("invalid MCP HTTP exchange request")
        }
        match (readTimeoutMillis) {
            case Some(value) => if (value <= 0) { throw IllegalArgumentException("invalid HTTP read timeout") }
            case None => ()
        }
        this.url = url
        this.method = "POST"
        this.headerValues = headers.clone()
        this.body = body
        this.readTimeoutMillis = readTimeoutMillis
        this.writeTimeoutMillis = writeTimeoutMillis
    }
}

public interface McpHttpExchangeResponse {
    prop status: Int64
    // Exact metadata whitelist consumed by the existing stateless client.
    // Request protocol/session headers remain part of the request, not this DTO.
    prop contentType: String
    prop bodySize: ?Int64
    prop body: InputStream
    func close(): Unit
}

public interface McpHttpExchange {
    // Exactly one send. close before send must prevent all network effects.
    func send(): McpHttpExchangeResponse
    // Concurrent close interrupts connect/header/body waits; no send/read lock.
    // Late response handles must be closed too. Repetition is harmless.
    func close(): Unit
}

public interface McpHttpExchangePort {
    // Must not perform network I/O. The returned exchange is registered with
    // the transport cancellation owner before send is allowed.
    func prepare(request: McpHttpExchangeRequest): McpHttpExchange
}

// Callback diagnostics can contain broker implementation details or secrets.
// Keep the existing JSON/SSE error codes while translating the client I/O
// boundary. The response owner still closes the underlying stream.
class McpClientResponseInput <: InputStream {
    private let input: InputStream
    init(input: InputStream) { this.input = input }
    public func read(buffer: Array<Byte>): Int64 {
        try { input.read(buffer) }
        catch (_: Exception) { throw IllegalStateException("MCP HTTP response stream failed") }
    }
}

private class OrosMcpResponse <: McpHttpExchangeResponse {
    private let exchange: OrosExchange
    private let head: Http1ResponseHead
    init(exchange: OrosExchange, head: Http1ResponseHead) {
        this.exchange = exchange
        this.head = head
    }
    public prop status: Int64 { get() { Int64(head.status) } }
    public prop contentType: String { get() { singleMcpContentType(head.headers) } }
    public prop bodySize: ?Int64 {
        get() {
            match (head.framing) {
                case Http1BodyFraming.Empty => Some(0)
                case Http1BodyFraming.ContentLength(length) => Some(length)
                case _ => None
            }
        }
    }
    public prop body: InputStream { get() { exchange } }
    public func close(): Unit { exchange.close() }
}

class McpTlsFailure <: Exception {
    let code: String
    init(code: String, message: String) { super(message); this.code = code }
}

private class OrosMcpExchange <: McpHttpExchange {
    private let exchange: OrosExchange
    init(exchange: OrosExchange) { this.exchange = exchange }

    public func send(): McpHttpExchangeResponse {
        try {
            OrosMcpResponse(exchange, exchange.send())
        } catch (_: TlsException) {
            throw McpTlsFailure("mcp.http_tls_verification_failed", "MCP HTTPS TLS certificate verification failed")
        } catch (_: TlsContextException) {
            throw McpTlsFailure("mcp.http_tls_unconfigured", "MCP HTTPS TLS trust configuration is invalid")
        }
    }
    public func close(): Unit { exchange.close() }
}

// Direct library callers only. Installed plugins inject the authorized broker port.
class OrosMcpHttpExchangePort <: McpHttpExchangePort {
    private let proxyUrl: String
    init(proxyUrl: String) { this.proxyUrl = proxyUrl }
    public func prepare(request: McpHttpExchangeRequest): McpHttpExchange {
        let fields = HttpHeaders.builder()
        for (header in request.headers) { fields.add(header.name, header.value) }
        // An SSE subscription may outlive any one frame; its reader bounds each event.
        OrosMcpExchange(OrosExchange(request.url, request.method, fields.build(), Some(ByteView(request.body)),
            proxyUrl: proxyUrl, timeoutMillis: request.readTimeoutMillis ?? 0,
            writeMillis: request.writeTimeoutMillis, maxBodyBytes: Int64.Max))
    }
}
