/*
 * HTTP/1.1 message connection assembly: origin routing, one message exchange
 * in each direction, and the reuse decision for the connection.
 *
 * This file is Oros-authored (no upstream source). It composes the pieces that
 * already exist in `oros.http` — the message model, the incremental head
 * parser, the framing decision and the chunked codec — plus the streaming
 * body reader. It owns no listening socket, no DNS policy and no TLS: the
 * accepted duplex and the dialed duplex both arrive through the narrow
 * assembly interfaces below, which is what keeps `oros.http` free of a second
 * TCP host and of any TLS import.
 *
 * Ownership is explicit. A client connection owns the duplex it was handed by
 * its assembly and terminates it once; a server connection borrows the duplex
 * the acceptor transferred unless the caller says otherwise, and never closes
 * what it does not own. A message body is streamed, never accumulated: request
 * payload is copied into one bounded scratch buffer per read only for chunked
 * framing, and response payload is delivered straight from the transport.
 *
 * Reuse is decided once per message and only after the framing was consumed
 * exactly. An aborted, truncated or invalid body leaves the connection
 * unusable, so it is never handed back for another message. Bytes that belong
 * to the next pipelined message are carried forward by this file, never lost.
 *
 * The caller's absolute deadline, cancellation and host scope cover the whole
 * exchange. Optional stage caps only shorten that budget at the wire boundary.
 */

package oros.http

import oros.text.asciiCaseEquals
import oros.bytes.{ByteBuffer, ByteView}
import oros.concurrent.CancellationToken
import oros.io.{ClockedIO, DirectBytesReader, DirectReader, DirectResource, DirectStream, DirectWriteShutdown,
    DirectWriter, IOErrorKind, IOException, IOOptions}
import oros.net.{NetworkBudget, NetworkConnectionPoolSnapshot, NetworkStage, NetworkTimeoutPolicy, Resolver}
import oros.time.Clock
import oros.url.{parse as parseUrl, validatePathAndQuery, Url, UrlError}
import std.collection.ArrayList
import std.core.Duration
import std.sync.{AtomicBool, Monitor}

/**
 * 客户端交换和所拥有的传输退役先后失败；与 IOException 分开捕获，两种错误均不授权重试。
 */
public class Http1ExchangeRetirementFailure <: Exception {
    /**
     * 记录引发交换失败的原始异常。
     * @return 引发交换失败的原始异常。
     */
    public let primary: Exception
    private let raiseRetirement: () -> Nothing

    internal init(primary: Exception, raiseRetirement: () -> Nothing) {
        super("HTTP/1 exchange failed with a duplex retirement diagnostic")
        this.primary = primary
        this.raiseRetirement = raiseRetirement
    }

    /**
     * 重抛退役阶段保存的诊断。
     * @return 不会正常返回。
     * @throws Exception 原始退役异常。
     */
    public func rethrowRetirement(): Nothing { raiseRetirement() }
}

/**
 * 单次 HTTP/1 请求失败的位置，本身不表示可以重放。
 */
public enum Http1RequestFailureStage { /** 建立或认证传输时失败。 */ | Assembly /** 发送请求头阶段失败。 */ | RequestHead /** 接收响应头阶段失败。 */ | ResponseHead }

/**
 * 一次请求的成功响应或异常结果。
 */
public enum Http1RequestAttempt {
    /**
     * 携带需要调用方释放的流式响应。
     */
    | Response(Http1Response)
    /**
     * 携带原始异常及可选阶段，阶段缺失时不能据此认定原借用已退役。
     */
    | Failed(Exception, ?Http1RequestFailureStage)
}

class Http1AttemptEvidence {
    private var failure: ?(Http1RequestFailureStage, Exception) = None
    private var assemblyRetired = false
    private var wireFailure: ?Exception = None
    private var exchangeRetired = false

    func confirmAssemblyRetirement(): Unit { assemblyRetired = true }

    func record(stage: Http1RequestFailureStage, primary: Exception): Unit { failure = Some((stage, primary)) }

    func recordWireFailure(primary: Exception): Unit { wireFailure = Some(primary) }
    func confirmExchangeRetirement(): Unit { exchangeRetired = true }

    func isRetiredWireFailure(primary: Exception): Bool {
        if (exchangeRetired && let Some(error) <- wireFailure) { return refEq(error, primary) }
        false
    }

    func stageFor(primary: Exception): ?Http1RequestFailureStage {
        let recorded = failure
        if (let Some((phase, error)) <- recorded && refEq(error, primary)) {
            if (let Http1RequestFailureStage.Assembly <- phase && !assemblyRetired) { return None }
            return Some(phase)
        }
        None
    }
}

/* ---- origin ---- */

/**
 * 区分明文与需要认证的 HTTP 路由。
 */
public enum HttpScheme {
    /**
     * 明文 HTTP，默认端口 80。
     */
    | Http
    /**
     * 要求安全装配的 HTTPS，默认端口 443。
     */
    | Https

    /**
     * 比较传输方案。
     * @param other 另一方案。
     * @return 两者均为明文或均为安全方案时为真。
     */
    public operator func ==(other: HttpScheme): Bool {
        match ((this, other)) {
            case (HttpScheme.Http, HttpScheme.Http) => true
            case (HttpScheme.Https, HttpScheme.Https) => true
            case _ => false
        }
    }
}

/**
 * 将请求 URL 拆分为源站身份和源站形式的请求目标。
 */
public class HttpOrigin {
    /**
     * 记录决定安全要求的 URL 方案。
     * @return 决定安全要求的 URL 方案。
     */
    public let scheme: HttpScheme
    /**
     * 记录保留原始拼写的主机，IPv6 字面量包含方括号。
     * @return 保留原始拼写的主机，IPv6 字面量包含方括号。
     */
    public let host: String
    /**
     * 记录有效端口号，包括省略端口时采用的默认值。
     * @return 有效端口号，包括省略端口时采用的默认值。
     */
    public let port: Int64
    /**
     * 记录URL 是否显式写出端口，即使它等于默认端口。
     * @return URL 是否显式写出端口，即使它等于默认端口。
     */
    public let explicitPort: Bool
    /**
     * 记录绝对路径及可选查询串，缺失路径使用斜杠。
     * @return 绝对路径及可选查询串，缺失路径使用斜杠。
     */
    public let requestTarget: String

    private init(scheme: HttpScheme, host: String, port: Int64, explicitPort: Bool, requestTarget: String) {
        this.scheme = scheme
        this.host = host
        this.port = port
        this.explicitPort = explicitPort
        this.requestTarget = requestTarget
    }

    /**
     * 解析并检查请求 URL，不解析 DNS。
     * @param text 含有效主机、不含用户信息和片段的绝对 HTTP 或 HTTPS URL。
     * @return 可用于路由和生成请求目标的源站。
     * @throws HttpAssemblyException 地址非法、方案不支持或端口不在 1 至 65535。
     */
    public static func parse(text: String): HttpOrigin {
        let url = parseOriginUrl(text)
        let scheme = match (url.scheme) {
            case Some(written) => httpScheme(written)
            case None => throw HttpAssemblyException(
                HttpAssemblyErrorCode.InvalidOrigin, "An HTTP request URL needs an explicit scheme")
        }
        fromParsed(text, url, scheme)
    }

    static func parseWebSocket(text: String): HttpOrigin {
        if (text.size == 0 || text.size > 8192) {
            throw HttpAssemblyException(HttpAssemblyErrorCode.InvalidOrigin, "A WebSocket URL must be 1..8192 bytes")
        }
        let url = parseOriginUrl(text)
        let scheme = match (url.scheme) {
            case Some(written) where asciiCaseEquals(written, "ws") => HttpScheme.Http
            case Some(written) where asciiCaseEquals(written, "wss") => HttpScheme.Https
            case _ => throw HttpAssemblyException(HttpAssemblyErrorCode.InvalidOrigin, "A WebSocket URL needs ws or wss")
        }
        fromParsed(text, url, scheme, maximumPortDigits: Some(5))
    }

    private static func fromParsed(text: String, url: Url, scheme: HttpScheme,
        maximumPortDigits!: ?Int64 = None): HttpOrigin {
        if (url.userInfo.isSome()) {
            throw HttpAssemblyException(HttpAssemblyErrorCode.InvalidOrigin, "HTTP request URL must not carry userinfo")
        }
        if (url.fragment.isSome()) {
            throw HttpAssemblyException(
                HttpAssemblyErrorCode.InvalidOrigin, "An HTTP request target never carries a fragment")
        }
        let host = match (url.host) {
            case Some(written) => written
            case None => throw HttpAssemblyException(HttpAssemblyErrorCode.InvalidOrigin, "An HTTP request URL needs a host")
        }
        validateOriginHost(host)
        // parseUrl preserves the written host; any port delimiter follows it.
        let hostEnd = url.scheme.getOrThrow().size + 3 + host.size
        if (hostEnd < text.size && text[hostEnd] == b':') {
            if (url.port.isNone()) {
                throw HttpAssemblyException(HttpAssemblyErrorCode.InvalidOrigin, "An HTTP origin port is empty")
            }
            if (let Some(maximum) <- maximumPortDigits && exceedsPortWidth(text, hostEnd + 1, maximum)) {
                throw HttpAssemblyException(HttpAssemblyErrorCode.InvalidOrigin, "A WebSocket port needs 1..5 digits")
            }
        }
        let port = match (url.port) {
            case Some(written) => if (written == 0) {
                throw HttpAssemblyException(HttpAssemblyErrorCode.InvalidOrigin, "An HTTP origin port must be 1..65535")
            } else {
                written
            }
            case None => defaultPortOf(scheme)
        }
        let path = if (url.path.size == 0) { "/" } else { url.path }
        let target = match (url.query) {
            case Some(query) => "${path}?${query}"
            case None => path
        }
        HttpOrigin(scheme, host, port, url.port.isSome(), target)
    }

    /**
     * 读取方案是否为必须安全装配的 HTTPS。
     * @return 方案是否为必须安全装配的 HTTPS。
     */
    public prop isSecure: Bool {
        get() {
            match (scheme) {
                case HttpScheme.Http => false
                case HttpScheme.Https => true
            }
        }
    }

    // Route authorization has already selected TLS; only TCP acquisition sees
    // this projection. Keep the original host and effective port.
    func rawTcpTarget(): HttpOrigin { HttpOrigin(HttpScheme.Http, host, port, true, "/") }

    /**
     * 按方案确定默认端口。
     * @return HTTP 为 80，HTTPS 为 443。
     */
    public func defaultPort(): Int64 { defaultPortOf(scheme) }

    /**
     * 读取用于地址解析的主机，IPv6 去掉方括号。
     * @return 用于地址解析的主机，IPv6 去掉方括号。
     */
    public prop endpointHost: String {
        get() {
            if (host.startsWith("[")) { return host[1..host.size - 1] }
            host
        }
    }

    /**
     * 读取用于 Host 的主机和非默认端口，省略默认端口。
     * @return 用于 Host 的主机和非默认端口，省略默认端口。
     */
    public prop authority: String {
        get() {
            if (port == defaultPort()) { return host }
            "${host}:${port}"
        }
    }

    /**
     * 比较方案、主机和有效端口，不比较请求目标。
     * @param other 另一源站。
     * @return 方案与端口相同且主机拼写按 ASCII 忽略大小写相等时为真。
     */
    public func sameOrigin(other: HttpOrigin): Bool {
        sameScheme(scheme, other.scheme) && asciiCaseEquals(host, other.host) && port == other.port
    }

    /**
     * 替换路径及查询，保留原源站身份。
     * @param target 源站形式的请求目标。
     * @return 使用新目标的独立源站对象。
     * @throws HttpAssemblyException 请求目标无效。
     */
    public func withTarget(target: String): HttpOrigin {
        validateHttpTarget(target)
        HttpOrigin(scheme, host, port, explicitPort, target)
    }

    // TCP dial parameters only. TLS identity remains the unchanged origin.
    func tcpEndpoint(): HttpOrigin { HttpOrigin(HttpScheme.Http, host, port, true, "/") }
}

private func httpScheme(written: String): HttpScheme {
    if (asciiCaseEquals(written, "http")) { return HttpScheme.Http }
    if (asciiCaseEquals(written, "https")) { return HttpScheme.Https }
    throw HttpAssemblyException(
        HttpAssemblyErrorCode.InvalidOrigin, "HTTP/1.1 core speaks only http and https: ${written}")
}

private func defaultPortOf(scheme: HttpScheme): Int64 {
    match (scheme) {
        case HttpScheme.Http => 80
        case HttpScheme.Https => 443
    }
}

private func sameScheme(left: HttpScheme, right: HttpScheme): Bool {
    match ((left, right)) {
        case (HttpScheme.Http, HttpScheme.Http) => true
        case (HttpScheme.Https, HttpScheme.Https) => true
        case _ => false
    }
}

/* A bracketed IPv6 literal or a DNS name; numeric hosts must be real addresses. */
private func validateOriginHost(host: String): Unit {
    try { validateHostTextOr(host, false) } catch (error: Http1ParseException) {
        throw HttpAssemblyException(HttpAssemblyErrorCode.InvalidOrigin, error.message)
    }
}


private func parseOriginUrl(text: String): Url {
    try { parseUrl(text) }
    catch (error: UrlError) { throw HttpAssemblyException(HttpAssemblyErrorCode.InvalidOrigin, error.message) }
}

private func exceedsPortWidth(text: String, firstDigit: Int64, maximum: Int64): Bool {
    if (maximum >= text.size - firstDigit) { return false }
    let next = text[firstDigit + maximum]
    b'0' <= next && next <= b'9'
}

/* HTTP selects origin-form. RFC 3986 component bytes belong to oros.url. */
private func validateHttpTarget(target: String): Unit {
    if (target.size == 0 || target[0] != 0x2F) {
        throw HttpAssemblyException(HttpAssemblyErrorCode.InvalidOrigin, "An HTTP request target must be an absolute path")
    }
    try { validatePathAndQuery(target) } catch (error: UrlError) {
        throw HttpAssemblyException(HttpAssemblyErrorCode.InvalidOrigin, error.message)
    }
}


/* ---- owned duplex and assembly ---- */

/**
 * 组合独立读写能力与负责最终关闭的资源句柄。
 */
public struct HttpDuplex {
    /**
     * 记录接收对端数据的读取端。
     * @return 接收对端数据的读取端。
     */
    public let reader: DirectReader
    /**
     * 记录向对端发送数据的写入端。
     * @return 向对端发送数据的写入端。
     */
    public let writer: DirectWriter
    /**
     * 记录负责终止整个传输的资源。
     * @return 负责终止整个传输的资源。
     */
    public let resource: DirectResource

    /**
     * 将三个能力组成同一传输，不主动读写。
     * @param reader 传输读取端。
     * @param writer 传输写入端。
     * @param resource 统一关闭及中止的资源句柄。
     */
    public init(reader: DirectReader, writer: DirectWriter, resource: DirectResource) {
        this.reader = reader
        this.writer = writer
        this.resource = resource
    }

    /**
     * 接管双向流；缺少任一方向时终止该流。
     * @param stream 已连接或接收的流。
     * @return 复用该流作为资源句柄的传输。
     * @throws HttpAssemblyException 缺少读取或写入能力。
     */
    public static func of(stream: DirectStream): HttpDuplex {
        let reader = if (let Some(value) <- stream.reader) {
            value
        } else {
            terminateUnused(stream)
            throw HttpAssemblyException(HttpAssemblyErrorCode.DuplexUnavailable, "HTTP/1 duplex has no read direction")
        }
        let writer = if (let Some(value) <- stream.writer) {
            value
        } else {
            terminateUnused(stream)
            throw HttpAssemblyException(HttpAssemblyErrorCode.DuplexUnavailable, "HTTP/1 duplex has no write direction")
        }
        HttpDuplex(reader, writer, stream)
    }

    /**
     * 读取读取端使用的时钟。
     * @return 读取端使用的时钟。
     */
    public prop clock: Clock {
        get() { reader.clock }
    }

