/*
 * HTTP cookie metadata and a bounded client cookie jar.
 *
 * Adapted from Wirestack `src/http/cookie.cj` at commit
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; see
 * THIRD_PARTY_NOTICES.md and docs/oros/wirestack-http1.md).
 *
 * Changed for Oros:
 *   - the package is `oros.http` and the origin arrives as the existing
 *     `HttpOrigin` (scheme, host, effective port and origin-form target), so no
 *     second URL type is introduced;
 *   - Wirestack passed an `OperationContext` to every entry point but never
 *     read it here: storing and selecting cookies performs no I/O. The
 *     parameter is gone rather than carried as a placeholder;
 *   - the Public Suffix List lives in its own MPL-2.0 file pair
 *     (`public_suffix.cj` / `public_suffix_data.cj`) and is called through the
 *     same package instead of a sibling internal package.
 *
 * Unchanged: name/value/domain/path/attribute bounds, the secure-overlay
 * asymmetry in both directions, deterministic cookie ordering (longest path,
 * then oldest identity), the `Set-Cookie` parser surface, and the header
 * builder's byte budget. This type performs no browser SameSite policy and
 * sends nothing by itself: an application asks for the `Cookie` value.
 */

package oros.http

import std.collection.ArrayList
import oros.text.{asciiLower, isAsciiAlphanumeric, isAsciiDigit}
import oros.text.parse.{ParseError, integer, unsignedExact}
import oros.time.{SystemClock, UtcClock}
import std.sync.Mutex
import std.time.DateTime

private const COOKIE_NAME_BYTES: Int64 = 256
private const COOKIE_VALUE_BYTES: Int64 = 4096
private const COOKIE_DOMAIN_BYTES: Int64 = 253
private const COOKIE_PATH_BYTES: Int64 = 1024
private const SET_COOKIE_BYTES: Int64 = 8192
private const SET_COOKIE_FIELDS: Int64 = 64

/**
 * 不可变的 HTTP Cookie 值和属性，不自行发送或执行浏览器 SameSite 策略。
 */
public class Cookie {
    /**
     * 记录HTTP 令牌形式的 Cookie 名称。
     * @return HTTP 令牌形式的 Cookie 名称。
     */
    public let cookieName: String
    /**
     * 记录未加引号和转义的 Cookie 值。
     * @return 未加引号和转义的 Cookie 值。
     */
    public let cookieValue: String
    /**
     * 记录可选的绝对过期时刻。
     * @return 可选的绝对过期时刻。
     */
    public let expires: ?DateTime
    /**
     * 记录相对寿命秒数，在容器中优先于 Expires。
     * @return 相对寿命秒数，在容器中优先于 Expires。
     */
    public let maxAge: ?Int64
    /**
     * 记录规范化的 Domain，空串表示仅适用于来源主机。
     * @return 规范化的 Domain，空串表示仅适用于来源主机。
     */
    public let domain: String
    /**
     * 记录Path 属性，空串表示由容器按请求目标推导默认路径。
     * @return Path 属性，空串表示由容器按请求目标推导默认路径。
     */
    public let path: String
    /**
     * 记录是否仅允许通过 HTTPS 发送。
     * @return 是否仅允许通过 HTTPS 发送。
     */
    public let secure: Bool
    /**
     * 记录是否保留 HttpOnly 属性；本客户端没有脚本接口，该属性只参与序列化，不改变发送选择。
     * @return 是否保留 HttpOnly 属性；本客户端没有脚本接口，该属性只参与序列化，不改变发送选择。
     */
    public let httpOnly: Bool

    /**
     * 校验属性并规范化域名，去掉开头的点。
     * @param name 1 至 256 字节的 HTTP 令牌。
     * @param value 最多 4096 字节的 cookie-octet，不加引号或转义。
     * @param expires 绝对过期时间，默认无。
     * @param maxAge 相对秒数，默认无，非正值用于删除。
     * @param domain 默认空串，仅来源主机。
     * @param path 默认空串，非空时以斜杠起始且至多 1024 字节。
     * @param secure 默认不要求 HTTPS。
     * @param httpOnly 默认不设置 HttpOnly。
     * @throws IllegalArgumentException 名称、值、域、路径不合法或 UTC 过期年份不在 1601 至 9999。
     */
    public init(
        name: String,
        value: String,
        expires!: ?DateTime = None<DateTime>,
        maxAge!: ?Int64 = None<Int64>,
        domain!: String = "",
        path!: String = "",
        secure!: Bool = false,
        httpOnly!: Bool = false
    ) {
        requireCookieName(name)
        requireCookieValue(value)
        let normalizedDomain = normalizeCookieDomain(domain, allowEmpty: true)
        requireCookiePath(path, allowEmpty: true)
        if (let Some(at) <- expires) {
            let year = at.inUTC().year
            if (year < 1601 || year > 9999) {
                throw IllegalArgumentException("cookie expiry year must be in 1601..9999")
            }
        }
        cookieName = name
        cookieValue = value
        this.expires = expires
        this.maxAge = maxAge
        this.domain = normalizedDomain
        this.path = path
        this.secure = secure
        this.httpOnly = httpOnly
    }

