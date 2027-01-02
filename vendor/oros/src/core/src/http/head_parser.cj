package oros.http

import oros.text.{asciiCaseEquals, asciiCasePrefix, asciiHexValue, isAsciiAlphanumeric}
import oros.url.{parse as parseUrl, validatePathAndQuery, UrlError}
import std.collection.ArrayList

/*
 * Incremental HTTP/1.1 message-head parsing adapted from Wirestack
 * `src/internal/http1/head_parser.cj` at commit
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; see
 * THIRD_PARTY_NOTICES.md and docs/oros/wirestack-intake.md).
 *
 * Changed for Oros: the package is `oros.http`; the error and head types are
 * package-local names, not aliases into another package. URL syntax is taken
 * from the public `oros.url` parser through the narrow authority helper below,
 * so no Wirestack `HttpUrl` type or second URL value crosses this boundary;
 * HTTP's own rules (http/https only, no userinfo, exact single Host field,
 * scheme-specific default port, DNS/IPv4/IPv6 host shape, authority-form
 * CONNECT with an explicit port) stay in this file. Header lines are parsed as
 * spans of the accumulated head instead of an `Array<Array<Byte>>` copy per
 * line, and the builder validates cumulative bytes without copying them.
 * Byte-at-a-time accumulation, CRLF strictness, bounds, obs-fold rejection,
 * `remaining` ordering and the parse error codes are unchanged.
 *
 * Nothing here reads a body, opens a connection or retains a socket.
 */

/**
 * 标识 HTTP/1.1 消息头被拒绝的原因。
 */
public enum Http1ParseErrorCode {
    /**
     * 头部总字节数超过限制。
     */
    | HeaderTooLarge
    /**
     * 起始行或字段行超过单行上限。
     */
    | LineTooLong
    /**
     * 行尾未使用完整的 CRLF。
     */
    | InvalidLineEnding
    /**
     * 起始行不符合请求行或状态行语法。
     */
    | InvalidStartLine
    /**
     * 版本标记不是 HTTP/1.1。
     */
    | InvalidVersion
    /**
     * 状态码不符合三位十进制格式。
     */
    | InvalidStatus
    /**
     * 请求目标非法或与方法不符。
     */
    | InvalidRequestTarget
    /**
     * 字段名称或值不符合语法。
     */
    | InvalidHeader
    /**
     * 行首空白构成已废弃的折行。
     */
    | ObsoleteLineFolding
    /**
     * 请求的 Host 缺失、重复或与目标不符。
     */
    | MissingOrDuplicateHost
    /**
     * 已完成的解析器再次收到输入。
     */
    | ParserAlreadyCompleted
}

/**
 * 报告 HTTP/1.1 起始行或字段解析错误。
 */
public class Http1ParseException <: Exception {
    /**
     * 记录消息头解析失败的类别。
     * @return 消息头解析失败的类别。
     */
    public let code: Http1ParseErrorCode

    /**
     * 保留消息头解析诊断。
     * @param code 错误类别。
     * @param message 具体拒绝原因。
     */
    public init(code: Http1ParseErrorCode, message: String) {
        super(message)
        this.code = code
    }
}

/**
 * 请求起始行、字段和对应的正文边界。
 */
public class Http1RequestHead {
    /**
     * 记录请求行中的方法令牌。
     * @return 请求行中的方法令牌。
     */
    public let method: HttpMethod
    /**
     * 记录请求行中的目标原文。
     * @return 请求行中的目标原文。
     */
    public let target: String
    /**
     * 记录请求使用的 HTTP 版本。
     * @return 请求使用的 HTTP 版本。
     */
    public let version: HttpVersion
    /**
     * 记录保持原顺序的请求字段。
     * @return 保持原顺序的请求字段。
     */
    public let headers: HttpHeaders
    /**
     * 记录请求正文的读取方式。
     * @return 请求正文的读取方式。
     */
    public let framing: Http1BodyFraming

    /**
     * 组合请求头，不重新推导分帧方式。
     * @param method 请求方法。
     * @param target 请求目标原文。
     * @param version 请求协议版本。
     * @param headers 请求字段集合。
     * @param framing 与字段一致的正文边界。
     */
    public init(
        method: HttpMethod,
        target: String,
        version: HttpVersion,
        headers: HttpHeaders,
        framing: Http1BodyFraming
    ) {
        this.method = method
        this.target = target
        this.version = version
        this.headers = headers
        this.framing = framing
    }
}

