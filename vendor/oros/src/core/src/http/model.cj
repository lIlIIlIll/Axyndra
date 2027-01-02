package oros.http

import oros.text.asciiCaseEquals
import std.collection.ArrayList

/*
 * HTTP/1.1 message model adapted from Wirestack `src/http_model.cj` at commit
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; see
 * THIRD_PARTY_NOTICES.md and docs/oros/wirestack-intake.md).
 *
 * Changed for Oros: the package is `oros.http`; the HTTP/2 version member is
 * gone, so `HttpVersion` spells only the version this head grammar accepts;
 * token, field-value and collection bounds are checked by byte index instead of
 * materialising arrays, and `HttpHeadersBuilder` keeps running totals instead
 * of copying the whole collection on every added field. Field spelling,
 * insertion order, lookup and every configured limit are unchanged. Nothing
 * here owns a connection, a body or TLS state.
 */

/**
 * 区分大小写的 HTTP 方法令牌，也允许扩展方法。
 */
public struct HttpMethod <: Equatable<HttpMethod> & Hashable & ToString {
    /**
     * 记录方法令牌的原始拼写。
     * @return 方法令牌的原始拼写。
     */
    public let value: String

    /**
     * 校验并保存方法名。
     * @param value 非空 HTTP 令牌。
     * @throws IllegalArgumentException 方法名为空或含非令牌字节。
     */
    public init(value: String) {
        validateHttpToken(value, "HTTP method")
        this.value = value
    }

    /**
     * 按原始拼写比较方法。
     * @param other 另一方法。
     * @return 字节完全相同时为真。
     */
    public operator func ==(other: HttpMethod): Bool { value == other.value }

    /**
     * 按方法原文计算散列。
     * @return 与方法相等规则一致的散列值。
     */
    public func hashCode(): Int64 { value.hashCode() }

    /**
     * 输出方法名。
     * @return 未转换大小写的令牌。
     */
    public func toString(): String { value }
}

/**
 * HTTP/1 消息头支持的协议版本。
 */
public enum HttpVersion <: Equatable<HttpVersion> {
    /**
     * 使用 HTTP/1.1 起始行。
     */
    | Http11
    // Axyndra also accepts legacy response lines, never HTTP/1.0 requests.
    | Http10

    /**
     * 比较协议版本。
     * @param other 待比较的版本。
     * @return 两者表示同一版本时为真。
     */
    public operator func ==(other: HttpVersion): Bool {
        match ((this, other)) {
            case (HttpVersion.Http11, HttpVersion.Http11) | (HttpVersion.Http10, HttpVersion.Http10) => true
            case _ => false
        }
    }
}

/**
 * 限制 HTTP/1 报文头、块大小行、尾部字段及正文的资源用量。
 */
public class HttpLimits {
    /**
     * 记录单个头行的字节上限。
     * @return 单个头行的字节上限。
     */
    public let maxHeaderLineBytes: Int64
    /**
     * 记录整个报文头的字节上限。
     * @return 整个报文头的字节上限。
     */
    public let maxHeaderBytes: Int64
    /**
     * 记录头字段条数上限，同名字段分别计数。
     * @return 头字段条数上限，同名字段分别计数。
     */
    public let maxHeaderCount: Int64
    /**
     * 记录块大小和扩展合计的字节上限。
     * @return 块大小和扩展合计的字节上限。
     */
    public let maxChunkLineBytes: Int64
    /**
     * 记录尾部字段区的字节上限。
     * @return 尾部字段区的字节上限。
     */
    public let maxTrailerBytes: Int64
    /**
     * 记录尾部字段条数上限。
     * @return 尾部字段条数上限。
     */
    public let maxTrailerCount: Int64
    /**
     * 记录正文有效载荷字节上限，零只允许空正文（流式响应另计）。
     * @return 正文有效载荷字节上限，零只允许空正文（流式响应另计）。
     */
    public let maxBodyBytes: Int64

