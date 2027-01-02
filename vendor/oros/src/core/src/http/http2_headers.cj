/*
 * Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea,
 * src/internal/http2/client_mapping.cj and src/internal/http2/server_mapping.cj,
 * under Apache-2.0. Modified for Oros: final package `oros.http`; the mapping is
 * re-expressed on this slice's own wire types instead of HTTP/1.1 model classes,
 * and every rule that has a protocol-error scope keeps that scope.
 *
 * Rules enforced here:
 *   - pseudo-fields precede regular fields, appear at most once, and use the
 *     fixed order `:method`, `:scheme`, `:authority`, `:path`;
 *   - connection-specific fields are rejected in both directions;
 *   - request field names are lowercase on the wire;
 *   - a response carries exactly one `:status` in 100..599.
 */
package oros.http

import oros.text.asciiCaseEquals
import std.collection.ArrayList
import oros.http.h2.{HpackDecoder, HpackException, HpackFieldEncoding, HpackHeaderField, Http2ErrorCode,
    Http2ErrorScope, Http2ProtocolException, Http2StreamId}

func decodeHttp2Message(decoder: HpackDecoder, bytes: Array<Byte>): ?Array<HpackHeaderField> {
    try { decoder.decodeMessage(bytes) } catch (failure: HpackException) {
        throw Http2ProtocolException(Http2ErrorCode.CompressionError, Http2ErrorScope.Connection, failure.message)
    }
}

func requireHttp2Fields(fields: ?Array<HpackHeaderField>, id: Http2StreamId): Array<HpackHeaderField> {
    fields.getOrThrow({ => invalidHttp2Field(Http2ErrorScope.Stream(id), "HTTP/2 field count exceeds limit") })
}

/**
 * 按线序保留解码字段名和值，精确匹配名称。
 */
public class Http2HeaderList {
    private let names: Array<String>
    private let values: Array<String>

    /**
     * 读取包含重复项和伪字段的条目数。
     * @return 包含重复项和伪字段的条目数。
     */
    public prop size: Int64 { get() { names.size } }

    /**
     * 按顺序复制名称和值，不负责验证报文语义。
     * @param fields HPACK 解码得到的字段数组。
     */
    public init(fields: Array<HpackHeaderField>) {
        names = Array<String>(fields.size, repeat: "")
        values = Array<String>(fields.size, repeat: "")
        for (index in 0..fields.size) {
            names[index] = fields[index].name
            values[index] = fields[index].value
        }
    }

    /**
     * 按位置读取名称。
     * @param index 从零开始的字段序号。
     * @return 对应字段的名称原文。
     * @throws IndexOutOfBoundsException 序号为负或不小于字段数。
     */
    public func nameAt(index: Int64): String { names[index] }
    /**
     * 按位置读取字段值。
     * @param index 从零开始的字段序号。
     * @return 对应字段的值原文。
     * @throws IndexOutOfBoundsException 序号为负或不小于字段数。
     */
    public func valueAt(index: Int64): String { values[index] }

    /**
     * 精确查找首个同名字段。
     * @param name 不做大小写转换的名称。
     * @return 首个值，无匹配时为 None。
     */
    public func first(name: String): ?String {
        for (index in 0..names.size) {
            if (names[index] == name) { return Some(values[index]) }
        }
        None<String>
    }

    /**
     * 精确收集同名字段。
     * @param name 不做大小写转换的名称。
     * @return 按线序排列的值数组，无匹配时为空。
     */
    public func all(name: String): Array<String> {
        let output = ArrayList<String>()
        for (index in 0..names.size) {
            if (names[index] == name) { output.add(values[index]) }
        }
        output.toArray()
    }
}

/**
 * 区分 HTTP/2 头部使用的伪字段集合。
 */
public enum Http2HeadKind {
    /**
     * 携带方法及目标信息的请求头。
     */
    | Request
    /**
     * 携带状态码的响应头。
     */
    | Response
}

/**
 * 标识已解码 HTTP/2 字段的语义错误。
 */