/**
 * 响应状态行、字段和对应的正文边界。
 */
public class Http1ResponseHead {
    /**
     * 记录响应使用的协议版本。
     * @return 响应使用的协议版本。
     */
    public let version: HttpVersion
    /**
     * 记录响应状态码。
     * @return 响应状态码。
     */
    public let status: UInt16
    /**
     * 记录状态行原因短语，可为空串。
     * @return 状态行原因短语，可为空串。
     */
    public let reason: String
    /**
     * 记录保持原顺序的响应字段。
     * @return 保持原顺序的响应字段。
     */
    public let headers: HttpHeaders
    /**
     * 记录结合请求方法得出的响应正文边界。
     * @return 结合请求方法得出的响应正文边界。
     */
    public let framing: Http1BodyFraming

    /**
     * 组合响应头，不重新推导分帧方式。
     * @param version 响应协议版本。
     * @param status 响应状态码。
     * @param reason 原因短语。
     * @param headers 响应字段集合。
     * @param framing 与状态及请求方法一致的分帧方式。
     */
    public init(
        version: HttpVersion,
        status: UInt16,
        reason: String,
        headers: HttpHeaders,
        framing: Http1BodyFraming
    ) {
        this.version = version
        this.status = status
        this.reason = reason
        this.headers = headers
        this.framing = framing
    }
}

/**
 * 一次解析完成的请求头及同批输入中紧随其后的字节。
 */
public struct Http1ParsedRequestHead {
    /**
     * 记录解析出的完整请求头。
     * @return 解析出的完整请求头。
     */
    public let head: Http1RequestHead
    private let ownedRemaining: Array<Byte>

    /**
     * 读取请求头后剩余字节的独立副本，可交给正文读取器。
     * @return 请求头后剩余字节的独立副本，可交给正文读取器。
     */
    public prop remaining: Array<Byte> {
        get() { ownedRemaining.clone() }
    }

    /**
     * 保存请求头并复制剩余字节。
     * @param head 已解析的请求头。
     * @param remaining 同批输入中头部之后的字节。
     */
    public init(head: Http1RequestHead, remaining: Array<Byte>) {
        this.head = head
        this.ownedRemaining = remaining.clone()
    }
}

/**
 * 一次解析完成的响应头及同批输入中紧随其后的字节。
 */
public struct Http1ParsedResponseHead {
    /**
     * 记录解析出的完整响应头。
     * @return 解析出的完整响应头。
     */
    public let head: Http1ResponseHead
    private let ownedRemaining: Array<Byte>

    /**
     * 读取响应头后剩余字节的独立副本，修改不影响再次读取。
     * @return 响应头后剩余字节的独立副本，修改不影响再次读取。
     */
    public prop remaining: Array<Byte> {
        get() { ownedRemaining.clone() }
    }

    /**
     * 保存响应头并复制剩余字节。
     * @param head 已解析的响应头。
     * @param remaining 同批输入中头部之后的字节。
     */
    public init(head: Http1ResponseHead, remaining: Array<Byte>) {
        this.head = head
        this.ownedRemaining = remaining.clone()
    }
}

/**
 * 逐批接收字节，解析一份 HTTP/1.1 请求头。
 */
public class Http1RequestHeadParser {
    private let limits: HttpLimits
    private let accumulator: Http1HeadAccumulator

    /**
     * 创建单次使用的请求头解析器。
     * @param limits 头部字节、行长和条数限制，默认采用 HttpLimits 的默认值。
     */
    public init(limits!: HttpLimits = HttpLimits()) {
        this.limits = limits
        this.accumulator = Http1HeadAccumulator(limits)
    }

    /**
     * 追加输入并在头部结束后校验目标、Host 和分帧声明。
     * @param input 按接收顺序提供的字节，不必按行切分。
     * @return 未收齐返回 None，否则返回头和剩余字节。
     * @throws Http1ParseException 请求头非法、超限或完成后再次输入。
     * @throws Http1FramingException 正文分帧声明无效或冲突。
     */
    public func feed(input: Array<Byte>): ?Http1ParsedRequestHead {
        if (let Some(completed) <- accumulator.feed(input)) {
            let start = parseRequestLine(completed.head, 0, firstLineEnd(completed.head))
            let headers = parseHeaders(completed.head, start.nextOffset, limits)
            validateHostHeader(headers, start.method, start.target)
            let framing = resolveRequestFraming(headers)
            return Some(Http1ParsedRequestHead(
                Http1RequestHead(start.method, start.target, HttpVersion.Http11, headers, framing),
                completed.remaining
            ))
        }
        None<Http1ParsedRequestHead>
    }

