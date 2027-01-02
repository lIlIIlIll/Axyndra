/*
 * Explicit HTTP/2 gzip response decoding over an existing public
 * `oros.http.Http2Stream`.
 *
 * Reference: Wirestack `d496a242fec98cc3271f8f71b5a79a3aba60feea`,
 * `src/gzip/client.cj` (`GzipClient`, `GzipResponse`) and the HTTP/2 gzip
 * acceptance cases in `src/gzip/native_test.cj`
 * (`http2GzipCloseAndMalformedMemberLeaveActiveSiblingAlive`,
 * `http2TypedStreamCancellationReclaimsDecoderWithoutClosingSibling`), Apache-2.0.
 *
 * Changed for Oros: there is no second connection or protocol engine here.
 * `Http2Connection` still owns the reader and writer tasks, the caller still
 * starts it, awaits readiness and finishes it, and `Http2Stream` still owns its
 * two directions. This package only decides the response coding, projects the
 * decoded header view, and wraps the stream's retained body in the existing
 * `GzipDecoder`.
 *
 * Consequences that belong to the public contract:
 *   - `requestFields` supplies the one `accept-encoding: gzip` offer the caller
 *     passes to `Http2Connection.openRequest`; a caller value always wins, so
 *     an explicit `identity` or `br` is never rewritten.
 *   - `attach` awaits the retained final head and answers one of three ways:
 *     decode `gzip`, pass the body through untouched, or reject a layered or
 *     unknown coding with `GzipErrorCode.UnsupportedCoding`. A rejected or
 *     failed stream is released with `Http2Stream.close`/`abort`, which is
 *     stream-scoped: a sibling stream and the connection stay alive.
 *   - The decoded header view omits `content-encoding`, the compressed
 *     `content-length`, framing and the representation validators that describe
 *     the encoded bytes. The wire head stays readable through `wireHeaders`.
 *   - Trailers are visible only after the member trailer and physical stream
 *     end are verified, so unverified output is never presented as final.
 *   - No automatic replay: a reset, cancelled or malformed stream is reported,
 *     never resubmitted, and `close`/`abort` never close the connection.
 */

package oros.http.gzip

import std.collection.ArrayList
import std.sync.AtomicBool
import oros.http.{Http2HeaderList, Http2ResponseHead, Http2Stream, HttpBufferBudget, HttpBufferLease,
    HttpHeader, HttpHeaders, HttpLimits}
import oros.io.{DirectReader, DirectResource, IOErrorKind, IOException, IOOptions}
import oros.time.Clock

/* Field overhead of one HTTP field line: name, value, ": " and CRLF. Used only
 * to bound the decoded view of a head the protocol layer already admitted. */
private let gzipHttp2FieldOverhead: Int64 = 4

/*
 * One explicit HTTP/2 gzip negotiation policy.
 *
 * It owns no connection: the caller keeps its `Http2Connection` and the stream
 * lifecycle. `limits` bounds the decoder, `passThroughUnsupported` decides
 * whether an unknown or layered coding is returned raw instead of rejected.
 */
/**
 * 在调用方管理的 HTTP/2 连接上按流选择 gzip，不自动重放失败请求。
 */
public class GzipHttp2Policy {
    private let limits: GzipLimits
    private let passThroughUnsupported: Bool
    private let buffers: ?HttpBufferBudget

    /**
     * 配置解码限制和透传策略。只有收到最终首部并选择 gzip 后才预留共享预算。
     *
     * @param limits 解码资源上限，默认使用 GzipLimits()。
     * @param passThroughUnsupported 是否透传未知、重复或多层编码，默认 false，即拒绝。
     * @param buffers 借用的共享缓冲预算，默认不另行预留。
     */
    public init(limits!: GzipLimits = GzipLimits(), passThroughUnsupported!: Bool = false,
        buffers!: ?HttpBufferBudget = None) {
        this.buffers = buffers
        this.limits = limits
        this.passThroughUnsupported = passThroughUnsupported
    }

    /**
     * 为 openRequest 补充小写 accept-encoding: gzip，保留调用方字段顺序、拼写和值。
     *
     * @param existing 已有的普通请求字段，默认空数组。
     * @return 已有协商字段时返回原数组，否则返回追加后的数组。
     */
    public func requestFields(existing!: Array<(String, String)> = []): Array<(String, String)> {
        let supplied = ArrayList<String>()
        for (entry in existing) {
            if (entry[0].toAsciiLower() == "accept-encoding") { supplied.add(entry[1]) }
        }
        let offer = gzipAcceptEncodingValue(supplied.toArray())
        if (offer.isNone()) { return existing }
        let fields = ArrayList<(String, String)>()
        for (entry in existing) { fields.add(entry) }
        fields.add(("accept-encoding", gzipAcceptEncoding))
        fields.toArray()
    }

