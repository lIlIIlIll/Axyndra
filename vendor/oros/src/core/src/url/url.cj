/*
 * RFC 3986 URI references.
 *
 * `parse` checks generic URI-reference syntax with decimal ports restricted to
 * 0..65535 and reports malformed input as a byte position. Nothing is
 * normalized implicitly — decoding, resolving against a base, and rendering
 * are separate calls, because a URL's spelling is observable (servers route on
 * it, caches key on it).
 *
 * `resolve` (§5.2) and `normalize` (§6.2.2) are the operations the generic
 * syntax itself defines. Neither adds scheme semantics: there are no default
 * ports, no empty-path rewriting and no registry-based host canonicalization.
 * Component encoding stays in `oros.encoding`; the URL operations work on the
 * written spelling so a caller decides when a value is safe to decode.
 */
package oros.url

import oros.text.parse.{ParseError, ParseProblem, unsignedExact}
import oros.text.{asciiHexValue, asciiLower, asciiUpper, isAsciiDigit, isAsciiLetter}
import std.collection.ArrayList
import std.net.{IPAddress, IPv6Address}

/**
 * URI 引用不符合语法时报告的带位置异常。
 */
public class UrlError <: Exception {
    /**
     * 定位原始输入中的错误。
     *
     * @return 从零开始的 UTF-8 字节偏移。
     */
    public let position: Int64

    /**
     * 记录引用解析失败的原因和位置。
     *
     * @param message 描述错误的文本。
     * @param position 原文中的字节偏移。
     */
    public init(message: String, position: Int64) {
        super("${message} at ${position}")
        this.position = position
    }
}

/**
 * 按 RFC 3986 拆分的 URI 引用，保留原始拼写。解析不自动解码、合并基地址或规范化，不应用协议专属规则。
 */
public struct Url {
    /**
     * 标识 URI 使用的方案。
     *
     * @return 不含冒号的方案名，未指定时为 None。
     */
    public let scheme: Option<String>
    /**
     * 保留授权部分中的用户信息。
     *
     * @return 不含分隔符 `@` 的原文，未指定时为 None。
     */
    public let userInfo: Option<String>
    /**
     * 记录主机部分，IP 字面量保留方括号。
     *
     * @return 非空主机文本，缺失或为空时为 None。
     */
    public let host: Option<String>
    /**
     * 将显式十进制端口表示为数值。
     *
     * @return 0 至 65535 的整数，省略端口或冒号后为空时为 None，不补默认端口。
     */
    public let port: Option<Int64>
    internal let writtenPort: Option<String>
    private let authority: Bool
    /**
     * 记录查询和片段之前的路径。
     *
     * @return 保留百分号编码和分隔符的路径文本，可为空。
     */
    public let path: String
    /**
     * 区分缺少查询与显式空查询。
     *
     * @return 不含首个问号的查询文本，未写问号时为 None。
     */
    public let query: Option<String>
    /**
     * 区分缺少片段与显式空片段。
     *
     * @return 不含井号的片段文本，未写井号时为 None。
     */
    public let fragment: Option<String>

    init(scheme: Option<String>, userInfo: Option<String>, host: Option<String>, port: Option<Int64>,
        writtenPort: Option<String>, authority: Bool, path: String, query: Option<String>, fragment: Option<String>) {
        this.scheme = scheme
        this.userInfo = userInfo
        this.host = host
        this.port = port
        this.writtenPort = writtenPort
        this.authority = authority
        this.path = path
        this.query = query
        this.fragment = fragment
    }

    /**
     * 检查是否显式写出授权部分的起始符。
     *
     * @return 存在引导授权部分的 `//` 时为 true，即使其内容为空。
     */
    public prop hasAuthority: Bool {
        get() { authority }
    }

    /**
     * 按是否有方案名判断绝对引用。
     *
     * @return 指定了方案时为 true，仅有根路径不算绝对引用。
     */
    public prop isAbsolute: Bool { get() { scheme.isSome() } }
}

func isSchemeChar(byte: Byte): Bool {
    isAsciiLetter(byte) || isAsciiDigit(byte) || byte == 0x2B || byte == 0x2D || byte == 0x2E
}