    /**
     * 按属性序列化单条 Cookie。
     * @return 不含字段名的 Set-Cookie 字段值。
     */
    public func toSetCookieString(): String {
        var result = "${cookieName}=${cookieValue}"
        if (let Some(value) <- expires) { result += "; Expires=${formatCookieDate(value)}" }
        if (let Some(value) <- maxAge) { result += "; Max-Age=${value}" }
        if (!domain.isEmpty()) { result += "; Domain=${domain}" }
        if (!path.isEmpty()) { result += "; Path=${path}" }
        if (secure) { result += "; Secure" }
        if (httpOnly) { result += "; HttpOnly" }
        result
    }
}

/**
 * 线程安全的有界内存容器，始终应用内置公共后缀表。无网络、计时器或后台线程，调用方主动生成请求字段。
 */
public class CookieJar {
    /**
     * 记录最多保留的有效 Cookie 身份数。
     * @return 最多保留的有效 Cookie 身份数。
     */
    public let maximumCookies: Int64
    /**
     * 记录输出 Cookie 请求字段值的最大字节数。
     * @return 输出 Cookie 请求字段值的最大字节数。
     */
    public let maximumHeaderBytes: Int64

    private let suffixes: Array<String>
    private let clock: UtcClock
    private let mutex = Mutex()
    private var entries = ArrayList<StoredCookie>()
    private var nextSequence: Int64 = 1

    /**
     * 创建空容器，每次判定过期前在锁外读取一次借用时钟。
     * @param maximumCookies 有效身份数，1 至 4096，默认 256。
     * @param maximumHeaderBytes 请求字段值字节数，1 至 1048576，默认 8192。
     * @param rejectPublicSuffixes 最多 256 项额外精确拒绝域，默认空，不能替换内置规则。
     * @param clock 借用的 UTC 时钟，默认系统时钟。
     * @throws IllegalArgumentException 容量越界、额外名单过长或含无效 DNS 名称或 IP 地址。
     */
    public init(
        maximumCookies!: Int64 = 256,
        maximumHeaderBytes!: Int64 = 8192,
        rejectPublicSuffixes!: Array<String> = Array<String>(),
        clock!: UtcClock = SystemClock()
    ) {
        if (maximumCookies <= 0 || maximumCookies > 4096) {
            throw IllegalArgumentException("cookie jar count bound must be in 1..4096")
        }
        if (maximumHeaderBytes <= 0 || maximumHeaderBytes > 1048576) {
            throw IllegalArgumentException("cookie header byte bound must be in 1..1048576")
        }
        if (rejectPublicSuffixes.size > 256) {
            throw IllegalArgumentException("cookie public-suffix blacklist has too many entries")
        }
        let normalized = ArrayList<String>()
        for (suffix in rejectPublicSuffixes) {
            let value = normalizeCookieDomain(suffix, allowEmpty: false)
            if (cookieIpHost(value)) {
                throw IllegalArgumentException("cookie public-suffix blacklist must contain DNS names")
            }
            if (!normalized.contains(value)) { normalized.add(value) }
        }
        this.maximumCookies = maximumCookies
        this.maximumHeaderBytes = maximumHeaderBytes
        suffixes = normalized.toArray()
        this.clock = clock
    }

    /**
     * 读取额外精确拒绝域的规范化独立副本，不含内置表。
     * @return 额外精确拒绝域的规范化独立副本，不含内置表。
     */
    public prop rejectPublicSuffixes: Array<String> {
        get() { suffixes.clone() }
    }