    /**
     * 仅关闭本地写方向，保留读取端。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @throws HttpAssemblyException 写入端不支持半关闭。
     * @throws IllegalArgumentException 期限与时钟域不符。
     * @throws IOException 操作被停止、超时或传输失败。
     */
    public func shutdownWrite(options!: IOOptions = IOOptions()): Unit {
        if (let Some(half) <- (writer as DirectWriteShutdown)) {
            half.shutdownWrite(options: options)
            return
        }
        throw HttpAssemblyException(
            HttpAssemblyErrorCode.DuplexUnavailable, "This duplex writer cannot half-close")
    }
}

/**
 * 客户端传输装配接口；安全实现须在返回前完成证书和主机身份验证。
 */
public interface HttpConnectionAssembly <: ClockedIO {
    /**
     * 在调用方预算内建立到源站的传输。
     * @param origin 已校验的源站。
     * @param options 调用方传入的 I/O 预算。
     * @return 调用方负责关闭的双向传输。
     * @throws IOException 连接、认证或等待失败。
     */
    func assemble(origin: HttpOrigin, options!: IOOptions): HttpDuplex
}

/**
 * 在解析地址和连接前做出的路由判定。
 */
public enum HttpRouteSelection {
    /**
     * 选择明文路径，可能经正向代理。
     */
    | Cleartext
    /**
     * 选择经过认证的安全路径。
     */
    | Secure
    /**
     * 缺少所需安全装配，不允许退回明文。
     */
    | Refused

    /**
     * 比较路由选择。
     * @param other 另一选择。
     * @return 两者表示同一条路径类别时为真。
     */
    public operator func ==(other: HttpRouteSelection): Bool {
        match ((this, other)) {
            case (HttpRouteSelection.Cleartext, HttpRouteSelection.Cleartext) => true
            case (HttpRouteSelection.Secure, HttpRouteSelection.Secure) => true
            case (HttpRouteSelection.Refused, HttpRouteSelection.Refused) => true
            case _ => false
        }
    }
}

/**
 * 指定 DNS 配置生效的连接方向。
 */
public enum HttpDnsRoute {
    /**
     * 直连源站时解析源站主机。
     */
    | Origin
    /**
     * 连接代理时解析代理主机。
     */
    | Proxy
}

private func terminateUnused(direct: DirectResource): Unit {
    try {
        direct.abort()
    } catch (_: Exception) {
        /* The assembly failure is authoritative; this handle is already unusable. */
    } catch (_: Error) {
        ()
    }
}

/**
 * 按方案和代理策略为每个目标独立选路，缺失 HTTPS 安全装配时拒绝降级。
 */
public class HttpRoute <: ClockedIO {
    private let cleartext: HttpConnectionAssembly
    private let secure: Option<HttpConnectionAssembly>
    private let tunnelSecurity: ?HttpTunnelSecuringAssembly
    private let secureHttp2: ?HttpTunnelSecuringAssembly
    /* One-opening adaptive security: core keeps the single raw/CONNECT dial and
     * the assembly only authenticates the duplex it is handed. */
    private let adaptive: ?HttpAdaptiveSecuringAssembly
    private let proxy: ?HttpProxyConfig
    private let proxyWire: HttpConnectionAssembly
    private let proxyTarget: ?HttpOrigin
    private let authenticateDirectWire: Bool
    private let projectedClock: ?Clock
    private let openingStop: ?CancellationToken

    /**
     * 组装直接和可选代理路径，不发起连接。
     * @param cleartext 直连明文传输。
     * @param secure HTTP/1.1 安全装配，默认无。
     * @param proxy 正向代理和绕过规则，默认直连。
     * @param secureHttp2 隧道上的 h2 安全装配，默认无。
     * @param adaptive 认证后按协议选择装配，默认无。
     * @param proxyTransport 同一时钟域的独立代理传输，默认共用明文路径。
     * @throws IllegalArgumentException 协议不匹配、无代理却提供代理传输或时钟域不同。
     */
    public init(cleartext: HttpConnectionAssembly, secure!: Option<HttpConnectionAssembly> = None,
        proxy!: ?HttpProxyConfig = None, secureHttp2!: ?HttpTunnelSecuringAssembly = None,
        adaptive!: ?HttpAdaptiveSecuringAssembly = None, proxyTransport!: ?HttpCleartextAssembly = None) {
        this.cleartext = cleartext
        this.secure = secure
        this.adaptive = adaptive
        tunnelSecurity = if (let Some(adapter) <- secure) { adapter as HttpTunnelSecuringAssembly }
            else { None<HttpTunnelSecuringAssembly> }
        if (let Some(adapter) <- tunnelSecurity && adapter.negotiatedProtocol != "http/1.1") {
            throw IllegalArgumentException("The HTTP/1.1 route requires HTTP/1.1 security")
        }
        if (let Some(adapter) <- secureHttp2 && adapter.negotiatedProtocol != "h2") {
            throw IllegalArgumentException("The HTTP/2 route requires h2 security")
        }
        this.secureHttp2 = secureHttp2
        this.proxy = proxy
        if (let Some(transport) <- proxyTransport) {
            if (proxy.isNone()) { throw IllegalArgumentException("A proxy transport requires a configured HTTP proxy") }
            if (!refEq(cleartext.clock.now().domain, transport.clock.now().domain)) {
                throw IllegalArgumentException("The direct and proxy route transports must share a clock domain")
            }
            proxyWire = transport
        } else { proxyWire = cleartext }
        proxyTarget = if (let Some(config) <- proxy) {
            Some(HttpOrigin.parse("http://${config.endpoint.identity}/"))
        } else { None<HttpOrigin> }
        authenticateDirectWire = false
        projectedClock = None
        openingStop = None
    }

    private init(previous: HttpRoute, direct: HttpConnectionAssembly, proxied: HttpConnectionAssembly,
        authenticateDirectWire: Bool, projectedClock!: ?Clock = None, openingStop!: ?CancellationToken = None) {
        cleartext = direct
        secure = previous.secure
        tunnelSecurity = previous.tunnelSecurity
        secureHttp2 = previous.secureHttp2
        adaptive = previous.adaptive
        proxy = previous.proxy
        proxyWire = proxied
        proxyTarget = previous.proxyTarget
        this.authenticateDirectWire = authenticateDirectWire
        this.projectedClock = if (projectedClock.isSome()) { projectedClock } else { previous.projectedClock }
        this.openingStop = openingStop
    }

    /**
     * 替换一侧的 Oros TCP 解析器，保留另一侧、代理策略和安全上下文。
     * @param resolver 新解析器。
     * @param side 选择源站或代理方向。
     * @return 独立的新路由。
     * @throws IllegalStateException 所选方向无代理或不暴露 Oros TCP 连接器，或安全装配不能认证外部传输。
     */
    public func withResolver(resolver: Resolver, side!: HttpDnsRoute): HttpRoute {
        match (side) {
            case HttpDnsRoute.Origin =>
                if (secure.isSome() && tunnelSecurity.isNone()) {
                    throw IllegalStateException("The direct security assembly cannot authenticate a supplied wire")
                }
                let assembly = resolveUsing(cleartext, resolver)
                HttpRoute(this, assembly, proxyWire, secure.isSome())
            case HttpDnsRoute.Proxy =>
                if (proxy.isNone()) { throw IllegalStateException("The HTTP route has no proxy") }
                let assembly = resolveUsing(proxyWire, resolver)
                HttpRoute(this, cleartext, assembly, authenticateDirectWire)
        }
    }

    private static func resolveUsing(assembly: HttpConnectionAssembly, resolver: Resolver): HttpCleartextAssembly {
        if (let Some(tcp) <- (assembly as HttpCleartextAssembly)) { return tcp.replacingResolver(resolver) }
        throw IllegalStateException("The HTTP transport does not expose an Oros TCP connector")
    }

    /* A pool lease can only reach its selected leg, so do not hold the other
     * resolver alive through each retired generation. */
    func resolverLeg(side: HttpDnsRoute): HttpRoute {
        let wire = match (side) {
            case HttpDnsRoute.Origin => cleartext
            case HttpDnsRoute.Proxy => proxyWire
        }
        HttpRoute(this, wire, wire, authenticateDirectWire, projectedClock: Some(clock))
    }

    // A DNS epoch projects just one wire; successors derive from the unguarded configuration.
    func guardSelectedDial(stop: CancellationToken): HttpRoute {
        let wire: HttpConnectionAssembly = if (let Some(tcp) <- (cleartext as HttpCleartextAssembly)) {
            tcp.guardDial(stop)
        } else { cleartext }
        HttpRoute(this, wire, wire, authenticateDirectWire, openingStop: Some(stop))
    }

    prop proxyPolicy: ?HttpProxyConfig { get() { proxy } }

    /**
     * 读取路由判断期限使用的时钟。
     * @return 路由判断期限使用的时钟。
     */
    public prop clock: Clock {
        get() { if (let Some(time) <- projectedClock) { time } else { cleartext.clock } }
    }

    /**
     * 不发起 I/O，判断 HTTP/1 方案能否使用；选择明文不意味着能直接装配代理连接。
     * @param origin 待访问的源站。
     * @return 明文、安全或拒绝。
     */
    public func selection(origin: HttpOrigin): HttpRouteSelection {
        if (origin.isSecure && selectProxy(origin).isSome() && tunnelSecurity.isNone()) { return HttpRouteSelection.Refused }
        match (origin.scheme) {
            case HttpScheme.Http => HttpRouteSelection.Cleartext
            case HttpScheme.Https => if (secure.isSome()) {
                HttpRouteSelection.Secure
            } else {
                HttpRouteSelection.Refused
            }
        }
    }

    func selectProxy(origin: HttpOrigin): ?HttpProxyConfig { matchingProxy(proxy, origin) }

    static func matchingProxy(policy: ?HttpProxyConfig, origin: HttpOrigin): ?HttpProxyConfig {
        if (let Some(config) <- policy && !config.noProxy.matches(origin)) { Some(config) } else { None<HttpProxyConfig> }
    }

    func planProxy(origin: HttpOrigin): ?Http1ProxyRequest {
        if (let Some(config) <- selectProxy(origin)) {
            Some(Http1ProxyRequest(!origin.isSecure, config.authorization(origin), selectedProxy: Some(config),
                openingFence: openingStop.map { stop => HttpConfigurationFence(None, Some(stop)) }))
        } else { None<Http1ProxyRequest> }
    }

    func checkHttp2Route(origin: HttpOrigin): Unit {
        if (origin.isSecure && secureHttp2.isNone()) {
            throw HttpAssemblyException(HttpAssemblyErrorCode.SecureRouteUnavailable,
                "HTTPS HTTP/2 requires an explicit h2 security assembly")
        }
    }

    func planHttp2Proxy(origin: HttpOrigin, openingFence!: ?HttpConfigurationFence = None): ?Http1ProxyRequest {
        checkHttp2Route(origin)
        if (let Some(config) <- selectProxy(origin)) {
            // HTTP/2 prior knowledge never sends absolute-form to an HTTP/1.1
            // proxy; CONNECT first establishes the selected Direct channel.
            Some(Http1ProxyRequest(false, config.authorization(origin), selectedProxy: Some(config),
                openingFence: openingFence))
        } else { None<Http1ProxyRequest> }
    }

    func assembleHttp2(origin: HttpOrigin, plan: ?Http1ProxyRequest, charged: ?HttpAssemblyRetirement,
        options: IOOptions, evidence!: ?Http1AttemptEvidence = None): HttpDuplex {
        if (!origin.isSecure && plan.isNone()) {
            let opened = observeRawOpening(cleartext, origin, options, evidence, charged: charged)
            if (let Some(owner) <- charged) { return owner.guardWire(opened) }
            return opened
        }
        let retirement = charged.getOrThrow()
        let wire = if (let Some(request) <- plan) {
            let config = request.selectedProxy.getOrThrow()
            let guarded = openProxyWire(retirement, options, evidence: evidence)
            assembleHttpProxyTunnel(guarded, config, request, origin, HttpLimits(), 8192, options)
        } else {
            let connected = observeRawOpening(cleartext, origin.tcpEndpoint(), options, evidence, charged: Some(retirement))
            retirement.guardWire(connected)
        }
        if (origin.isSecure) {
            return secureHttp2.getOrThrow().authenticateTunnel(origin, wire, retirement.trackSecurity, options)
        }
        wire
    }

    func refuse(origin: HttpOrigin): Nothing {
        if (origin.isSecure && selectProxy(origin).isSome()) {
            throw HttpAssemblyException(HttpAssemblyErrorCode.TunnelNotSupported,
                "The selected proxy does not have an explicit HTTPS tunnel assembly")
        }
        throw HttpAssemblyException(HttpAssemblyErrorCode.SecureRouteUnavailable,
            "https requires an explicit secure assembly; refusing before any resolution or dial")
    }

    /**
     * 直接装配连接，代理报文交由 HttpClient 或路由式 WebSocket 握手处理。
     * @param origin 直连源站。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @return 须由调用方关闭的传输。
     * @throws HttpAssemblyException 安全路径不可用或所选路径要求代理。
     * @throws IllegalArgumentException 期限与时钟域不符。
     * @throws IOException 操作被停止、超时或传输失败。
     */
    public func assemble(origin: HttpOrigin, options!: IOOptions = IOOptions()): HttpDuplex {
        if (selection(origin) == HttpRouteSelection.Refused) { refuse(origin) }
        if (selectProxy(origin).isSome()) {
            throw HttpAssemblyException(HttpAssemblyErrorCode.MessageFailed,
                "The selected proxy requires a routed HTTP request")
        }
        assembleDirect(origin, options)
    }

    func needsHttp1OpeningReceipt(origin: HttpOrigin, proxyPlan: ?Http1ProxyRequest): Bool {
        if (let Some(plan) <- proxyPlan) {
            return !plan.absoluteForm || (proxyWire as HttpCleartextAssembly).isSome()
        }
        if (!origin.isSecure) { return (cleartext as HttpCleartextAssembly).isSome() }
        if (authenticateDirectWire) { return true }
        if (let Some(adapter) <- secure) { return (adapter as HttpGuardedDirectSecuringAssembly).isSome() }
        false
    }

    func checkResourceRetirement(): Unit {
        if ((cleartext as HttpCleartextAssembly).isNone() || (proxyWire as HttpCleartextAssembly).isNone()) {
            throw IllegalArgumentException(
                "Metered HTTP resource admission requires Oros TCP cleartext and proxy assemblies")
        }
        if (let Some(adapter) <- secure &&
            (adapter as HttpTcpRetirementGuardedDirectSecuringAssembly).isNone()) {
            throw IllegalArgumentException(
                "Metered HTTP resource admission requires TLS assemblies with TCP retirement evidence")
        }
    }

    func checkPreparedTlsTransport(): Unit {
        if ((cleartext as HttpCleartextAssembly).isNone() || (proxyWire as HttpCleartextAssembly).isNone()) {
            throw IllegalArgumentException("Prepared TLS requires managed raw TCP transports")
        }
        if (secure.isSome() || secureHttp2.isSome() || adaptive.isSome()) {
            throw IllegalArgumentException("Prepared TLS requires a raw route without a preconfigured security assembly")
        }
    }

    func assemblePreparedHttp1(origin: HttpOrigin, options: IOOptions, plan: ?Http1ProxyRequest,
        opening: HttpPreparedTlsOpening, limits: HttpLimits, readSize: Int64): HttpDuplex {
        match (selectPreparedTls(origin, options, plan, opening, limits, readSize)) {
            case HttpAuthenticatedSelection.Http1(authenticated) => authenticated
            case HttpAuthenticatedSelection.Http2(_) =>
                throw HttpAssemblyException(HttpAssemblyErrorCode.SecureRouteUnavailable,
                    "The prepared HTTP/1.1 binding authenticated HTTP/2")
        }
    }