/* RFC 3986 §2.3: ALPHA / DIGIT / "-" / "." / "_" / "~". */
func isUnreserved(byte: Byte): Bool {
    isAsciiLetter(byte) || isAsciiDigit(byte) || byte == 0x2D || byte == 0x2E || byte == 0x5F || byte == 0x7E
}

private func isSubDelimiter(byte: Byte): Bool {
    byte == 0x21 || byte == 0x24 || byte == 0x26 || byte == 0x27 || byte == 0x28 ||
        byte == 0x29 || byte == 0x2A || byte == 0x2B || byte == 0x2C || byte == 0x3B || byte == 0x3D
}

private func pathDelimiter(byte: Byte): Bool { byte == 0x2F || byte == 0x3A || byte == 0x40 }

private func queryDelimiter(byte: Byte): Bool { pathDelimiter(byte) || byte == 0x3F }

private func validateComponent(text: String, start: Int64, end: Int64, base: Int64,
    delimiter: (Byte) -> Bool, noColonInFirst!: Bool = false): Unit {
    var index = start
    var noColon = noColonInFirst
    while (index < end) {
        let byte = text[index]
        if (byte == 0x25) {
            if (end - index < 3) { fail("truncated percent escape", base + index) }
            if (asciiHexValue(text[index + 1]).isNone()) { fail("invalid percent escape", base + index + 1) }
            if (asciiHexValue(text[index + 2]).isNone()) { fail("invalid percent escape", base + index + 2) }
            index += 3
            continue
        }
        if (byte == 0x2F) { noColon = false }
        if (byte == 0x3A && noColon) { fail("colon in the first relative-path segment", base + index) }
        if (!isUnreserved(byte) && !isSubDelimiter(byte) && !delimiter(byte)) {
            fail("invalid URI component byte", base + index)
        }
        index++
    }
}

/**
 * 只校验路径和可选查询，不解析方案、授权部分或片段。开头的 `//` 仍属于路径。
 *
 * @param text 以首个问号分隔路径和查询的原文。
 * @throws UrlError 含非法字符、片段分隔符或无效百分号编码。
 */
public func validatePathAndQuery(text: String): Unit {
    var cut: Int64 = 0
    while (cut < text.size && text[cut] != 0x3F) { cut++ }
    validateComponent(text, 0, cut, 0, pathDelimiter)
    if (cut < text.size) { validateComponent(text, cut + 1, text.size, 0, queryDelimiter) }
}

func fail(message: String, position: Int64): Nothing {
    throw UrlError(message, position)
}

/**
 * 按通用 URI 引用语法解析绝对或相对引用，不执行规范化，不执行 DNS 查询。
 *
 * @param text 保留百分号编码的引用原文，允许空串。
 * @return 可按原拼写重新渲染的各组成部分。
 * @throws UrlError 语法、百分号编码、IP 字面量不合法，或非空端口不是 0 至 65535 的十进制数。
 */