    internal prop hasInput: Bool { get() { accumulator.hasInput } }

    internal func validateLinesAtEof(): Unit {
        let lines = accumulator.linesAtEof()
        if (lines.isEmpty()) { return }
        let start = parseRequestLine(lines, 0, firstLineEnd(lines))
        let headers = parseHeaders(lines, start.nextOffset, limits, requireTerminator: false)
        let _ = resolveRequestFraming(headers)
    }
}

/**
 * 逐批接收字节，解析一份 HTTP/1.1 响应头。
 */
public class Http1ResponseHeadParser {
    private let limits: HttpLimits
    private let requestMethod: HttpMethod
    private let accumulator: Http1HeadAccumulator

    /**
     * 创建单次使用的响应头解析器。
     * @param requestMethod 用于判断 HEAD 和 CONNECT 语义的原请求方法。
     * @param limits 头部字节、行长和条数限制，默认采用 HttpLimits 的默认值。
     */
    public init(requestMethod: HttpMethod, limits!: HttpLimits = HttpLimits()) {
        this.requestMethod = requestMethod
        this.limits = limits
        this.accumulator = Http1HeadAccumulator(limits)
    }

    /**
     * 追加输入并在头部结束后解析状态和分帧声明。
     * @param input 按接收顺序提供的字节，可跨行分批。
     * @return 未收齐返回 None，否则返回响应头和剩余字节；信息响应也单独完成。
     * @throws Http1ParseException 响应头非法、超限或完成后再次输入。
     * @throws Http1FramingException 正文分帧声明无效、冲突或被禁止。
     */
    public func feed(input: Array<Byte>): ?Http1ParsedResponseHead {
        if (let Some(completed) <- accumulator.feed(input)) {
            let start = parseResponseLine(completed.head, 0, firstLineEnd(completed.head))
            let headers = parseHeaders(completed.head, start.nextOffset, limits)
            let framing = resolveResponseFraming(headers, start.status, requestMethod)
            return Some(Http1ParsedResponseHead(
                Http1ResponseHead(start.version, start.status, start.reason, headers, framing),
                completed.remaining
            ))
        }
        None<Http1ParsedResponseHead>
    }

    internal func validateLinesAtEof(): Unit {
        let lines = accumulator.linesAtEof()
        if (lines.isEmpty()) { return }
        let start = parseResponseLine(lines, 0, firstLineEnd(lines))
        let headers = parseHeaders(lines, start.nextOffset, limits, requireTerminator: false)
        let _ = resolveResponseFraming(headers, start.status, requestMethod)
    }

    internal func validatedReplayPrefix(): Bool {
        validateLinesAtEof()
        !accumulator.hasUnterminatedLine
    }
}

/* The accumulated head bytes and the unconsumed tail of the completing feed. */
private struct CompletedHeadBytes {
    let head: Array<Byte>
    let remaining: Array<Byte>

    init(head: Array<Byte>, remaining: Array<Byte>) {
        this.head = head
        this.remaining = remaining
    }
}

/*
 * Collects head bytes until the first CRLFCRLF. Line endings and both limits
 * are checked as bytes arrive, so a feed can never grow past the bounds before
 * it is rejected.
 */
private class Http1HeadAccumulator {
    private let limits: HttpLimits
    private let bytes = ArrayList<Byte>()
    private var lineBytes: Int64 = 0
    private var completed = false

    init(limits: HttpLimits) { this.limits = limits }

    prop hasInput: Bool { get() { !bytes.isEmpty() } }

    prop hasUnterminatedLine: Bool {
        get() { lineBytes > 0 && bytes[bytes.size - 1] != 13u8 }
    }

    func feed(input: Array<Byte>): ?CompletedHeadBytes {
        if (completed) {
            throw Http1ParseException(
                Http1ParseErrorCode.ParserAlreadyCompleted,
                "HTTP/1 head parser cannot be reused after completion"
            )
        }
        for (inputIndex in 0..input.size) {
            let value = input[inputIndex]
            let previous = if (bytes.isEmpty()) { None<Byte> } else { Some(bytes[bytes.size - 1]) }
            if (value == 10u8) {
                if (previous != Some(13u8)) { invalidLineEnding() }
                lineBytes = 0
            } else {
                if (previous == Some(13u8)) { invalidLineEnding() }
                if (value != 13u8) {
                    lineBytes++
                    if (lineBytes > limits.maxHeaderLineBytes) {
                        throw Http1ParseException(Http1ParseErrorCode.LineTooLong, "HTTP/1 line exceeds configured limit")
                    }
                }
            }
            bytes.add(value)
            if (bytes.size > limits.maxHeaderBytes) {
                throw Http1ParseException(Http1ParseErrorCode.HeaderTooLarge, "HTTP/1 head exceeds configured limit")
            }
            if (endsHead(bytes)) {
                completed = true
                return Some(CompletedHeadBytes(bytes.toArray(), copyRange(input, inputIndex + 1, input.size)))
            }
        }
        None<CompletedHeadBytes>
    }