    func selectPreparedTls(origin: HttpOrigin, options: IOOptions, plan: ?Http1ProxyRequest,
        opening: HttpPreparedTlsOpening, limits: HttpLimits, readSize: Int64): HttpAuthenticatedSelection {
        let target = if (plan.isSome()) { proxyTarget.getOrThrow() } else { origin.tcpEndpoint() }
        let tcp = (cleartext as HttpCleartextAssembly).getOrThrow()
        let guarded = tcp.guardDial(opening.epoch.cohort.token)
        let raw = guarded.openWire(target, options, opening.retirement.tcpDial)
        let supplied = opening.retirement.guardWire(raw)
        let wire = if (let Some(proxy) <- plan) {
            let config = proxy.selectedProxy.getOrThrow()
            let fenced = Http1ProxyRequest(false, proxy.authorization, selectedProxy: Some(config),
                openingFence: Some(opening.authority))
            assembleHttpProxyTunnel(supplied, config, fenced, origin, limits, readSize, options)
        } else { supplied }
        opening.authority.requireOpen()
        let selected = opening.epoch.binding.onWire(origin, wire, opening.retirement, opening.authority, options)
        let terminal = match (selected) {
            case HttpAuthenticatedSelection.Http1(duplex) => duplex.resource
            case HttpAuthenticatedSelection.Http2(duplex) => duplex.resource
        }
        opening.retirement.trackSelection(terminal)
        selected
    }

    func assembleForRequest(origin: HttpOrigin, options: IOOptions, proxyPlan: ?Http1ProxyRequest,
        limits!: HttpLimits = HttpLimits(), readSize!: Int64 = 8192,
        charged!: ?HttpAssemblyRetirement = None): HttpDuplex {
        if (let Some(config) <- selectProxy(origin)) {
            let plan = proxyPlan.getOrThrow({ => IllegalStateException("Missing selected HTTP proxy plan") })
            if (plan.absoluteForm) { return assembleHttp1Wire(proxyWire, proxyTarget.getOrThrow(), options, charged) }
            return authenticateHttp1Wire(origin, options, charged,
                { receipt => openTunnel(origin, config, plan, receipt, options, limits, readSize) })
        }
        assembleDirect(origin, options, charged: charged)
    }

    private func authenticateHttp1Wire(origin: HttpOrigin, options: IOOptions, charged: ?HttpAssemblyRetirement,
        openWire: (HttpAssemblyRetirement) -> HttpDuplex): HttpDuplex {
        let adapter = tunnelSecurity.getOrThrow()
        let retirement = if (let Some(owner) <- charged) { owner } else { HttpAssemblyRetirement() }
        // A charged opening keeps its original raw and security receipts.
        try {
            let wire = openWire(retirement)
            if (let Some(stop) <- openingStop && stop.isCancellationRequested) { throw IOException(IOErrorKind.Closed, 0) }
            return adapter.authenticateTunnel(origin, wire, retirement.trackSecurity, options)
        } catch (failure: Exception) {
            if (charged.isNone()) {
                try { retirement.abandon() }
                catch (cleanup: Exception) { throw Http1ExchangeRetirementFailure(failure, { => throw cleanup }) }
                catch (cleanup: Error) { throw Http1ExchangeRetirementFailure(failure, { => throw cleanup }) }
            }
            throw failure
        } catch (failure: Error) {
            if (charged.isNone()) {
                try { retirement.abandon() } catch (_: Exception) {} catch (_: Error) {}
            }
            throw failure
        }
    }

    /**
     * 直接或通过 CONNECT 认证一次 HTTPS 连接，失败不另拨其他协议。
     * @param url 绝对 HTTPS URL。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @return 持有传输的协议分支，须交给匹配实现一次或关闭。
     * @throws HttpAssemblyException 地址非法或缺少自适应装配。
     * @throws IllegalArgumentException 期限与时钟域不符。
     * @throws IOException 操作被停止、超时或传输失败。
     */
    public func selectProtocol(url: String, options!: IOOptions = IOOptions()): HttpAuthenticatedSelection {
        let origin = HttpOrigin.parse(url)
        options.checkActive(clock)
        let plan = planAdaptiveProtocol(origin, options)
        let retirement = HttpAssemblyRetirement(trackOpeningAbort: true)
        try { selectPreparedProtocol(origin, plan, retirement, options) }
        finally { retirement.finishOpening() }
    }

    func checkAdaptiveRoute(origin: HttpOrigin): Unit {
        if (!origin.isSecure) {
            throw HttpAssemblyException(HttpAssemblyErrorCode.InvalidOrigin, "adaptive selection requires https")
        }
        if (adaptive.isNone()) {
            throw HttpAssemblyException(HttpAssemblyErrorCode.SecureRouteUnavailable,
                "https requires an explicit adaptive security assembly")
        }
    }

    func planAdaptiveProtocol(origin: HttpOrigin, options: IOOptions): ?Http1ProxyRequest {
        checkAdaptiveRoute(origin)
        let plan = planProxy(origin)
        options.checkActive(clock)
        plan
    }

    func selectPreparedProtocol(origin: HttpOrigin, plan: ?Http1ProxyRequest, retirement: HttpAssemblyRetirement,
        options: IOOptions, evidence!: ?Http1AttemptEvidence = None): HttpAuthenticatedSelection {
        let adapter = adaptive.getOrThrow()
        try {
            let wire = try { openAdaptiveWire(origin, plan, retirement, options) }
                catch (failure: Exception) {
                    if (let Some(attempt) <- evidence) { attempt.record(Http1RequestFailureStage.Assembly, failure) }
                    throw failure
                }
            options.checkActive(clock)
            let choice = adapter.authenticateAdaptive(origin, wire, retirement.trackSecurity, options)
            retirement.trackSelection(choice.duplex.resource)
            options.checkActive(clock)
            retirement.finishOpening()
            choice
        } catch (failure: HttpProxyConnectException) {
            // The rejection remains an HTTP proxy result, not a TLS failure.
            if (retirement.hasBoundWire()) {
                failure.recordTransportRetirement(captureHttpRetirementFailure(retirement.retireRaw))
            }
            throw failure
        } catch (failure: Exception) {
            let (raw, secure) = retireAdaptive(retirement)
            if (raw.isSome() || secure.isSome()) { throw HttpProtocolAcquisitionFailure(failure, raw, secure) }
            throw failure
        } catch (failure: Error) {
            let _ = retireAdaptive(retirement)
            throw failure
        }
    }

    private func openAdaptiveWire(origin: HttpOrigin, plan: ?Http1ProxyRequest, retirement: HttpAssemblyRetirement,
        options: IOOptions): HttpDuplex {
        if (let Some(request) <- plan) {
            let config = request.selectedProxy.getOrThrow()
            try { return openTunnel(origin, config, request, retirement, options, HttpLimits(), 8192) }
            catch (failure: Http1ExchangeRetirementFailure) {
                // Unwrap only the exchange over our bound wire. An assembly
                // that failed before binding still owns its own receipt.
                if (retirement.hasBoundWire()) { throw failure.primary }
                throw failure
            }
        }
        acquireGuardedWire(origin.rawTcpTarget(), retirement, options)
    }

    private func retireAdaptive(retirement: HttpAssemblyRetirement): (?() -> Nothing, ?() -> Nothing) {
        let selectionFailure = captureHttpRetirementFailure(retirement.retireSelection)
        let raw = captureHttpRetirementFailure(retirement.retireRaw)
        let secure = captureHttpRetirementFailure(retirement.requireSecurityRetired)
        (raw, if (secure.isSome() || raw.isSome()) { secure } else { selectionFailure })
    }

    private func openTunnel(origin: HttpOrigin, config: HttpProxyConfig, plan: Http1ProxyRequest,
        charged: HttpAssemblyRetirement, options: IOOptions, limits: HttpLimits, readSize: Int64): HttpDuplex {
        let guarded = openProxyWire(charged, options)
        assembleHttpProxyTunnel(guarded, config, plan, origin, limits, readSize, options)
    }

    private func openProxyWire(charged: HttpAssemblyRetirement, options: IOOptions,
        evidence!: ?Http1AttemptEvidence = None): HttpDuplex {
        let connected = observeRawOpening(proxyWire, proxyTarget.getOrThrow(), options, evidence, charged: Some(charged))
        charged.guardWire(connected)
    }

    private func acquireGuardedWire(origin: HttpOrigin, retirement: HttpAssemblyRetirement,
        options: IOOptions): HttpDuplex {
        retirement.guardWire(assembleHttp1Wire(cleartext, origin, options, Some(retirement)))
    }

    private func assembleDirect(origin: HttpOrigin, options: IOOptions,
        charged!: ?HttpAssemblyRetirement = None): HttpDuplex {
        match (selection(origin)) {
            case HttpRouteSelection.Cleartext => assembleHttp1Wire(cleartext, origin, options, charged)
            case HttpRouteSelection.Secure =>
                if (authenticateDirectWire) {
                    return authenticateHttp1Wire(origin, options, charged,
                        { receipt => acquireGuardedWire(origin.tcpEndpoint(), receipt, options) })
                }
                let adapter = secure.getOrThrow()
                if (let Some(retirement) <- charged &&
                    let Some(tcpRetirement) <- retirement.tcpDial &&
                    let Some(guarded) <- (adapter as HttpTcpRetirementGuardedDirectSecuringAssembly)) {
                    return guarded.assembleGuardedWithTcpRetirement(origin, tcpRetirement, retirement.guardWire,
                        retirement.trackSecurity, options)
                }
                if (let Some(retirement) <- charged &&
                    let Some(guarded) <- (adapter as HttpGuardedDirectSecuringAssembly)) {
                    return guarded.assembleGuarded(origin, retirement.guardWire, retirement.trackSecurity, options)
                }
                adapter.assemble(origin, options: options)
            case HttpRouteSelection.Refused => refuse(origin)
        }
    }
}

func checkResourceRoute(route: HttpRoute, group: ?HttpAdmissionGroup, requests: ?HttpRequestPolicy): Unit {
    if (let Some(admission) <- group && admission.metered) {
        if (requests.isNone()) {
            throw IllegalArgumentException("Metered HTTP resource admission requires a request policy")
        }
        route.checkResourceRetirement()
    }
}

private func assembleHttp1Wire(assembly: HttpConnectionAssembly, target: HttpOrigin, options: IOOptions,
    charged: ?HttpAssemblyRetirement): HttpDuplex {
    if (let Some(owner) <- charged && let Some(tcp) <- (assembly as HttpCleartextAssembly)) {
        return tcp.openWire(target, options, owner.tcpDial)
    }
    assembly.assemble(target, options: options)
}

private func observeRawOpening(assembly: HttpConnectionAssembly, target: HttpOrigin, options: IOOptions,
    evidence: ?Http1AttemptEvidence, charged!: ?HttpAssemblyRetirement = None): HttpDuplex {
    try { assembleHttp1Wire(assembly, target, options, charged) }
    catch (failure: Exception) {
        if (let Some(attempt) <- evidence) { attempt.record(Http1RequestFailureStage.Assembly, failure) }
        throw failure
    }
}

/* ---- message bodies ---- */

/**
 * 约束同一正文能交给多少次消息尝试。
 */
public enum HttpBodyOwnership {
    /**
     * 只允许调用一次 open，即使打开回调失败。
     */
    | OneShot
    /**
     * 允许为显式重试或重定向重新打开正文。
     */
    | Replayable
}

/**
 * 流式发送正文；HTTP/1 已知长度使用 Content-Length，未知长度使用分块传输。
 */
public class Http1MessageBody {
    /**
     * 记录是否允许再次打开正文。
     * @return 是否允许再次打开正文。
     */
    public let ownership: HttpBodyOwnership
    /**
     * 记录声明的净字节数，None 表示长度未知。
     * @return 声明的净字节数，None 表示长度未知。
     */
    public let length: Option<Int64>

    private let replayable: Bool
    private let opener: () -> DirectReader
    private let gate = Monitor()
    private var opened = false

    /**
     * 登记正文工厂，发送时才打开。
     * @param length 声明长度，None 选择未知长度。
     * @param open 每次尝试提供借用读取端的回调。
     * @param ownership 默认只允许打开一次。
     * @throws IllegalArgumentException 已知长度为负。
     */
    public init(length: Option<Int64>, open: () -> DirectReader,
        ownership!: HttpBodyOwnership = HttpBodyOwnership.OneShot) {
        if (let Some(value) <- length) {
            if (value < 0) { throw IllegalArgumentException("HTTP/1 body length cannot be negative") }
        }
        this.length = length
        this.ownership = ownership
        this.replayable = match (ownership) {
            case HttpBodyOwnership.OneShot => false
            case HttpBodyOwnership.Replayable => true
        }
        this.opener = open
    }

    /**
     * 每次打开有独立字节额度的未知长度正文。到限后非空读取探测 EOF，多出的一个字节被消费但不交付并报 LimitExceeded。探测失败后不可继续，同一读取端并发非空读取报 Busy。
     * @param maximumBytes 允许交付的字节数，从零到 Int64.Max 减一。
     * @param open 提供借用读取端的回调。
     * @param ownership 默认只打开一次。
     * @return 带限额的流式正文。
     * @throws IllegalArgumentException 上限为负或等于 Int64.Max。
     */
    public static func bounded(maximumBytes: Int64, open: () -> DirectReader,
        ownership!: HttpBodyOwnership = HttpBodyOwnership.OneShot): Http1MessageBody {
        if (maximumBytes < 0 || maximumBytes == Int64.Max) {
            throw IllegalArgumentException("HTTP streaming limit must leave room for an EOF probe")
        }
        Http1MessageBody(None, { => BoundedMessageReader(open(), maximumBytes) }, ownership: ownership)
    }

    /**
     * 借用视图而不复制，别名修改可能影响发送内容。
     * @param source 正文的字节范围。
     * @param ownership 默认只打开一次。
     * @return 长度等于视图字节数的正文。
     */
    public static func bytes(source: ByteView,
        ownership!: HttpBodyOwnership = HttpBodyOwnership.OneShot): Http1MessageBody {
        Http1MessageBody(Some(source.size), { => DirectBytesReader(source) }, ownership: ownership)
    }

    /**
     * 复制选中范围，构造后原数据的修改不影响正文。
     * @param source 构造期间不得修改的视图。
     * @return 可重放正文，每次打开具有独立游标。
     */
    public static func snapshot(source: ByteView): Http1MessageBody {
        let stable = if (source.size == 0) { ByteView.empty } else { ByteView(source.toArray()) }
        bytes(stable, ownership: HttpBodyOwnership.Replayable)
    }

    /*
     * Whether this body was already handed to a message. A one-shot body is
     * unusable after that; asking never opens or spends anything, so a caller
     * can refuse a spent body before it dials.
     */
    prop isSpent: Bool {
        get() { synchronized(gate) { opened } }
    }

    /**
     * 将一次打开资格交给本次消息，工厂异常原样传播。
     * @return 借用读取器，HTTP 不负责关闭。
     * @throws HttpAssemblyException 再次打开一次性正文。
     */
    public func open(): DirectReader {
        synchronized(gate) {
            if (!replayable && opened) {
                throw HttpAssemblyException(HttpAssemblyErrorCode.OneShotBodyReused,
                    "A one-shot HTTP/1 body was already handed to a connection")
            }
            opened = true
        }
        opener()
    }
}

/* ---- client request and connection ---- */

/**
 * 客户端请求中不由 URL 推导的字段、正文和等待策略。
 */
public class Http1ClientRequest {
    /**
     * 记录请求方法令牌。
     * @return 请求方法令牌。
     */
    public let method: HttpMethod
    /**
     * 记录应用提供的不可变请求字段。
     * @return 应用提供的不可变请求字段。
     */
    public let headers: HttpHeaders
    /**
     * 记录可选的上传正文。
     * @return 可选的上传正文。
     */
    public let body: Option<Http1MessageBody>
    /**
     * 记录HTTP/1 等待 100 Continue 的最长时长。
     * @return HTTP/1 等待 100 Continue 的最长时长。
     */
    public let continueWait: Duration
    /**
     * 记录写请求和读取响应头等阶段的预算策略。
     * @return 写请求和读取响应头等阶段的预算策略。
     */
    public let timeouts: NetworkTimeoutPolicy

    /**
     * 使用默认阶段策略并等待 100 Continue 最长一秒。
     * @param method 请求方法。
     * @param headers 附加请求字段，默认为空。
     * @param body 待发送正文，默认无正文。
     */
    public init(method: HttpMethod, headers!: HttpHeaders = HttpHeaders(), body!: Option<Http1MessageBody> = None) {
        this(method, NetworkTimeoutPolicy(), headers: headers, body: body)
    }