    /**
     * 按来源应用 Cookie，空域限于当前主机；满时淘汰最早可替换身份，明文来源不能挤出安全项。
     * @param cookie 已校验的 Cookie。
     * @param origin 收到响应的源站和路径。
     * @return 接受时为真，包括过期删除；策略拒绝时为假。
     */
    public func store(cookie: Cookie, origin: HttpOrigin): Bool {
        let prepared = prepareStoredCookie(cookie, origin)
        match (prepared) {
            case None => false
            case Some(candidate) => commitPrepared(candidate, origin)
        }
    }

    /**
     * 解析单个 Set-Cookie 值并应用来源限制，不接受外域、公共后缀、不安全覆盖或字段注入。
     * @param value 最多 8192 字节、64 个分号分段的字段值。
     * @param origin 收到该字段的源站。
     * @return 接受时为真，包括删除不存在的身份；语法或策略拒绝时为假。
     */
    public func acceptSetCookie(value: String, origin: HttpOrigin): Bool {
        if (!safeSetCookieInput(value)) { return false }
        let fields = value.split(";")
        if (fields.isEmpty() || fields.size > SET_COOKIE_FIELDS) { return false }
        let pair = fields[0].trimAscii()
        let separator = cookieFirstEquals(pair)
        if (separator <= 0) { return false }
        let pairBytes = pair.toArray()
        let name = cookieStringRange(pairBytes, 0, separator).trimAscii()
        let rawValue = cookieStringRange(pairBytes, separator + 1, pairBytes.size).trimAscii()
        let cookieValue = unwrapCookieValue(rawValue)
        if (cookieValue.isNone()) { return false }

        var domain = ""
        var path = ""
        var secure = false
        var httpOnly = false
        var expires = None<DateTime>
        var maxAge = None<Int64>
        for (index in 1..fields.size) {
            let field = fields[index].trimAscii()
            if (field.isEmpty()) { continue }
            let equals = cookieFirstEquals(field)
            let bytes = field.toArray()
            let attributeName = if (equals < 0) {
                asciiLower(field)
            } else {
                asciiLower(cookieStringRange(bytes, 0, equals).trimAscii())
            }
            let attributeValue = if (equals < 0) {
                ""
            } else {
                cookieStringRange(bytes, equals + 1, bytes.size).trimAscii()
            }
            if (attributeName == "secure") {
                secure = true
            } else if (attributeName == "httponly") {
                httpOnly = true
            } else if (attributeName == "domain" && equals >= 0) {
                if (attributeValue.isEmpty()) { return false }
                domain = try {
                    normalizeCookieDomain(attributeValue, allowEmpty: false)
                } catch (_: IllegalArgumentException) {
                    return false
                }
            } else if (attributeName == "path" && equals >= 0) {
                if (validCookiePath(attributeValue, allowEmpty: false)) { path = attributeValue }
            } else if (attributeName == "expires" && equals >= 0) {
                if (let Some(parsed) <- parseCookieDate(attributeValue)) { expires = Some(parsed) }
            } else if (attributeName == "max-age" && equals >= 0) {
                if (let Some(parsed) <- parseCookieMaxAge(attributeValue)) { maxAge = Some(parsed) }
            }
        }

        let parsed = try {
            Cookie(
                name,
                cookieValue.getOrThrow(),
                expires: expires,
                maxAge: maxAge,
                domain: domain,
                path: path,
                secure: secure,
                httpOnly: httpOnly
            )
        } catch (_: IllegalArgumentException) {
            return false
        }
        let prepared = prepareStoredCookie(parsed, origin)
        match (prepared) {
            case None => false
            case Some(candidate) => commitPrepared(candidate, origin)
        }
    }

    /**
     * 清除过期项，按路径从长到短、同长按创建先后选择。
     * @param origin 准备发送请求的源站和路径。
     * @return 匹配的有效 Cookie 数组，无匹配时为空。
     */
    public func cookiesFor(origin: HttpOrigin): Array<Cookie> {
        let now = clock.nowUTC()
        synchronized(mutex) {
            purgeExpired(now)
            let selected = select(origin)
            let result = ArrayList<Cookie>()
            for (entry in selected) { result.add(entry.cookie) }
            result.toArray()
        }
    }