public enum Http2HeadErrorCode {
    /**
     * 伪字段名称或使用场景不合法。
     */
    | InvalidPseudoField
    /**
     * 普通字段之后再次出现伪字段。
     */
    | PseudoFieldOrder
    /**
     * 同一伪字段出现多次。
     */
    | DuplicatePseudoField
    /**
     * 缺少必要的伪字段。
     */
    | MissingPseudoField
    /**
     * 携带 HTTP/2 禁止的连接专用字段。
     */
    | ForbiddenConnectionField
    /**
     * 字段名中包含大写字母。
     */
    | UppercaseFieldName
    /**
     * 状态伪字段不符合响应状态要求。
     */
    | InvalidStatus
    /**
     * 字段值或字段组合无效。
     */
    | InvalidValue
}

/**
 * HTTP/2 头部验证失败，区别于更早发生的帧和 HPACK 错误。
 */
public class Http2HeadException <: Exception {
    /**
     * 记录头部被拒绝的具体原因。
     * @return 头部被拒绝的具体原因。
     */
    public let code: Http2HeadErrorCode
    /**
     * 记录失败影响的流或连接范围。
     * @return 失败影响的流或连接范围。
     */
    public let scope: Http2ErrorScope

    /**
     * 保存字段语义错误。
     * @param code 拒绝类别。
     * @param scope 协议错误范围。
     * @param message 具体错误说明。
     */
    public init(code: Http2HeadErrorCode, scope: Http2ErrorScope, message: String) {
        super(message)
        this.code = code
        this.scope = scope
    }

    /**
     * 提供异常显示名称。
     * @return HTTP/2 消息头异常类名。
     */
    protected override func getClassName(): String { "Http2HeadException" }
}

/**
 * 已验证的请求头，保留发送时的路径和 authority。
 */
public class Http2RequestHead {
    /**
     * 记录请求方法伪字段的值。
     * @return 请求方法伪字段的值。
     */
    public let method: String
    /**
     * 记录请求方案，普通 CONNECT 不发送方案伪字段。
     * @return 请求方案，普通 CONNECT 不发送方案伪字段。
     */
    public let scheme: String
    /**
     * 记录请求目标的 authority 原文。
     * @return 请求目标的 authority 原文。
     */
    public let authority: String
    /**
     * 记录请求路径及查询原文，普通 CONNECT 不发送路径伪字段。
     * @return 请求路径及查询原文，普通 CONNECT 不发送路径伪字段。
     */
    public let path: String
    /**
     * 记录扩展 CONNECT 的协议令牌，其他请求为 None。
     * @return 扩展 CONNECT 的协议令牌，其他请求为 None。
     */
    public let protocol: ?String
    /**
     * 记录按线序保存的已解码请求字段。
     * @return 按线序保存的已解码请求字段。
     */
    public let fields: Http2HeaderList
    let admittedAuthority: HttpAuthority

    init(target: Http2RequestTargetFields, fields: Http2HeaderList, admittedAuthority: HttpAuthority) {
        method = target.method.getOrThrow()
        scheme = target.scheme.getOrDefault({ => "" })
        authority = target.authority.getOrDefault({ => "" })
        path = target.path.getOrDefault({ => "" })
        protocol = target.protocol
        this.fields = fields
        this.admittedAuthority = admittedAuthority
    }
}

/**
 * 已验证的响应头及此前信息响应计数。
 */
public class Http2ResponseHead {
    /**
     * 记录响应状态伪字段的数值。
     * @return 响应状态伪字段的数值。
     */
    public let status: Int64
    /**
     * 记录按线序保存的已解码响应字段。
     * @return 按线序保存的已解码响应字段。
     */
    public let fields: Http2HeaderList
    /**
     * 记录此前已收到的信息响应数量。
     * @return 此前已收到的信息响应数量。
     */
    public let informational: Int64

    init(status: Int64, fields: Http2HeaderList, informational: Int64) {
        this.status = status
        this.fields = fields
        this.informational = informational
    }
}

/**
 * 在向处理器交付流前检查解码请求字段，帧和 HPACK 错误应在此前处理。
 * @param fields 按线序排列的字段，包括伪字段。
 * @param streamId 校验失败所影响的流。
 * @param extendedConnectEnabled 是否已允许扩展 CONNECT，默认否。
 * @return 已验证且保留目标拼写的请求头。
 * @throws Http2HeadException 伪字段顺序、必填项、目标、名称或值非法。
 */
