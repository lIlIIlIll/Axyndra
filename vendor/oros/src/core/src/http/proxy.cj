/*
 * Explicit HTTP proxy policy: endpoint identity, NO_PROXY matching and the
 * per-URL direct-or-proxy decision.
 *
 * Adapted from Wirestack `src/http/proxy.cj` at commit
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; see
 * THIRD_PARTY_NOTICES.md and docs/oros/wirestack-http1.md).
 *
 * Changed for Oros:
 *   - the package is `oros.http` and every URL is the existing `HttpOrigin`;
 *   - the endpoint keeps a host spelling or a parsed `std.net.IPAddress`, so a
 *     typed address never re-enters DNS;
 *   - `HttpProxyConfig` no longer carries a resolver: resolution is the
 *     network assembly's decision, and this file makes none;
 *   - `authorization` drops Wirestack's unused `OperationContext`, which this
 *     local policy never observed, and propagates provider failures and
 *     invalid fields before any connection is acquired (only `None` means
 *     "no credentials").
 *
 * Scope: no environment variable, PAC or WPAD lookup occurs. In addition to
 * proxy policy, this file hosts the CONNECT tunnel handshake helper and
 * securing/retirement interfaces over an already-acquired `HttpDuplex`;
 * connection dialing remains owned by the client assembly.
 */

package oros.http

import oros.text.asciiCaseEquals
import oros.io.{DirectResource, IOOptions}
import oros.net.{NetworkBudget, NetworkStage, NetworkTimeoutPolicy, TcpDialRetirement}
import oros.time.Clock
import std.collection.ArrayList
import std.net.IPAddress
import std.sync.Monitor

/**
 * 用 DNS 名或已解析 IP 标识代理；字面地址不经过 DNS。
 */
public class HttpProxyEndpoint {
    /**
     * 记录按名称配置时的小写主机名，字面地址时为 None。
     * @return 按名称配置时的小写主机名，字面地址时为 None。
     */
    public let hostName: ?String
    /**
     * 记录按地址配置时的 IP，主机名方式为 None。
     * @return 按地址配置时的 IP，主机名方式为 None。
     */
    public let ipAddress: ?IPAddress
    /**
     * 记录代理 TCP 端口，不能为零。
     * @return 代理 TCP 端口，不能为零。
     */
    public let port: UInt16
    /**
     * 记录用于诊断的稳定主机和端口标识，IPv6 带方括号。
     * @return 用于诊断的稳定主机和端口标识，IPv6 带方括号。
     */
    public let identity: String

    private init(hostName: ?String, ipAddress: ?IPAddress, port: UInt16, identity: String) {
        if (port == 0) { throw IllegalArgumentException("HTTP proxy port must be non-zero") }
        this.hostName = hostName
        this.ipAddress = ipAddress
        this.port = port
        this.identity = identity
    }

    /**
     * 验证 DNS 名称并转换为小写。
     * @param value 非地址字面量的主机名。
     * @param port 非零 TCP 端口。
     * @return 按名称解析的代理端点。
     * @throws IllegalArgumentException 名称无效、使用地址字面量或端口为零。
     */
    public static func hostname(value: String, port: UInt16): HttpProxyEndpoint {
        let host = normalizeProxyHostName(value)
        HttpProxyEndpoint(Some(host), None<IPAddress>, port, "${host}:${port}")
    }

    /**
     * 使用已解析地址构造端点，不保留主机名。
     * @param value 代理 IP 地址。
     * @param port 非零 TCP 端口。
     * @return 无需解析的代理端点。
     * @throws IllegalArgumentException 端口为零。
     */
    public static func address(value: IPAddress, port: UInt16): HttpProxyEndpoint {
        let encoded = proxyAddressIdentity(value)
        HttpProxyEndpoint(None<String>, Some(value), port, "${encoded}:${port}")
    }
}

/**
 * 按请求提供代理认证值，仅在实际构造代理请求时调用，不用于直连。
 */
public interface HttpProxyAuthorizationProvider {
    /**
     * 为给定代理和目标选择凭据。
     * @param proxy 所选代理端点。
     * @param target 实际访问的源站。
     * @return Proxy-Authorization 字段值，None 表示不发送凭据。
     */
    func authorization(proxy: HttpProxyEndpoint, target: HttpOrigin): ?String
}

/**
 * 显式的 NO_PROXY 规则集合，按主机忽略大小写匹配，指定端口时须精确相等。
 */
public class NoProxyPolicy {
    private let ownedRules: Array<NoProxyRule>