    /**
     * 在字节上限内按发送顺序拼接完整名值对，遇到放不下的首项即停止。
     * @param origin 请求源站和路径。
     * @return 以分号和空格分隔的字段值，无可发送项时为空串。
     */
    public func headerFor(origin: HttpOrigin): String {
        let now = clock.nowUTC()
        synchronized(mutex) {
            purgeExpired(now)
            let selected = select(origin)
            var result = ""
            for (entry in selected) {
                let pairBytes = entry.cookie.cookieName.size + 1 + entry.cookie.cookieValue.size
                let separatorBytes = if (result.isEmpty()) { 0 } else { 2 }
                if (pairBytes + separatorBytes > maximumHeaderBytes - result.size) { break }
                if (!result.isEmpty()) { result += "; " }
                result += "${entry.cookie.cookieName}=${entry.cookie.cookieValue}"
            }
            result
        }
    }

    /**
     * 按名称、来源主机和精确路径删除一项。
     * @param name Cookie 名称。
     * @param origin 提供主机身份的源站。
     * @param path 要删除的路径，默认为根路径。
     * @return 存在并删除有效项时为真。
     * @throws IllegalArgumentException 名称或路径非法。
     */
    public func remove(name: String, origin: HttpOrigin, path!: String = "/"): Bool {
        requireCookieName(name)
        requireCookiePath(path, allowEmpty: false)
        let now = clock.nowUTC()
        synchronized(mutex) {
            purgeExpired(now)
            removeKey(name, cookieOriginHost(origin), path)
        }
    }

    /**
     * 删除有效域精确匹配的所有 Cookie，不扩展到子域。
     * @param domain 待规范化的非空域名。
     * @return 清除过期项后实际移除的数量。
     * @throws IllegalArgumentException 域名不合法。
     */
    public func removeCookies(domain: String): Int64 {
        let normalized = normalizeCookieDomain(domain, allowEmpty: false)
        let now = clock.nowUTC()
        synchronized(mutex) {
            purgeExpired(now)
            var removed: Int64 = 0
            var index: Int64 = entries.size - 1
            while (index >= 0) {
                if (entries[index].effectiveDomain == normalized) {
                    let _ = entries.remove(at: index)
                    removed++
                }
                index--
            }
            removed
        }
    }

    /**
     * 清空全部已存储 Cookie。
     */
    public func clear(): Unit {
        synchronized(mutex) { entries = ArrayList<StoredCookie>() }
    }

    /**
     * 清除过期项并按稳定创建顺序采样。
     * @return 包含所有有效项的新数组。
     */
    public func snapshot(): Array<Cookie> {
        let now = clock.nowUTC()
        synchronized(mutex) {
            purgeExpired(now)
            let result = ArrayList<Cookie>()
            for (entry in entries) { result.add(entry.cookie) }
            result.toArray()
        }
    }

    private func prepareStoredCookie(cookie: Cookie, origin: HttpOrigin): ?PreparedCookie {
        if (cookie.secure && !origin.isSecure) { return None<PreparedCookie> }
        let source = cookieOriginHost(origin)
        let hostOnly = cookie.domain.isEmpty()
        let effectiveDomain = if (hostOnly) { source } else { cookie.domain }
        if (!hostOnly) {
            if (cookieIpHost(source) || !cookieDomainMatches(effectiveDomain, source) ||
                cookieDomainCrossesPublicSuffix(effectiveDomain, source) ||
                rejectedSuffix(effectiveDomain)) {
                return None<PreparedCookie>
            }
        }
        let effectivePath = if (cookie.path.isEmpty()) {
            defaultCookiePath(origin.requestTarget)
        } else {
            cookie.path
        }
        let scoped = if (effectivePath == cookie.path) {
            cookie
        } else {
            Cookie(
                cookie.cookieName,
                cookie.cookieValue,
                expires: cookie.expires,
                maxAge: cookie.maxAge,
                domain: cookie.domain,
                path: effectivePath,
                secure: cookie.secure,
                httpOnly: cookie.httpOnly
            )
        }
        Some(PreparedCookie(scoped, effectiveDomain, hostOnly))
    }

    private func rejectedSuffix(domain: String): Bool {
        for (suffix in suffixes) {
            if (domain == suffix) { return true }
        }
        false
    }

    private func commitPrepared(candidate: PreparedCookie, origin: HttpOrigin): Bool {
        let now = clock.nowUTC()
        synchronized(mutex) {
            purgeExpired(now)
            if (!admittedPrepared(candidate, origin)) {
                false
            } else {
                storePrepared(candidate, now, origin.isSecure)
            }
        }
    }