public func validateHttp2RequestHead(
    fields: Array<HpackHeaderField>,
    streamId: Http2StreamId, extendedConnectEnabled!: Bool = false
): Http2RequestHead {
    let scope = Http2ErrorScope.Stream(streamId)
    let target = Http2RequestTargetFields()
    var sawRegular = false
    for (field in fields) {
        if (field.name.isEmpty()) { throw invalidHttp2Field(scope, "HTTP/2 field name is empty") }
        if (field.name[0] == b':') {
            if (sawRegular) {
                throw Http2HeadException(Http2HeadErrorCode.PseudoFieldOrder, scope,
                    "HTTP/2 pseudo-field appeared after a regular field")
            }
            target.acceptPseudo(field, scope)
        } else {
            sawRegular = true
            validateHttp2Regular(field.name, field.value, scope, true)
            validateHttp2TrailerField(field.name, field.value, scope)
            if (field.name == "host") { target.acceptHost(field.value, scope) }
        }
    }
    let authority = target.validate(scope, extendedConnectEnabled)
    Http2RequestHead(target, Http2HeaderList(fields), authority)
}

class Http2RequestTargetFields {
    var method: ?String = None
    var scheme: ?String = None
    var authority: ?String = None
    var path: ?String = None
    var protocol: ?String = None
    private var host: ?String = None

    func acceptPseudo(field: HpackHeaderField, scope: Http2ErrorScope): Unit {
        let value = field.value
        match (field.name) {
            case ":method" => method = setOnce(method, value, field.name, scope)
            case ":scheme" => scheme = setOnce(scheme, value, field.name, scope)
            case ":authority" => authority = setOnce(authority, value, field.name, scope)
            case ":path" => path = setOnce(path, value, field.name, scope)
            case ":protocol" => protocol = setOnce(protocol, value, field.name, scope)
            case _ => throw Http2HeadException(Http2HeadErrorCode.InvalidPseudoField, scope,
                "HTTP/2 request used an unknown pseudo-field")
        }
    }

    func acceptHost(value: String, scope: Http2ErrorScope): Unit {
        if (host.isSome()) { throw invalidHttp2Field(scope, "HTTP/2 request repeated Host") }
        host = Some(value)
    }

    func explicitHost(): ?String { host }

    func validate(scope: Http2ErrorScope, extendedEnabled: Bool): HttpAuthority {
        let verb = http2Token(requireHttp2Pseudo(method, ":method", scope), scope)
        if (let Some(value) <- protocol) {
            if (verb.value != "CONNECT" || !extendedEnabled) {
                throw invalidHttp2Field(scope, "extended CONNECT was not negotiated")
            }
            let _ = http2Token(value, scope)
        }
        if (verb.value == "CONNECT" && protocol.isNone()) {
            if (scheme.isSome() || path.isSome()) {
                throw invalidHttp2Field(scope, "ordinary CONNECT forbids :scheme and :path")
            }
            let destination = requireHttp2Pseudo(authority, ":authority", scope)
            return validateHttp2Authority(destination, host, "http", scope, true)
        }
        let protocolScheme = requireHttp2Pseudo(scheme, ":scheme", scope)
        if (protocolScheme != "http" && protocolScheme != "https") {
            throw invalidHttp2Field(scope, "HTTP/2 :scheme must be http or https")
        }
        let target = requireHttp2Pseudo(path, ":path", scope)
        validateHttp2OriginPath(verb, target, scope)
        let destination = if (let Some(value) <- authority) { value }
            else if (protocol.isNone()) { requireHttp2Pseudo(host, ":authority or Host", scope) }
            else { requireHttp2Pseudo(authority, ":authority", scope) }
        validateHttp2Authority(destination, host, protocolScheme, scope, false)
    }
}

private func http2Token(value: String, scope: Http2ErrorScope): HttpMethod {
    try { HttpMethod(value) }
    catch (_: IllegalArgumentException) { throw invalidHttp2Field(scope, "invalid HTTP/2 method or protocol token") }
}

private func requireHttp2Pseudo(value: ?String, name: String, scope: Http2ErrorScope): String {
    value.getOrThrow({ => Http2HeadException(Http2HeadErrorCode.MissingPseudoField, scope, "missing ${name}") })
}

