/* Adapted from Wirestack src/gzip/client.cj at d496a242fec98cc3271f8f71b5a79a3aba60feea
 * (Apache-2.0). A selected codec owns an Oros HTTP message, not its connection pool. */
package oros.http.gzip

import oros.http.{Http1BodyFraming, Http1ClientRequest, Http1Response, HttpBufferBudget, HttpBufferLease,
    HttpClient, HttpHeaders, HttpLimits, HttpTrailer}
import oros.io.{IOErrorKind, IOException, IOOptions}
import std.sync.AtomicBool

/* Opt-in. Plain HttpClient.request never adds Accept-Encoding or interprets Content-Encoding. */
/**
 * 为借用的 HTTP/1 客户端显式启用 gzip 协商和流式解码。原客户端的请求行为不变。
 */
public class GzipClient {
    private let client: HttpClient
    private let limits: GzipLimits
    private let passThroughUnsupported: Bool

    private let buffers: ?HttpBufferBudget
    private let totalTimeout: ?Duration

    /**
     * 创建解码包装器。非 HEAD 请求在发送前预留解码预算，只有解码响应接管这笔预留。
     *
     * @param client 借用的 HTTP/1 客户端。
     * @param limits 解码资源上限，默认使用 GzipLimits()。
     * @param passThroughUnsupported 是否透传未知、重复或多层编码，默认 false，即拒绝。
     * @param buffers 借用的共享缓冲预算，默认不另行预留。
     */
    public init(client: HttpClient, limits!: GzipLimits = GzipLimits(), passThroughUnsupported!: Bool = false,
        buffers!: ?HttpBufferBudget = None) {
        this(client, limits, passThroughUnsupported, buffers, None)
    }

    /**
     * 创建带总时限的包装器。计时从每次请求预留预算前开始，覆盖读取与解码，只能缩短调用方期限，不代替关闭响应。
     *
     * @param client 借用的 HTTP/1 客户端。
     * @param requestTimeout 每次请求允许的正时长。
     * @param limits 解码资源上限，默认使用 GzipLimits()。
     * @param passThroughUnsupported 是否透传未知、重复或多层编码，默认 false，即拒绝。
     * @param buffers 借用的共享缓冲预算，默认不另行预留。
     * @throws IllegalArgumentException 总时限不是正时长。
     */
    public init(client: HttpClient, requestTimeout: Duration, limits!: GzipLimits = GzipLimits(),
        passThroughUnsupported!: Bool = false, buffers!: ?HttpBufferBudget = None) {
        this(client, limits, passThroughUnsupported, buffers, Some(requestTimeout))
    }

    private init(client: HttpClient, limits: GzipLimits, passThroughUnsupported: Bool,
        buffers: ?HttpBufferBudget, timeout: ?Duration) {
        if (let Some(cap) <- timeout && cap <= Duration.Zero) {
            throw IllegalArgumentException("gzip request timeout must be positive")
        }
        this.client = client
        this.limits = limits
        this.passThroughUnsupported = passThroughUnsupported
        this.buffers = buffers
        totalTimeout = timeout
    }

    /**
     * 仅在请求未指定 Accept-Encoding 时添加 gzip。HEAD、无正文状态和隧道跳过编码选择。
     *
     * @param url 请求的目标 URL。
     * @param request 包含方法、首部及正文的 HTTP/1 请求。
     * @param options 本次操作的截止时间和取消选项，默认使用 IOOptions()。
     * @return 由调用方关闭的原始或解码响应。
     * @throws GzipException 正文编码未知、重复或分层且不允许透传。
     * @throws IOException 等待响应或预留缓冲失败。
     */
    public func request(url: String, request: Http1ClientRequest, options!: IOOptions = IOOptions()): GzipResponse {
        let effective = if (let Some(cap) <- totalTimeout) { options.withTimeout(cap, client.clock) } else { options }
        let outgoing = gzipOffer(request, client.limits)
        let lease = if (request.method.value != "HEAD" && let Some(budget) <- buffers) {
            Some(budget.reserve(limits.maximumRetainedBytes, client.clock, options: effective))
        } else { None<HttpBufferLease> }
        var opened = false
        let wire = try {
            let response = client.request(url, outgoing, options: effective)
            opened = true
            response
        } finally {
            if (!opened && let Some(held) <- lease) { held.close() }
        }
        attach(wire, request.method.value, lease, effective)
    }