public func parse(text: String): Url {
    var offset: Int64 = 0
    let size = text.size

    /* Scheme: `ALPHA *( ALPHA / DIGIT / "+" / "-" / "." ) ":"` */
    var scheme: Option<String> = None
    if (size > 0 && isAsciiLetter(text[0])) {
        var probe: Int64 = 1
        while (probe < size && isSchemeChar(text[probe])) { probe++ }
        if (probe < size && text[probe] == 0x3A) {
            scheme = Some(text[0..probe])
            offset = probe + 1
        }
    }

    /* Fragment is stripped first: it may contain any of the earlier delimiters. */
    var fragment: Option<String> = None
    var end = size
    var fragmentStart = size
    var scan: Int64 = offset
    while (scan < size) {
        if (text[scan] == 0x23) {
            fragmentStart = scan + 1
            fragment = Some(text[scan + 1..size])
            end = scan
            break
        }
        scan++
    }

    /* Query: everything after the first '?' in the remaining span. */
    var query: Option<String> = None
    let queryEnd = end
    var queryStart = end
    scan = offset
    while (scan < end) {
        if (text[scan] == 0x3F) {
            queryStart = scan + 1
            query = Some(text[scan + 1..end])
            end = scan
            break
        }
        scan++
    }

    /* Authority: only after `//`. */
    var authority = false
    var userInfo: Option<String> = None
    var host: Option<String> = None
    var port: Option<Int64> = None
    var writtenPort: Option<String> = None
    var pathStart = offset
    if (offset + 1 < end && text[offset] == 0x2F && text[offset + 1] == 0x2F) {
        var authorityEnd = offset + 2
        while (authorityEnd < end) {
            let byte = text[authorityEnd]
            if (byte == 0x2F) { break }
            authorityEnd++
        }
        authority = true
        let written = text[offset + 2..authorityEnd]
        (userInfo, host, port, writtenPort) = authorityOf(written, offset + 2)
        pathStart = authorityEnd
    }
    validateComponent(text, pathStart, end, 0, pathDelimiter,
        noColonInFirst: scheme.isNone() && !authority && pathStart < end && text[pathStart] != 0x2F)
    if (query.isSome()) { validateComponent(text, queryStart, queryEnd, 0, queryDelimiter) }
    if (fragment.isSome()) { validateComponent(text, fragmentStart, size, 0, queryDelimiter) }
    Url(scheme, userInfo, host, port, writtenPort, authority, text[pathStart..end], query, fragment)
}

/*
 * Splits `[userinfo@]host[:port]`. A bracketed IPv6 literal keeps its
 * brackets so the value round-trips, and the port is taken from after `]`.
 */
func authorityOf(authority: String, base: Int64): (Option<String>, Option<String>, Option<Int64>, Option<String>) {
    var userInfo: Option<String> = None
    var rest = authority
    var restBase = base
    var at: Int64 = -1
    for (i in 0..authority.size) {
        if (authority[i] == 0x40) { at = i; break }
    }
    if (at >= 0) {
        validateComponent(authority, 0, at, base, { byte: Byte => byte == 0x3A })
        userInfo = Some(authority[0..at])
        rest = authority[at + 1..authority.size]
        restBase = base + at + 1
    }
    var hostText = rest
    var portStart: Int64 = -1
    if (rest.size > 0 && rest[0] == 0x5B) {
        /* IPv6 literal: the close bracket is mandatory. */
        var close: Int64 = -1
        for (i in 0..rest.size) {
            if (rest[i] == 0x5D) { close = i; break }
        }
        if (close < 0) { fail("unterminated IPv6 literal", restBase) }
        validateIpLiteral(rest, close, restBase)
        hostText = rest[0..close + 1]
        if (close + 1 < rest.size) {
            if (rest[close + 1] != 0x3A) { fail("characters after an IPv6 literal", restBase + close + 1) }
            portStart = close + 2
        }
    } else {
        var colon: Int64 = -1
        for (i in 0..rest.size) {
            if (rest[i] == 0x3A) { colon = i; break }
        }
        if (colon >= 0) {
            hostText = rest[0..colon]
            portStart = colon + 1
        }
        validateComponent(rest, 0, hostText.size, restBase, { _: Byte => false })
    }
    let host = if (hostText.size == 0) { Option<String>.None } else { Some(hostText) }
    if (portStart < 0) { return (userInfo, host, None, None) }
    let spelled = rest[portStart..rest.size]
    (userInfo, host, portOf(spelled, restBase + portStart), Some(spelled))
}

private func validateIpLiteral(text: String, close: Int64, base: Int64): Unit {
    if (close == 1) { fail("empty IP literal", base + 1) }
    if (text[1] == 0x76 || text[1] == 0x56) {
        var dot: Int64 = 2
        while (dot < close && asciiHexValue(text[dot]).isSome()) { dot++ }
        if (dot == 2 || dot == close || text[dot] != 0x2E || dot + 1 == close) {
            fail("invalid IPvFuture literal", base + dot)
        }
        for (index in dot + 1..close) {
            let byte = text[index]
            if (!isUnreserved(byte) && !isSubDelimiter(byte) && byte != 0x3A) {
                fail("invalid IPvFuture literal", base + index)
            }
        }
        return
    }
    for (index in 1..close) {
        let byte = text[index]
        if (asciiHexValue(byte).isNone() && byte != 0x3A && byte != 0x2E) { fail("invalid IPv6 literal", base + index) }
    }
    if (let Some(address) <- IPAddress.tryParse(text[1..close])) {
        if (address is IPv6Address) { return }
    }
    fail("invalid IPv6 literal", base + 1)
}