    /**
     * 配置报文解析与编码上限。
     * @param maxHeaderLineBytes 头行字节数，默认 8192。
     * @param maxHeaderBytes 头部总字节数，默认 65536。
     * @param maxHeaderCount 头字段数，默认 100。
     * @param maxChunkLineBytes 块大小行字节数，默认 8192。
     * @param maxTrailerBytes 尾部总字节数，默认 16384。
     * @param maxTrailerCount 尾部字段数，默认 32。
     * @param maxBodyBytes 正文总字节数，默认 1073741824，可为零。
     * @throws IllegalArgumentException 正文上限为负、其他上限非正或头行上限超过头部总上限。
     */
    public init(
        maxHeaderLineBytes!: Int64 = 8192,
        maxHeaderBytes!: Int64 = 65536,
        maxHeaderCount!: Int64 = 100,
        maxChunkLineBytes!: Int64 = 8192,
        maxTrailerBytes!: Int64 = 16384,
        maxTrailerCount!: Int64 = 32,
        maxBodyBytes!: Int64 = 1073741824
    ) {
        if (maxHeaderLineBytes <= 0 || maxHeaderBytes <= 0 || maxHeaderCount <= 0 ||
            maxChunkLineBytes <= 0 || maxTrailerBytes <= 0 || maxTrailerCount <= 0 ||
            maxBodyBytes < 0) {
            throw IllegalArgumentException("HTTP limits must be positive (body may be zero)")
        }
        if (maxHeaderLineBytes > maxHeaderBytes) {
            throw IllegalArgumentException("header line limit cannot exceed total header limit")
        }
        this.maxHeaderLineBytes = maxHeaderLineBytes
        this.maxHeaderBytes = maxHeaderBytes
        this.maxHeaderCount = maxHeaderCount
        this.maxChunkLineBytes = maxChunkLineBytes
        this.maxTrailerBytes = maxTrailerBytes
        this.maxTrailerCount = maxTrailerCount
        this.maxBodyBytes = maxBodyBytes
    }
}

/**
 * 保留名称拼写和值的单条 HTTP 字段。
 */
public struct HttpHeader <: Equatable<HttpHeader> {
    /**
     * 记录未折叠大小写的字段名。
     * @return 未折叠大小写的字段名。
     */
    public let name: String
    /**
     * 记录字段值原文，可为空。
     * @return 字段值原文，可为空。
     */
    public let value: String

    /**
     * 校验并保存头字段。
     * @param name 非空 HTTP 令牌。
     * @param value 允许水平制表符的字段值。
     * @throws IllegalArgumentException 名称不是令牌或值含制表符以外的 ASCII 控制字节。
     */
    public init(name: String, value: String) {
        validateHttpToken(name, "header name")
        validateHeaderValue(value)
        this.name = name
        this.value = value
    }

    /**
     * 逐字节比较名称和值，区别于忽略大小写的名称查找。
     * @param other 另一字段。
     * @return 名称和值均相同时为真。
     */
    public operator func ==(other: HttpHeader): Bool {
        name == other.name && value == other.value
    }
}

/**
 * 不可变的有序字段集合，允许重复字段，按 ASCII 忽略名称大小写查找。
 */
public class HttpHeaders {
    private let ownedEntries: Array<HttpHeader>

    /**
     * 读取包含重复字段的条目数。
     * @return 包含重复字段的条目数。
     */
    public prop size: Int64 {
        get() { ownedEntries.size }
    }

    /**
     * 读取按插入顺序排列的独立字段数组。
     * @return 按插入顺序排列的独立字段数组。
     */
    public prop entries: Array<HttpHeader> {
        get() { ownedEntries.clone() }
    }

    /**
     * 校验并复制字段数组；每行计入冒号、空格和 CRLF。
     * @param entries 按发送顺序排列的字段，默认空数组。
     * @param limits 字段条数、行长与总长度限制，默认使用 HttpLimits 的默认值。
     * @throws IllegalArgumentException 字段条数、行长或总字节数超限。
     */
    public init(entries!: Array<HttpHeader> = Array<HttpHeader>(), limits!: HttpLimits = HttpLimits()) {
        validateHeaderCollection(entries, limits)
        ownedEntries = entries.clone()
    }