    /**
     * 单独设置 HTTP/1 等待 100 Continue 的时间。
     * @param method 请求方法。
     * @param continueWait 正的等待时长。
     * @param headers 附加请求字段，默认为空。
     * @param body 待发送正文，默认无正文。
     * @throws IllegalArgumentException 等待时长非正。
     */
    public init(method: HttpMethod, continueWait: Duration, headers!: HttpHeaders = HttpHeaders(),
        body!: Option<Http1MessageBody> = None) {
        this(method, NetworkTimeoutPolicy(), continueWait: continueWait, headers: headers, body: body)
    }

    /**
     * 设置 HTTP/1 和托管 HTTP/2 的写请求与响应头预算。
     * @param method 请求方法。
     * @param timeouts 各阶段超时策略。
     * @param continueWait 仅 HTTP/1 Expect 使用，默认一秒。
     * @param headers 附加请求字段，默认为空。
     * @param body 待发送正文，默认无正文。
     * @throws IllegalArgumentException 等待时长非正。
     */
    public init(method: HttpMethod, timeouts: NetworkTimeoutPolicy, continueWait!: Duration = Duration.second,
        headers!: HttpHeaders = HttpHeaders(), body!: Option<Http1MessageBody> = None) {
        if (continueWait <= Duration.Zero) { throw IllegalArgumentException("HTTP/1 continue wait must be positive") }
        this.continueWait = continueWait
        this.method = method
        this.headers = headers
        this.body = body
        this.timeouts = timeouts
    }
}

/**
 * 消息释放完成后对连接复用的最终决定。
 */
public enum Http1Release {
    /**
     * 已通过边界检查，连接可用于后续请求。
     */
    | Reusable
    /**
     * 连接不再用于后续消息。
     */
    | Discarded

    /**
     * 比较释放结果。
     * @param other 另一释放决定。
     * @return 两者对复用的判断相同时为真。
     */
    public operator func ==(other: Http1Release): Bool {
        match ((this, other)) {
            case (Http1Release.Reusable, Http1Release.Reusable) => true
            case (Http1Release.Discarded, Http1Release.Discarded) => true
            case _ => false
        }
    }
}

/**
 * 指定 HTTP/1 连接结束时由谁终止底层传输。
 */
public enum Http1ConnectionOwnership {
    /**
     * HTTP 停止使用，原调用方负责终止资源。
     */
    | Borrowed
    /**
     * 由连接在终止路径负责一次收尾。
     */
    | Owned

    /**
     * 比较传输所有权。
     * @param other 另一所有权声明。
     * @return 两者终止责任一致时为真。
     */
    public operator func ==(other: Http1ConnectionOwnership): Bool {
        match ((this, other)) {
            case (Http1ConnectionOwnership.Borrowed, Http1ConnectionOwnership.Borrowed) => true
            case (Http1ConnectionOwnership.Owned, Http1ConnectionOwnership.Owned) => true
            case _ => false
        }
    }
}

func isOwned(ownership: Http1ConnectionOwnership): Bool {
    match (ownership) {
        case Http1ConnectionOwnership.Borrowed => false
        case Http1ConnectionOwnership.Owned => true
    }
}

/*
 * One HTTP/1.1 connection's framing state: the borrowed duplex directions, the
 * bytes carried over from an earlier message, one bounded scratch buffer, and
 * the terminal latch. Head parsing, head writing and body writing live here so
 * both the client and the server share exactly one implementation of the
 * message order.
 */
class Http1MessageChannel {
    let reader: DirectReader
    let writer: DirectWriter
    let limits: HttpLimits
    let readSize: Int64

    private let storage = ByteBuffer()
    private let scratch: Array<Byte>
    private let failed = AtomicBool(false)
    var headFailureWithoutReplayEvidence = false
    private var bodyTransportFailure: ?IOException = None
    private var continueTransportFailure: ?IOException = None

    init(reader: DirectReader, writer: DirectWriter, limits: HttpLimits, readSize: Int64) {
        if (readSize <= 0) { throw IllegalArgumentException("HTTP/1 message read size must be positive") }
        this.reader = reader
        this.writer = writer
        this.limits = limits
        this.readSize = readSize
        this.scratch = Array<Byte>(readSize, repeat: 0)
    }

    prop clock: Clock {
        get() { reader.clock }
    }

    prop isFailed: Bool {
        get() { failed.load() }
    }

    @When[test]
    var afterFailureLatched: ?() -> Unit = None

    @When[test]
    func markFailed(): Unit {
        failed.store(true)
        if (let Some(observe) <- afterFailureLatched) { observe() }
    }

    @When[!test]
    func markFailed(): Unit { failed.store(true) }

    /*
     * Buffered bytes of the next pipelined message. The view keeps the storage
     * alive; it is consumed immediately by a body reader, which copies it,
     * before anything else appends here.
     */
    func takePending(): ByteView {
        let view = storage.view()
        storage.clear()
        view
    }

    func appendPending(bytes: ByteView): Unit {
        if (bytes.size == 0) { return }
        storage.append(bytes)
    }

    private func failedState(): IOException {
        IOException(IOErrorKind.Faulted, "HTTP/1 message connection already failed", transferred: 0)
    }

    /* ---- reading ---- */

    func readRequestHead(options: IOOptions): Option<Http1RequestHead> {
        checkEntry(options, clock)
        if (isFailed) { throw failedState() }
        let parser = Http1RequestHeadParser(limits: limits)
        let produced = Array<Option<Http1RequestHead>>(1, repeat: None<Http1RequestHead>)
        let completed = pumpHead(options, { chunk =>
            let parsed = parser.feed(chunk)
            if (let Some(value) <- parsed) {
                adoptRemainder(value.remaining)
                produced[0] = Some(value.head)
                return true
            }
            false
        })
        if (!completed) {
            if (!parser.hasInput) { return None<Http1RequestHead> }
            markFailed()
            parser.validateLinesAtEof()
            throw Http1TruncatedMessage("HTTP/1 connection ended inside a message head")
        }
        produced[0]
    }

    func readResponseHead(requestMethod: HttpMethod, options: IOOptions, checkFailedPrefix!: Bool = false): Http1ResponseHead {
        checkEntry(options, clock)
        if (isFailed) { throw failedState() }
        let parser = Http1ResponseHeadParser(requestMethod, limits: limits)
        let produced = Array<Option<Http1ResponseHead>>(1, repeat: None<Http1ResponseHead>)
        let validateFailure: ?() -> Bool = if (checkFailedPrefix) { Some(parser.validatedReplayPrefix) } else { None }
        let completed = pumpHead(options, { chunk =>
            let parsed = parser.feed(chunk)
            if (let Some(value) <- parsed) {
                adoptRemainder(value.remaining)
                produced[0] = Some(value.head)
                return true
            }
            false
        }, validateFailure: validateFailure)
        if (!completed) {
            markFailed()
            parser.validateLinesAtEof()
            throw Http1TruncatedMessage("HTTP/1 connection ended inside a message head")
        }
        produced[0].getOrThrow()
    }

    /*
     * One interim loop serves both lanes: an ordinary exchange rejects a 101
     * (`acceptSwitch` false), while a generic Upgrade exchange asks for that
     * switch to be returned as its final head. The 16-interim cap, the 101
     * exclusion from that count and the 100-continue notification are shared,
     * so neither lane can drift from the other.
     */
    func readFinalResponseHead(method: HttpMethod, options: IOOptions,
        checkFailedPrefix!: Bool = false, onContinue!: ?() -> Unit = None,
        acceptSwitch!: Bool = false): (Http1ResponseHead, ?Array<Http1ResponseHead>) {
        var interim: ?ArrayList<Http1ResponseHead> = None
        while (true) {
            let head = readResponseHead(method, options, checkFailedPrefix: checkFailedPrefix)
            if (head.status >= 200 || (acceptSwitch && head.status == 101)) {
                let prior: ?Array<Http1ResponseHead> = if (let Some(seen) <- interim) { Some(seen.toArray()) }
                    else { None<Array<Http1ResponseHead>> }
                return (head, prior)
            }
            if (head.status == 101) {
                throw HttpAssemblyException(HttpAssemblyErrorCode.UnsupportedUpgrade,
                    "Unexpected HTTP/1 protocol switch; an Upgrade exchange must own it")
            }
            if (interim.isNone()) { interim = Some(ArrayList<Http1ResponseHead>()) }
            let seen = interim.getOrThrow()
            if (seen.size == 16) {
                throw Http1ParseException(Http1ParseErrorCode.HeaderTooLarge, "Too many HTTP/1 interim responses")
            }
            seen.add(head)
            if (head.status == 100 && let Some(notify) <- onContinue) { notify() }
        }
        throw IllegalStateException("Unreachable HTTP/1 head sequence")
    }

    /* The parser already accumulated the head, so only its tail is still ours. */
    private func adoptRemainder(tail: Array<Byte>): Unit {
        storage.clear()
        if (tail.size > 0) { storage.append(ByteView(tail)) }
    }

    /*
     * Feeds the head accumulator from buffered bytes first, then from the
     * transport. Returns false only on transport EOF before a complete head.
     */
    private func pumpHead(options: IOOptions, onChunk: (Array<Byte>) -> Bool,
        validateFailure!: ?() -> Bool = None): Bool {
        while (true) {
            if (storage.length > 0) {
                let chunk = storage.view().toArray()
                let complete = feedHeadChunk(onChunk, chunk)
                if (complete) { return true }
                storage.clear()
                continue
            }
            let count = readSource(options, onChunk, validateFailure)
            if (count == 0) { return false }
            let complete = feedHeadChunk(onChunk, scratch.slice(0, count))
            if (complete) { return true }
        }
        throw IllegalStateException("HTTP/1 head pump exited without a decision")
    }

    private func feedHeadChunk(onChunk: (Array<Byte>) -> Bool, chunk: Array<Byte>): Bool {
        try {
            return onChunk(chunk)
        } catch (error: Exception) {
            markFailed()
            throw error
        } catch (error: Error) {
            markFailed()
            throw error
        }
    }

    private func readSource(options: IOOptions, onChunk: (Array<Byte>) -> Bool, validateFailure: ?() -> Bool): Int64 {
        let count = try {
            reader.read(scratch, options: options)
        } catch (error: IOException) {
            markFailed()
            if (error.transferred < 0 || error.transferred > readSize) {
                throw IllegalStateException("HTTP/1 head reader reported invalid progress")
            }
            if (let Some(validate) <- validateFailure) {
                checkHeadAtFailure(error.transferred, onChunk, validate)
            }
            throw httpPayloadFailure(error, 0)
        }
        if (count < 0 || count > readSize) {
            markFailed()
            throw IllegalStateException("HTTP/1 reader reported an invalid byte count")
        }
        count
    }

    /* A failed transport read does not deliver a head. Still inspect its
     * verified bytes and any earlier complete lines before certifying a
     * retry candidate. Keep the original I/O failure authoritative. */
    private func checkHeadAtFailure(carried: Int64, onChunk: (Array<Byte>) -> Bool, validate: () -> Bool): Unit {
        headFailureWithoutReplayEvidence = true
        try {
            if (carried > 0 && onChunk(scratch.slice(0, carried))) { return }
            headFailureWithoutReplayEvidence = !validate()
        } catch (_: Http1ParseException) {
            ()
        } catch (_: Http1FramingException) {
            ()
        } catch (_: IllegalArgumentException) {
            ()
        }
    }

    /* ---- writing ---- */

    /* At the message boundary, head bytes never count as body progress. */
    func writeHead(text: String, options: IOOptions, fence!: ?HttpConfigurationFence = None): Unit {
        writeHeadOn(text, options, clock, fence: fence)
    }

    /*
     * The same write, entered on the clock of the direction that carries it.
     * A duplex may join independently clocked capabilities, so a stage budget
     * derived on the writer's clock must be validated there, not on the
     * reader's. One implementation, two entry clocks.
     */
    func writeHeadOn(text: String, options: IOOptions, on: Clock, fence!: ?HttpConfigurationFence = None): Unit {
        checkEntry(options, on)
        try { writeAdmittedHead(text, options, fence: fence) }
        catch (error: IOException) { throw httpPayloadFailure(error, 0) }
    }

    func writeAdmittedHead(text: String, options: IOOptions, fence!: ?HttpConfigurationFence = None): Unit {
        if (isFailed) { throw failedState() }
        let view = ByteView(text)
        if (let Some(authority) <- fence) { authority.requireOpen() }
        var done: Int64 = 0
        while (done < view.size) {
            let piece = view.slice(done, view.size - done)
            let accepted = try {
                writer.write(piece, options: options)
            } catch (error: IOException) {
                if (error.transferred < 0 || error.transferred > piece.size) {
                    markFailed()
                    throw IllegalStateException("HTTP/1 writer reported an invalid transferred count")
                }
                markFailed()
                // Keep the complete head prefix, not just the last transport call.
                throw httpPayloadFailure(error, done + error.transferred)
            }
            if (accepted < 0 || accepted > piece.size) {
                markFailed()
                throw IllegalStateException("HTTP/1 writer reported an invalid byte count")
            }
            if (accepted == 0) {
                markFailed()
                throw IOException(IOErrorKind.WriteZero, "HTTP/1 writer accepted no bytes", transferred: done)
            }
            done += accepted
        }
    }

    /*
     * Streams one body with the framing its head declared. The count reported
     * on failure is payload only: chunk size lines, extensions and terminators
     * are framing and never inflate the body's progress.
     */
    func writeBody(source: DirectReader, framing: Http1BodyFraming, options: IOOptions): Unit {
        if (isFailed) { throw failedState() }
        writeStagedBody(source, framing, options, scratch)
    }

    /* False means a concurrent response failure prevented write admission;
     * the caller must join the parser to recover the original failure. */
    func writeConcurrentBody(source: DirectReader, framing: Http1BodyFraming, options: IOOptions): Bool {
        if (isFailed) { return false }
        writeStagedBody(source, framing, options, Array<Byte>(readSize, repeat: 0))
        true
    }

    private func writeStagedBody(source: DirectReader, framing: Http1BodyFraming, options: IOOptions,
        staging: Array<Byte>): Unit {
        match (framing) {
            case Http1BodyFraming.Empty => ()
            case Http1BodyFraming.ContentLength(length) => writeFixedBody(source, length, staging, options)
            case Http1BodyFraming.Chunked => writeChunkedBody(source, staging, options)
            case Http1BodyFraming.Tunnel => throw HttpAssemblyException(
                HttpAssemblyErrorCode.TunnelNotSupported,
                "Bytes after a successful CONNECT are not an HTTP/1 message body")
            case Http1BodyFraming.CloseDelimited => throw HttpAssemblyException(
                HttpAssemblyErrorCode.BodyNotAllowed,
                "A body with no declared length must use chunked coding on HTTP/1.1")
        }
    }

    private func writeFixedBody(source: DirectReader, length: Int64, scratch: Array<Byte>, options: IOOptions): Unit {
        var remaining = length
        var written: Int64 = 0
        while (remaining > 0) {
            let want = min(remaining, readSize)
            let target = if (want == scratch.size) { scratch } else { scratch.slice(0, want) }
            let count = readPayload(source, target, written, options)
            if (count == 0) {
                markFailed()
                throw IOException(IOErrorKind.UnexpectedEof,
                    "HTTP/1 message body ended before its declared length", transferred: written)
            }
            pushPayload(ByteView(scratch).slice(0, count), written, options)
            written += count
            remaining -= count
        }
    }

    private func writeChunkedBody(source: DirectReader, scratch: Array<Byte>, options: IOOptions): Unit {
        var written: Int64 = 0
        while (true) {
            let count = readPayload(source, scratch, written, options)
            if (count == 0) { break }
            let payload = ByteView(scratch).slice(0, count)
            let encoded = try {
                encodeHttp1Chunk(payload, limits: limits)
            } catch (error: Exception) {
                markFailed()
                throw error
            }
            /* [size line][payload][CRLF] — only the middle span is body progress. */
            pushChunk(encoded, count, encoded.size - count - 2, written, options)
            written += count
        }
        pushFrame(encodeHttp1FinalChunk(limits: limits), written, options)
    }