private func validateHttp2OriginPath(method: HttpMethod, path: String, scope: Http2ErrorScope): Unit {
    if (!(path == "*" && method.value == "OPTIONS") && !path.startsWith("/")) {
        throw invalidHttp2Field(scope, "HTTP/2 :path must be an origin-form target")
    }
    // Extended CONNECT uses the origin-form grammar, not CONNECT authority-form.
    let verb = if (method.value == "CONNECT") { HttpMethod("GET") } else { method }
    try { validateRequestTarget(verb, path) }
    catch (_: Http1ParseException) { throw invalidHttp2Field(scope, "invalid HTTP/2 :path") }
}

private func validateHttp2Authority(value: String, host: ?String, scheme: String, scope: Http2ErrorScope,
    explicitPort: Bool): HttpAuthority {
    try {
        let parsed = if (explicitPort) { connectTargetAuthority(value) } else { parseHostAuthority(value, scheme) }
        if (let Some(legacy) <- host && !sameAuthority(parsed, parseHostAuthority(legacy, scheme))) {
            throw invalidHttp2Field(scope, "HTTP/2 Host contradicts :authority")
        }
        parsed
    } catch (_: Http1ParseException) { throw invalidHttp2Field(scope, "invalid HTTP/2 authority") }
}

/**
 * 检查响应伪字段及普通字段并带入信息响应计数。
 * @param fields 按线序排列的解码字段。
 * @param streamId 校验错误所属流。
 * @param informational 此前的信息响应数量，默认零。
 * @return 已验证的响应头。
 * @throws Http2HeadException 状态、伪字段、名称或字段值非法。
 */
public func validateHttp2ResponseHead(
    fields: Array<HpackHeaderField>,
    streamId: Http2StreamId,
    informational!: Int64 = 0
): Http2ResponseHead {
    let scope = Http2ErrorScope.Stream(streamId)
    var status = None<Int64>
    var regularStart: Int64 = -1
    for (index in 0..fields.size) {
        let field = fields[index]
        if (field.name.isEmpty()) {
            throw Http2HeadException(Http2HeadErrorCode.InvalidValue, scope, "HTTP/2 field name is empty")
        }
        if (field.name[0] == 0x3A) {
            if (regularStart >= 0) {
                throw Http2HeadException(
                    Http2HeadErrorCode.PseudoFieldOrder, scope,
                    "HTTP/2 pseudo-field appeared after a regular field"
                )
            }
            if (field.name != ":status") {
                throw Http2HeadException(
                    Http2HeadErrorCode.InvalidPseudoField, scope,
                    "HTTP/2 response used an unknown pseudo-field"
                )
            }
            if (status.isSome()) {
                throw Http2HeadException(
                    Http2HeadErrorCode.DuplicatePseudoField, scope,
                    "HTTP/2 response repeated :status"
                )
            }
            status = Some(parseHttp2Status(field.value, scope))
        } else {
            if (regularStart < 0) { regularStart = index }
            validateHttp2Regular(field.name, field.value, scope, false)
            validateHttp2TrailerField(field.name, field.value, scope)
        }
    }
    match (status) {
        case Some(value) => Http2ResponseHead(value, Http2HeaderList(fields), informational)
        case None => throw Http2HeadException(
            Http2HeadErrorCode.MissingPseudoField, scope, "HTTP/2 response is missing :status"
        )
    }
}

/** A trailing block has no pseudo-fields and terminates the peer's direction. */
func http2Trailers(fields: Array<HpackHeaderField>, id: Http2StreamId, endStream: Bool): Http2HeaderList {
    let scope = Http2ErrorScope.Stream(id)
    if (!endStream) { throw Http2HeadException(Http2HeadErrorCode.InvalidValue, scope, "trailers require END_STREAM") }
    for (field in fields) {
        let name = field.name
        if (name.isEmpty() || name[0] == 0x3a) {
            throw Http2HeadException(Http2HeadErrorCode.InvalidPseudoField, scope, "invalid HTTP/2 trailer name")
        }
        validateHttp2Regular(name, field.value, scope, false)
        if (isForbiddenHttp2TrailerName(name)) {
            throw Http2HeadException(Http2HeadErrorCode.InvalidValue, scope, "routing or framing field in trailers")
        }
    }
    Http2HeaderList(fields)
}