    // HTTP/2 already enforced its negotiated limits. Do not reapply the
    // unrelated HTTP/1 parser defaults to an accepted head or trailer.
    init(fields: Http2HeaderList, regularStart!: Int64) {
        ownedEntries = Array<HttpHeader>(fields.size - regularStart, { i =>
            HttpHeader(fields.nameAt(i + regularStart), fields.valueAt(i + regularStart))
        })
    }

    func hasListToken(name: String, token: String): Bool {
        for (entry in ownedEntries) {
            if (asciiCaseEquals(entry.name, name) && listHasToken(entry.value, token)) { return true }
        }
        false
    }

    /**
     * 按名称检查字段是否存在。
     * @param name 忽略 ASCII 大小写的字段名。
     * @return 至少匹配一次时为真。
     * @throws IllegalArgumentException 名称不是有效令牌。
     */
    public func contains(name: String): Bool {
        validateHttpToken(name, "header name")
        for (entry in ownedEntries) {
            if (asciiCaseEquals(entry.name, name)) { return true }
        }
        false
    }

    /**
     * 查找最早加入的同名字段。
     * @param name 忽略 ASCII 大小写的字段名。
     * @return 首个匹配值，无匹配时为 None。
     * @throws IllegalArgumentException 名称不是有效令牌。
     */
    public func getFirst(name: String): ?String {
        validateHttpToken(name, "header name")
        for (entry in ownedEntries) {
            if (asciiCaseEquals(entry.name, name)) { return Some(entry.value) }
        }
        None<String>
    }

    /**
     * 依次收集全部同名字段，不按逗号拆分。
     * @param name 忽略 ASCII 大小写的字段名。
     * @return 独立的值数组，无匹配时为空。
     * @throws IllegalArgumentException 名称不是有效令牌。
     */
    public func getAll(name: String): Array<String> {
        validateHttpToken(name, "header name")
        let values = ArrayList<String>()
        for (entry in ownedEntries) {
            if (asciiCaseEquals(entry.name, name)) { values.add(entry.value) }
        }
        values.toArray()
    }

    /**
     * 忽略 ASCII 大小写匹配唯一的 Content-Type，并校验参数语法。
     * @param primary 主类型令牌，如 application。
     * @param subtype 子类型令牌，如 json。
     * @return 仅有一个该字段、类型匹配且语法有效时为真。
     * @throws IllegalArgumentException 任一期望类型不是有效令牌。
     */
    public func hasMediaType(primary: String, subtype: String): Bool {
        validateHttpToken(primary, "media type")
        validateHttpToken(subtype, "media subtype")
        var media: ?String = None
        for (entry in ownedEntries) {
            if (asciiCaseEquals(entry.name, "Content-Type")) {
                if (media.isSome()) { return false }
                media = Some(entry.value)
            }
        }
        if (let Some(value) <- media) { return matchesHttpMediaType(value, primary, subtype) }
        false
    }

    /**
     * 创建空的有序字段构建器。
     * @param limits 构建时检查的限制，默认采用标准 HTTP 限制。
     * @return 独立的可变构建器。
     */
    public static func builder(limits!: HttpLimits = HttpLimits()): HttpHeadersBuilder {
        HttpHeadersBuilder(limits: limits)
    }
}

/**
 * 按加入顺序维护可重复的字段，每次写入先检查容量。
 */
public class HttpHeadersBuilder {
    private let limits: HttpLimits
    private var values = ArrayList<HttpHeader>()
    private var totalBytes: Int64 = 0

    /**
     * 从空字段集开始构建。
     * @param limits 条数、行长和总字节限制，默认采用 HttpLimits 的默认值。
     */
    public init(limits!: HttpLimits = HttpLimits()) { this.limits = limits }

    /**
     * 追加一条字段，保留同名旧值。
     * @param name 字段名令牌。
     * @param value 新字段值。
     * @return 当前构建器，可继续添加。
     * @throws IllegalArgumentException 字段非法或追加后超限，原集合不变。
     */
    public func add(name: String, value: String): HttpHeadersBuilder {
        let candidate = HttpHeader(name, value)
        let lineBytes = headerWireSize(candidate)
        validateHeaderShape(values.size + 1, lineBytes, totalBytes + lineBytes, limits)
        values.add(candidate)
        totalBytes += lineBytes
        this
    }