    private func readPayload(source: DirectReader, target: Array<Byte>, written: Int64,
        options: IOOptions): Int64 {
        let count = try {
            source.read(target, options: options)
        } catch (error: IOException) {
            if (error.transferred < 0 || error.transferred > target.size) {
                markFailed()
                throw IllegalStateException("HTTP/1 body reader reported an invalid transferred count")
            }
            markFailed()
            throw httpPayloadFailure(error, written)
        }
        if (count < 0 || count > target.size) {
            markFailed()
            throw IllegalStateException("HTTP/1 body reader reported an invalid byte count")
        }
        count
    }

    /* Payload bytes already delivered to the writer stay counted on failure. */
    private func pushPayload(piece: ByteView, written: Int64, options: IOOptions): Unit {
        var done: Int64 = 0
        while (done < piece.size) {
            let view = piece.slice(done, piece.size - done)
            let accepted = try {
                writer.write(view, options: options)
            } catch (error: IOException) {
                if (error.transferred < 0 || error.transferred > view.size) {
                    markFailed()
                    throw IllegalStateException("HTTP/1 writer reported an invalid transferred count")
                }
                throw failedBodyWrite(error, written + done + error.transferred)
            }
            if (accepted < 0 || accepted > view.size) {
                markFailed()
                throw IllegalStateException("HTTP/1 writer reported an invalid byte count")
            }
            if (accepted == 0) {
                markFailed()
                throw IOException(IOErrorKind.WriteZero, "HTTP/1 writer accepted no bytes",
                    transferred: written + done)
            }
            done += accepted
        }
    }

    private func pushChunk(encoded: Array<Byte>, payloadSize: Int64, dataOffset: Int64, written: Int64,
        options: IOOptions): Unit {
        var done: Int64 = 0
        while (done < encoded.size) {
            let view = ByteView(encoded).slice(done, encoded.size - done)
            let accepted = try {
                writer.write(view, options: options)
            } catch (error: IOException) {
                if (error.transferred < 0 || error.transferred > view.size) {
                    markFailed()
                    throw IllegalStateException("HTTP/1 writer reported an invalid transferred count")
                }
                throw failedBodyWrite(error, written + chunkPayloadAccepted(done + error.transferred,
                    dataOffset, payloadSize))
            }
            if (accepted < 0 || accepted > view.size) {
                markFailed()
                throw IllegalStateException("HTTP/1 writer reported an invalid byte count")
            }
            if (accepted == 0) {
                markFailed()
                throw IOException(IOErrorKind.WriteZero, "HTTP/1 writer accepted no bytes",
                    transferred: written + chunkPayloadAccepted(done, dataOffset, payloadSize))
            }
            done += accepted
        }
    }

    private func pushFrame(encoded: Array<Byte>, written: Int64, options: IOOptions): Unit {
        var done: Int64 = 0
        while (done < encoded.size) {
            let view = ByteView(encoded).slice(done, encoded.size - done)
            let accepted = try {
                writer.write(view, options: options)
            } catch (error: IOException) {
                if (error.transferred < 0 || error.transferred > view.size) {
                    markFailed()
                    throw IllegalStateException("HTTP/1 writer reported an invalid transferred count")
                }
                throw failedBodyWrite(error, written)
            }
            if (accepted < 0 || accepted > view.size) {
                markFailed()
                throw IllegalStateException("HTTP/1 writer reported an invalid byte count")
            }
            if (accepted == 0) {
                markFailed()
                throw IOException(IOErrorKind.WriteZero, "HTTP/1 writer accepted no bytes", transferred: written)
            }
            done += accepted
        }
    }

    private func failedBodyWrite(error: IOException, transferred: Int64): IOException {
        markFailed()
        let failure = httpPayloadFailure(error, transferred)
        bodyTransportFailure = Some(failure)
        failure
    }

    func isBodyTransportFailure(primary: IOException): Bool {
        if (let Some(error) <- bodyTransportFailure) { return refEq(error, primary) }
        false
    }

    func recordContinueTransportFailure(primary: IOException): Unit { continueTransportFailure = Some(primary) }

    func isContinueTransportFailure(primary: Exception): Bool {
        if (let Some(error) <- continueTransportFailure) { return refEq(error, primary) }
        false
    }
}

/* Payload bytes inside a partially accepted chunk frame; framing is excluded. */
private func chunkPayloadAccepted(accepted: Int64, dataOffset: Int64, payloadSize: Int64): Int64 {
    if (accepted <= dataOffset) { return 0 }
    let inside = accepted - dataOffset
    if (inside >= payloadSize) { return payloadSize }
    inside
}


/*
 * One invocation's stop sources. A deadline in another clock domain is an
 * argument error; a cancelled token or drained scope stops the exchange before
 * any buffered byte is handed over.
 */
func checkEntry(options: IOOptions, clock: Clock): Unit { options.checkActive(clock) }

/* Preserve an ancestor's authoritative class before considering local intent. */
func httpStopKind(options: IOOptions, clock: Clock): Int32 { options.entryStopStatus(clock) }

/* A deadline from another clock domain is an argument error at every entry. */
func checkDomain(options: IOOptions, clock: Clock): Unit { options.checkClock(clock) }

/* ---- head serialization ---- */

/* What the request head will declare and what the body writer must apply. */
struct RequestWire {
    let framing: Http1BodyFraming
    let declaredLength: Option<Int64>
    let chunked: Bool

    init(framing: Http1BodyFraming, declaredLength: Option<Int64>, chunked: Bool) {
        this.framing = framing
        this.declaredLength = declaredLength
        this.chunked = chunked
    }
}

func requestWire(body: Option<Http1MessageBody>): RequestWire {
    if (let Some(descriptor) <- body) {
        if (let Some(length) <- descriptor.length) {
            if (length == 0) {
                return RequestWire(Http1BodyFraming.Empty, Some(0), false)
            }
            return RequestWire(Http1BodyFraming.ContentLength(length), Some(length), false)
        }
        return RequestWire(Http1BodyFraming.Chunked, None, true)
    }
    RequestWire(Http1BodyFraming.Empty, None, false)
}

/* What the response head will declare, and whether body bytes follow it. */
struct ResponseWire {
    let framing: Http1BodyFraming
    let declaredLength: Option<Int64>
    let chunked: Bool
    let sendBody: Bool

    init(framing: Http1BodyFraming, declaredLength: Option<Int64>, chunked: Bool, sendBody: Bool) {
        this.framing = framing
        this.declaredLength = declaredLength
        this.chunked = chunked
        this.sendBody = sendBody
    }
}

/*
 * A response that cannot carry a body never declares one: 1xx and 204 forbid
 * framing fields, HEAD and 304 keep the description but send no bytes, and a
 * successful CONNECT is a tunnel the HTTP/1.1 core does not assemble.
 */
func responseWire(status: UInt16, method: HttpMethod, body: Option<Http1MessageBody>): ResponseWire {
    let connect = method.value == "CONNECT"
    if (connect && status >= 200 && status < 300) {
        throw HttpAssemblyException(
            HttpAssemblyErrorCode.TunnelNotSupported, "A successful CONNECT response is a tunnel")
    }
    if (status == 204 || status == 304) {
        if (body.isSome()) {
            throw HttpAssemblyException(
                HttpAssemblyErrorCode.BodyNotAllowed, "This HTTP/1 status cannot carry a response body")
        }
        return ResponseWire(Http1BodyFraming.Empty, None, false, false)
    }
    let headOnly = method.value == "HEAD"
    if (let Some(descriptor) <- body) {
        if (let Some(length) <- descriptor.length) {
            let framing = if (headOnly || length == 0) { Http1BodyFraming.Empty } else {
                Http1BodyFraming.ContentLength(length)
            }
            return ResponseWire(framing, Some(length), false, !headOnly)
        }
        /* Unknown length describes chunked coding even for HEAD; no bytes follow there. */
        return ResponseWire(if (headOnly) { Http1BodyFraming.Empty } else { Http1BodyFraming.Chunked },
            None, true, !headOnly)
    }
    ResponseWire(Http1BodyFraming.Empty, Some(0), false, false)
}

/* The assembly owns framing and routing fields; a caller's copy would be ambiguous. */
func validateReservedHeaders(entries: Array<HttpHeader>, request: Bool): Unit {
    validateReservedFields(entries, request, false)
}

/*
 * The same rule set for a generic switch request, which is the one lane that
 * may name `Upgrade` itself. The default path can never reach this permission
 * because it calls `validateReservedHeaders`, which hardcodes the refusal.
 */
private func validateUpgradeReservedHeaders(entries: Array<HttpHeader>): Unit {
    validateReservedFields(entries, true, true)
}

private func validateReservedFields(entries: Array<HttpHeader>, request: Bool, allowUpgrade: Bool): Unit {
    for (entry in entries) {
        let framingOwned = asciiCaseEquals(entry.name, "content-length") ||
            asciiCaseEquals(entry.name, "transfer-encoding") || asciiCaseEquals(entry.name, "trailer")
        if (framingOwned || (!allowUpgrade && asciiCaseEquals(entry.name, "upgrade"))) {
            throw HttpAssemblyException(HttpAssemblyErrorCode.ReservedHeader,
                "HTTP/1 assembly writes the ${entry.name} field from the message body")
        }
        if (request && asciiCaseEquals(entry.name, "host")) {
            throw HttpAssemblyException(HttpAssemblyErrorCode.ReservedHeader,
                "HTTP/1 assembly writes the Host field from the request URL")
        }
        if (request && asciiCaseEquals(entry.name, "connection") && listHasToken(entry.value, "proxy-authorization")) {
            throw HttpAssemblyException(HttpAssemblyErrorCode.ReservedHeader,
                "Connection must not nominate Proxy-Authorization")
        }
    }
}

/* True when a `Connection` field lists `close` as its own token. */
func connectionHasClose(entries: Array<HttpHeader>): Bool {
    for (entry in entries) {
        if (asciiCaseEquals(entry.name, "connection") && listHasToken(entry.value, "close")) { return true }
    }
    false
}

func requestsContinue(headers: HttpHeaders, framing: Http1BodyFraming): Bool {
    if (let Http1BodyFraming.ContentLength(length) <- framing && length > 0) {
        return headers.hasListToken("expect", "100-continue")
    }
    if (let Http1BodyFraming.Chunked <- framing) { return headers.hasListToken("expect", "100-continue") }
    false
}

func listHasToken(value: String, token: String): Bool {
    var start: Int64 = 0
    while (start <= value.size) {
        var end = start
        while (end < value.size && value[end] != 0x2C) { end++ }
        let left = trimTokenStart(value, start, end)
        let right = trimTokenEnd(value, left, end)
        if (asciiCaseEquals(value, left, right, token)) { return true }
        if (end == value.size) { return false }
        start = end + 1
    }
    false
}

private func trimTokenStart(text: String, start: Int64, end: Int64): Int64 {
    var result = start
    while (result < end && (text[result] == 0x20 || text[result] == 0x09)) { result++ }
    result
}

private func trimTokenEnd(text: String, start: Int64, end: Int64): Int64 {
    var result = end
    while (result > start && (text[result - 1] == 0x20 || text[result - 1] == 0x09)) { result-- }
    result
}

private func buildRequestHead(origin: HttpOrigin, method: HttpMethod, entries: Array<HttpHeader>,
    wire: RequestWire, forwarding: ?Http1ProxyRequest): String {
    let builder = StringBuilder()
    builder.append(method.value)
    builder.append(" ")
    let authority = origin.authority
    let absolute = if (let Some(proxy) <- forwarding) { proxy.absoluteForm } else { false }
    appendHttp1RequestTarget(builder, origin, authority, absolute)
    builder.append(" HTTP/1.1\r\nHost: ")
    builder.append(authority)
    builder.append("\r\n")
    for (entry in entries) {
        /* Neither a caller's proxy credential nor its legacy hop-by-hop
         * field can enter an origin request, a redirect or another proxy. */
        if (http1ProxyOwnedHeader(entry.name)) { continue }
        builder.append(entry.name)
        builder.append(": ")
        builder.append(entry.value)
        builder.append("\r\n")
    }
    appendHttp1ProxyAuthorization(builder, forwarding)
    if (wire.chunked) { builder.append("Transfer-Encoding: chunked\r\n") }
    if (let Some(length) <- wire.declaredLength) {
        builder.append("Content-Length: ")
        builder.append(length.toString())
        builder.append("\r\n")
    }
    builder.append("\r\n")
    builder.toString()
}

func buildResponseHead(status: UInt16, reason: String, entries: Array<HttpHeader>,
    wire: ResponseWire, addClose: Bool): String {
    let builder = StringBuilder()
    builder.append("HTTP/1.1 ")
    builder.append(status.toString())
    builder.append(" ")
    builder.append(reason)
    builder.append("\r\n")
    for (entry in entries) {
        builder.append(entry.name)
        builder.append(": ")
        builder.append(entry.value)
        builder.append("\r\n")
    }
    if (wire.chunked) { builder.append("Transfer-Encoding: chunked\r\n") }
    if (let Some(length) <- wire.declaredLength) {
        builder.append("Content-Length: ")
        builder.append(length.toString())
        builder.append("\r\n")
    }
    if (addClose) { builder.append("Connection: close\r\n") }
    builder.append("\r\n")
    builder.toString()
}

/*
 * Everything about a client request that is decidable without a connection:
 * reserved fields, a body the framing cannot carry, CONNECT and a spent
 * one-shot body. It opens nothing, so refusing a request here cannot consume a
 * valid body or leave a transport behind.
 */
private func preflightClientRequest(request: Http1ClientRequest, limits: HttpLimits): RequestWire {
    if (request.method.value == "CONNECT") {
        throw HttpAssemblyException(HttpAssemblyErrorCode.TunnelNotSupported,
            "CONNECT establishes a tunnel the HTTP/1.1 core does not assemble")
    }
    let entries = request.headers.entries
    validateReservedHeaders(entries, true)
    let wire = requestWire(request.body)
    if (let Some(length) <- wire.declaredLength && length > limits.maxBodyBytes) {
        throw IllegalArgumentException("HTTP/1 request body exceeds maxBodyBytes")
    }
    if (let Some(descriptor) <- request.body) {
        if (descriptor.isSpent && !isReplayableBody(descriptor)) {
            throw HttpAssemblyException(
                HttpAssemblyErrorCode.OneShotBodyReused,
                "A one-shot HTTP/1 body was already handed to a connection")
        }
    }
    wire
}

private func isReplayableBody(body: Http1MessageBody): Bool {
    match (body.ownership) {
        case HttpBodyOwnership.OneShot => false
        case HttpBodyOwnership.Replayable => true
    }
}

/*
 * The request side of a generic protocol switch, decided before the pool or a
 * dial is touched: a non-CONNECT method, a known-empty body, `Connection:
 * upgrade` and at least one well-formed offered protocol. Readiness checks
 * that `Connection` names `upgrade` so a caller cannot offer a protocol and
 * then send the request as an ordinary exchange.
 */
/* One validated switch request: the offers to match and the head to write.
 * Computed once per attempt, so no lane parses or opens the body twice. */
struct Http1UpgradePlan {
    let offers: Array<String>
    let wire: RequestWire

    init(offers: Array<String>, wire: RequestWire) {
        this.offers = offers
        this.wire = wire
    }
}

func planHttp1Upgrade(request: Http1ClientRequest): Http1UpgradePlan {
    let (offers, wire) = preflightUpgradeRequest(request)
    Http1UpgradePlan(offers, wire)
}

