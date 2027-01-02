package http_worker

import http_transport.*
import oros.bytes.ByteView
import oros.http.*
import oros.io.readStreamToEnd
import std.collection.*
import std.convert.*
import std.env.*

const WORKER_MAX_URL_BYTES: Int64 = 16384
const WORKER_MAX_BODY_LIMIT: Int64 = 67108864
const WORKER_MAX_STDIN_BODY_BYTES: Int64 = 67108864
const WORKER_MAX_RESPONSE_HEADER_BYTES: Int64 = 32768
const WORKER_CONNECT_TIMEOUT_MS: Int64 = 10000
const WORKER_IO_BUFFER_BYTES: Int64 = 16384

class WorkerConfig {
    let method: String
    let url: String
    let headers: Array<HttpHeader>
    let maxBytes: Int64
    let timeoutMillis: Int64
    let stream: Bool
    let body: ?String

    init(method: String, url: String, headers: Array<HttpHeader>, maxBytes: Int64,
        timeoutMillis: Int64, stream: Bool, body: ?String) {
        this.method = method
        this.url = url
        this.headers = headers
        this.maxBytes = maxBytes
        this.timeoutMillis = timeoutMillis
        this.stream = stream
        this.body = body
    }
}

func writeWorkerError(message: String): Unit {
    let stderr = getStdErr()
    stderr.write((message + "\n").toArray())
    stderr.flush()
}

func isValidHttpToken(value: String): Bool {
    if (value == "" || value.size > 128) { return false }
    for (byte in value.toArray()) {
        let ok = (byte >= 48u8 && byte <= 57u8) ||
            (byte >= 65u8 && byte <= 90u8) ||
            (byte >= 97u8 && byte <= 122u8) ||
            byte == 33u8 || byte == 35u8 || byte == 36u8 || byte == 37u8 ||
            byte == 38u8 || byte == 39u8 || byte == 42u8 || byte == 43u8 ||
            byte == 45u8 || byte == 46u8 || byte == 94u8 || byte == 95u8 ||
            byte == 96u8 || byte == 124u8 || byte == 126u8
        if (!ok) { return false }
    }
    true
}

func hasSafeHeaderBytes(value: String, allowTab: Bool): Bool {
    for (byte in value.toArray()) {
        if (byte == 13u8 || byte == 10u8 || byte == 0u8 || byte == 127u8) { return false }
        if (byte < 32u8 && !(allowTab && byte == 9u8)) { return false }
    }
    true
}

func parseNonNegativeInt(text: String): ?Int64 {
    if (text == "" || text.size > 18) { return None }
    for (byte in text.toArray() where byte < 48u8 || byte > 57u8) { return None }
    try {
        let value = Int64.parse(text)
        if (value < 0) { None } else { Some(value) }
    } catch (_: Exception) { None }
}

func parseHeaderSpec(spec: String): ?HttpHeader {
    let colon = match (spec.indexOf(":")) {
        case Some(value) => value
        case None => return None
    }
    let name = spec[..colon]
    if (!isValidHttpToken(name)) { return None }
    var value = spec[colon + 1..]
    if (value.startsWith(" ")) {
        value = value[1..]
    }
    if (!hasSafeHeaderBytes(value, true)) { return None }
    try { Some(HttpHeader(name, value)) } catch (_: Exception) { None }
}