    private func admittedPrepared(candidate: PreparedCookie, origin: HttpOrigin): Bool {
        if (origin.isSecure) { return true }
        /*
         * The storage rule is intentionally asymmetric: a cleartext origin may
         * not overlay an equal-or-deeper secure identity, while a secure origin
         * may replace a cleartext one.
         */
        for (existing in entries) {
            if (existing.cookie.secure &&
                existing.cookie.cookieName == candidate.cookie.cookieName &&
                (cookieDomainMatches(existing.effectiveDomain, candidate.effectiveDomain) ||
                    cookieDomainMatches(candidate.effectiveDomain, existing.effectiveDomain)) &&
                cookiePathMatches(existing.cookie.path, candidate.cookie.path)) {
                return false
            }
        }
        true
    }

    private func storePrepared(candidate: PreparedCookie, now: DateTime, secureOrigin: Bool): Bool {
        let expiry = cookieExpiry(candidate.cookie, now)
        let existing = findKey(candidate.cookie.cookieName, candidate.effectiveDomain, candidate.cookie.path)
        if (expiry.deleteNow) {
            if (existing >= 0) { let _ = entries.remove(at: existing) }
            return true
        }
        if (existing >= 0) {
            let sequence = entries[existing].sequence
            entries[existing] = StoredCookie(
                candidate.cookie,
                candidate.effectiveDomain,
                candidate.hostOnly,
                expiry.at,
                sequence
            )
            return true
        }
        if (entries.size >= maximumCookies) {
            var victim: Int64 = 0
            if (!secureOrigin) {
                /* A cleartext flood must not evict a secure identity it could not install. */
                while (victim < entries.size && entries[victim].cookie.secure) { victim++ }
                if (victim == entries.size) { return false }
            }
            let _ = entries.remove(at: victim)
        }
        entries.add(StoredCookie(
            candidate.cookie,
            candidate.effectiveDomain,
            candidate.hostOnly,
            expiry.at,
            nextSequence
        ))
        nextSequence++
        true
    }

    private func select(origin: HttpOrigin): ArrayList<StoredCookie> {
        let selected = ArrayList<StoredCookie>()
        let host = cookieOriginHost(origin)
        let path = cookieRequestPath(origin.requestTarget)
        let secureRequest = origin.isSecure
        for (entry in entries) {
            if (entry.cookie.secure && !secureRequest) { continue }
            if (entry.hostOnly) {
                if (host != entry.effectiveDomain) { continue }
            } else if (!cookieDomainMatches(entry.effectiveDomain, host)) {
                continue
            }
            if (!cookiePathMatches(entry.cookie.path, path)) { continue }
            var at: Int64 = selected.size
            for (index in 0..selected.size) {
                let current = selected[index]
                if (entry.cookie.path.size > current.cookie.path.size ||
                    (entry.cookie.path.size == current.cookie.path.size &&
                        entry.sequence < current.sequence)) {
                    at = index
                    break
                }
            }
            selected.add(entry, at: at)
        }
        selected
    }

    private func purgeExpired(now: DateTime): Unit {
        var index = entries.size - 1
        while (index >= 0) {
            if (let Some(expiry) <- entries[index].expiresAt) {
                if (expiry <= now) { let _ = entries.remove(at: index) }
            }
            index--
        }
    }

    private func findKey(name: String, domain: String, path: String): Int64 {
        for (index in 0..entries.size) {
            let entry = entries[index]
            if (entry.cookie.cookieName == name && entry.effectiveDomain == domain &&
                entry.cookie.path == path) {
                return index
            }
        }
        -1
    }

    private func removeKey(name: String, domain: String, path: String): Bool {
        let index = findKey(name, domain, path)
        if (index < 0) { return false }
        let _ = entries.remove(at: index)
        true
    }
}

private class PreparedCookie {
    let cookie: Cookie
    let effectiveDomain: String
    let hostOnly: Bool

    init(cookie: Cookie, effectiveDomain: String, hostOnly: Bool) {
        this.cookie = cookie
        this.effectiveDomain = effectiveDomain
        this.hostOnly = hostOnly
    }
}

private class StoredCookie {
    let cookie: Cookie
    let effectiveDomain: String
    let hostOnly: Bool
    let expiresAt: ?DateTime
    let sequence: Int64

    init(cookie: Cookie, effectiveDomain: String, hostOnly: Bool, expiresAt: ?DateTime, sequence: Int64) {
        this.cookie = cookie
        this.effectiveDomain = effectiveDomain
        this.hostOnly = hostOnly
        this.expiresAt = expiresAt
        this.sequence = sequence
    }
}

private class CookieExpiry {
    let at: ?DateTime
    let deleteNow: Bool