    /**
     * 创建不绕过任何目标的空规则集。
     */
    public init() {
        ownedRules = Array<NoProxyRule>()
    }

    /**
     * 解析并保存绕过规则。
     * @param patterns 最多 256 个各 1 至 512 字节的模式，支持星号、主机、点或星号点前缀及可选端口。
     * @throws IllegalArgumentException 条数、长度、主机或端口不合法。
     */
    public init(patterns: Array<String>) {
        if (patterns.size > 256) { throw IllegalArgumentException("NO_PROXY has too many patterns") }
        let rules = ArrayList<NoProxyRule>()
        for (pattern in patterns) { rules.add(parseNoProxyRule(pattern)) }
        ownedRules = rules.toArray()
    }

    /**
     * 检查主机和有效端口；域名可匹配自身和子域，地址只精确匹配。
     * @param origin 目标源站。
     * @return 至少命中一条绕过规则时为真。
     */
    public func matches(origin: HttpOrigin): Bool {
        for (rule in ownedRules) {
            if (rule.matches(origin.host, origin.port)) { return true }
        }
        false
    }
}

/**
 * 在取得连接前作出的代理路由决定。
 */
public enum HttpProxyRoute {
    /**
     * 绕过代理，直接连接目标。
     */
    | Direct
    /**
     * 通过携带的代理配置连接目标。
     */
    | Proxy(HttpProxyConfig)
}

/**
 * 显式代理策略，不读取环境变量、不进行 PAC 或 WPAD 发现。
 */
public class HttpProxyConfig {
    /**
     * 记录代理服务的主机或地址及端口。
     * @return 代理服务的主机或地址及端口。
     */
    public let endpoint: HttpProxyEndpoint
    /**
     * 记录决定哪些目标绕过该代理的规则。
     * @return 决定哪些目标绕过该代理的规则。
     */
    public let noProxy: NoProxyPolicy
    /**
     * 记录可选的按目标提供代理认证值的回调对象。
     * @return 可选的按目标提供代理认证值的回调对象。
     */
    public let authorizationProvider: ?HttpProxyAuthorizationProvider
    let timeouts: NetworkTimeoutPolicy

    /**
     * 组合固定代理、例外规则和可选凭据。
     * @param endpoint 代理 TCP 端点。
     * @param noProxy 默认不绕过任何主机。
     * @param authorizationProvider 默认无代理凭据。
     * @param connectTimeout 代理 CONNECT 阶段上限，默认无额外限制。
     * @throws IllegalArgumentException 指定的超时时长不符合网络预算要求。
     */
    public init(endpoint: HttpProxyEndpoint,
        noProxy!: NoProxyPolicy = NoProxyPolicy(),
        authorizationProvider!: ?HttpProxyAuthorizationProvider = None<HttpProxyAuthorizationProvider>,
        connectTimeout!: ?Duration = None) {
        this.endpoint = endpoint
        this.noProxy = noProxy
        this.authorizationProvider = authorizationProvider
        timeouts = NetworkTimeoutPolicy(proxyConnect: connectTimeout)
    }

    /**
     * 不拨号，按绕过规则决定是否使用代理。
     * @param origin 待访问源站。
     * @return 命中例外返回直连，否则返回携带本配置的代理路由。
     */
    public func routeFor(origin: HttpOrigin): HttpProxyRoute {
        if (noProxy.matches(origin)) { HttpProxyRoute.Direct } else { HttpProxyRoute.Proxy(this) }
    }

    /**
     * 取得并校验代理凭据；提供方失败原样传播，在获取连接前停止请求。
     * @param target 代理将访问的目标源站。
     * @return 有效字段值，只有 None 表示不发送凭据。
     * @throws IllegalArgumentException 提供方返回了无效字段值。
     */
    public func authorization(target: HttpOrigin): ?String {
        match (authorizationProvider) {
            case Some(value) =>
                match (value.authorization(endpoint, target)) {
                    case Some(header) =>
                        requireHttp1ProxyAuthorization(header)
                        Some(header)
                    case None => None<String>
                }
            case None => None<String>
        }
    }
}

/* Per-message routing, never a pool key or a stored credential. */
struct Http1ProxyRequest {
    let absoluteForm: Bool
    let authorization: ?String
    let allowReuse: Bool
    let selectedProxy: ?HttpProxyConfig
    let openingFence: ?HttpConfigurationFence