func http2ContentLength(fields: Http2HeaderList, id: Http2StreamId): ?Int64 {
    if (fields.first("content-length").isNone()) { return None<Int64> }
    try { parseContentLengths(fields.all("content-length")) }
    catch (_: Http1FramingException) {
        throw invalidHttp2Field(Http2ErrorScope.Stream(id), "invalid or conflicting HTTP/2 Content-Length")
    }
}

// RFC 9113 §8.4: a bodyless, safe and cacheable request. Origin authority
// checks for delivering a push belong to the authenticated connection owner.
func promisedHttp2Head(fields: Array<HpackHeaderField>, id: Http2StreamId): ?Http2RequestHead {
    if (!fields.any({ field => field.name == ":authority" })) { return None<Http2RequestHead> }
    try {
        let promised = validateHttp2RequestHead(fields, id)
        if (promised.method != "GET" && promised.method != "HEAD") { return None<Http2RequestHead> }
        let length = http2ContentLength(promised.fields, id)
        if (length.isNone() || length == Some(0)) { Some(promised) } else { None<Http2RequestHead> }
    } catch (_: Http2HeadException) { None<Http2RequestHead> }
}

func isSuccessfulConnect(method: String, status: Int64): Bool {
    method == "CONNECT" && status >= 200 && status < 300
}

func http2OutgoingLengths(fields: Array<HpackFieldEncoding>): Array<String> {
    var values: ?ArrayList<String> = None
    for (item in fields) {
        if (item.field.name == "content-length") {
            if (values.isNone()) { values = Some(ArrayList<String>()) }
            values.getOrThrow().add(item.field.value)
        }
    }
    if (let Some(found) <- values) { found.toArray() } else { Array<String>() }
}

// RFC 9110 §9.3.6: an incoming successful CONNECT ignores Content-Length.
// The sender must still refuse to generate such a field or an initial FIN.
func http2ResponseRemaining(method: String, status: Int64, end: Bool, values: Array<String>,
    sending: Bool): ?Int64 {
    if (isSuccessfulConnect(method, status)) {
        if (sending && (end || !values.isEmpty())) {
            throw IllegalArgumentException("successful CONNECT opens a tunnel without Content-Length or END_STREAM")
        }
        return None<Int64>
    }
    if ((status < 200 || status == 204) && !values.isEmpty()) {
        throw IllegalArgumentException("this HTTP/2 response forbids Content-Length")
    }
    let length = try { parseContentLengths(values) }
        catch (_: Http1FramingException) { throw IllegalArgumentException("invalid or conflicting HTTP/2 Content-Length") }
    if (status < 200) { return None<Int64> }
    if (method == "HEAD" || status == 204 || status == 304) {
        if (!end) { throw IllegalArgumentException("this HTTP/2 response must end on its head") }
        return Some(0)
    }
    if (let Some(count) <- length && count != 0 && (end || status == 205)) {
        throw IllegalArgumentException("HTTP/2 Content-Length contradicts an empty response")
    }
    if (status == 205) { Some(0) } else { length }
}

/**
 * 构造并校验待编码请求字段，普通 CONNECT 只使用方法和 authority 伪字段。
 * @param method 请求方法。
 * @param scheme 请求方案。
 * @param authority 主机及可选端口。
 * @param path 路径及可选查询串。
 * @param regular 按顺序排列的普通字段名值对。
 * @param protocol 扩展 CONNECT 协议令牌，默认无。
 * @return 供 HPACK 编码的字段序列。
 * @throws IllegalArgumentException 请求目标、伪字段或普通字段不合法。
 */
public func encodeHttp2RequestFields(
    method: String,
    scheme: String,
    authority: String,
    path: String,
    regular: Array<(String, String)>,
    protocol!: ?String = None
): Array<HpackFieldEncoding> {
    let target = Http2RequestTargetFields()
    target.method = Some(method)
    target.protocol = protocol
    let full = method != "CONNECT" || protocol.isSome()
    if (full) {
        target.scheme = Some(scheme)
        target.path = Some(path)
        if (!authority.isEmpty()) { target.authority = Some(authority) }
    } else { target.authority = Some(authority) }
    encodeHttp2OutboundHead(target, regular, false)
}