    /**
     * 等待最终响应头。HEAD、1xx、204、205 和 304 跳过编码判断；失败释放此流，不关闭兄弟流。
     *
     * @param stream 调用方打开的请求流。
     * @param method 原始请求方法，用于识别 HEAD。
     * @param options 本次操作的截止时间和取消选项，默认使用 IOOptions()。
     * @return 接管该流的原始或解码响应。
     * @throws GzipException 正文编码未知、重复或分层且不允许透传。
     * @throws IOException 等待响应或预留缓冲失败。
     */
    public func attach(stream: Http2Stream, method: String, options!: IOOptions = IOOptions()): GzipHttp2Response {
        var handedOff = false
        var reserved: ?HttpBufferLease = None
        try {
            let head = stream.awaitResponse(options: options)
            let bodyless = method == "HEAD" || head.status < 200 || head.status == 204 ||
                head.status == 205 || head.status == 304
            let coding = if (bodyless) {
                GzipCoding.Plain
            } else {
                gzipSelectedCoding(head.fields.all("content-encoding"))
            }
            let other = match (coding) { case GzipCoding.Other => true; case _ => false }
            if (other && !passThroughUnsupported) {
                throw GzipException(GzipErrorCode.UnsupportedCoding, "unsupported or layered HTTP content coding")
            }
            let decoded = match (coding) { case GzipCoding.Gzip => true; case _ => false }
            let view = gzipHttp2HeaderView(head.fields, decoded)
            let body = stream.reader()
            let decoder = if (decoded) {
                if (let Some(budget) <- buffers) {
                    reserved = Some(budget.reserveForOpenStream(
                        limits.maximumRetainedBytes, stream.clock, options: options))
                }
                let lease = reserved
                Some(GzipDecoder(body, limits, { verified =>
                    if (let Some(held) <- lease) { held.close() }
                    if (verified) { stream.close(options: options) } else { stream.abort() }
                }))
            } else { None<GzipDecoder> }
            let response = GzipHttp2Response(stream, head, view, body, decoder, options)
            handedOff = true
            response
        } finally {
            if (!handedOff) {
                if (let Some(held) <- reserved) { held.close() }
                try { stream.close(options: options) } catch (_: Exception) {} catch (_: Error) {}
            }
        }
    }
}

/*
 * One raw or decoded HTTP/2 response body.
 *
 * The stream remains the owner of the inbound direction; this type only reads
 * through its retained reader and releases that one stream. A read that returns
 * zero with a non-empty destination is the stream's real end, never a synthetic
 * EOF, and a decoded failure reports the plaintext this call wrote as
 * `IOException.transferred`.
 */
/**
 * 拥有单个 HTTP/2 流的响应视图，释放仅作用于该流。
 */
public class GzipHttp2Response <: DirectReader & DirectResource {
    /**
     * 标识此响应负责释放的流。
     *
     * @return 所属的 HTTP/2 流。
     */
    public let stream: Http2Stream
    /**
     * 保留线上最终首部。
     *
     * @return 含伪字段、原编码与压缩长度的首部列表。
     */
    public let wireHeaders: Http2HeaderList
    private let head: Http2ResponseHead
    private let body: DirectReader
    private let decoder: ?GzipDecoder
    private let options: IOOptions
    private let headerView: HttpHeaders
    private let rawEof = AtomicBool(false)

    internal init(stream: Http2Stream, head: Http2ResponseHead, headers: HttpHeaders,
        body: DirectReader, decoder: ?GzipDecoder, options: IOOptions) {
        this.stream = stream
        this.head = head
        this.wireHeaders = head.fields
        this.headerView = headers
        this.body = body
        this.decoder = decoder
        this.options = options
    }

    /**
     * 沿用流的时钟。
     *
     * @return 解释读写截止时间的时钟。
     */
    public prop clock: Clock { get() { stream.clock } }
    /**
     * 保留最终响应状态。
     *
     * @return 从最终首部取得的状态码。
     */
    public prop status: Int64 { get() { head.status } }
    /**
     * 呈现不含伪字段的正文首部。
     *
     * @return 解码时另行剔除编码、压缩长度、分帧及原表示校验字段的视图。
     */
    public prop headers: HttpHeaders { get() { headerView } }
    /**
     * 判断是否选用 gzip 解码。
     *
     * @return 已绑定解码器时为 true。
     */
    public prop isDecoded: Bool { get() { decoder.isSome() } }
    /**
     * 解析唯一的 content-length 字段。
     *
     * @return 线上字节数；缺失、重复、非十进制或溢出时为 None。
     */
    public prop wireContentLength: ?Int64 { get() {
        let declared = wireHeaders.all("content-length")
        if (declared.size != 1) { return None<Int64> }
        gzipHttp2Length(declared[0])
    } }
    /**
     * 区分原始长度与未知的明文长度。
     *
     * @return 解码时为 None，否则与 wireContentLength 相同。
     */
    public prop contentLength: ?Int64 { get() { if (decoder.isSome()) { None<Int64> } else { wireContentLength } } }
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
    public prop integrityVerified: Bool { get() {
        match (decoder) { case Some(d) => d.integrityVerified; case None => false }
    } }
    /**
     * 查看 HTTP/2 尾部字段。解码时须先通过完整性检查。
     *
     * @return 底层流提供的尾部；解码尚未验证或没有尾部时为 `None`。
     */
    public prop trailers: ?Http2HeaderList { get() {
        if (let Some(d) <- decoder && !d.integrityVerified) { return None<Http2HeaderList> }
        stream.trailers
    } }