    init(absoluteForm: Bool, authorization: ?String, selectedProxy!: ?HttpProxyConfig = None,
        openingFence!: ?HttpConfigurationFence = None) {
        this.openingFence = openingFence
        this.selectedProxy = selectedProxy
        this.absoluteForm = absoluteForm
        this.authorization = authorization
        allowReuse = if (!absoluteForm) { authorization.isNone() } else if (let Some(value) <- authorization) {
            var end: Int64 = 0
            while (end < value.size && value[end] != 0x20) { end++ }
            if (end < value.size) {
                let scheme = value[0..end]
                asciiCaseEquals(scheme, "Basic") || asciiCaseEquals(scheme, "Bearer") || asciiCaseEquals(scheme, "Digest")
            } else { false }
        } else { true }
    }
}

func appendHttp1RequestTarget(builder: StringBuilder, origin: HttpOrigin, authority: String, forward: Bool): Unit {
    if (forward) { builder.append("http://"); builder.append(authority) }
    builder.append(origin.requestTarget)
}

func http1ProxyOwnedHeader(name: String): Bool {
    name.size >= 6 && asciiCaseEquals(name, 0, 6, "proxy-")
}

func appendHttp1ProxyAuthorization(builder: StringBuilder, forwarding: ?Http1ProxyRequest): Unit {
    if (let Some(proxy) <- forwarding && proxy.absoluteForm && let Some(value) <- proxy.authorization) {
        builder.append("Proxy-Authorization: ")
        builder.append(value)
        builder.append("\r\n")
    }
}

/**
 * 为 HTTPS 代理路径认证已连接的隧道，不提供解析器、拨号器或传输；创建引擎前同步登记退役检查，回调不得逃逸。
 */
public interface HttpTunnelSecuringAssembly <: HttpConnectionAssembly {
    /**
     * 读取安全装配预期协商的协议标识。
     * @return 安全装配预期协商的协议标识。
     */
    prop negotiatedProtocol: String
    /**
     * 在已有隧道上认证目标身份。
     * @param origin 待认证源站。
     * @param wire 已连接的双向隧道。
     * @param registerRetirementCheck 引擎创建前同步登记安全资源退役检查。
     * @param options 本次认证使用的 I/O 预算。
     * @return 已认证的双向传输。
     * @throws IOException 认证或传输失败。
     */
    func authenticateTunnel(origin: HttpOrigin, wire: HttpDuplex,
        registerRetirementCheck: (() -> Unit) -> Unit, options: IOOptions): HttpDuplex
}

/**
 * 保留自身拨号策略的直连 HTTPS 装配，须在 TLS 前将每个原始传输交给守护回调，之后只用返回的终止句柄。
 */
public interface HttpGuardedDirectSecuringAssembly <: HttpConnectionAssembly {
    /**
     * 拨号并认证直连传输，两个回调均只限本次同步调用。
     * @param origin 待认证源站。
     * @param guardWire 将原始传输包装成受保护传输的回调。
     * @param registerRetirementCheck 同步登记引擎退役检查。
     * @param options 拨号和认证共用的预算。
     * @return 已认证且受保护的传输。
     * @throws IOException 拨号、认证或等待失败。
     */
    func assembleGuarded(origin: HttpOrigin, guardWire: (HttpDuplex) -> HttpDuplex,
        registerRetirementCheck: (() -> Unit) -> Unit, options: IOOptions): HttpDuplex
}

/**
 * 向自有 TCP 连接器传递本次打开的退役凭据，涵盖竞速落选连接的释放。
 */
protected abstract class HttpTcpRetirementGuardedDirectSecuringAssembly <: HttpGuardedDirectSecuringAssembly {
    /**
     * 在可核实 TCP 退役的前提下装配直连 HTTPS。
     * @param origin 待认证源站。
     * @param tcpRetirement 本次拨号及竞速落选项的退役见证。
     * @param guardWire TLS 前同步包装原始传输。
     * @param registerRetirementCheck 引擎创建前同步登记退役检查。
     * @param options 拨号与握手共用预算。
     * @return 经保护并完成认证的传输。
     * @throws IOException 连接或认证失败。
     */
    protected func assembleGuardedWithTcpRetirement(origin: HttpOrigin, tcpRetirement: TcpDialRetirement,
        guardWire: (HttpDuplex) -> HttpDuplex, registerRetirementCheck: (() -> Unit) -> Unit,
        options: IOOptions): HttpDuplex
}

/* The checkout's intermediate raw owner. Forwarding of actual I/O stays on
 * the original Direct capabilities. No allocator, queue or worker lives here. */