    /**
     * 在首个同名位置替换并删除其余同名项；无匹配时追加。
     * @param name 忽略 ASCII 大小写匹配的新字段名。
     * @param value 替换后的唯一值。
     * @return 当前构建器。
     * @throws IllegalArgumentException 字段非法或替换后超限，原集合不变。
     */
    public func set(name: String, value: String): HttpHeadersBuilder {
        validateHttpToken(name, "header name")
        let replacement = HttpHeader(name, value)
        let replacementBytes = headerWireSize(replacement)
        let updated = ArrayList<HttpHeader>()
        var total: Int64 = 0
        var inserted = false
        for (entry in values) {
            if (asciiCaseEquals(entry.name, name)) {
                if (!inserted) {
                    updated.add(replacement)
                    total += replacementBytes
                    inserted = true
                }
            } else {
                updated.add(entry)
                total += headerWireSize(entry)
            }
        }
        if (!inserted) {
            updated.add(replacement)
            total += replacementBytes
        }
        validateHeaderShape(updated.size, replacementBytes, total, limits)
        values = updated
        totalBytes = total
        this
    }

    /**
     * 移除所有同名字段并保留其余顺序。
     * @param name 忽略 ASCII 大小写的字段名。
     * @return 当前构建器，无匹配时内容不变。
     * @throws IllegalArgumentException 名称不是有效令牌。
     */
    public func remove(name: String): HttpHeadersBuilder {
        validateHttpToken(name, "header name")
        let retained = ArrayList<HttpHeader>()
        var total: Int64 = 0
        for (entry in values) {
            if (!asciiCaseEquals(entry.name, name)) {
                retained.add(entry)
                total += headerWireSize(entry)
            }
        }
        values = retained
        totalBytes = total
        this
    }

    /**
     * 固定当前字段顺序和值。
     * @return 不受后续构建器操作影响的快照。
     */
    public func build(): HttpHeaders {
        HttpHeaders(entries: values.toArray(), limits: limits)
    }
}

/**
 * 与消息头分离的尾部字段，禁止改变路由和消息边界。
 */
public class HttpTrailer {
    /**
     * 记录通过尾部字段限制检查的不可变集合。
     * @return 通过尾部字段限制检查的不可变集合。
     */
    public let headers: HttpHeaders

    private static let forbiddenNames = [
        "content-length", "transfer-encoding", "host", "connection",
        "trailer", "upgrade", "proxy-connection", "keep-alive"
    ]

    /**
     * 校验尾部字段名，不改变顺序。
     * @param headers 尾部字段集，默认为空。
     * @throws IllegalArgumentException 含 Content-Length、Transfer-Encoding、Host、Connection、Trailer、Upgrade、Proxy-Connection 或 Keep-Alive。
     */
    public init(headers!: HttpHeaders = HttpHeaders()) {
        for (name in forbiddenNames) {
            if (headers.contains(name)) {
                throw IllegalArgumentException("HTTP trailer contains a forbidden routing or framing field")
            }
        }
        this.headers = headers
    }

    internal static func forbids(name: String): Bool {
        for (field in forbiddenNames) { if (asciiCaseEquals(name, field)) { return true } }
        false
    }
}

/* Bytes one field occupies on the wire, including its ": " and CRLF. */
private func headerWireSize(entry: HttpHeader): Int64 {
    entry.name.size + entry.value.size + 4
}

private func validateHeaderCollection(entries: Array<HttpHeader>, limits: HttpLimits): Unit {
    if (entries.size > limits.maxHeaderCount) { headerCountExceeded() }
    var total: Int64 = 0
    for (entry in entries) {
        let lineBytes = headerWireSize(entry)
        if (lineBytes > limits.maxHeaderLineBytes) { headerLineExceeded() }
        total += lineBytes
        if (total > limits.maxHeaderBytes) { headerTotalExceeded() }
    }
}

/*
 * Shape check for one mutation. Entries that stay in the collection were
 * already checked against the same limits when they were added, so only the
 * incoming field's line size and the new cumulative total need checking; the
 * count, line and total checks keep their original order.
 */