    /**
     * 读取下一段正文。透传时，非空读取遇 EOF 会关闭当前流；除 `Busy` 外的读取失败会放弃该流。
     *
     * @param destination 调用方提供的输出缓冲区，不保留引用。
     * @param options 本次操作的截止时间和取消选项，默认使用 IOOptions()。
     * @return 写入目标的字节数；空目标返回零，非空目标返回零表示 EOF。
     * @throws GzipException 解码并发冲突、格式无效、校验失败或超出解码限额。
     * @throws IOException 已关闭、取消、超时或源读取失败。
     */
    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        if (let Some(d) <- decoder) { return d.read(destination, options: options) }
        if (rawEof.load()) { return 0 }
        try {
            let count = body.read(destination, options: options)
            if (count == 0 && !destination.isEmpty()) {
                stream.close(options: options)
                rawEof.store(true)
            }
            count
        } catch (error: IOException) {
            if (error.kind != IOErrorKind.Busy) { discard() }
            throw error
        } catch (error: Exception) { discard(); throw error }
          catch (error: Error) { discard(); throw error }
    }

    /**
     * 停止解码并释放当前流，已绑定的解码器自行终结其源。
     *
     * @param options 透传流关闭时使用的预算，默认 IOOptions()。
     * @throws IOException 底层资源终结失败。
     */
    public func close(options!: IOOptions = IOOptions()): Unit {
        match (decoder) { case Some(d) => d.close(); case None => stream.close(options: options) }
    }

    /**
     * 终止当前流或关闭已绑定的解码器，释放错误向调用方报告。
     *
     * @throws IOException 底层资源终结失败。
     */
    public func abort(): Unit {
        match (decoder) {
            case Some(d) => d.close()
            case None => stream.abort()
        }
    }

    /**
     * 判断响应资源是否已关闭。
     *
     * @return 已关闭时为 true。
     */
    public func isClosed(): Bool { stream.isClosed() }

    private func discard(): Unit { try { stream.abort() } catch (_: Exception) {} catch (_: Error) {} }
}

/*
 * Builds the published header view. `decoded` selects the omission of the
 * coding, the compressed length, framing and the validators of encoded bytes;
 * the wire head keeps every field.
 *
 * Pseudo-fields are protocol metadata, not HTTP fields: `:status` is exposed
 * through `status`, so it never enters the field collection (an `HttpHeaders`
 * name must be a token and cannot start with a colon).
 *
 * The view imposes no second admission: the protocol layer already bounded the
 * field list, so the view limits are derived from these same fields and cannot
 * reject a head that was accepted on the wire. A field the HTTP field model
 * cannot represent is a peer format failure, never a caller error, so the one
 * field authority reports it as `InvalidData` instead of leaking its own
 * argument exception.
 */
private func gzipHttp2HeaderView(fields: Http2HeaderList, decoded: Bool): HttpHeaders {
    var total: Int64 = 0
    var widest: Int64 = 0
    var regular: Int64 = 0
    for (index in 0..fields.size) {
        let line = Int64(fields.nameAt(index).size + fields.valueAt(index).size) + gzipHttp2FieldOverhead
        widest = max(widest, line)
        total += line
        if (!gzipHttp2IsPseudoField(fields.nameAt(index))) { regular++ }
    }
    let line = max(widest, 1)
    let limits = HttpLimits(maxHeaderLineBytes: line, maxHeaderBytes: max(total, line),
        maxHeaderCount: max(regular, 1))
    let entries = ArrayList<HttpHeader>()
    try {
        for (index in 0..fields.size) {
            let name = fields.nameAt(index)
            if (!gzipHttp2IsPseudoField(name) && (!decoded || !gzipStripsDecodedField(name))) {
                entries.add(HttpHeader(name, fields.valueAt(index)))
            }
        }
        return HttpHeaders(entries: entries.toArray(), limits: limits)
    } catch (_: IllegalArgumentException) {
        throw IOException(IOErrorKind.InvalidData, "HTTP/2 response field is not representable as an HTTP field")
    }
}

/* Pseudo-fields carry protocol metadata, never a printable HTTP field. */
private func gzipHttp2IsPseudoField(name: String): Bool {
    !name.isEmpty() && name[0] == 0x3A
}

/* Parses a `content-length` value; anything but decimal digits is unknown. */
private func gzipHttp2Length(text: String): ?Int64 {
    if (text.isEmpty()) { return None<Int64> }
    var value: Int64 = 0
    for (index in 0..text.size) {
        let byte = text[index]
        if (byte < 0x30 || byte > 0x39) { return None<Int64> }
        let digit = Int64(byte - 0x30)
        if (value > (Int64.Max - digit) / 10) { return None<Int64> }
        value = value * 10 + digit
    }
    Some(value)
}