class HttpAssemblyRetirement <: DirectResource & HttpPhysicalRetirementEvidence {
    private let rawGate = Monitor()
    private var rawAbortOwner: ?Thread = None
    private var raw: ?DirectResource = None
    private var retired = false
    private var checkSecurity: ?() -> Unit = None
    private var opening: Bool
    let tcpDial: ?TcpDialRetirement
    private var openingAbortFailure: ?() -> Nothing = None
    private let trackRetiredDiagnostic: Bool
    private var rawDiagnostic: ?() -> Nothing = None
    private var selected: ?DirectResource = None
    private var selectionAbortFailure: ?() -> Nothing = None

    init(trackOpeningAbort!: Bool = false, trackTcp!: Bool = false, trackRetiredDiagnostic!: Bool = false) {
        opening = trackOpeningAbort
        tcpDial = if (trackTcp) { Some(TcpDialRetirement()) } else { None<TcpDialRetirement> }
        this.trackRetiredDiagnostic = trackRetiredDiagnostic
    }
    func finishOpening(): Unit { synchronized(rawGate) { opening = false; rawGate.notifyAll() } }
    func trackSelection(terminal: DirectResource): Unit { selected = Some(terminal) }
    func confirmSelectionRetired(): Unit { selected = None; selectionAbortFailure = None }

    private func recoverSelection(terminal: DirectResource): Bool {
        if (!synchronized(rawGate) { opening } &&
            let Some(recovery) <- (terminal as HttpPhysicalRetirementRecovery)) {
            return recovery.retryPhysicalRetirement()
        }
        false
    }

    func retireSelection(): Unit {
        if (opening && let Some(raise) <- selectionAbortFailure) { raise() }
        if (let Some(terminal) <- selected) {
            if (recoverSelection(terminal)) { confirmSelectionRetired(); return }
            try {
                terminal.abort()
                requireHttpTransportRetired(terminal)
                confirmSelectionRetired()
            }
            catch (failure: Exception) {
                if (opening) { selectionAbortFailure = Some({ => throw failure }) }
                throw failure
            } catch (failure: Error) {
                if (opening) { selectionAbortFailure = Some({ => throw failure }) }
                throw failure
            }
        }
    }
    func bind(resource: DirectResource): Unit { synchronized(rawGate) { raw = Some(resource) } }
    func guardWire(wire: HttpDuplex): HttpDuplex {
        bind(wire.resource)
        HttpDuplex(wire.reader, wire.writer, this)
    }
    func hasBoundWire(): Bool { synchronized(rawGate) { raw.isSome() } }
    public prop clock: Clock { get() { let terminal = synchronized(rawGate) { raw.getOrThrow() }; terminal.clock } }
    public func isClosed(): Bool {
        let terminal = synchronized(rawGate) { raw.getOrThrow() }
        terminal.isClosed()
    }
    public func physicalRetirementConfirmed(): Bool { synchronized(rawGate) { retired } }

    public func close(options!: IOOptions = IOOptions()): Unit {
        let terminal = synchronized(rawGate) {
            if (retired) { return }
            raw.getOrThrow()
        }
        let failure = captureHttpRetirementFailure({ => terminal.close(options: options) })
        let fate = http1RetirementAfterTerminal(terminal, failure)
        if (fate.isRetired()) { synchronized(rawGate) { retired = true; rawGate.notifyAll() } }
        if (let Http1TransportEnd.Unconfirmed(raise) <- fate && let Some(report) <- raise) { report() }
        if (let Some(report) <- failure) { report() }
    }
    public func abort(): Unit {
        // Route rollback and TLS's retained receipt share this raw arbiter.
        // Abort can still interrupt a lower graceful close.
        let current = Thread.currentThread
        let terminal = synchronized(rawGate) {
            while (let Some(owner) <- rawAbortOwner) {
                if (owner.id == current.id) { throw IllegalStateException("HTTP wire abort cannot join itself") }
                rawGate.wait()
            }
            if (retired) { return }
            if (opening && let Some(failed) <- openingAbortFailure) { failed() }
            let resource = raw.getOrThrow()
            rawAbortOwner = Some(current)
            resource
        }
        let (fate, failure) = abortHttp1Transport(terminal)
        synchronized(rawGate) {
            if (fate.isRetired()) {
                retired = true
                if (opening && trackRetiredDiagnostic) { rawDiagnostic = failure }
            } else if (opening) { openingAbortFailure = failure }
            rawAbortOwner = None
            rawGate.notifyAll()
        }
        if (let Some(raise) <- failure) { raise() }
    }