    private func attach(wire: Http1Response, method: String, lease: ?HttpBufferLease, options: IOOptions): GzipResponse {
        var handedOff = false
        var retained = false
        try {
            let status = wire.head.status
            let bodyless = method == "HEAD" || status < 200 || status == 204 || status == 205 || status == 304 ||
                wire.head.framing == Http1BodyFraming.Tunnel
            let decode = !bodyless && selectCoding(wire.head.headers, passThroughUnsupported)
            let headers = if (decode) { gzipDecodedHeaders(wire.head.headers, client.limits) } else { wire.head.headers }
            let decoder = if (decode) {
                Some(GzipDecoder(wire, limits, { verified =>
                    if (let Some(held) <- lease) { held.close() }
                    if (verified) { wire.close(options: options) } else { wire.abort() }
                }))
            } else { None<GzipDecoder> }
            let response = GzipResponse(wire, headers, decoder, options)
            retained = decode
            handedOff = true
            response
        } finally {
            if (!retained && let Some(held) <- lease) { held.close() }
            if (!handedOff) {
                try { wire.abort() } catch (_: Exception) {} catch (_: Error) {}
            }
        }
    }
}

/* The original request budget covers every body pull and every bounded batch of CPU work. */
/**
 * 拥有单条 HTTP/1 响应。后续读取沿用发起请求时的预算，不持有连接池所有权。
 */
public class GzipResponse {
    private let wire: Http1Response
    private let decoder: ?GzipDecoder
    private let options: IOOptions
    private let rawEof = AtomicBool(false)
    /**
     * 呈现当前正文对应的首部。
     *
     * @return 解码时移除编码、压缩长度、分帧和原表示校验字段后的首部，否则为原首部。
     */
    public let headers: HttpHeaders
    /**
     * 保留解码前的首部。
     *
     * @return 含原编码和长度信息的响应首部。
     */
    public prop wireHeaders: HttpHeaders { get() { wire.head.headers } }
    /**
     * 保留响应的状态码。
     *
     * @return 最终响应的 HTTP 状态码。
     */
    public prop status: UInt16 { get() { wire.head.status } }
    /**
     * 查询 HTTP/1 定长分帧的长度。
     *
     * @return 线上正文的字节数，非定长分帧时为 None。
     */
    public prop wireContentLength: ?Int64 { get() {
        match (wire.head.framing) { case Http1BodyFraming.ContentLength(count) => Some(count); case _ => None<Int64> }
    } }
    /**
     * 区分原始长度与未知的明文长度。
     *
     * @return 解码时为 None，否则与 wireContentLength 相同。
     */
    public prop contentLength: ?Int64 { get() { if (decoder.isSome()) { None<Int64> } else { wireContentLength } } }
    /**
     * 判断是否选用 gzip 解码。
     *
     * @return 已绑定解码器时为 true。
     */
    public prop isDecoded: Bool { get() { decoder.isSome() } }
    /**
     * 统计解码器实际拉取的压缩数据。
     *
     * @return 包含预读的字节总数，透传时为零。
     */
    public prop encodedBytesRead: Int64 { get() { match (decoder) { case Some(d) => d.encodedBytesRead; case None => 0 } } }
    /**
     * 统计解码器已产生的明文，后续校验失败不回退。
     *
     * @return 累计明文字节数，透传时为零。
     */
    public prop decodedBytes: Int64 { get() { match (decoder) { case Some(d) => d.decodedBytes; case None => 0 } } }
    /**
     * 统计已接受成员头的数量。
     *
     * @return 已识别的 gzip 成员数，透传时为零。
     */
    public prop memberCount: Int64 { get() { match (decoder) { case Some(d) => d.memberCount; case None => 0 } } }
    /**
     * 判断是否已校验所有成员尾部并确认源 EOF。
     *
     * @return 完整验证结束时为 true，透传时为 false。
     */
    public prop integrityVerified: Bool { get() { match (decoder) { case Some(d) => d.integrityVerified; case None => false } } }
    /**
     * 在解码通过完整性检查后公开 HTTP 尾部。
     *
     * @return 可用的尾部，尚未验证或没有尾部时为 None。
     */
    public prop trailer: ?HttpTrailer { get() {
        if (let Some(d) <- decoder && !d.integrityVerified) { return None }
        wire.body.trailer
    } }