/* Ports are decimal only. The numeric model treats an empty port as absent,
 * while the written form retains the colon and any leading zeroes. */
func portOf(text: String, base: Int64): Option<Int64> {
    if (text.size == 0) { return None }
    let value = try {
        Int64(unsignedExact(text, 0, text.size, maximum: UInt64(Int64.Max)))
    } catch (error: ParseError) {
        match (error.problem) {
            case ParseProblem.Overflow => fail("port out of range", base + error.position)
            case _ => fail("a port must be decimal", base + error.position)
        }
    }
    if (value > 65535) { fail("port out of range", base) }
    Some(value)
}

/**
 * 按语法顺序重组引用，保留空授权部分、空查询、空片段及端口的原始拼写。
 *
 * @param url 要渲染的引用。
 * @return 不额外解码或规范化的引用文本。
 */
public func render(url: Url): String {
    let out = ArrayList<Byte>()
    if (let Some(value) <- url.scheme) {
        for (byte in value.toArray()) { out.add(byte) }
        out.add(0x3A)
    }
    if (url.hasAuthority) {
        out.add(0x2F)
        out.add(0x2F)
        if (let Some(value) <- url.userInfo) {
            for (byte in value.toArray()) { out.add(byte) }
            out.add(0x40)
        }
        if (let Some(value) <- url.host) { for (byte in value.toArray()) { out.add(byte) } }
        if (let Some(value) <- url.writtenPort) {
            out.add(0x3A)
            for (byte in value.toArray()) { out.add(byte) }
        }
    }
    for (byte in url.path.toArray()) { out.add(byte) }
    if (let Some(value) <- url.query) {
        out.add(0x3F)
        for (byte in value.toArray()) { out.add(byte) }
    }
    if (let Some(value) <- url.fragment) {
        out.add(0x23)
        for (byte in value.toArray()) { out.add(byte) }
    }
    String.fromUtf8(out.toArray())
}

/**
 * 按 RFC 3986 第 5.2 节严格解析引用。合并路径时消除字面点段，不改写百分号编码；自带方案时不继承基地址的授权部分。
 *
 * @param base 必须带方案的基地址。
 * @param reference 相对引用或已有方案的引用。
 * @return 解析得到的带方案引用。
 * @throws IllegalArgumentException 基地址没有方案。
 */
public func resolve(base: Url, reference: Url): Url {
    if (base.scheme.isNone()) {
        throw IllegalArgumentException("resolve requires a base reference with a scheme")
    }
    var userInfo = reference.userInfo
    var host = reference.host
    var port = reference.port
    var writtenPort = reference.writtenPort
    var authority = reference.hasAuthority
    var path = reference.path
    var query = reference.query
    if (reference.scheme.isSome()) {
        path = removeDotSegments(reference.path)
    } else if (reference.hasAuthority) {
        path = removeDotSegments(reference.path)
    } else {
        userInfo = base.userInfo
        host = base.host
        port = base.port
        writtenPort = base.writtenPort
        authority = base.hasAuthority
        if (reference.path.size == 0) {
            path = base.path
            if (reference.query.isNone()) { query = base.query }
        } else {
            path = if (reference.path[0] == 0x2F) {
                removeDotSegments(reference.path)
            } else {
                removeDotSegments(mergePaths(base, reference.path))
            }
        }
    }
    let scheme = if (reference.scheme.isSome()) { reference.scheme } else { base.scheme }
    Url(scheme, userInfo, host, port, writtenPort, authority, pathWithoutAuthority(path, authority),
        query, reference.fragment)
}