    func trackSecurity(check: () -> Unit): Unit {
        if (checkSecurity.isSome()) { throw IllegalStateException("HTTP tunnel retirement check was already registered") }
        checkSecurity = Some(check)
    }
    func abandon(): Unit {
        let (_, failure) = settleOpening()
        if (let Some(raise) <- failure) { raise() }
    }

    func settleOpening(): (Http1TransportEnd, ?() -> Nothing) {
        let selection = captureHttpRetirementFailure(retireSelection)
        let rawResult = captureHttpRetirementFailure(retireRaw)
        let transport = if (trackRetiredDiagnostic) {
            synchronized(rawGate) {
                let first = if (rawDiagnostic.isSome()) { rawDiagnostic } else { rawResult }
                rawDiagnostic = None
                first
            }
        } else { rawResult }
        let security = captureHttpRetirementFailure(requireSecurityRetired)
        let failure = if (transport.isSome()) { transport } else if (security.isSome()) { security } else { selection }
        let proven = (transport.isNone() || rawOpeningRetired()) && security.isNone() && selection.isNone()
        (if (proven) { Http1TransportEnd.Retired } else { Http1TransportEnd.Unconfirmed(failure) }, failure)
    }

    private func rawOpeningRetired(): Bool {
        if (let Some(dial) <- tcpDial && dial.hasUnconfirmedDisposal) { return false }
        synchronized(rawGate) { raw.isNone() || retired }
    }

    func retireRaw(): Unit {
        if (hasBoundWire()) { abort() }
        if (let Some(dial) <- tcpDial && dial.hasUnconfirmedDisposal) {
            throw IllegalStateException("TCP race disposal has no retirement receipt")
        }
    }
    func requireSecurityRetired(): Unit { if (let Some(check) <- checkSecurity) { check() } }
}

/**
 * 代理拒绝 CONNECT 的最终响应，不是源站响应或重试依据；排空或关闭失败时仍保留状态和原因。
 */
public class HttpProxyConnectException <: Exception {
    /**
     * 记录代理拒绝隧道的最终状态码。
     * @return 代理拒绝隧道的最终状态码。
     */
    public let status: UInt16
    /**
     * 记录代理返回的原因短语。
     * @return 代理返回的原因短语。
     */
    public let reason: String
    private let cleanup: ?() -> Nothing
    private var transportRetirement: ?() -> Nothing = None

    init(head: Http1ResponseHead, cleanup: ?() -> Nothing) {
        super("HTTP proxy refused CONNECT with status ${head.status}")
        status = head.status
        reason = head.reason
        this.cleanup = cleanup
    }

    /**
     * 检查拒绝响应的排空或关闭结果，再检查底层退役。
     * @throws Exception 重抛保存的清理或退役异常。
     */
    public func checkCleanup(): Unit { if (let Some(raise) <- cleanup) { raise() }; checkTransportRetirement() }

    /**
     * 单独检查已尝试的物理连接回滚。
     * @throws Exception 重抛保存的传输退役异常。
     */
    public func checkTransportRetirement(): Unit { if (let Some(raise) <- transportRetirement) { raise() } }

    func recordTransportRetirement(fault: ?() -> Nothing): Unit { transportRetirement = fault }
}

func assembleHttpProxyTunnel(duplex: HttpDuplex, config: HttpProxyConfig, plan: Http1ProxyRequest,
    origin: HttpOrigin, limits: HttpLimits, readSize: Int64, options: IOOptions): HttpDuplex {
    let deadline = NetworkBudget(duplex.clock, options: options, policy: config.timeouts)
        .forStage(NetworkStage.ProxyConnect).options
    let wire = ownedHttp1Connection(duplex, origin, limits, readSize)
    match (wire.connectOwned(HttpHeaders(), plan.authorization, deadline, openingFence: plan.openingFence)) {
        case Http1ConnectResult.Connected(_, tunnel, _) => HttpDuplex(tunnel.reader, tunnel.writer, tunnel)
        case Http1ConnectResult.Refused(response) =>
            var cleanup: ?() -> Nothing = None
            try { drainHttp1Body(response.body, 64 * 1024, deadline) }
            catch (failure: Exception) { cleanup = Some({ => throw failure }) }
            catch (failure: Error) { cleanup = Some({ => throw failure }) }
            try { response.close(options: deadline) }
            catch (failure: Exception) { if (cleanup.isNone()) { cleanup = Some({ => throw failure }) } }
            catch (failure: Error) { if (cleanup.isNone()) { cleanup = Some({ => throw failure }) } }
            throw HttpProxyConnectException(response.head, cleanup)
    }
}