func parseArguments(argv: Array<String>): ?WorkerConfig {
    var method: ?String = None
    var url: ?String = None
    var maxBytes: ?Int64 = None
    var timeoutMillis: Int64 = 0
    var hasTimeout = false
    var stream = false
    var body: ?String = None
    let headers = ArrayList<HttpHeader>()

    var index: Int64 = 1
    while (index < argv.size) {
        let flag = argv[index]
        if (flag == "--stream") {
            if (stream) { return None }
            stream = true
            index += 1
        } else if (flag == "--method") {
            if (method.isSome() || index + 1 >= argv.size) { return None }
            let value = argv[index + 1]
            if (!isValidHttpToken(value)) { return None }
            method = Some(value)
            index += 2
        } else if (flag == "--url") {
            if (url.isSome() || index + 1 >= argv.size) { return None }
            let value = argv[index + 1]
            if (value.size == 0 || value.size > WORKER_MAX_URL_BYTES) { return None }
            let lower = value.toAsciiLower()
            if (!lower.startsWith("http://") && !lower.startsWith("https://")) { return None }
            url = Some(value)
            index += 2
        } else if (flag == "--header") {
            if (index + 1 >= argv.size) { return None }
            match (parseHeaderSpec(argv[index + 1])) {
                case Some(header) => headers.add(header)
                case None => return None
            }
            index += 2
        } else if (flag == "--max-bytes") {
            if (maxBytes.isSome() || index + 1 >= argv.size) { return None }
            let parsed = match (parseNonNegativeInt(argv[index + 1])) {
                case Some(value) => value
                case None => return None
            }
            if (parsed < 1 || parsed > WORKER_MAX_BODY_LIMIT) { return None }
            maxBytes = Some(parsed)
            index += 2
        } else if (flag == "--timeout-ms") {
            if (hasTimeout || index + 1 >= argv.size) { return None }
            let parsed = match (parseNonNegativeInt(argv[index + 1])) {
                case Some(value) => value
                case None => return None
            }
            timeoutMillis = parsed
            hasTimeout = true
            index += 2
        } else if (flag == "--body") {
            if (body.isSome() || index + 1 >= argv.size) { return None }
            body = Some(argv[index + 1])
            index += 2
        } else {
            return None
        }
    }

    if (method.isNone() || url.isNone() || maxBytes.isNone()) { return None }
    if (stream && body.isSome()) { return None }
    Some(WorkerConfig(
        method.getOrThrow(),
        url.getOrThrow(),
        headers.toArray(),
        maxBytes.getOrThrow(),
        timeoutMillis,
        stream,
        body
    ))
}

func isValidLoopbackProxy(proxy: String): Bool {
    let prefix = "http://127.0.0.1:"
    if (!proxy.startsWith(prefix)) { return false }
    var rest = proxy[prefix.size..]
    if (rest.endsWith("/")) { rest = rest[..rest.size - 1] }
    if (rest.size < 1 || rest.size > 5) { return false }
    for (byte in rest.toArray() where byte < 48u8 || byte > 57u8) { return false }
    let port = try { Int64.parse(rest) } catch (_: Exception) { return false }
    port >= 1 && port <= 65535
}

func resolveProxyUrl(url: String): ?String {
    let isHttps = url.toAsciiLower().startsWith("https://")
    let candidates = if (isHttps) {
        ["HTTPS_PROXY", "https_proxy"]
    } else {
        ["HTTP_PROXY", "http_proxy"]
    }
    for (name in candidates) {
        match (getVariable(name)) {
            case Some(raw) =>
                let trimmed = raw.trimAscii()
                if (trimmed != "") {
                    if (isValidLoopbackProxy(trimmed)) { return Some(trimmed) }
                    return None
                }
            case None => ()
        }
    }
    None
}

func buildRequestHeaders(config: WorkerConfig): ?HttpHeaders {
    try {
        let builder = HttpHeaders.builder()
        var hasContentType = false
        for (entry in config.headers) {
            if (entry.name.toAsciiLower() == "content-type") { hasContentType = true }
            builder.add(entry.name, entry.value)
        }
        // Match curl --data-binary default when small request omits Content-Type.
        if (!config.stream && config.body.isSome() && !hasContentType) {
            builder.add("Content-Type", "application/x-www-form-urlencoded")
        }
        Some(builder.build())
    } catch (_: Exception) { None }
}

func readStdinBody(): ?ByteView {
    try {
        Some(ByteView(readStreamToEnd(getStdIn(), maxBytes: WORKER_MAX_STDIN_BODY_BYTES)))
    } catch (_: Exception) { None }
}

func sanitizeReason(reason: String): String {
    let bytes = ArrayList<Byte>()
    for (byte in reason.toArray()) {
        if (bytes.size >= 128) { break }
        if (byte >= 32u8 && byte != 127u8) { bytes.add(byte) }
    }
    if (bytes.isEmpty()) { "" } else { String.fromUtf8(bytes.toArray()) }
}