private func preflightUpgradeRequest(request: Http1ClientRequest): (Array<String>, RequestWire) {
    if (request.method.value == "CONNECT") {
        throw HttpAssemblyException(HttpAssemblyErrorCode.UnsupportedUpgrade,
            "CONNECT is a tunnel handoff, not a generic protocol switch")
    }
    let entries = request.headers.entries
    validateUpgradeReservedHeaders(entries)
    if (!request.headers.hasListToken("connection", "upgrade")) {
        throw HttpAssemblyException(HttpAssemblyErrorCode.UnsupportedUpgrade,
            "An HTTP/1 protocol switch requires Connection: upgrade")
    }
    let offers = upgradeOffers(request.headers)
    if (offers.size == 0) {
        throw HttpAssemblyException(HttpAssemblyErrorCode.UnsupportedUpgrade,
            "An HTTP/1 protocol switch requires at least one offered protocol")
    }
    let wire = requestWire(request.body)
    let empty = match (wire.framing) {
        case Http1BodyFraming.Empty => true
        case _ => false
    }
    if (!empty) {
        throw HttpAssemblyException(HttpAssemblyErrorCode.UnsupportedUpgrade,
            "An HTTP/1 protocol switch request must have a known empty body")
    }
    if (let Some(descriptor) <- request.body) {
        if (descriptor.isSpent && !isReplayableBody(descriptor)) {
            throw HttpAssemblyException(HttpAssemblyErrorCode.OneShotBodyReused,
                "A one-shot HTTP/1 body was already handed to a connection")
        }
    }
    (offers, wire)
}

/*
 * The declared-empty body must actually be at EOF before the switch head is
 * written. This is the only point that opens it, and it runs after the wire's
 * clock domains were validated and under the caller's own options, so a stop or
 * deadline still ends a body that opens empty but never returns. The head
 * promises no body bytes, so any private failure reports zero payload progress
 * regardless of what the body source itself reported.
 */
private func probeEmptyUpgradeBody(request: Http1ClientRequest, options: IOOptions): Unit {
    let descriptor = match (request.body) {
        case Some(value) => value
        case None => return
    }
    let probe = Array<Byte>(1, repeat: 0u8)
    let count = try { descriptor.open().read(probe, options: options) }
    catch (error: IOException) { throw httpPayloadFailure(error, 0) }
    if (count != 0) {
        throw HttpAssemblyException(HttpAssemblyErrorCode.UnsupportedUpgrade,
            "HTTP/1 protocol switch request body is not empty")
    }
}

/*
 * The response side of a switch, all four conditions independent and
 * required: `Connection: upgrade`, exactly one `Upgrade` field, a well-formed
 * protocol name, and that name offered by the request (case-insensitive). Any
 * failure is a protocol failure of this attempt, never a retryable parse.
 */
private func confirmUpgradeResponse(head: Http1ResponseHead, offered: Array<String>): String {
    let named = head.headers.getAll("upgrade")
    if (!head.headers.hasListToken("connection", "upgrade") || named.size != 1 ||
        !isUpgradeProtocol(named[0])) {
        throw HttpAssemblyException(HttpAssemblyErrorCode.UnsupportedUpgrade,
            "HTTP/1 101 does not confirm a single well-formed Upgrade protocol")
    }
    let protocol = named[0]
    var matched = false
    for (offer in offered) {
        if (asciiCaseEquals(offer, protocol)) { matched = true }
    }
    if (!matched) {
        throw HttpAssemblyException(HttpAssemblyErrorCode.UnsupportedUpgrade,
            "HTTP/1 101 names a protocol the request did not offer")
    }
    protocol
}

/* ---- client connection ---- */

enum Http1TransportEnd {
    | Open
    | Retiring(Thread)
    | Retired
    | BorrowReturned
    | Unconfirmed(?() -> Nothing)

    func isRetiring(): Bool { if (let Retiring(_) <- this) { true } else { false } }
    func isRetired(): Bool { if (let Retired <- this) { true } else { false } }
}

func abortHttp1Transport(resource: DirectResource): (Http1TransportEnd, ?() -> Nothing) {
    let failure = captureHttpRetirementFailure(resource.abort)
    let end = http1RetirementAfterTerminal(resource, failure)
    if (let Http1TransportEnd.Unconfirmed(raise) <- end) { return (end, raise) }
    (end, failure)
}

func http1RetirementAfterTerminal(resource: DirectResource, failure: ?() -> Nothing): Http1TransportEnd {
    if (failure.isNone()) {
        if (let Some(unconfirmed) <- missingHttpTransportReceipt(resource)) {
            return Http1TransportEnd.Unconfirmed(Some({ => throw unconfirmed }))
        }
        return Http1TransportEnd.Retired
    }
    /* A failure after a proven endpoint retirement is still a retirement; a
     * TLS or other wrapper exposes its own physical proof through the evidence
     * interface, and that proof is what decides — not the wrapper's close. */
    if (confirmedHttpStreamRetirement(resource)) { return Http1TransportEnd.Retired }
    Http1TransportEnd.Unconfirmed(failure)
}

/**
 * 单个 HTTP/1.1 客户端连接；上次响应释放后才能发下一条请求。
 */
public class HttpClientConnection {
    /**
     * 记录此连接绑定的请求目标和源站。
     * @return 此连接绑定的请求目标和源站。
     */
    public let origin: HttpOrigin

    private let duplex: HttpDuplex
    private let ownership: Http1ConnectionOwnership
    private let channel: Http1MessageChannel
    private let limits: HttpLimits
    private let readSize: Int64

    private let gate = Monitor()
    private let exchangeLease = HttpMessageLease()
    private var activeBody: Option<Http1BodyReader> = None
    private var reusable = true
    private var inFlight = false
    private var closed = false
    private var upgraded = false
    private var transportEnd = Http1TransportEnd.Open
    private var terminalEpoch: Int64 = 0

    prop transportRetirement: Http1TransportEnd { get() { synchronized(gate) { transportEnd } } }

    /**
     * 在已有传输上建立串行消息连接。
     * @param origin 已连接的源站。
     * @param duplex 双向传输能力。
     * @param ownership 默认接管资源。
     * @param limits 消息大小限制，默认 HttpLimits()。
     * @param readSize 读取缓冲区字节数，默认 8192。
     * @throws IllegalArgumentException 读取缓冲区大小非正。
     */
    public init(origin: HttpOrigin, duplex: HttpDuplex,
        ownership!: Http1ConnectionOwnership = Http1ConnectionOwnership.Owned,
        limits!: HttpLimits = HttpLimits(), readSize!: Int64 = 8192) {
        this.origin = origin
        this.duplex = duplex
        this.ownership = ownership
        this.limits = limits
        this.readSize = readSize
        this.channel = Http1MessageChannel(duplex.reader, duplex.writer, limits, readSize)
    }

    /**
     * 读取当前是否可接收下一条请求，响应尚未释放时为假。
     * @return 当前是否可接收下一条请求，响应尚未释放时为假。
     */
    public prop isReusable: Bool {
        get() { synchronized(gate) { reusableLocked() } }
    }

    func poolReturnEvidence(): (Bool, Http1TransportEnd) {
        synchronized(gate) { (reusableLocked(), transportEnd) }
    }

    private func reusableLocked(): Bool { reusable && !inFlight && !closed && !channel.isFailed }

    @When[test]
    prop isBusy: Bool { get() { synchronized(gate) { inFlight } } }

    @When[test]
    func observeHeadFailureForTest(observe: () -> Unit): Unit { channel.afterFailureLatched = Some(observe) }

    /* Terminal for pooling: either it failed or it was closed. */
    prop isUnusable: Bool {
        get() { synchronized(gate) { closed || channel.isFailed } }
    }

    /* True permanently once a 101 switch transferred the duplex. */
    prop isUpgraded: Bool {
        get() { synchronized(gate) { upgraded } }
    }

    private func requireAttachedLocked(): Unit {
        if (upgraded) {
            throw IllegalStateException("HTTP/1 connection was handed to another protocol")
        }
    }

    prop clock: Clock {
        get() { channel.clock }
    }

    /**
     * 发送一次请求并等到最终响应头，后续正文按需读取。
     * @param request 本次请求。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @return 调用方须释放的响应，释放时决定是否保留连接。
     * @throws IllegalStateException 当前状态不允许该操作。
     * @throws HttpAssemblyException 消息或路由不满足装配条件。
     * @throws IllegalArgumentException 期限与时钟域不符。
     * @throws IOException 操作被停止、超时或传输失败。
     */
    public func sendRequest(request: Http1ClientRequest,
        options!: IOOptions = IOOptions()): Http1Response {
        exchange(origin, request, options)
    }

    /* A standalone CONNECT owns its supplied wire even on local refusal. */
    func connectOwned(headers: HttpHeaders, authorization: ?String, options: IOOptions,
        openingFence!: ?HttpConfigurationFence = None): Http1ConnectResult {
        let requestHead = try {
            checkEntry(options, channel.clock)
            let entries = headers.entries
            validateReservedHeaders(entries, true)
            buildConnectHead(origin, entries, authorization)
        } catch (failure: Exception) { let _ = retireFailedExchange(failure, options); throw failure }
          catch (failure: Error) { abandon(options); throw failure }
        connectExchange(requestHead, options, None, None, openingFence: openingFence)
    }

    func connectExchange(requestHead: String, options: IOOptions, transfer: ?Http1UpgradeTransfer,
        poolLease: ?Http1PoolLease, openingFence!: ?HttpConfigurationFence = None): Http1ConnectResult {
        let fence = if (openingFence.isSome()) { openingFence } else { poolLease.flatMap { lease => lease.revocationFence() } }
        runTransferExchange<Http1ConnectResult>(options, transfer, poolLease,
            { child => runConnectExchange(requestHead, child, transfer, poolLease, fence) },
            { result =>
                match (result) {
                    case Http1ConnectResult.Connected(_, tunnel, _) => Some(tunnel)
                    case Http1ConnectResult.Refused(_) => None<HttpUpgradedDuplex>
                }
            })
    }

    private func runConnectExchange(requestHead: String, options: IOOptions, transfer: ?Http1UpgradeTransfer,
        poolLease: ?Http1PoolLease, fence: ?HttpConfigurationFence): Http1ConnectResult {
        checkEntry(options, channel.clock)
        options.checkClock(duplex.writer.clock)
        channel.writeHead(requestHead, options, fence: fence)
        let (head, interim) = channel.readFinalResponseHead(HttpMethod("CONNECT"), options)
        checkEntry(options, channel.clock)
        if (head.framing == Http1BodyFraming.Tunnel) {
            let prior = interim ?? Array<Http1ResponseHead>()
            return Http1ConnectResult.Connected(head, transferCandidate(transfer), prior)
        }
        Http1ConnectResult.Refused(makeResponse(head, interim, false, poolLease))
    }

    /*
     * Only the fresh, owned connection created by `upgradeHttp1` can call this:
     * the switch duplex or the refusal response becomes the sole resource
     * owner. Validation runs before the head is written, and the wrapper is
     * built before `upgraded` is flipped, so a failure leaves this connection
     * the one owner and it retains its abort-once retirement.
     */
    func upgradeOwned(origin: HttpOrigin, request: Http1ClientRequest,
        options: IOOptions): Http1UpgradeResult {
        upgradeExchange(origin, request, options, None, None, None, None)
    }

    /*
     * The one switch exchange, shared by the owned and pooled entries: the
     * plan is computed before any admission, and `transfer` is the pooled
     * ledger handle (absent on the standalone lane). A pooled refusal keeps the
     * existing response lease so its release returns the transport normally.
     */
    func upgradeExchange(origin: HttpOrigin, request: Http1ClientRequest, options: IOOptions,
        validated: ?Http1UpgradePlan, transfer: ?Http1UpgradeTransfer,
        poolLease: ?Http1PoolLease, forwarding: ?Http1ProxyRequest): Http1UpgradeResult {
        runTransferExchange<Http1UpgradeResult>(options, transfer, poolLease,
            { child => runUpgradeExchange(origin, request, child, validated, transfer, poolLease, forwarding) },
            { result =>
                match (result) {
                    case Http1UpgradeResult.Upgraded(_, _, tunnel, _) => Some(tunnel)
                    case Http1UpgradeResult.Refused(_) => None<HttpUpgradedDuplex>
                }
            })
    }

    private func runTransferExchange<T>(options: IOOptions, transfer: ?Http1UpgradeTransfer,
        lease: ?Http1PoolLease, run: (IOOptions) -> T, connected: (T) -> ?HttpUpgradedDuplex): T {
        synchronized(gate) {
            /* A handed-off connection is reported as such before any other
             * closed/failed verdict, so the caller sees the real cause. */
            requireAttachedLocked()
            if (closed || channel.isFailed || inFlight) {
                throw HttpAssemblyException(HttpAssemblyErrorCode.MessageFailed,
                    "HTTP/1 client connection is closed, failed or already in flight")
            }
            exchangeLease.enter()
            inFlight = true
        }
        try {
            let result = if (let Some(owner) <- lease) {
                owner.withRevocationWake(options, { active => exchangeLease.withOptions(active, run) })
            } else { exchangeLease.withOptions(options, run) }
            // The detached exchange still owns the wire. A caller stop or a
            // pool seal can win until the final transfer decision.
            if (let Some(tunnel) <- connected(result)) {
                if (let Some(handle) <- transfer) { handle.authorize(tunnel, options) }
                else { checkEntry(options, channel.clock) }
                synchronized(gate) {
                    if (transfer.isNone() && options.token.isCancellationRequested) {
                        throw IOException(IOErrorKind.Cancelled, 0)
                    }
                    upgraded = true
                    reusable = false
                }
            } else {
                if (let Some(owner) <- lease) { owner.authorizeDelivery(options) }
                else { checkEntry(options, channel.clock) }
            }
            result
        } catch (failure: Exception) {
            let _ = retireFailedExchange(failure, options)
            throw failure
        } catch (failure: Error) {
            abandon(options)
            throw failure
        } finally { exchangeLease.leave() }
    }

    private func runUpgradeExchange(origin: HttpOrigin, request: Http1ClientRequest, options: IOOptions,
        validated: ?Http1UpgradePlan, transfer: ?Http1UpgradeTransfer,
        poolLease: ?Http1PoolLease, forwarding: ?Http1ProxyRequest): Http1UpgradeResult {
        let plan = if (let Some(value) <- validated) { value } else { planHttp1Upgrade(request) }
        let headBytes = buildRequestHead(origin, request.method, request.headers.entries, plan.wire, forwarding)
        // Reader and writer can use different clocks. Check both domains
        // before probing the body; derive each stage cap on its own clock.
        options.checkClock(duplex.writer.clock)
        options.checkActive(channel.clock)
        probeEmptyUpgradeBody(request, options)
        let writing = Http1StageBudget(NetworkStage.RequestWrite, options, duplex.writer.clock, request.timeouts)
        try { channel.writeHeadOn(headBytes, writing.options, duplex.writer.clock,
            fence: poolLease.flatMap { lease => lease.revocationFence() }) }
        catch (error: IOException) { throw writing.failure(error) }
        let reading = Http1StageBudget(NetworkStage.ResponseHeaders, options, channel.clock, request.timeouts)
        let (head, interim) = try {
            channel.readFinalResponseHead(request.method, reading.options, acceptSwitch: true)
        } catch (error: IOException) { throw reading.failure(error) }
        checkEntry(options, channel.clock)
        if (head.status == 101) {
            let protocol = confirmUpgradeResponse(head, plan.offers)
            return Http1UpgradeResult.Upgraded(head, protocol, transferCandidate(transfer),
                interim ?? Array<Http1ResponseHead>())
        }
        Http1UpgradeResult.Refused(makeResponse(head, interim, false, poolLease))
    }

    private func transferCandidate(transfer: ?Http1UpgradeTransfer): HttpUpgradedDuplex {
        let settle = transfer.map { handle => { fate: Http1TransportEnd => handle.settle(fate) } }
        HttpUpgradedDuplex(duplex, channel.takePending(), settle: settle)
    }

