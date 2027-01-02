package oros.http

import oros.text.asciiCaseEquals
import oros.text.parse.{ParseError, unsignedExact}

/*
 * HTTP/1.1 body framing adapted from Wirestack `src/internal/http1/package.cj`
 * at commit d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; see
 * THIRD_PARTY_NOTICES.md and docs/oros/wirestack-intake.md).
 *
 * Changed for Oros: the package is `oros.http`; the framing decision reads the
 * public `oros.http` model instead of an internal alias package, list splitting
 * keeps its byte offsets instead of copying each element into a fresh array,
 * and the error type keeps its own class. The accepted grammar is unchanged:
 * one bounded decimal Content-Length shared by all fields and list elements,
 * exactly one final `chunked` transfer coding, no coexistence, and no body
 * framing fields on responses that cannot carry a body. Framing decides only
 * how many body bytes follow; nothing here reads them or owns the connection.
 */

/**
 * 描述 HTTP/1 消息体结束位置或协议切换。
 */
public enum Http1BodyFraming <: Equatable<Http1BodyFraming> {
    /**
     * 无正文，不消耗头部之后的字节。
     */
    | Empty
    /**
     * 按携带的字节数精确读取正文。
     */
    | ContentLength(Int64)
    /**
     * 逐块读取，直至零长度块和尾部结束。
     */
    | Chunked
    /**
     * 以对端关闭写方向为正文结束标志，连接不可复用。
     */
    | CloseDelimited
    /**
     * 成功的 CONNECT 已切换为双向隧道。
     */
    | Tunnel

    /**
     * 比较结束方式以及定长正文的字节数。
     * @param other 另一分帧决定。
     * @return 种类和携带的长度相同时为真。
     */
    public operator func ==(other: Http1BodyFraming): Bool {
        match ((this, other)) {
            case (Http1BodyFraming.Empty, Http1BodyFraming.Empty) => true
            case (Http1BodyFraming.Chunked, Http1BodyFraming.Chunked) => true
            case (Http1BodyFraming.CloseDelimited, Http1BodyFraming.CloseDelimited) => true
            case (Http1BodyFraming.Tunnel, Http1BodyFraming.Tunnel) => true
            case (Http1BodyFraming.ContentLength(first), Http1BodyFraming.ContentLength(second)) =>
                first == second
            case _ => false
        }
    }
}

/**
 * 标识 HTTP/1 正文边界无法安全确定的原因。
 */
public enum Http1FramingErrorCode {
    /**
     * 多个 Content-Length 数值不一致。
     */
    | ConflictingContentLength
    /**
     * 长度为空、不是十进制数字、溢出或超过允许值。
     */
    | InvalidContentLength
    /**
     * 同时声明 Content-Length 和 Transfer-Encoding。
     */
    | ContentLengthWithTransferEncoding
    /**
     * 传输编码无法解释为支持的唯一分块编码。
     */
    | AmbiguousTransferEncoding
    /**
     * 该响应禁止携带正文分帧字段。
     */
    | ForbiddenBodyFraming
}

/**
 * 报告请求或响应的正文分帧错误。
 */
public class Http1FramingException <: Exception {
    /**
     * 记录导致分帧失败的类别。
     * @return 导致分帧失败的类别。
     */
    public let code: Http1FramingErrorCode

    /**
     * 保留分帧诊断。
     * @param code 分帧错误类别。
     * @param message 便于定位错误的说明。
     */
    public init(code: Http1FramingErrorCode, message: String) {
        super(message)
        this.code = code
    }
}

/**
 * 校验所有长度和传输编码；无声明或长度为零时视为无正文。
 * @param headers 完整请求字段集合。
 * @return 空正文、定长或分块方式。
 * @throws Http1FramingException 长度无效或冲突、传输编码不明确或两种声明并存。
 */
public func resolveRequestFraming(headers: HttpHeaders): Http1BodyFraming {
    let contentLength = parseContentLength(headers)
    let chunked = parseTransferEncoding(headers)
    rejectContentLengthWithTransferEncoding(contentLength, chunked)
    if (chunked) { return Http1BodyFraming.Chunked }
    match (contentLength) {
        case Some(value) => if (value == 0) { Http1BodyFraming.Empty } else { Http1BodyFraming.ContentLength(value) }
        case None => Http1BodyFraming.Empty
    }
}

/**
 * 结合方法与状态决定响应边界；成功 CONNECT 转入隧道，HEAD 和 304 无正文。
 * @param headers 完整响应字段集合。
 * @param status 100 至 999 的响应状态码。
 * @param requestMethod 对应请求的方法。
 * @return 分帧方式，普通响应缺少长度及编码时读至关闭。
 * @throws IllegalArgumentException 状态码不在三位数范围。
 * @throws Http1FramingException 分帧声明无效、冲突，或 1xx、204、成功 CONNECT 携带分帧字段。
 */