func encodeCompleteHttp2RequestFields(method: String, origin: HttpOrigin,
    regular: Array<(String, String)>): Array<HpackFieldEncoding> {
    let target = Http2RequestTargetFields()
    target.method = Some(method)
    target.scheme = Some(if (origin.isSecure) { "https" } else { "http" })
    target.authority = Some(origin.authority)
    target.path = Some(origin.requestTarget)
    encodeHttp2OutboundHead(target, regular, true)
}

private func encodeHttp2OutboundHead(target: Http2RequestTargetFields, regular: Array<(String, String)>,
    useHostAuthority: Bool): Array<HpackFieldEncoding> {
    let output = ArrayList<HpackFieldEncoding>()
    let scope = Http2ErrorScope.Connection  // No stream ID exists during local validation.
    let method = target.method.getOrThrow()
    output.add(HpackFieldEncoding(HpackHeaderField(":method", method)))
    if (let Some(value) <- target.protocol) { output.add(HpackFieldEncoding(HpackHeaderField(":protocol", value))) }
    if (let Some(value) <- target.scheme) { output.add(HpackFieldEncoding(HpackHeaderField(":scheme", value))) }
    let authorityIndex = output.size
    if (let Some(value) <- target.authority) { output.add(HpackFieldEncoding(HpackHeaderField(":authority", value))) }
    if (let Some(value) <- target.path) { output.add(HpackFieldEncoding(HpackHeaderField(":path", value))) }
    try {
        for ((name, value) in regular) {
            let lower = name.toAsciiLower()
            validateHttp2Regular(lower, value, scope, true)
            validateHttp2TrailerField(lower, value, scope)
            if (lower == "host") {
                target.acceptHost(value, scope)
                if (useHostAuthority) { continue }
            }
            if (method == "CONNECT" && lower == "content-length") {
                throw invalidHttp2Field(scope, "CONNECT request carries Content-Length")
            }
            output.add(encodeValidatedH2Field(lower, value))
        }
        target.validate(scope, true)
        // A complete request always has a URL authority. Only its validated Host
        // spelling is substituted here; the route and security key stay untouched.
        if (useHostAuthority && let Some(value) <- target.explicitHost()) {
            output[authorityIndex] = HpackFieldEncoding(HpackHeaderField(":authority", value))
        }
    } catch (failure: Http2HeadException) { throw IllegalArgumentException(failure.message) }
    output.toArray()
}

/**
 * 生成以状态伪字段开头的响应字段序列。
 * @param status HTTP/2 响应状态码。
 * @param regular 按顺序排列的普通字段名值对。
 * @return 供 HPACK 编码的字段序列。
 * @throws IllegalArgumentException 状态码或响应字段不符合 HTTP/2 要求。
 */
public func encodeHttp2ResponseFields(
    status: Int64,
    regular: Array<(String, String)>
): Array<HpackFieldEncoding> {
    if (status < 100 || status > 599) {
        throw IllegalArgumentException("HTTP/2 status must be in [100, 599]")
    }
    let output = ArrayList<HpackFieldEncoding>()
    output.add(HpackFieldEncoding(HpackHeaderField(":status", status.toString())))
    try {
        for ((name, value) in regular) {
            let lower = name.toAsciiLower()
            validateHttp2Regular(lower, value, Http2ErrorScope.Connection, false)
            output.add(encodeValidatedH2Field(lower, value))
        }
    } catch (failure: Http2HeadException) { throw IllegalArgumentException(failure.message) }
    output.toArray()
}

private func encodeValidatedH2Field(lower: String, value: String): HpackFieldEncoding {
    let secret = lower == "authorization" || lower == "proxy-authorization" || lower == "cookie" || lower == "set-cookie"
    HpackFieldEncoding(HpackHeaderField(lower, value, sensitive: secret))
}

private func validateHttp2Regular(name: String, value: String, scope: Http2ErrorScope, request: Bool): Unit {
    requireLowercaseName(name, scope)
    if (isConnectionSpecificField(name) || (name == "te" && (!request || !asciiCaseEquals(value, "trailers")))) {
        throw Http2HeadException(Http2HeadErrorCode.ForbiddenConnectionField, scope, "invalid HTTP/2 field ${name}")
    }
    try { let _ = HttpHeader(name, value) }
    catch (_: IllegalArgumentException) { throw invalidHttp2Field(scope, "invalid HTTP/2 regular field") }
    if (!value.isEmpty() && (isHttp2Ows(value[0]) || isHttp2Ows(value[value.size - 1]))) {
        throw invalidHttp2Field(scope, "HTTP/2 field values cannot begin or end with whitespace")
    }
}