    init(at: ?DateTime, deleteNow: Bool) {
        this.at = at
        this.deleteNow = deleteNow
    }
}

private class ParsedCookieTime {
    let hour: Int64
    let minute: Int64
    let second: Int64

    init(hour: Int64, minute: Int64, second: Int64) {
        this.hour = hour
        this.minute = minute
        this.second = second
    }
}

/* The origin host in the spelling cookie policy compares against. */
private func cookieOriginHost(origin: HttpOrigin): String {
    asciiLower(origin.endpointHost)
}

private func cookieExpiry(cookie: Cookie, now: DateTime): CookieExpiry {
    match (cookie.maxAge) {
        case Some(seconds) =>
            if (seconds <= 0) { return CookieExpiry(None<DateTime>, true) }
            let at = try {
                now.addSeconds(seconds)
            } catch (_: Exception) {
                DateTime.ofUTC(year: 9999, month: 12, dayOfMonth: 31, hour: 23, minute: 59, second: 59)
            }
            CookieExpiry(Some(at), false)
        case None => match (cookie.expires) {
            case Some(at) => CookieExpiry(Some(at), at <= now)
            case None => CookieExpiry(None<DateTime>, false)
        }
    }
}

private func safeSetCookieInput(value: String): Bool {
    if (value.isEmpty() || value.size > SET_COOKIE_BYTES) { return false }
    for (byte in value.toArray()) {
        if (byte < 32u8 || byte >= 127u8) { return false }
    }
    true
}

private func requireCookieName(value: String): Unit {
    if (value.isEmpty() || value.size > COOKIE_NAME_BYTES) {
        throw IllegalArgumentException("cookie name length is invalid")
    }
    for (byte in value.toArray()) {
        if (byte <= 32u8 || byte >= 127u8 || byte == b'(' || byte == b')' || byte == b'<' ||
            byte == b'>' || byte == b'@' || byte == b',' || byte == b';' || byte == b':' ||
            byte == b'\\' || byte == b'"' || byte == b'/' || byte == b'[' || byte == b']' ||
            byte == b'?' || byte == b'=' || byte == b'{' || byte == b'}') {
            throw IllegalArgumentException("cookie name is not an HTTP token")
        }
    }
}

private func requireCookieValue(value: String): Unit {
    if (value.size > COOKIE_VALUE_BYTES) {
        throw IllegalArgumentException("cookie value exceeds its byte bound")
    }
    for (byte in value.toArray()) {
        if (!cookieOctet(byte)) { throw IllegalArgumentException("cookie value contains an invalid byte") }
    }
}

private func cookieOctet(value: Byte): Bool {
    value == 0x21u8 || (value >= 0x23u8 && value <= 0x2Bu8) ||
        (value >= 0x2Du8 && value <= 0x3Au8) ||
        (value >= 0x3Cu8 && value <= 0x5Bu8) ||
        (value >= 0x5Du8 && value <= 0x7Eu8)
}

private func unwrapCookieValue(value: String): ?String {
    if (value.size >= 2 && value.startsWith("\"") && value.endsWith("\"")) {
        let bytes = value.toArray()
        let inner = cookieStringRange(bytes, 1, bytes.size - 1)
        try {
            requireCookieValue(inner)
            Some(inner)
        } catch (_: IllegalArgumentException) {
            None<String>
        }
    } else {
        try {
            requireCookieValue(value)
            Some(value)
        } catch (_: IllegalArgumentException) {
            None<String>
        }
    }
}

private func normalizeCookieDomain(value: String, allowEmpty!: Bool): String {
    if (value.isEmpty()) {
        if (allowEmpty) { return "" }
        throw IllegalArgumentException("cookie domain must not be empty")
    }
    if (value.size > COOKIE_DOMAIN_BYTES + 1) {
        throw IllegalArgumentException("cookie domain exceeds its byte bound")
    }
    var normalized = asciiLower(value)
    if (normalized.startsWith(".")) {
        let bytes = normalized.toArray()
        normalized = cookieStringRange(bytes, 1, bytes.size)
    }
    if (normalized.isEmpty() || normalized.size > COOKIE_DOMAIN_BYTES || normalized.endsWith(".")) {
        throw IllegalArgumentException("cookie domain is invalid")
    }
    let labels = normalized.split(".")
    for (label in labels) {
        if (label.isEmpty() || label.size > 63 || !isAsciiAlphanumeric(label[0]) ||
            !isAsciiAlphanumeric(label[label.size - 1])) {
            throw IllegalArgumentException("cookie domain contains an invalid DNS label")
        }
        for (i in 0..label.size) {
            if (!isAsciiAlphanumeric(label[i]) && label[i] != b'-') {
                throw IllegalArgumentException("cookie domain must be an ASCII DNS name")
            }
        }
    }
    normalized
}