private class NoProxyRule {
    private let any: Bool
    private let host: String
    private let port: ?UInt16
    private let addressLiteral: Bool

    init(any: Bool, host: String, port: ?UInt16, addressLiteral: Bool) {
        this.any = any
        this.host = host
        this.port = port
        this.addressLiteral = addressLiteral
    }

    func matches(candidateHost: String, candidatePort: Int64): Bool {
        if (any) { return true }
        if (let Some(required) <- port) {
            if (Int64(required) != candidatePort) { return false }
        }
        let candidate = candidateHost.toAsciiLower()
        if (addressLiteral) { return candidate == host }
        candidate == host || candidate.endsWith(".${host}")
    }
}

private func parseNoProxyRule(value: String): NoProxyRule {
    if (value.isEmpty() || value.toArray().size > 512) {
        throw IllegalArgumentException("NO_PROXY pattern length is invalid")
    }
    if (value == "*") { return NoProxyRule(true, "", None<UInt16>, false) }
    var authority = value
    if (authority.startsWith("*.")) {
        authority = dropAsciiPrefix(authority, 2)
    } else if (authority.startsWith(".")) {
        authority = dropAsciiPrefix(authority, 1)
    }
    if (authority.isEmpty() || authority.contains("*") || authority.contains("/") ||
        authority.contains("?") || authority.contains("#") || authority.contains("@")) {
        throw IllegalArgumentException("NO_PROXY pattern is invalid")
    }
    /* The HTTP authority grammar splits host and port; the scheme is never sent. */
    let parsed = try {
        HttpOrigin.parse("http://${authority}/")
    } catch (_: Exception) {
        throw IllegalArgumentException("NO_PROXY pattern is invalid")
    }
    let explicit = if (parsed.explicitPort) { Some(UInt16(parsed.port)) } else { None<UInt16> }
    NoProxyRule(false, parsed.host.toAsciiLower(), explicit, isIpLiteralHost(parsed.host))
}

private func isIpLiteralHost(host: String): Bool {
    if (host.contains(":")) { return true }
    for (byte in host.toArray()) {
        if ((byte < b'0' || byte > b'9') && byte != b'.') { return false }
    }
    true
}

/* A proxy endpoint name must be an ASCII DNS name, never an address literal. */
private func normalizeProxyHostName(value: String): String {
    if (value.contains(":") || value.startsWith("[")) {
        throw IllegalArgumentException("HTTP proxy hostname must not be an address literal")
    }
    let parsed = try {
        HttpOrigin.parse("http://${value}/")
    } catch (_: Exception) {
        throw IllegalArgumentException("HTTP proxy hostname is invalid")
    }
    if (parsed.explicitPort || parsed.host.isEmpty()) {
        throw IllegalArgumentException("HTTP proxy hostname is invalid")
    }
    let host = parsed.host.toAsciiLower()
    if (isIpLiteralHost(host)) {
        throw IllegalArgumentException("HTTP proxy hostname must not be an address literal")
    }
    host
}

func requireHttp1ProxyAuthorization(value: String): Unit {
    if (!validProxyAuthorization(value)) { throw IllegalArgumentException("Invalid HTTP proxy authorization field") }
}

/* A token auth scheme, at least one SP, and a nonempty single-line payload.
 * The proxy validates credentials for the specific scheme. */
private func validProxyAuthorization(value: String): Bool {
    if (value.isEmpty() || value.size > 4096) { return false }
    var end: Int64 = 0
    while (end < value.size && value[end] != 0x20u8) {
        if (!isHttpTokenByte(value[end])) { return false }
        end++
    }
    if (end == 0) { return false }
    while (end < value.size && value[end] == 0x20u8) { end++ }
    if (end == value.size) { return false }
    for (index in end..value.size) {
        let byte = value[index]
        if (byte < 0x20u8 || byte >= 0x7Fu8) { return false }
    }
    true
}

private func proxyAddressIdentity(value: IPAddress): String {
    if (value.isIPv4()) { return "${value}" }
    "[${value}]"
}

private func dropAsciiPrefix(value: String, count: Int64): String {
    let bytes = value.toArray()
    let result = Array<Byte>(bytes.size - count, repeat: 0)
    for (index in count..bytes.size) { result[index - count] = bytes[index] }
    String.fromUtf8(result)
}