    internal init(wire: Http1Response, headers: HttpHeaders, decoder: ?GzipDecoder, options: IOOptions) {
        this.wire = wire; this.headers = headers; this.decoder = decoder; this.options = options
    }

    /**
     * 读取下一段正文。解码错误的 transferred 仅计本次交付的明文前缀，原始读取遇非 Busy 失败会放弃响应。
     *
     * @param destination 调用方提供的输出缓冲区，不保留引用。
     * @return 写入字节数；空目标返回零，非空目标返回零表示 EOF。
     * @throws GzipException 解码并发冲突、格式无效、校验失败或超出解码限额。
     * @throws IOException 已关闭、取消、超时或源读取失败。
     */
    public func read(destination: Array<Byte>): Int64 {
        if (let Some(d) <- decoder) { return d.read(destination, options: options) }
        if (rawEof.load()) { return 0 }
        try {
            let count = wire.read(destination, options: options)
            if (count == 0 && !destination.isEmpty()) { wire.close(options: options); rawEof.store(true) }
            count
        } catch (error: IOException) {
            if (error.kind != IOErrorKind.Busy) { discardWire() }; throw error
        } catch (error: Exception) { discardWire(); throw error }
          catch (error: Error) { discardWire(); throw error }
    }

    private func discardWire(): Unit { try { wire.abort() } catch (_: Exception) {} catch (_: Error) {} }
    /**
     * 停止解码并释放响应。提前终止不代表已验证正文。
     *
     * @throws IOException 底层资源终结失败。
     */
    public func close(): Unit {
        match (decoder) { case Some(d) => d.close(); case None => wire.close(options: options) }
    }
}

internal func gzipOffer(request: Http1ClientRequest, limits: HttpLimits): Http1ClientRequest {
    let value = gzipAcceptEncodingValue(request.headers.getAll("accept-encoding"))
    if (let Some(offer) <- value) {
        let builder = HttpHeaders.builder(limits: limits)
        for (entry in request.headers.entries) { builder.add(entry.name, entry.value) }
        Http1ClientRequest(request.method, request.timeouts, continueWait: request.continueWait,
            headers: builder.add("Accept-Encoding", offer).build(), body: request.body)
    } else { request }
}

private func selectCoding(headers: HttpHeaders, passThrough: Bool): Bool {
    match (gzipSelectedCoding(headers.getAll("content-encoding"))) {
        case GzipCoding.Gzip => true
        case GzipCoding.Plain => false
        case GzipCoding.Other =>
            if (passThrough) { false }
            else { throw GzipException(GzipErrorCode.UnsupportedCoding, "unsupported or layered HTTP content coding") }
    }
}

internal func gzipDecodedHeaders(original: HttpHeaders, limits: HttpLimits): HttpHeaders {
    let builder = HttpHeaders.builder(limits: limits)
    for (entry in original.entries) {
        if (!gzipStripsDecodedField(entry.name)) { builder.add(entry.name, entry.value) }
    }
    builder.build()
}