public func resolveResponseFraming(
    headers: HttpHeaders,
    status: UInt16,
    requestMethod: HttpMethod
): Http1BodyFraming {
    if (status < 100 || status > 999) {
        throw IllegalArgumentException("HTTP response status must contain three digits")
    }
    let contentLength = parseContentLength(headers)
    let chunked = parseTransferEncoding(headers)
    rejectContentLengthWithTransferEncoding(contentLength, chunked)

    /* Every 2xx CONNECT ends HTTP framing, including 204. Like the
     * pinned parser, reject framing fields on the successful switch. */
    if (requestMethod.value == "CONNECT" && status >= 200 && status < 300) {
        if (contentLength.isSome() || chunked) { forbiddenBodyFraming() }
        return Http1BodyFraming.Tunnel
    }
    if (status < 200 || status == 204) {
        if (contentLength.isSome() || chunked) { forbiddenBodyFraming() }
        return Http1BodyFraming.Empty
    }
    /* HEAD and 304 keep the framing fields but carry no body. */
    if (requestMethod.value == "HEAD" || status == 304) {
        return Http1BodyFraming.Empty
    }
    if (chunked) { return Http1BodyFraming.Chunked }
    match (contentLength) {
        case Some(value) => if (value == 0) { Http1BodyFraming.Empty } else { Http1BodyFraming.ContentLength(value) }
        case None => Http1BodyFraming.CloseDelimited
    }
}

private func rejectContentLengthWithTransferEncoding(contentLength: ?Int64, chunked: Bool): Unit {
    if (chunked && contentLength.isSome()) {
        throw Http1FramingException(
            Http1FramingErrorCode.ContentLengthWithTransferEncoding,
            "Content-Length and Transfer-Encoding cannot frame the same HTTP/1 message"
        )
    }
}

/*
 * Every Content-Length field is parsed as a comma-separated list, because a
 * proxy may join repeated fields into one line. All elements must agree; an
 * empty element is not a length.
 */
private func parseContentLength(headers: HttpHeaders): ?Int64 {
    parseContentLengths(headers.getAll("content-length"))
}

func parseContentLengths(values: Array<String>): ?Int64 {
    var resolved: ?Int64 = None<Int64>
    for (field in values) {
        var start: Int64 = 0
        while (start <= field.size) {
            var end = start
            while (end < field.size && field[end] != 0x2C) { end++ }
            let value = parseDecimal(field, trimOwsStart(field, start, end), trimOwsEnd(field, start, end))
            if (let Some(existing) <- resolved) {
                if (existing != value) {
                    throw Http1FramingException(
                        Http1FramingErrorCode.ConflictingContentLength,
                        "HTTP/1 message contains conflicting Content-Length values"
                    )
                }
            } else {
                resolved = Some(value)
            }
            if (end == field.size) { break }
            start = end + 1
        }
    }
    resolved
}

/* True when the message is chunked; any other coding set is rejected. */
private func parseTransferEncoding(headers: HttpHeaders): Bool {
    var chunked = false
    for (field in headers.getAll("transfer-encoding")) {
        // Only a single coding is supported. A comma, even a trailing one,
        // cannot be part of that token.
        let start = trimOwsStart(field, 0, field.size)
        let end = trimOwsEnd(field, start, field.size)
        if (chunked || !asciiCaseEquals(field, start, end, "chunked")) { ambiguousTransferEncoding() }
        chunked = true
    }
    chunked
}

private func parseDecimal(text: String, start: Int64, end: Int64): Int64 {
    if (start >= end || end - start > 19) { invalidContentLength() }
    try { Int64(unsignedExact(text, start, end, maximum: UInt64(Int64.Max))) }
    catch (_: ParseError) { invalidContentLength() }
}

private func invalidContentLength(): Nothing {
    throw Http1FramingException(
        Http1FramingErrorCode.InvalidContentLength,
        "HTTP/1 Content-Length must be one bounded non-negative decimal value"
    )
}

private func ambiguousTransferEncoding(): Nothing {
    throw Http1FramingException(
        Http1FramingErrorCode.AmbiguousTransferEncoding,
        "HTTP/1 Transfer-Encoding must be exactly one final chunked coding"
    )
}

private func forbiddenBodyFraming(): Nothing {
    throw Http1FramingException(
        Http1FramingErrorCode.ForbiddenBodyFraming,
        "HTTP/1 status or successful CONNECT forbids body framing fields"
    )
}

private func trimOwsStart(text: String, start: Int64, end: Int64): Int64 {
    var result = start
    while (result < end && (text[result] == 0x20 || text[result] == 0x09)) { result++ }
    result
}

private func trimOwsEnd(text: String, start: Int64, end: Int64): Int64 {
    var result = end
    while (result > start && (text[result - 1] == 0x20 || text[result - 1] == 0x09)) { result-- }
    result
}