private func requireCookiePath(value: String, allowEmpty!: Bool): Unit {
    if (!validCookiePath(value, allowEmpty: allowEmpty)) {
        throw IllegalArgumentException("cookie path is invalid")
    }
}

private func validCookiePath(value: String, allowEmpty!: Bool): Bool {
    if (value.isEmpty()) { return allowEmpty }
    if (value.size > COOKIE_PATH_BYTES || !value.startsWith("/")) { return false }
    for (byte in value.toArray()) {
        if (byte < 0x21u8 || byte >= 0x7Fu8 || byte == b';') { return false }
    }
    true
}

private func cookieIpHost(value: String): Bool {
    if (value.contains(":")) { return true }
    var numeric = true
    for (byte in value.toArray()) {
        if ((byte < b'0' || byte > b'9') && byte != b'.') { numeric = false }
    }
    numeric
}

private func cookieDomainMatches(domain: String, host: String): Bool {
    host == domain || host.endsWith(".${domain}")
}

private func cookieRequestPath(target: String): String {
    let bytes = target.toArray()
    for (index in 0..bytes.size) {
        if (bytes[index] == b'?') { return cookieStringRange(bytes, 0, index) }
    }
    target
}

private func defaultCookiePath(target: String): String {
    let path = cookieRequestPath(target)
    if (path.isEmpty() || !path.startsWith("/")) { return "/" }
    let bytes = path.toArray()
    var lastSlash: Int64 = 0
    for (index in 1..bytes.size) {
        if (bytes[index] == b'/') { lastSlash = index }
    }
    if (lastSlash == 0) { "/" } else { cookieStringRange(bytes, 0, lastSlash) }
}

private func cookiePathMatches(cookiePath: String, requestPath: String): Bool {
    if (cookiePath == requestPath) { return true }
    if (!requestPath.startsWith(cookiePath)) { return false }
    if (cookiePath.endsWith("/")) { return true }
    let bytes = requestPath.toArray()
    cookiePath.size < bytes.size && bytes[cookiePath.size] == b'/'
}

private func cookieFirstEquals(value: String): Int64 {
    let bytes = value.toArray()
    for (index in 0..bytes.size) {
        if (bytes[index] == b'=') { return index }
    }
    -1
}

private func cookieStringRange(bytes: Array<Byte>, start: Int64, end: Int64): String {
    let result = Array<Byte>(end - start, repeat: 0u8)
    for (index in start..end) { result[index - start] = bytes[index] }
    String.fromUtf8(result)
}

private func parseCookieMaxAge(value: String): ?Int64 {
    if (value.isEmpty() || value.size > 20 || value.startsWith("+")) { return None<Int64> }
    try {
        let parsed = integer(value)
        if (parsed.next == value.size) { Some(parsed.value) } else { None<Int64> }
    } catch (_: ParseError) {
        None<Int64>
    }
}

private func parseCookieDate(value: String): ?DateTime {
    if (value.isEmpty() || value.size > 128) { return None<DateTime> }
    let tokens = cookieDateTokens(value)
    if (tokens.isNone()) { return None<DateTime> }
    var day: Int64 = -1
    var month: Int64 = -1
    var year: Int64 = -1
    var clock = None<ParsedCookieTime>
    for (token in tokens.getOrThrow()) {
        if (clock.isNone() && token.contains(":")) {
            clock = parseCookieClock(token)
            continue
        }
        let parsedMonth = cookieMonth(token)
        if (month < 0 && parsedMonth > 0) {
            month = parsedMonth
            continue
        }
        if (!cookieDigits(token)) { continue }
        if (token.size <= 2 && day < 0) {
            day = Int64(unsignedExact(token, 0, token.size))
        } else if (token.size >= 2 && year < 0) {
            year = try { Int64(unsignedExact(token, 0, token.size, maximum: UInt64(Int64.Max))) }
                catch (_: ParseError) { return None<DateTime> }
        }
    }
    if (year >= 0 && year <= 69) { year += 2000 }
    else if (year >= 70 && year <= 99) { year += 1900 }
    if (day < 1 || day > 31 || month < 1 || year < 1601 || clock.isNone()) { return None<DateTime> }
    let time = clock.getOrThrow()
    try {
        Some(DateTime.ofUTC(
            year: year,
            month: month,
            dayOfMonth: day,
            hour: time.hour,
            minute: time.minute,
            second: time.second
        ))
    } catch (_: Exception) {
        None<DateTime>
    }
}