    /* A pooled transport keeps its origin; the request target belongs to the
     * current message. Only HttpClient chooses reuse across request URLs. */
    func exchange(target: HttpOrigin, request: Http1ClientRequest, options: IOOptions,
        evidence!: ?Http1AttemptEvidence = None, poolLease!: ?Http1PoolLease = None,
        forwarding!: ?Http1ProxyRequest = None): Http1Response {
        synchronized(gate) {
            /* A handed-off connection is reported as such before any other
             * closed/failed verdict, so the caller sees the real cause. */
            requireAttachedLocked()
            if (closed || channel.isFailed || inFlight) {
                throw HttpAssemblyException(HttpAssemblyErrorCode.MessageFailed,
                    "HTTP/1 client connection is closed, failed or already in flight")
            }
            exchangeLease.enter()
            inFlight = true
        }
        var delivered = false
        try {
            let run = { child: IOOptions => runExchange(target, request, child, evidence, poolLease, forwarding) }
            let response = if (let Some(lease) <- poolLease) {
                lease.withRevocationWake(options, { active => exchangeLease.withOptions(active, run) })
            } else { exchangeLease.withOptions(options, run) }
            if (let Some(lease) <- poolLease) { lease.authorizeDelivery(options) }
            delivered = true
            response
        } finally {
            try {
                if (!delivered) {
                    try {
                        if (synchronized(gate) { activeBody.isSome() && !closed }) { abandon(options) }
                    } catch (_: Exception) {} catch (_: Error) {}
                    synchronized(gate) { inFlight = false }
                }
            } finally { exchangeLease.leave() }
        }
    }

    private func runExchange(target: HttpOrigin, request: Http1ClientRequest, options: IOOptions,
        evidence: ?Http1AttemptEvidence, poolLease: ?Http1PoolLease, forwarding: ?Http1ProxyRequest): Http1Response {
        checkEntry(options, channel.clock)
        let wire = preflightClientRequest(request, limits)
        let entries = request.headers.entries
        let proxyReuse = match (forwarding) {
            case Some(proxy) => proxy.allowReuse
            case None => true
        }
        let requestKeepAlive = !connectionHasClose(entries) && proxyReuse
        let expect = requestsContinue(request.headers, wire.framing)
        let payload = if (expect) { None<DirectReader> } else { request.body.map { descriptor => descriptor.open() } }
        channel.headFailureWithoutReplayEvidence = false
        var phase: ?Http1RequestFailureStage = None
        try {
            if (isUnusable) { throw HttpAssemblyException(HttpAssemblyErrorCode.MessageFailed, "HTTP/1 connection closed while opening body") }
            let headBytes = buildRequestHead(target, request.method, entries, wire, forwarding)
            phase = Some(Http1RequestFailureStage.RequestHead)
            let writing = Http1StageBudget(NetworkStage.RequestWrite, options, channel.clock, request.timeouts)
            try { channel.writeHead(headBytes, writing.options, fence: poolLease.flatMap { lease => lease.revocationFence() }) }
            catch (error: IOException) { throw writing.failure(error) }
            phase = None
            let (head, interim, completeUpload) = if (expect) {
                exchangeHttp1Continue(channel, request, wire.framing, writing, options, exchangeLease)
            } else {
                if (let Some(source) <- payload) {
                    writeClientBody(source, wire.framing, writing, options, evidence)
                }
                phase = Some(Http1RequestFailureStage.ResponseHead)
                let reading = Http1StageBudget(NetworkStage.ResponseHeaders, options, channel.clock, request.timeouts)
                let (head, interim) = try {
                    channel.readFinalResponseHead(request.method, reading.options, checkFailedPrefix: evidence.isSome())
                } catch (error: IOException) { throw reading.failure(error) }
                (head, interim, true)
            }
            phase = None
            checkEntry(options, channel.clock)
            makeResponse(head, interim, head.version == HttpVersion.Http11 && completeUpload &&
                requestKeepAlive && !connectionHasClose(head.headers.entries), poolLease)
        } catch (error: Exception) {
            if (retireFailedExchange(error, options) && !channel.headFailureWithoutReplayEvidence) {
                if (let Some(record) <- evidence) {
                    record.confirmExchangeRetirement()
                    if (let Some(at) <- phase) { record.record(at, error) }
                    if (expect && channel.isContinueTransportFailure(error)) { record.recordWireFailure(error) }
                }
            }
            throw error
        } catch (error: Error) {
            abandon(options)
            throw error
        }
    }

    private func writeClientBody(source: DirectReader, framing: Http1BodyFraming, writing: Http1StageBudget,
        options: IOOptions, evidence: ?Http1AttemptEvidence): Unit {
        let adapted = writing.bodySource(source, options, channel.clock, exchangeLease)
        try { channel.writeBody(adapted, framing, writing.options) }
        catch (error: IOException) {
            let failure = writing.failure(error)
            if (let Some(record) <- evidence && channel.isBodyTransportFailure(error)) { record.recordWireFailure(failure) }
            throw failure
        }
    }

    private func makeResponse(head: Http1ResponseHead, interim: ?Array<Http1ResponseHead>, keepAlive: Bool,
        poolLease: ?Http1PoolLease): Http1Response {
        let body = Http1BodyReader(head.framing, channel.reader, prefetched: channel.takePending(), limits: limits,
            readSize: readSize, streamingResponse: true)
        body.startLease(revocation: poolLease.flatMap { lease => lease.revocationFence() })
        let response = Http1Response(head, interim, body, this, keepAlive, poolLease)
        synchronized(gate) {
            if (closed) { throw HttpAssemblyException(HttpAssemblyErrorCode.MessageFailed, "HTTP/1 connection closed before response delivery") }
            activeBody = Some(body)
        }
        response
    }

    private func retireFailedExchange(primary: Exception, options: IOOptions): Bool {
        try {
            if (!claimTerminal()) { return false }
            terminate(options, true)
            transportRetirement.isRetired()
        } catch (retirement: Exception) {
            throw Http1ExchangeRetirementFailure(primary, { => throw retirement })
        } catch (retirement: Error) {
            throw Http1ExchangeRetirementFailure(primary, { => throw retirement })
        }
    }

    /*
     * A failed exchange can never be completed, so the connection is finished.
     * The original failure is authoritative: cleanup cannot replace it, and the
     * owned duplex is terminated once here rather than again by the terminator.
     */
    func abandon(options: IOOptions): Unit {
        if (claimTerminal()) {
            try { terminate(options, true) } catch (_: Exception) {} catch (_: Error) {}
        }
    }

    /* The release point: validate the message, then keep or finish the connection. */
    func completeMessage(remainder: ByteView, reusableNow: Bool, complete: Bool, options: IOOptions,
        revocation: ?HttpConfigurationFence): Bool {
        var aborting = !complete
        try {
            synchronized(gate) {
                activeBody = None
                if (closed) { return false }
                if (let Some(fence) <- revocation && fence.revoked()) { aborting = true }
                if (reusableNow && !aborting) {
                    channel.appendPending(remainder)
                    reusable = true
                    inFlight = false
                    return true
                }
                beginTerminalLocked()
            }
        } catch (error: Exception) { abandon(options); throw error }
          catch (error: Error) { abandon(options); throw error }
        terminate(options, aborting)
        false
    }

    func checkTerminalDomain(options: IOOptions): Unit {
        checkDomain(options, channel.clock)
        if (isOwned(ownership)) { checkDomain(options, duplex.resource.clock) }
    }

    /* Do not hold the connection lock while a read returns its borrow. A
     * self-reentrant source is refused before the terminal latch is changed. */
    private func claimTerminal(): Bool {
        while (true) {
            let body = synchronized(gate) {
                if (closed) { return false }
                if (activeBody.isNone()) {
                    beginTerminalLocked()
                    return true
                }
                activeBody.getOrThrow()
            }
            body.endLease()
            synchronized(gate) {
                if (let Some(current) <- activeBody) {
                    if (refEq(current, body)) { activeBody = None }
                }
            }
        }
        throw IllegalStateException("Unreachable HTTP/1 close state")
    }

    private func beginTerminalLocked(): Unit {
        transportEnd = Http1TransportEnd.Retiring(Thread.currentThread)
        closed = true
        inFlight = false
        reusable = false
        channel.markFailed()
    }

    private func retireExchange(): Unit {
        let pending = synchronized(gate) { activeBody }
        if (let Some(body) <- pending) { body.endWithExchange(exchangeLease) } else { exchangeLease.end() }
    }

    /* Pool preflight only: no caller clocks, stops or user callbacks. */
    func checkPoolCloseReentry(): Unit {
        rejectTerminalReentry()
        exchangeLease.checkEndAllowed()
        let body = synchronized(gate) { activeBody }
        if (let Some(active) <- body) { active.checkReleaseAllowed() }
    }

    func awaitPoolTransportFate(): Http1TransportEnd {
        rejectTerminalReentry()
        synchronized(gate) {
            while (transportEnd.isRetiring()) { gate.wait() }
            transportEnd
        }
    }

    /**
     * 放弃连接，拥有的传输走中止路径，借用的留给原所有者。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @throws IOException 等待或终止资源失败。
     */
    public func discard(options!: IOOptions = IOOptions()): Unit {
        rejectTerminalReentry()
        retireExchange()
        if (claimTerminal()) { terminate(options, true) } else { joinTerminal(options) }
    }

    /**
     * 停止使用连接并等待终止，已交接的升级连接不受影响。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @throws IOException 等待或关闭传输失败。
     */
    public func close(options!: IOOptions = IOOptions()): Unit {
        rejectTerminalReentry()
        checkTerminalDomain(options)
        retireExchange()
        if (claimTerminal()) { terminate(options, false) } else { joinTerminal(options) }
    }

    private func terminate(options: IOOptions, aborting: Bool): Unit {
        var fate = Http1TransportEnd.Unconfirmed(None)
        try {
            if (!isOwned(ownership)) { fate = Http1TransportEnd.BorrowReturned; return }
            /* A switched duplex belongs to its new protocol owner; HTTP must
             * not terminate it here, and no retirement is claimed. */
            if (synchronized(gate) { upgraded }) { fate = Http1TransportEnd.BorrowReturned; return }
            if (aborting) {
                let (end, diagnostic) = abortHttp1Transport(duplex.resource)
                fate = end
                if (let Some(raise) <- diagnostic) { raise() }
            } else {
                try {
                    duplex.resource.close(options: options)
                    fate = http1RetirementAfterTerminal(duplex.resource, None)
                } catch (error: Exception) {
                    fate = fateAfterCloseFailure({ => throw error })
                    throw error
                } catch (error: Error) {
                    fate = fateAfterCloseFailure({ => throw error })
                    throw error
                }
                if (let Http1TransportEnd.Unconfirmed(Some(raise)) <- fate) { raise() }
            }
        } finally {
            synchronized(gate) {
                transportEnd = fate
                signalTerminalLocked()
            }
        }
    }

    private func fateAfterCloseFailure(primary: () -> Nothing): Http1TransportEnd {
        if (let Some(stream) <- (duplex.resource as DirectStream) && stream.isClosed()) {
            // A subsequent abort on this host state is a no-op, not proof.
            return http1RetirementAfterTerminal(duplex.resource, Some(primary))
        }
        abortHttp1Transport(duplex.resource)[0]
    }

    private func signalTerminalLocked(): Unit {
        terminalEpoch++
        gate.notifyAll()
    }

    private func rejectTerminalReentry(): Unit {
        synchronized(gate) {
            if (let Http1TransportEnd.Retiring(owner) <- transportEnd && owner.id == Thread.currentThread.id) {
                throw IllegalStateException("HTTP/1 terminal callback cannot join its own transport")
            }
        }
    }

    /* Observes a concurrent terminal owner, not another provider action.
     * Late duplicate close/discard remains idempotent; the pool's physical
     * witness separately records an unconfirmed provider failure. */
    private func joinTerminal(options: IOOptions): Unit {
        if (!transportRetirement.isRetiring()) { return }
        options.withStopNotifications<Unit>(clock, { => synchronized(gate) { signalTerminalLocked() } }, { =>
            while (true) {
                let epoch = synchronized(gate) {
                    if (!transportEnd.isRetiring()) { return }
                    terminalEpoch
                }
                options.checkActive(clock)
                synchronized(gate) {
                    if (terminalEpoch == epoch) { gate.wait() }
                }
            }
        })
    }
}


/**
 * 在一条路由上维护有界的 HTTP/1.1 连接池。
 */
public class HttpClient <: ClockedIO {
    private let clientClock: Clock
    /**
     * 记录每个连接的消息限制。
     * @return 每个连接的消息限制。
     */
    public let limits: HttpLimits
    /**
     * 读取客户端应用期限的路由时钟。
     * @return 客户端应用期限的路由时钟。
     */
    public prop clock: Clock { get() { clientClock } }
    private let pool: Http1ClientPool

    /**
     * 创建按需拨号的客户端。
     * @param route 直接及代理路径。
     * @param limits 消息大小限制，默认 HttpLimits()。
     * @param readSize 读取缓冲区字节数，默认 8192。
     * @param poolPolicy 连接池配置，省略时采用默认策略。
     * @throws IllegalArgumentException 读取缓冲区大小非正。
     */
    public init(route: HttpRoute, limits!: HttpLimits = HttpLimits(), readSize!: Int64 = 8192,
        poolPolicy!: ?Http1PoolPolicy = None) {
        if (readSize <= 0) { throw IllegalArgumentException("HTTP/1 message read size must be positive") }
        clientClock = route.clock
        this.limits = limits
        pool = Http1ClientPool(route, limits, readSize, poolPolicy)
    }

    /**
     * 为同一连接池绑定离线准备的 HTTP/1.1 安全上下文，路由提供直接或 CONNECT 后的托管 TCP。
     * @param route 支持托管传输的路由。
     * @param security 已准备的 HTTP/1.1 安全绑定。
     * @param limits 消息大小限制，默认 HttpLimits()。
     * @param readSize 读取缓冲区字节数，默认 8192。
     * @param poolPolicy 连接池配置，省略时采用默认策略。
     * @throws IllegalArgumentException 读取大小非正、路由不支持绑定或协议角色不匹配。
     */
    public init(route: HttpRoute, security: HttpClientSecurityBinding, limits!: HttpLimits = HttpLimits(),
        readSize!: Int64 = 8192, poolPolicy!: ?Http1PoolPolicy = None) {
        if (readSize <= 0) { throw IllegalArgumentException("HTTP/1 message read size must be positive") }
        route.checkPreparedTlsTransport()
        clientClock = route.clock
        this.limits = limits
        pool = Http1ClientPool(route, limits, readSize, poolPolicy, security: Some(security))
    }

    @When[test]
    func testPoolBoundary(action: (String) -> Unit): Unit { pool.boundary = action }

    /**
     * 发送请求，不自动跟随重定向。
     * @param url 目的 URL，须为绝对 HTTP 或 HTTPS 地址。
     * @param request 方法、字段和正文。
     * @param options 逻辑请求在排队及执行期间共用的选项，默认 IOOptions()。
     * @param retry 重试条件，默认不重试。
     * @return 仍可读取且须释放的响应，含重定向响应。
     * @throws HttpAssemblyException 消息或路由不满足装配条件。
     * @throws IllegalArgumentException 期限与时钟域不符。
     * @throws IOException 操作被停止、超时或传输失败。
     * @throws Http1ExchangeRetirementFailure 交换失败且传输退役另有诊断。
     */
    public func request(url: String, request: Http1ClientRequest,
        options!: IOOptions = IOOptions(), retry!: ?HttpRetryPolicy = None): Http1Response {
        let target = HttpOrigin.parse(url)
        /* One logical lease per caller call, retries included. */
        let lease = leaseFor(target, request, options)
        try {
            let response = requestWithPolicy(target, request, options, retry, lease)
            if (let Some(active) <- lease) { return active.deliver(response) }
            response
        } catch (error: Exception) {
            if (let Some(active) <- lease) { active.fail() }
            throw error
        } catch (error: Error) {
            if (let Some(active) <- lease) { active.fail() }
            throw error
        }
    }

    /**
     * 使用本池的连接额度尝试一次协议切换。借用前验证方法、字段、提议协议及空正文声明；借用后在写头前按本次预算验证实际 EOF，多出字节即退役。升级成功后客户端不复用、终止或等待该传输，仍占用的额度只在新所有者通过 close、abort 或 duplex.resource 确认终止后归还。非 101 响应可读，释放后不复用。
     * @param url 目的 URL，须为绝对 HTTP 或 HTTPS 地址。
     * @param request 无正文、非 CONNECT 的合法升级请求。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @return 交接给调用方的升级传输或须释放的拒绝响应。
     * @throws HttpAssemblyException 消息或路由不满足装配条件。
     * @throws IllegalArgumentException 期限与时钟域不符。
     * @throws IOException 操作被停止、超时或传输失败。
     */
    public func upgrade(url: String, request: Http1ClientRequest,
        options!: IOOptions = IOOptions()): Http1UpgradeResult {
        let target = HttpOrigin.parse(url)
        checkEntry(options, clock)
        let plan = planHttp1Upgrade(request)
        pool.withResolverEpoch(target, { epoch => upgradeOnRoute(target, request, plan, epoch, options) })
    }