    /* At EOF a final CR already fixes its line's contents. A partial line
     * lacking even CR is not known complete and is left out of validation. */
    func linesAtEof(): Array<Byte> {
        let size = bytes.size
        if (size > 0 && bytes[size - 1] == 13u8) {
            return Array<Byte>(size + 1, { index => if (index == size) { 10u8 } else { bytes[index] } })
        }
        var end = size
        while (end > 0 && bytes[end - 1] != 10u8) { end-- }
        Array<Byte>(end, { index => bytes[index] })
    }
}

/* A request line split into its parts; `nextOffset` is just past its CRLF. */
private struct RequestLineParts {
    let method: HttpMethod
    let target: String
    let nextOffset: Int64

    init(method: HttpMethod, target: String, nextOffset: Int64) {
        this.method = method
        this.target = target
        this.nextOffset = nextOffset
    }
}

/* A response line split into its parts; `nextOffset` is just past its CRLF. */
private struct ResponseLineParts {
    let version: HttpVersion
    let status: UInt16
    let reason: String
    let nextOffset: Int64

    init(version: HttpVersion, status: UInt16, reason: String, nextOffset: Int64) {
        this.version = version
        this.status = status
        this.reason = reason
        this.nextOffset = nextOffset
    }
}

private func parseRequestLine(head: Array<Byte>, start: Int64, end: Int64): RequestLineParts {
    let first = findInLine(head, start, end, 0x20)
    let second = if (first < 0) { -1 } else { findInLine(head, first + 1, end, 0x20) }
    if (first <= start || second <= first + 1 || second + 1 >= end ||
        findInLine(head, second + 1, end, 0x20) >= 0) {
        invalidStartLine("HTTP/1 request line must contain method, target and version")
    }
    let method = try {
        HttpMethod(sliceString(head, start, first))
    } catch (_: IllegalArgumentException) {
        invalidStartLine("HTTP/1 request method is invalid")
    }
    let target = try {
        sliceString(head, first + 1, second)
    } catch (_: IllegalArgumentException) {
        invalidTarget()
    }
    validateRequestTarget(method, target)
    if (!rangeEquals(head, second + 1, end, "HTTP/1.1")) { invalidVersion() }
    RequestLineParts(method, target, end + 2)
}

private func parseResponseLine(head: Array<Byte>, start: Int64, end: Int64): ResponseLineParts {
    let first = findInLine(head, start, end, 0x20)
    let second = if (first < 0) { -1 } else { findInLine(head, first + 1, end, 0x20) }
    if (first <= start || second != first + 4 || second >= end) {
        invalidStartLine("HTTP/1 response line must contain version, three-digit status and reason")
    }
    let version = if (rangeEquals(head, start, first, "HTTP/1.1")) { HttpVersion.Http11 }
        else if (rangeEquals(head, start, first, "HTTP/1.0")) { HttpVersion.Http10 }
        else { invalidVersion() }
    var status: Int64 = 0
    var statusIndex = first + 1
    while (statusIndex < second) {
        let value = head[statusIndex]
        if (value < 0x30 || value > 0x39) { invalidStatus() }
        status = status * 10 + Int64(value - 0x30)
        statusIndex++
    }
    if (status < 100 || status > 999) { invalidStatus() }
    var reasonIndex = second + 1
    while (reasonIndex < end) {
        let value = head[reasonIndex]
        if ((value < 32u8 && value != 9u8) || value == 127u8) {
            invalidStartLine("HTTP/1 reason phrase contains a control byte")
        }
        reasonIndex++
    }
    let reason = try {
        sliceString(head, second + 1, end)
    } catch (_: IllegalArgumentException) {
        invalidStartLine("HTTP/1 reason phrase is not valid UTF-8")
    }
    ResponseLineParts(version, UInt16(status), reason, end + 2)
}