private func validateHeaderShape(count: Int64, lineBytes: Int64, totalBytes: Int64, limits: HttpLimits): Unit {
    if (count > limits.maxHeaderCount) { headerCountExceeded() }
    if (lineBytes > limits.maxHeaderLineBytes) { headerLineExceeded() }
    if (totalBytes > limits.maxHeaderBytes) { headerTotalExceeded() }
}

private func headerCountExceeded(): Nothing {
    throw IllegalArgumentException("HTTP header count exceeds configured limit")
}

private func headerLineExceeded(): Nothing {
    throw IllegalArgumentException("HTTP header line exceeds configured limit")
}

private func headerTotalExceeded(): Nothing {
    throw IllegalArgumentException("HTTP headers exceed configured total limit")
}

private func validateHeaderValue(value: String): Unit {
    for (index in 0..value.size) {
        let byte = value[index]
        if (byte == 0u8 || byte == 10u8 || byte == 13u8) {
            throw IllegalArgumentException("header value contains NUL, CR, or LF")
        }
        if ((byte < 32u8 && byte != 9u8) || byte == 127u8) {
            throw IllegalArgumentException("header value contains a control character")
        }
    }
}

private func validateHttpToken(value: String, kind: String): Unit {
    if (value.isEmpty()) { throw IllegalArgumentException("${kind} must not be empty") }
    for (index in 0..value.size) {
        if (!isHttpTokenByte(value[index])) {
            throw IllegalArgumentException("${kind} contains an invalid byte")
        }
    }
}

func isHttpTokenByte(value: Byte): Bool {
    (value >= 0x30 && value <= 0x39) || (value >= 0x41 && value <= 0x5A) ||
        (value >= 0x61 && value <= 0x7A) || value == 0x21 || value == 0x23 ||
        value == 0x24 || value == 0x25 || value == 0x26 || value == 0x27 ||
        value == 0x2A || value == 0x2B || value == 0x2D || value == 0x2E ||
        value == 0x5E || value == 0x5F || value == 0x60 || value == 0x7C || value == 0x7E
}

/* Tests one already validated HTTP field value against a media type. The
 * parameter grammar accepts HTTP tokens and quoted strings, including quoted
 * semicolons and quoted pairs; a comma-separated list is never a media type. */
private func matchesHttpMediaType(value: String, primary: String, subtype: String): Bool {
    let start = skipMediaOws(value, 0)
    let slash = start + primary.size
    if (slash >= value.size || value[slash] != b'/' ||
        !mediaTokenMatches(value, start, primary) || !mediaTokenMatches(value, slash + 1, subtype)) { return false }
    var cursor = skipMediaOws(value, slash + 1 + subtype.size)
    while (cursor < value.size) {
        if (value[cursor] != b';') { return false }
        cursor = skipMediaOws(value, cursor + 1)
        if (cursor == value.size || value[cursor] == b';') { continue }
        let name = cursor
        while (cursor < value.size && isHttpTokenByte(value[cursor])) { cursor++ }
        if (cursor == name || cursor == value.size || value[cursor] != b'=') { return false }
        cursor++
        if (cursor < value.size && value[cursor] == b'"') {
            cursor++
            while (cursor < value.size && value[cursor] != b'"') {
                if (value[cursor] == b'\\') { cursor++ }
                cursor++
            }
            if (cursor >= value.size) { return false }
            cursor++
        } else {
            let content = cursor
            while (cursor < value.size && isHttpTokenByte(value[cursor])) { cursor++ }
            if (cursor == content) { return false }
        }
        cursor = skipMediaOws(value, cursor)
    }
    true
}

private func mediaTokenMatches(value: String, start: Int64, token: String): Bool {
    if (token.size > value.size - start) { return false }
    asciiCaseEquals(value, start, start + token.size, token)
}

private func skipMediaOws(value: String, start: Int64): Int64 {
    var cursor = start
    while (cursor < value.size && (value[cursor] == b' ' || value[cursor] == b'\t')) { cursor++ }
    cursor
}