private func cookieDateTokens(value: String): ?Array<String> {
    let bytes = value.toArray()
    let tokens = ArrayList<String>()
    var start: Int64 = -1
    for (index in 0..bytes.size) {
        let byte = bytes[index]
        let tokenByte = isAsciiAlphanumeric(byte) || byte == b':'
        if (tokenByte) {
            if (start < 0) { start = index }
        } else if (start >= 0) {
            tokens.add(cookieStringRange(bytes, start, index))
            if (tokens.size > 16) { return None<Array<String>> }
            start = -1
        }
    }
    if (start >= 0) { tokens.add(cookieStringRange(bytes, start, bytes.size)) }
    if (tokens.size > 16) { None<Array<String>> } else { Some(tokens.toArray()) }
}

private func parseCookieClock(value: String): ?ParsedCookieTime {
    let fields = value.split(":")
    if (fields.size != 3 || !cookieDigits(fields[0]) || !cookieDigits(fields[1]) ||
        !cookieDigits(fields[2]) || fields[0].size < 1 || fields[0].size > 2 ||
        fields[1].size != 2 || fields[2].size != 2) {
        return None<ParsedCookieTime>
    }
    let hour = Int64(unsignedExact(fields[0], 0, fields[0].size))
    let minute = Int64(unsignedExact(fields[1], 0, 2))
    let second = Int64(unsignedExact(fields[2], 0, 2))
    if (hour > 23 || minute > 59 || second > 59) { return None<ParsedCookieTime> }
    Some(ParsedCookieTime(hour, minute, second))
}

private func cookieDigits(value: String): Bool {
    if (value.isEmpty()) { return false }
    for (i in 0..value.size) {
        if (!isAsciiDigit(value[i])) { return false }
    }
    true
}

private func cookieMonth(value: String): Int64 {
    let lower = asciiLower(value)
    if (lower.startsWith("jan")) { 1 }
    else if (lower.startsWith("feb")) { 2 }
    else if (lower.startsWith("mar")) { 3 }
    else if (lower.startsWith("apr")) { 4 }
    else if (lower.startsWith("may")) { 5 }
    else if (lower.startsWith("jun")) { 6 }
    else if (lower.startsWith("jul")) { 7 }
    else if (lower.startsWith("aug")) { 8 }
    else if (lower.startsWith("sep")) { 9 }
    else if (lower.startsWith("oct")) { 10 }
    else if (lower.startsWith("nov")) { 11 }
    else if (lower.startsWith("dec")) { 12 }
    else { -1 }
}

private func formatCookieDate(value: DateTime): String {
    let utc = value.inUTC()
    "${cookieWeekdayName(utc.dayOfWeek.toInteger())}, ${cookieTwoDigits(utc.dayOfMonth)} " +
        "${cookieMonthName(utc.month.toInteger())} ${cookieFourDigits(utc.year)} " +
        "${cookieTwoDigits(utc.hour)}:${cookieTwoDigits(utc.minute)}:${cookieTwoDigits(utc.second)} GMT"
}

private func cookieWeekdayName(value: Int64): String {
    match (value) {
        case 0 => "Sun"
        case 1 => "Mon"
        case 2 => "Tue"
        case 3 => "Wed"
        case 4 => "Thu"
        case 5 => "Fri"
        case _ => "Sat"
    }
}

private func cookieMonthName(value: Int64): String {
    match (value) {
        case 1 => "Jan"
        case 2 => "Feb"
        case 3 => "Mar"
        case 4 => "Apr"
        case 5 => "May"
        case 6 => "Jun"
        case 7 => "Jul"
        case 8 => "Aug"
        case 9 => "Sep"
        case 10 => "Oct"
        case 11 => "Nov"
        case _ => "Dec"
    }
}

private func cookieTwoDigits(value: Int64): String {
    if (value < 10) { "0${value}" } else { "${value}" }
}

private func cookieFourDigits(value: Int64): String {
    if (value < 10) { "000${value}" }
    else if (value < 100) { "00${value}" }
    else if (value < 1000) { "0${value}" }
    else { "${value}" }
}