/*
 * Parses every field line between `start` and the blank line that ends the
 * head. Field lines are read in place; only the name and value strings are
 * materialised.
 */
private func parseHeaders(head: Array<Byte>, start: Int64, limits: HttpLimits,
    requireTerminator!: Bool = true): HttpHeaders {
    let builder = HttpHeaders.builder(limits: limits)
    var offset = start
    var terminated = false
    while (offset < head.size) {
        let contentEnd = lineEnd(head, offset)
        if (contentEnd < 0) {
            throw Http1ParseException(Http1ParseErrorCode.InvalidHeader, "HTTP/1 header line is not terminated")
        }
        if (contentEnd == offset) {
            /* The blank line must be the last thing in the accumulated head. */
            if (contentEnd + 2 != head.size) {
                throw Http1ParseException(Http1ParseErrorCode.InvalidHeader, "bytes follow the HTTP/1 head terminator")
            }
            terminated = true
            offset = head.size
            break
        }
        if (head[offset] == 0x20 || head[offset] == 0x09) {
            throw Http1ParseException(Http1ParseErrorCode.ObsoleteLineFolding, "HTTP/1 obs-fold is forbidden")
        }
        let colon = findInLine(head, offset, contentEnd, 0x3A)
        if (colon <= offset) {
            throw Http1ParseException(Http1ParseErrorCode.InvalidHeader, "HTTP/1 header line has no valid field name")
        }
        let valueStart = trimStart(head, colon + 1, contentEnd)
        let valueEnd = trimEnd(head, valueStart, contentEnd)
        try {
            builder.add(sliceString(head, offset, colon), sliceString(head, valueStart, valueEnd))
        } catch (_: IllegalArgumentException) {
            throw Http1ParseException(Http1ParseErrorCode.InvalidHeader, "HTTP/1 header field is invalid")
        }
        offset = contentEnd + 2
    }
    if (requireTerminator && !terminated) {
        throw Http1ParseException(Http1ParseErrorCode.InvalidHeader, "HTTP/1 head has no terminating blank line")
    }
    builder.build()
}

/*
 * Exactly one Host field is required, and when the target carries an authority
 * the two must name the same host and the same effective port.
 */
func validateHostHeader(headers: HttpHeaders, method: HttpMethod, target: String): Unit {
    let hosts = headers.getAll("host")
    if (hosts.size != 1) {
        throw Http1ParseException(
            Http1ParseErrorCode.MissingOrDuplicateHost,
            "HTTP/1.1 request requires exactly one Host field"
        )
    }
    if (isAbsoluteFormTarget(target)) {
        let targetAuthority = absoluteTargetAuthority(target)
        let hostAuthority = parseHostAuthority(hosts[0], targetAuthority.scheme)
        if (!sameAuthority(targetAuthority.authority, hostAuthority)) {
            throw Http1ParseException(
                Http1ParseErrorCode.MissingOrDuplicateHost,
                "absolute-form target and Host authority differ"
            )
        }
    } else if (method.value == "CONNECT") {
        let targetAuthority = connectTargetAuthority(target)
        let hostAuthority = parseHostAuthority(hosts[0], "http")
        if (!sameAuthority(targetAuthority, hostAuthority)) {
            throw Http1ParseException(
                Http1ParseErrorCode.MissingOrDuplicateHost,
                "CONNECT target and Host authority differ"
            )
        }
    } else {
        let _ = parseHostAuthority(hosts[0], "http")
    }
}

/* Valid request-target shapes: asterisk-form, authority-form and absolute-form are method-bound. */
func validateRequestTarget(method: HttpMethod, target: String): Unit {
    if (target == "*") {
        if (method.value != "OPTIONS") { invalidTarget() }
        return
    }
    if (method.value == "CONNECT") {
        /* authority-form: host:port only, and the port is mandatory. */
        if (target.contains("/") || target.contains("?") || target.contains("#")) { invalidTarget() }
        let _ = connectTargetAuthority(target)
        return
    }
    if (isAbsoluteFormTarget(target)) {
        let _ = absoluteTargetAuthority(target)
        return
    }
    /* The method selects origin-form; the URL package owns component grammar. */
    if (target.isEmpty() || target[0] != 0x2F) { invalidTarget() }
    try { validatePathAndQuery(target) } catch (_: UrlError) { invalidTarget() }
}

/* One HTTP authority: lowercase host spelling, effective port, whether it was written. */
struct HttpAuthority {
    let host: String
    let port: Int64
    let explicitPort: Bool