    private func upgradeOnRoute(target: HttpOrigin, request: Http1ClientRequest, plan: Http1UpgradePlan,
        epoch: HttpRequestEpoch, options: IOOptions): Http1UpgradeResult {
        let route = epoch.openingRoute
        if (epoch.tls.isNone() && route.selection(target) == HttpRouteSelection.Refused) { route.refuse(target) }
        let forwarding = route.planProxy(target)
        if (forwarding.isSome()) { checkEntry(options, route.clock) }
        let lease = pool.acquire(target, epoch, options, None, forwarding)
        try {
            let transfer = lease.transferUpgraded()
            if (transfer.isNone()) {
                throw HttpAssemblyException(HttpAssemblyErrorCode.UnsupportedUpgrade,
                    "This connection cannot be transferred to another protocol")
            }
            /* The selected proxy plan must reach the serializer, exactly as an
             * ordinary request's does, or the proxy would see origin-form. */
            let result = lease.connection.upgradeExchange(target, request, options, Some(plan), transfer,
                Some(lease), forwarding)
            /* Only a confirmed switch leaves the ledger; a refusal is a normal
             * response whose release returns or retires the transport. */
            match (result) {
                case Http1UpgradeResult.Upgraded(_, _, _, _) => ()
                case Http1UpgradeResult.Refused(_) => lease.leaveCheckout()
            }
            result
        } catch (failure: Exception) {
            lease.returnAfterFailure(options)
            throw failure
        } catch (failure: Error) {
            lease.returnAfterFailure(options)
            throw failure
        } finally { lease.leaveCheckout() }
    }

    /**
     * 新建专用连接向所选源站或正向代理发送一次 CONNECT。
     * @param url 目的 URL，须为绝对 HTTP 或 HTTPS 地址。
     * @param headers 附加请求字段，默认为空。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @return 成功交接仍占额度的传输，客户端关闭或代际退役不再拥有它；拒绝时返回可读但不可复用的响应。
     * @throws HttpAssemblyException 消息或路由不满足装配条件。
     * @throws IllegalArgumentException 期限与时钟域不符。
     * @throws IOException 操作被停止、超时或传输失败。
     */
    public func connect(url: String, headers!: HttpHeaders = HttpHeaders(),
        options!: IOOptions = IOOptions()): Http1ConnectResult {
        let target = HttpOrigin.parse(url)
        checkEntry(options, clock)
        let entries = headers.entries
        validateReservedHeaders(entries, true)
        pool.withResolverEpoch(target, { epoch => connectOnRoute(target, entries, epoch, options) }, rawProxy: true)
    }

    private func connectOnRoute(target: HttpOrigin, entries: Array<HttpHeader>, epoch: HttpRequestEpoch,
        options: IOOptions): Http1ConnectResult {
        let route = epoch.openingRoute
        let proxy = route.selectProxy(target)
        if (proxy.isNone() && epoch.tls.isNone() && route.selection(target) == HttpRouteSelection.Refused) {
            route.refuse(target)
        }
        let forwarding: ?Http1ProxyRequest = proxy.map { config => Http1ProxyRequest(true, config.authorization(target)) }
        let proxyAuthorization = if (let Some(plan) <- forwarding) { plan.authorization } else { None<String> }
        let requestHead = buildConnectHead(target, entries, proxyAuthorization)
        if (forwarding.isSome()) { checkEntry(options, route.clock) }
        let lease = pool.acquire(target, epoch, options, None, forwarding, fresh: true)
        try {
            let transfer = lease.transferUpgraded()
            let exchange = if (let Some(config) <- proxy) {
                NetworkBudget(clock, options: options, policy: config.timeouts).forStage(NetworkStage.ProxyConnect).options
            } else { options }
            return lease.connection.connectExchange(requestHead, exchange, transfer, Some(lease))
        } catch (failure: Exception) { lease.returnAfterFailure(options); throw failure }
          catch (failure: Error) { lease.returnAfterFailure(options); throw failure }
        finally { lease.leaveCheckout() }
    }

    /**
     * 只尝试一次，将 Exception 作为结果返回，Error 仍传播。
     * @param origin 已解析的请求目标。
     * @param request 方法、字段及可选正文。
     * @param options 逻辑请求在排队及执行期间共用的选项，默认 IOOptions()。
     * @return 响应或失败，只有带阶段的失败才证明原借用已退役。
     */
    public func requestAttempt(origin: HttpOrigin, request: Http1ClientRequest,
        options!: IOOptions = IOOptions()): Http1RequestAttempt {
        let evidence = Http1AttemptEvidence()
        var lease: ?HttpRequestLease = None
        try {
            lease = leaseFor(origin, request, options)
            let response = requestTo(origin, request, options, evidence: Some(evidence), requestLease: lease)
            if (let Some(active) <- lease) { let _ = active.deliver(response) }
            Http1RequestAttempt.Response(response)
        }
        catch (error: Exception) {
            if (let Some(active) <- lease) { active.fail() }
            Http1RequestAttempt.Failed(error, evidence.stageFor(error))
        }
        catch (error: Error) {
            if (let Some(active) <- lease) { active.fail() }
            throw error
        }
    }

    /**
     * 按显式策略跟随重定向，每跳重新选路。
     * @param url 目的 URL，须为绝对 HTTP 或 HTTPS 地址。
     * @param request 初始请求。
     * @param policy 重定向规则，默认 HttpRedirectPolicy()。
     * @param options 逻辑请求在排队及执行期间共用的选项，默认 IOOptions()。
     * @param retry 每跳的重试条件，默认不重试。
     * @return 调用方负责释放的最终响应。
     * @throws HttpRedirectException 重定向违反策略或超限。
     * @throws HttpAssemblyException 消息或路由不满足装配条件。
     * @throws IllegalArgumentException 期限与时钟域不符。
     * @throws IOException 操作被停止、超时或传输失败。
     */
    public func requestFollowingRedirects(url: String, request: Http1ClientRequest,
        policy!: HttpRedirectPolicy = HttpRedirectPolicy(), options!: IOOptions = IOOptions(),
        retry!: ?HttpRetryPolicy = None): Http1Response {
        var target = HttpOrigin.parse(url)
        var current = request
        /* One logical request covers the whole hop loop: only the response the
         * caller receives is bound, and every hop must release its own. */
        let lease = leaseFor(target, request, options)
        try {
            for (followed in 0..=policy.maximumRedirects) {
                let response = requestWithPolicy(target, current, options, retry, lease)
                try {
                    match (policy.nextRequest(target, current, response.head, redirectsFollowed: followed,
                        limits: limits)) {
                        case None =>
                            if (let Some(active) <- lease) { return active.deliver(response) }
                            return response
                        case Some((nextTarget, nextRequest)) =>
                            drainHttp1Body(response.body, policy.maximumDrainBytes, options)
                            let _ = response.release(options: options)
                            target = nextTarget
                            current = nextRequest
                    }
                } catch (error: Exception) { response.abandonRedirect(options); throw error }
                  catch (error: Error) { response.abandonRedirect(options); throw error }
            }
        } catch (error: Exception) {
            if (let Some(active) <- lease) { active.fail() }
            throw error
        } catch (error: Error) {
            if (let Some(active) <- lease) { active.fail() }
            throw error
        }
        if (let Some(active) <- lease) { active.fail() }
        throw IllegalStateException("Redirect limit did not stop iteration")
    }

    private func requestWithPolicy(target: HttpOrigin, request: Http1ClientRequest, options: IOOptions,
        retry: ?HttpRetryPolicy, requestLease: ?HttpRequestLease): Http1Response {
        if (let Some(policy) <- retry && policy.maximumAttempts > 1 && policy.permits(request)) {
            checkEntry(options, clock)
            return pool.withResolverEpoch(target, { epoch =>
                requestWithRetries(target, request, options, epoch, policy.maximumAttempts, requestLease) })
        }
        requestTo(target, request, options, requestLease: requestLease)
    }

    private func requestWithRetries(target: HttpOrigin, request: Http1ClientRequest, options: IOOptions,
        epoch: HttpRequestEpoch, maximumAttempts: Int64, requestLease: ?HttpRequestLease): Http1Response {
        var original: ?Exception = None
        for (_ in 1..maximumAttempts) {
            let evidence = Http1AttemptEvidence()
            try { return requestOnRoute(target, request, options, Some(evidence), epoch, requestLease) }
            catch (sealed: HttpResolverLegSealed) { throw original.getOrDefault({ => sealed }) }
            catch (error: Exception) {
                if (!retryableHttp1Failure(error, evidence) || !retryBudgetActive(options, clock) || !pool.canRetry(epoch)) {
                    throw error
                }
                original = Some(error)
            }
        }
        try { requestOnRoute(target, request, options, None, epoch, requestLease) }
        catch (sealed: HttpResolverLegSealed) { throw original.getOrDefault({ => sealed }) }
    }

    /* Snapshot the logical ledger only after every pure refusal: a request the
     * client could never have sent must not consume an identity or a row. */
    private func leaseFor(target: HttpOrigin, request: Http1ClientRequest,
        options: IOOptions): ?HttpRequestLease {
        if (pool.requests.isNone()) { return None<HttpRequestLease> }
        checkHttpRequestEntry(pool.requests, options, clock)
        pool.checkRequestRoute(target)
        /* Reserved fields, CONNECT and a spent one-shot body are refused before
         * any quota row or request identity is consumed. */
        let _ = preflightClientRequest(request, limits)
        /* A redirect replaces the target, so the initial origin admits here. */
        return pool.requests.map { ledger => ledger.begin(target, options) }
    }

    private func requestTo(target: HttpOrigin, request: Http1ClientRequest, options: IOOptions,
        evidence!: ?Http1AttemptEvidence = None, requestLease!: ?HttpRequestLease = None): Http1Response {
        /*
         * The caller's own budget is checked before the pool or a dial is
         * touched, so a pre-cancelled, elapsed or foreign-domain request leaves
         * a healthy pooled connection exactly as it was.
         */
        checkEntry(options, clock)
        pool.withResolverEpoch(target,
            { epoch => requestOnRoute(target, request, options, evidence, epoch, requestLease) })
    }

    private func requestOnRoute(target: HttpOrigin, request: Http1ClientRequest, options: IOOptions,
        evidence: ?Http1AttemptEvidence, epoch: HttpRequestEpoch,
        requestLease: ?HttpRequestLease): Http1Response {
        let route = epoch.openingRoute
        /* The scheme decision is pure: a refused origin cannot evict the pool. */
        if (epoch.tls.isNone() && route.selection(target) == HttpRouteSelection.Refused) { route.refuse(target) }
        /*
         * A request that is invalid on its own terms is refused before the pool
         * is consulted, so a failed dial can never stand in for the real
         * diagnostic and a healthy pooled connection is never disturbed by a
         * request that could not have been sent anyway.
         */
        let _ = preflightClientRequest(request, limits)
        let forwarding = route.planProxy(target)
        if (forwarding.isSome()) { checkEntry(options, route.clock) }
        let exchange = { =>
            let checkedOut = pool.acquire(target, epoch, options, evidence, forwarding)
            try {
                checkedOut.connection.exchange(target, request, options, evidence: evidence,
                    poolLease: Some(checkedOut), forwarding: forwarding)
            } catch (failure: Exception) { checkedOut.returnAfterFailure(options); throw failure }
            catch (failure: Error) { checkedOut.returnAfterFailure(options); throw failure }
            finally { checkedOut.leaveCheckout() }
        }
        if (let Some(active) <- requestLease) { return active.attempt(exchange) }
        exchange()
    }

    /**
     * 读取逻辑请求统计，不含地址、目标或字段值。
     * @return 未配置请求策略时为 None，否则为当前快照。
     */
    public func requestSnapshot(): ?HttpRequestSnapshot {
        pool.requests.map { ledger => ledger.snapshot() }
    }

    /**
     * 读取连接池实际占用，不暴露连接、凭据或地址。
     * @return 连接统计快照，HTTP/1 无多路复用流。
     */
    public func observationSnapshot(): NetworkConnectionPoolSnapshot { pool.observationSnapshot() }

    /**
     * 平滑替换一侧 DNS；已开始的请求保留原解析器和传输，旧连接不再回到空闲池。
     * @param resolver 新解析器。
     * @param side 源站或代理方向。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @return 新配置及旧配置退役凭据。
     * @throws IllegalStateException 当前状态不允许该操作。
     * @throws IllegalArgumentException 期限与时钟域不符。
     * @throws IOException 操作被停止、超时或传输失败。
     */
    public func rotateResolver(resolver: Resolver, side!: HttpDnsRoute,
        options!: IOOptions = IOOptions()): HttpResolverPublication {
        rotateResolver(resolver, side: side, mode: HttpPoolRetirementMode.Graceful, options: options)
    }

    /**
     * 按模式替换一侧 DNS。安全替换停止旧池任务；不透明装配只能阻止迟到的交付，无法拦截内部拨号或 TLS 工厂。
     * @param resolver 新解析器。
     * @param side 源站或代理方向。
     * @param mode 平滑退役或安全替换。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @return 包含仍存旧代和已转交连接的凭据，已转交传输只能由接收方退役。
     * @throws IllegalStateException 当前状态不允许该操作。
     * @throws IllegalArgumentException 期限与时钟域不符。
     * @throws IOException 操作被停止、超时或传输失败。
     */
    public func rotateResolver(resolver: Resolver, side!: HttpDnsRoute, mode!: HttpPoolRetirementMode,
        options!: IOOptions = IOOptions()): HttpResolverPublication {
        pool.rotateResolver(resolver, side, mode, options)
    }

    /**
     * 发布新 HTTP/1.1 TLS 上下文，保留明文连接和两侧解析器。
     * @param binding 新准备的安全绑定。
     * @param mode 默认平滑退役。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @return 新绑定及旧绑定退役凭据。
     * @throws IllegalStateException 当前状态不允许该操作。
     * @throws IllegalArgumentException 期限与时钟域不符。
     * @throws IOException 操作被停止、超时或传输失败。
     */
    public func rotateTls(binding: HttpClientSecurityBinding, mode!: HttpPoolRetirementMode = HttpPoolRetirementMode.Graceful,
        options!: IOOptions = IOOptions()): HttpTlsPublication {
        pool.rotateTls(binding, mode, options)
    }

    /**
     * 拒绝新请求、丢弃空闲连接并允许已授权请求完成；等待其他所有者收尾须调用 close。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @throws IOException 退役操作失败。
     */
    public func retire(options!: IOOptions = IOOptions()): Unit { pool.retire(options) }

    /**
     * 封闭当前代际；安全替换也不会收回已完成的 101 交接。
     * @param mode 退役方式。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @return 同一代重复调用共享的物理退役凭据。
     * @throws IOException 退役操作失败。
     */
    public func retireGeneration(mode: HttpPoolRetirementMode, options!: IOOptions = IOOptions()): HttpPoolRetirement {
        pool.retireGeneration(mode, options)
    }

    /**
     * 关闭连接池并等待池拥有的终止任务，不收回已转交传输。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @throws IOException 等待或关闭资源失败。
     */
    public func close(options!: IOOptions = IOOptions()): Unit {
        pool.close(options)
    }
}

private func buildConnectHead(origin: HttpOrigin, entries: Array<HttpHeader>, authorization: ?String): String {
    if (let Some(value) <- authorization) { requireHttp1ProxyAuthorization(value) }
    let authority = "${origin.host}:${origin.port}"
    let builder = StringBuilder()
    builder.append("CONNECT ${authority} HTTP/1.1\r\nHost: ${authority}\r\n")
    for (entry in entries) {
        if (!http1ProxyOwnedHeader(entry.name)) { builder.append("${entry.name}: ${entry.value}\r\n") }
    }
    if (let Some(value) <- authorization) { builder.append("Proxy-Authorization: ${value}\r\n") }
    builder.append("\r\n")
    builder.toString()
}