/*
 * RFC 3986 §3.3: a path with no authority may not begin with "//", because
 * `render` would emit `scheme://…` and the next `parse` would read that as an
 * authority. Dot-segment removal can produce exactly that shape
 * (`/a/..//x` → `//x`), so the leading empty segment is spelled `/.` — which
 * `removeDotSegments` maps back to the same segments, keeping the transform
 * idempotent and the component list unchanged.
 */
func pathWithoutAuthority(path: String, authority: Bool): String {
    if (authority || path.size < 2 || path[0] != 0x2F || path[1] != 0x2F) { return path }
    "/." + path
}

/*
 * RFC 3986 §5.2.3. A base with an authority and an empty path contributes
 * "/", which is why the empty authority has to be remembered separately.
 */
func mergePaths(base: Url, referencePath: String): String {
    if (base.hasAuthority && base.path.size == 0) { return "/" + referencePath }
    var cut: Int64 = -1
    for (index in 0..base.path.size) {
        if (base.path[index] == 0x2F) { cut = index }
    }
    if (cut < 0) { return referencePath }
    base.path[0..cut + 1] + referencePath
}

/*
 * RFC 3986 §5.2.4. The input is consumed left to right; the output grows one
 * complete segment at a time, so removing the last segment is one list pop.
 * Dot characters that arrived as `%2E` are not dots here: this algorithm runs
 * on the spelling, and normalization is what decodes before the second pass.
 */
func removeDotSegments(path: String): String {
    if (!hasDotSegment(path)) { return path }
    let segments = ArrayList<String>()
    let size = path.size
    var index: Int64 = 0
    while (index < size) {
        if (size - index >= 3 && path[index] == 0x2E && path[index + 1] == 0x2E && path[index + 2] == 0x2F) {
            index += 3
        } else if (size - index >= 2 && path[index] == 0x2E && path[index + 1] == 0x2F) {
            index += 2
        } else if (size - index >= 3 && path[index] == 0x2F && path[index + 1] == 0x2E &&
            path[index + 2] == 0x2F) {
            /* "/./" becomes "/": skip the dot and keep the following slash. */
            index += 2
        } else if (size - index == 2 && path[index] == 0x2F && path[index + 1] == 0x2E) {
            segments.add("/")
            index = size
        } else if (size - index >= 4 && path[index] == 0x2F && path[index + 1] == 0x2E &&
            path[index + 2] == 0x2E && path[index + 3] == 0x2F) {
            if (segments.size > 0) { segments.remove(at: segments.size - 1) }
            /* "/../" becomes "/": the slash inside the prefix is the replacement. */
            index += 3
        } else if (size - index == 3 && path[index] == 0x2F && path[index + 1] == 0x2E &&
            path[index + 2] == 0x2E) {
            if (segments.size > 0) { segments.remove(at: segments.size - 1) }
            segments.add("/")
            index = size
        } else if ((size - index == 1 && path[index] == 0x2E) ||
            (size - index == 2 && path[index] == 0x2E && path[index + 1] == 0x2E)) {
            index = size
        } else {
            var end = index
            if (path[index] == 0x2F) { end++ }
            while (end < size && path[end] != 0x2F) { end++ }
            segments.add(path[index..end])
            index = end
        }
    }
    let builder = StringBuilder()
    for (segment in segments) { builder.append(segment) }
    builder.toString()
}

/*
 * True when the path contains a segment `.` or `..`, which is the only input
 * for which RFC 3986 §5.2.4 changes anything. "." and ".." count as segments
 * only when the whole segment is exactly dots; `g.` and `..g` are ordinary.
 */
func hasDotSegment(path: String): Bool {
    let size = path.size
    var index: Int64 = 0
    while (index < size) {
        while (index < size && path[index] == 0x2F) { index++ }
        let start = index
        while (index < size && path[index] != 0x2F) { index++ }
        let length = index - start
        if (length == 1 && path[start] == 0x2E) { return true }
        if (length == 2 && path[start] == 0x2E && path[start + 1] == 0x2E) { return true }
    }
    false
}

/**
 * 按通用语法规范化方案和注册名大小写、百分号编码及非保留字符。带方案、授权部分或根路径时消除点段，普通相对路径保留点段供合并时处理。
 *
 * @param url 待规范化的引用。
 * @return 规范化的引用，保留端口拼写、空路径和保留字符的百分号编码。
 */