    init(host: String, port: Int64, explicitPort: Bool) {
        this.host = host
        this.port = port
        this.explicitPort = explicitPort
    }
}

/* An absolute-form target's scheme and authority. */
private struct AbsoluteTargetAuthority {
    let scheme: String
    let authority: HttpAuthority

    init(scheme: String, authority: HttpAuthority) {
        this.scheme = scheme
        this.authority = authority
    }
}

func sameAuthority(left: HttpAuthority, right: HttpAuthority): Bool {
    asciiCaseEquals(left.host, right.host) && left.port == right.port
}

private func isAbsoluteFormTarget(target: String): Bool {
    asciiCasePrefix(target, "http://") || asciiCasePrefix(target, "https://")
}

/*
 * Absolute-form target. `oros.url` supplies the URI split; the HTTP-only rules
 * on top of it are the scheme set, the absence of userinfo, a present host and
 * the scheme's default port when none was written.
 */
private func absoluteTargetAuthority(target: String): AbsoluteTargetAuthority {
    if (hasUnsafeTargetBytes(target)) { invalidTarget() }
    /* `scheme://host:/path` parses as "no port" in oros.url; HTTP refuses the empty port. */
    if (hasEmptyAuthorityPort(target)) { invalidTarget() }
    let url = try {
        parseUrl(target)
    } catch (_: UrlError) {
        invalidTarget()
    }
    let scheme = match (url.scheme) {
        case Some(value) => value.toAsciiLower()
        case None => invalidTarget()
    }
    if (scheme != "http" && scheme != "https") { invalidTarget() }
    if (url.userInfo.isSome()) { invalidTarget() }
    let host = match (url.host) {
        case Some(value) => value
        case None => invalidTarget()
    }
    /* A host defect inside the target is a target defect, not a Host-field one. */
    validateHostTextOr(host, true)
    let port = match (url.port) {
        case Some(value) => if (value == 0) { invalidTarget() } else { value }
        case None => if (scheme == "https") { 443 } else { 80 }
    }
    AbsoluteTargetAuthority(scheme, HttpAuthority(host.toAsciiLower(), port, url.port.isSome()))
}

/* authority-form target: `host:port`, parsed through the same origin rules. */
func connectTargetAuthority(target: String): HttpAuthority {
    if (hasUnsafeTargetBytes(target)) { invalidTarget() }
    let authority = parseHostAuthorityInner(target, "http", invalidViaTarget: true)
    if (!authority.explicitPort) { invalidTarget() }
    authority
}

/*
 * Host field value. The value is a bare authority, so it is parsed as the
 * authority of a URL in the target's scheme to keep one set of rules for both
 * sides of the comparison.
 */
func parseHostAuthority(value: String, scheme: String): HttpAuthority {
    parseHostAuthorityInner(value, scheme, invalidViaTarget: false)
}

private func parseHostAuthorityInner(value: String, scheme: String, invalidViaTarget!: Bool): HttpAuthority {
    if (value.isEmpty() || value.endsWith(":")) { invalidHost(invalidViaTarget) }
    if (hasUnsafeTargetBytes(value)) { invalidHost(invalidViaTarget) }
    let url = try {
        parseUrl("${scheme}://${value}/")
    } catch (_: UrlError) {
        invalidHost(invalidViaTarget)
    }
    if (url.userInfo.isSome() || url.path != "/" || url.query.isSome() || url.fragment.isSome()) {
        invalidHost(invalidViaTarget)
    }
    let host = match (url.host) {
        case Some(found) => found
        case None => invalidHost(invalidViaTarget)
    }
    validateHostTextOr(host, invalidViaTarget)
    let port = match (url.port) {
        case Some(found) => if (found == 0) { invalidHost(invalidViaTarget) } else { found }
        case None => if (scheme == "https") { 443 } else { 80 }
    }
    HttpAuthority(host.toAsciiLower(), port, url.port.isSome())
}

/* HTTP host grammar: a bracketed IPv6 literal, a dotted-quad, or a DNS name. */
func validateHostTextOr(host: String, invalidViaTarget: Bool) {
    if (host.startsWith("[")) {
        /* "[]" and "[" cannot hold a literal; refuse before slicing the inside. */
        if (host.size < 3 || !host.endsWith("]")) { invalidHost(invalidViaTarget) }
        validateIpv6LiteralOr(host[1..host.size - 1], invalidViaTarget)
        return
    }
    validateDnsOrIpv4Host(host, invalidViaTarget)
}