func formatStreamHead(head: Http1ResponseHead): ?Array<Byte> {
    let status = Int64(head.status)
    if (status < 200 || status > 599) { return None }
    let out = ArrayList<Byte>()
    let reason = sanitizeReason(head.reason)
    let version = if (head.version == HttpVersion.Http10) { "HTTP/1.0 " } else { "HTTP/1.1 " }
    let statusLine = version + status.toString() + (if (reason == "") { "" } else { " " + reason }) + "\r\n"
    out.add(all: statusLine.toArray())
    for (entry in head.headers.entries) {
        let lower = entry.name.toAsciiLower()
        // Exchange.read yields dechunked body bytes; do not emit Transfer-Encoding.
        if (lower == "transfer-encoding") { continue }
        if (!isValidHttpToken(entry.name) || !hasSafeHeaderBytes(entry.value, true)) { return None }
        let line = entry.name + ": " + entry.value + "\r\n"
        if (out.size + line.size + 2 > WORKER_MAX_RESPONSE_HEADER_BYTES) { return None }
        out.add(all: line.toArray())
    }
    out.add(all: "\r\n".toArray())
    Some(out.toArray())
}

func runExchange(config: WorkerConfig, proxyUrl: String, headers: HttpHeaders, requestBody: ?ByteView): ?String {
    let exchange = try {
        OrosExchange(
            config.url,
            config.method,
            headers,
            requestBody,
            timeoutMillis: config.timeoutMillis,
            proxyUrl: proxyUrl,
            maxBodyBytes: config.maxBytes,
            connectMillis: WORKER_CONNECT_TIMEOUT_MS
        )
    } catch (_: Exception) {
        return Some("http_worker: exchange init failed")
    }

    let stdout = getStdOut()
    try {
        let head = exchange.send()
        let status = Int64(head.status)
        if (status < 100 || status > 599) {
            return Some("http_worker: invalid response status")
        }
        if (config.stream) {
            let formatted = match (formatStreamHead(head)) {
                case Some(value) => value
                case None => return Some("http_worker: invalid response headers")
            }
            stdout.write(formatted)
            stdout.flush()
        }

        let buffer = Array<Byte>(WORKER_IO_BUFFER_BYTES, repeat: 0)
        var totalBytes: Int64 = 0
        while (true) {
            let readCount = try { exchange.read(buffer) } catch (_: Exception) {
                return Some("http_worker: response read failed")
            }
            if (readCount == 0) { break }
            if (readCount < 0) {
                return Some("http_worker: response read invalid")
            }
            totalBytes += readCount
            if (totalBytes > config.maxBytes) {
                return Some("http_worker: response body limit exceeded")
            }
            stdout.write(buffer[..readCount])
            stdout.flush()
        }

        if (!config.stream) {
            stdout.write(("\n" + status.toString()).toArray())
            stdout.flush()
        }
        None
    } catch (_: Exception) {
        Some("http_worker: exchange failed")
    } finally {
        exchange.close()
    }
}

main(): Int64 {
    let config = match (parseArguments(getCommandLine())) {
        case Some(value) => value
        case None => writeWorkerError("http_worker: invalid arguments"); return 2
    }
    let proxyUrl = match (resolveProxyUrl(config.url)) {
        case Some(value) => value
        case None => writeWorkerError("http_worker: loopback proxy required"); return 2
    }
    let headers = match (buildRequestHeaders(config)) {
        case Some(value) => value
        case None => writeWorkerError("http_worker: invalid request headers"); return 2
    }
    let requestBody: ?ByteView = if (config.stream) {
        if (config.method.toAsciiUpper() == "POST") {
            match (readStdinBody()) {
                case Some(value) => Some(value)
                case None => writeWorkerError("http_worker: request body read failed"); return 2
            }
        } else { None }
    } else {
        match (config.body) {
            case Some(text) => Some(ByteView(text))
            case None => None
        }
    }
    try {
        match (runExchange(config, proxyUrl, headers, requestBody)) {
            case None => 0
            case Some(message) => writeWorkerError(message); 1
        }
    } catch (_: Exception) {
        writeWorkerError("http_worker: exchange cleanup failed")
        1
    }
}