public func normalize(url: Url): Url {
    let scheme = match (url.scheme) {
        case Some(value) => Some(asciiLower(value))
        case None => Option<String>.None
    }
    let userInfo = normalizePart(url.userInfo)
    let host = match (url.host) {
        case Some(value) =>
            let normalized = normalizePercent(value)
            /* Do not case-fold the contents of bracketed IP literals. */
            Some(if (normalized.startsWith("[")) { normalized } else { lowerHost(normalized) })
        case None => Option<String>.None
    }
    let path = normalizePercent(url.path)
    let rooted = url.isAbsolute || url.hasAuthority || (path.size > 0 && path[0] == 0x2F)
    Url(scheme, userInfo, host, url.port, url.writtenPort, url.hasAuthority,
        pathWithoutAuthority(if (rooted) { removeDotSegments(path) } else { path }, url.hasAuthority),
        normalizePart(url.query), normalizePart(url.fragment))
}

func normalizePart(value: Option<String>): Option<String> {
    if (let Some(text) <- value) { return Some(normalizePercent(text)) }
    Option<String>.None
}

/*
 * RFC 3986 §6.2.2.1–2 for one component: the two hex digits become uppercase
 * and escapes for unreserved characters are decoded. Escapes for reserved
 * characters are never decoded, so `%2F` cannot turn into a path delimiter.
 *
 * A component that is already canonical is returned as the same `String`; the
 * common case allocates nothing beyond the scan.
 */
func normalizePercent(text: String): String {
    if (!percentNeedsRewrite(text)) { return text }
    let out = ArrayList<Byte>()
    let size = text.size
    var index: Int64 = 0
    while (index < size) {
        let byte = text[index]
        if (byte == 0x25 && index + 2 < size) {
            let high = asciiHexValue(text[index + 1]) ?? -1
            let low = asciiHexValue(text[index + 2]) ?? -1
            if (high >= 0 && low >= 0) {
                let decoded = UInt8((high << 4) | low)
                if (isUnreserved(decoded)) {
                    out.add(decoded)
                } else {
                    out.add(0x25)
                    out.add(asciiUpper(text[index + 1]))
                    out.add(asciiUpper(text[index + 2]))
                }
                index += 3
                continue
            }
        }
        out.add(byte)
        index++
    }
    String.fromUtf8(out.toArray())
}

/* True when `normalizePercent` would change at least one byte. */
func percentNeedsRewrite(text: String): Bool {
    let size = text.size
    var index: Int64 = 0
    while (index < size) {
        if (text[index] != 0x25) {
            index++
            continue
        }
        if (index + 2 >= size) { return false }
        let high = asciiHexValue(text[index + 1]) ?? -1
        let low = asciiHexValue(text[index + 2]) ?? -1
        if (high < 0 || low < 0) {
            index++
            continue
        }
        /* An unreserved escape is decoded; any lowercase hex digit is folded. */
        if (isUnreserved(UInt8((high << 4) | low)) ||
            text[index + 1] >= 0x61 && text[index + 1] <= 0x66 ||
            text[index + 2] >= 0x61 && text[index + 2] <= 0x66) {
            return true
        }
        index += 3
    }
    false
}

/* Lowercase a registered name but keep the hex digits of percent escapes. */
func lowerHost(text: String): String {
    var index: Int64 = 0
    while (index < text.size) {
        let byte = text[index]
        if (byte == 0x25) { index += 3; continue }
        if (byte >= 0x41 && byte <= 0x5A) { break }
        index++
    }
    if (index == text.size) { return text }
    let out = ArrayList<Byte>()
    let size = text.size
    index = 0
    while (index < size) {
        let byte = text[index]
        if (byte == 0x25 && index + 2 < size && asciiHexValue(text[index + 1]).isSome() &&
            asciiHexValue(text[index + 2]).isSome()) {
            out.add(byte)
            out.add(text[index + 1])
            out.add(text[index + 2])
            index += 3
            continue
        }
        out.add(asciiLower(byte))
        index++
    }
    String.fromUtf8(out.toArray())
}