/* ASCII letters, digits and hyphens, one- to 63-byte labels, numeric hosts are IPv4. */
private func validateDnsOrIpv4Host(host: String, invalidViaTarget: Bool) {
    if (host.isEmpty() || host.size > 253) { invalidHost(invalidViaTarget) }
    var numeric = true
    for (index in 0..host.size) {
        let value = host[index]
        if ((value < 0x30 || value > 0x39) && value != 0x2E) { numeric = false }
    }
    if (numeric) {
        validateIpv4LiteralOr(host, invalidViaTarget)
        return
    }
    /* Scan labels in place so an empty label is visible instead of dropped. */
    var labelStart: Int64 = 0
    while (labelStart <= host.size) {
        var labelEnd = labelStart
        while (labelEnd < host.size && host[labelEnd] != 0x2E) { labelEnd++ }
        let length = labelEnd - labelStart
        if (length == 0 || length > 63 || !isAsciiAlphanumeric(host[labelStart]) ||
            !isAsciiAlphanumeric(host[labelEnd - 1])) {
            invalidHost(invalidViaTarget)
        }
        for (index in labelStart..labelEnd) {
            let value = host[index]
            if (!isAsciiAlphanumeric(value) && value != 0x2D) { invalidHost(invalidViaTarget) }
        }
        if (labelEnd >= host.size) { return }
        labelStart = labelEnd + 1
    }
}

/* Exactly four decimal groups, 0..255, no leading zero on multi-digit groups. */
private func validateIpv4LiteralOr(host: String, invalidViaTarget: Bool) {
    var groups: Int64 = 0
    var index: Int64 = 0
    while (index < host.size) {
        let groupStart = index
        var value: Int64 = 0
        while (index < host.size && host[index] != 0x2E) {
            let digit = host[index]
            if (digit < 0x30 || digit > 0x39) { invalidHost(invalidViaTarget) }
            if (index - groupStart >= 3) { invalidHost(invalidViaTarget) }
            value = value * 10 + Int64(digit - 0x30)
            index++
        }
        let length = index - groupStart
        if (length == 0 || value > 255 || (length > 1 && host[groupStart] == 0x30)) {
            invalidHost(invalidViaTarget)
        }
        groups++
        if (index < host.size) {
            index++
            if (index == host.size) { invalidHost(invalidViaTarget) }
        }
    }
    if (groups != 4) { invalidHost(invalidViaTarget) }
}

/*
 * IPv6 literal without its brackets: hex groups of one to four digits, at most
 * one `::` compression, and an optional dotted-quad tail standing for the last
 * two groups.
 */
private func validateIpv6LiteralOr(host: String, invalidViaTarget: Bool) {
    let size = host.size
    if (size == 0 || size > 45) { invalidHost(invalidViaTarget) }
    var index: Int64 = 0
    var groups: Int64 = 0
    var compressed = false
    if (host[0] == 0x3A) {
        if (size < 2 || host[1] != 0x3A) { invalidHost(invalidViaTarget) }
        compressed = true
        index = 2
    }
    while (index < size) {
        let groupStart = index
        var hasDot = false
        while (index < size && host[index] != 0x3A) {
            let value = host[index]
            if (value == 0x2E) { hasDot = true }
            else if (asciiHexValue(value).isNone()) { invalidHost(invalidViaTarget) }
            index++
        }
        if (hasDot) {
            /* A dotted tail is the final group pair. */
            if (index != size) { invalidHost(invalidViaTarget) }
            validateIpv4LiteralOr(host[groupStart..size], invalidViaTarget)
            groups += 2
            break
        }
        let length = index - groupStart
        if (length < 1 || length > 4) { invalidHost(invalidViaTarget) }
        groups++
        if (index >= size) { break }
        if (index + 1 < size && host[index + 1] == 0x3A) {
            if (compressed) { invalidHost(invalidViaTarget) }
            compressed = true
            index += 2
        } else {
            index++
            if (index >= size) { invalidHost(invalidViaTarget) }
        }
    }
    if (compressed) {
        if (groups >= 8) { invalidHost(invalidViaTarget) }
    } else if (groups != 8) {
        invalidHost(invalidViaTarget)
    }
}

/*
 * True when the text contains a byte HTTP cannot put on a request line: a
 * control, space or non-ASCII byte, a backslash or '#', or a broken percent
 * escape. The same rule covers targets, authorities and Host values.
 */