private func isForbiddenHttp2TrailerName(name: String): Bool {
    HttpTrailer.forbids(name) || asciiCaseEquals(name, "te")
}

private func validateHttp2TrailerField(name: String, value: String, scope: Http2ErrorScope): Unit {
    if (name != "trailer") { return }
    var cursor: Int64 = 0
    while (true) {
        while (cursor < value.size && isHttp2Ows(value[cursor])) { cursor++ }
        let start = cursor
        while (cursor < value.size && isHttpTokenByte(value[cursor])) { cursor++ }
        if (cursor == start || isForbiddenHttp2TrailerName(value[start..cursor])) {
            throw invalidHttp2Field(scope, "HTTP/2 Trailer names must be allowed field tokens")
        }
        while (cursor < value.size && isHttp2Ows(value[cursor])) { cursor++ }
        if (cursor == value.size) { return }
        if (value[cursor] != b',') {
            throw invalidHttp2Field(scope, "HTTP/2 Trailer names must be comma-separated")
        }
        cursor++
    }
}

private func requireLowercaseName(name: String, scope: Http2ErrorScope): Unit {
    for (index in 0..name.size) {
        let value = name[index]
        if (value >= 0x41 && value <= 0x5A) {
            throw Http2HeadException(
                Http2HeadErrorCode.UppercaseFieldName, scope,
                "HTTP/2 field names must be lowercase on the wire"
            )
        }
    }
}

/**
 * 精确检查 RFC 9113 禁止的五种连接字段；te 的值须另行检查是否为 trailers。
 * @param name 小写字段名。
 * @return 名称为 connection、keep-alive、proxy-connection、transfer-encoding 或 upgrade 时为真。
 */
public func isConnectionSpecificField(name: String): Bool {
    name == "connection" || name == "keep-alive" || name == "proxy-connection" ||
        name == "transfer-encoding" || name == "upgrade"
}

private func invalidHttp2Field(scope: Http2ErrorScope, message: String): Http2HeadException {
    Http2HeadException(Http2HeadErrorCode.InvalidValue, scope, message)
}

private func isHttp2Ows(char: Byte): Bool {
    char == 0x20u8 || char == 0x09u8
}

private func setOnce(
    current: Option<String>,
    value: String,
    name: String,
    scope: Http2ErrorScope
): Option<String> {
    if (current.isSome()) {
        throw Http2HeadException(
            Http2HeadErrorCode.DuplicatePseudoField, scope,
            "HTTP/2 head repeated ${name}"
        )
    }
    Some(value)
}

private func parseHttp2Status(value: String, scope: Http2ErrorScope): Int64 {
    if (value.size != 3) {
        throw Http2HeadException(Http2HeadErrorCode.InvalidStatus, scope, "HTTP/2 status must have three digits")
    }
    var status: Int64 = 0
    for (index in 0..3) {
        let digit = value[index]
        if (digit < 0x30 || digit > 0x39) {
            throw Http2HeadException(Http2HeadErrorCode.InvalidStatus, scope, "HTTP/2 status must be numeric")
        }
        status = status * 10 + Int64(digit - 0x30)
    }
    if (status < 100 || status > 599) {
        throw Http2HeadException(
            Http2HeadErrorCode.InvalidStatus, scope, "HTTP/2 status must be in [100, 599]"
        )
    }
    status
}

func h2EndToEndFields(regular: Array<(String, String)>, logicalProxy!: Bool = false): Array<(String, String)> {
    if (!regular.any({ field => h2OuterProxyField(field[0], logicalProxy) })) { return regular }
    let kept = ArrayList<(String, String)>()
    for (field in regular) {
        if (!h2OuterProxyField(field[0], logicalProxy)) { kept.add(field) }
    }
    kept.toArray()
}

private func h2OuterProxyField(name: String, logicalProxy: Bool): Bool {
    http1ProxyOwnedHeader(name) && !(logicalProxy && asciiCaseEquals(name, "proxy-authorization"))
}