private func hasUnsafeTargetBytes(text: String): Bool {
    var index: Int64 = 0
    while (index < text.size) {
        let value = text[index]
        if (value <= 0x20 || value >= 0x7F || value == 0x5C || value == 0x23) { return true }
        if (value == 0x25) {
            if (index + 2 >= text.size || asciiHexValue(text[index + 1]).isNone() || asciiHexValue(text[index + 2]).isNone()) {
                return true
            }
            index += 2
        }
        index++
    }
    false
}

/* True when a scheme-prefixed target's authority ends with ":" and no port digits. */
private func hasEmptyAuthorityPort(target: String): Bool {
    var index = 0
    while (index < target.size && target[index] != 0x2F) { index++ }
    if (index + 1 >= target.size || target[index + 1] != 0x2F) { return false }
    index += 2
    while (index < target.size && target[index] != 0x2F && target[index] != 0x3F) { index++ }
    /* `index` is the authority end, so a ':' there wrote no port digits. */
    index > 0 && target[index - 1] == 0x3A
}

/* The end of the first line; the accumulator guarantees a CR before every LF. */
private func firstLineEnd(head: Array<Byte>): Int64 {
    let end = lineEnd(head, 0)
    if (end < 0) { invalidStartLine("HTTP/1 head has no complete start line") }
    end
}

/* Offset of the CR that ends the line starting at `start`, or -1. */
private func lineEnd(head: Array<Byte>, start: Int64): Int64 {
    var index = start
    while (index < head.size && head[index] != 10u8) { index++ }
    if (index >= head.size || index == start || head[index - 1] != 13u8) { return -1 }
    index - 1
}

private func endsHead(bytes: ArrayList<Byte>): Bool {
    let size = bytes.size
    size >= 4 && bytes[size - 4] == 13u8 && bytes[size - 3] == 10u8 &&
        bytes[size - 2] == 13u8 && bytes[size - 1] == 10u8
}

private func findInLine(bytes: Array<Byte>, start: Int64, end: Int64, needle: Byte): Int64 {
    for (index in start..end) {
        if (bytes[index] == needle) { return index }
    }
    -1
}

private func trimStart(bytes: Array<Byte>, start: Int64, end: Int64): Int64 {
    var result = start
    while (result < end && (bytes[result] == 0x20 || bytes[result] == 0x09)) { result++ }
    result
}

private func trimEnd(bytes: Array<Byte>, start: Int64, end: Int64): Int64 {
    var result = end
    while (result > start && (bytes[result - 1] == 0x20 || bytes[result - 1] == 0x09)) { result-- }
    result
}

private func copyRange(bytes: Array<Byte>, start: Int64, end: Int64): Array<Byte> {
    let output = Array<Byte>(if (end > start) { end - start } else { 0 }, repeat: 0)
    for (index in start..end) { output[index - start] = bytes[index] }
    output
}

private func sliceString(bytes: Array<Byte>, start: Int64, end: Int64): String {
    String.fromUtf8(copyRange(bytes, start, end))
}

/* Exact byte comparison of a head span against a literal; no allocation. */
private func rangeEquals(bytes: Array<Byte>, start: Int64, end: Int64, literal: String): Bool {
    if (end - start != literal.size) { return false }
    for (index in 0..literal.size) {
        if (bytes[start + index] != literal[index]) { return false }
    }
    true
}

private func invalidLineEnding(): Nothing {
    throw Http1ParseException(Http1ParseErrorCode.InvalidLineEnding, "HTTP/1 requires exact CRLF line endings")
}

private func invalidStartLine(message: String): Nothing {
    throw Http1ParseException(Http1ParseErrorCode.InvalidStartLine, message)
}

private func invalidVersion(): Nothing {
    throw Http1ParseException(Http1ParseErrorCode.InvalidVersion, "unsupported HTTP message version")
}

private func invalidStatus(): Nothing {
    throw Http1ParseException(Http1ParseErrorCode.InvalidStatus, "HTTP/1 response status must contain three decimal digits")
}

private func invalidTarget(): Nothing {
    throw Http1ParseException(Http1ParseErrorCode.InvalidRequestTarget, "HTTP/1 request target is invalid or ambiguous")
}

/* An invalid authority is reported through the target code when it came from the target. */
private func invalidHost(fromTarget: Bool): Nothing {
    if (fromTarget) { invalidTarget() }
    throw Http1ParseException(Http1ParseErrorCode.MissingOrDuplicateHost, "HTTP/1.1 Host field is invalid")
}
