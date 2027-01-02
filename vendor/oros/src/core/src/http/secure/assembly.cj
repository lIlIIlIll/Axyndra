package oros.http.secure

import oros.bytes.ByteView
import oros.http.{Http1ConnectionOwnership, Http2Connection, Http2ConnectionLimits, HttpAdaptiveSecuringAssembly,
    HttpAssemblyErrorCode, HttpAssemblyException, HttpAuthenticatedSelection, HttpClientConnection, HttpDuplex,
    HttpLimits, HttpOrigin, HttpPhysicalRetirementEvidence,
    HttpPhysicalRetirementRecovery, HttpTcpRetirementGuardedDirectSecuringAssembly, HttpTunnelSecuringAssembly}
import oros.io.{DirectReader, DirectResource, DirectWriter, IOOptions}
import oros.net.{NetworkBudget, NetworkObserver, NetworkStage, NetworkTimeoutPolicy, Resolver, TcpConnector, TcpDialer,
    TcpDialRetirement, TcpRacePolicy}
import oros.time.Clock
import oros.tls.{TlsClientContext, TlsConnectRetirement, TlsErrorCode, TlsException, TlsHandshakeInfo, TlsProvider,
    TlsReferenceIdentity, TlsSession}
import std.deriving.Derive
import std.net.IPAddress
import std.sync.Monitor

/**
 * 一次 TLS 认证握手选定的应用协议，不是连接池键或线码。改编自 Wirestack 的 `src/internal/http1/http2_connection_pool.cj` 中的 HttpNegotiatedProtocol 和 selectHttpNegotiatedProtocol（d496a242fec98cc3271f8f71b5a79a3aba60feea，Apache-2.0，见 THIRD_PARTY_NOTICES.md）。
 */
@Derive[Equatable, ToString]
public enum HttpTlsProtocol {
    /**
     * 选定 HTTP/1.1，包括自适应模式下未选择 ALPN 的情况。
     */
    | Http11
    /**
     * 通过 ALPN 选定 h2。
     */
    | Http2
}

/**
 * RFC 7301 selection over one completed authenticated handshake.
 *
 * Adapted from Wirestack `selectHttpNegotiatedProtocol` at d496a242
 * (Apache-2.0): an absent selection leaves the protocol unchanged, which for
 * this h2-first profile is HTTP/1.1, and a selection the client did not offer
 * fails closed with `NoSharedAlpn`. It is never mapped to HTTP/1.1, so a peer
 * cannot make its chosen protocol look like the fallback one.
 */
func selectedHttpProtocol(negotiated: ?String): HttpTlsProtocol {
    match (negotiated) {
        case Some("h2") => HttpTlsProtocol.Http2
        case Some("http/1.1") => HttpTlsProtocol.Http11
        case None => HttpTlsProtocol.Http11
        case Some(_) => throw TlsException(TlsErrorCode.NoSharedAlpn,
            "TLS selected an ALPN protocol this client cannot route")
    }
}

/**
 * 持有已认证的双工传输。只可转交给一个匹配的协议连接；未转交时须自行关闭或中止，不提供明文回退。
 */
public class HttpTlsProtocolSelection <: DirectResource {
    /**
     * 记录本次认证的目标。
     *
     * @return 握手对应的 HTTPS 源站。
     */
    public let origin: HttpOrigin
    /**
     * 标识唯一可接管传输的协议。
     *
     * @return 协商结果对应的 HTTP 分支。
     */
    public let protocol: HttpTlsProtocol
    /* Negotiated version, cipher, ALPN, resumption and the verified reference
     * identity the provider actually enforced. */
    /**
     * 保留提供方实际验证的身份与协商结果。
     *
     * @return TLS 版本、密码套件、ALPN、恢复和身份信息。
     */
    public let handshake: TlsHandshakeInfo

    private let wire: HttpDuplex
    /* Native engine retirement, recorded by the session that owned it. It does
     * not certify the TCP or other Direct transport. */
    private let retirement: TlsConnectRetirement
    private let gate = Monitor()
    private var transferred = false

    init(origin: HttpOrigin, protocol: HttpTlsProtocol, handshake: TlsHandshakeInfo, wire: HttpDuplex,
        retirement: TlsConnectRetirement) {
        this.origin = origin
        this.protocol = protocol
        this.handshake = handshake
        this.wire = wire
        this.retirement = retirement
    }

    /**
     * 沿用已认证传输的时钟。
     *
     * @return 判定操作期限的时钟。
     */
    public prop clock: Clock {
        get() {
            wire.clock
        }
    }

    /**
     * 核实原生 TLS 引擎已释放，不证明 TCP 退役。释放失败时原样抛出清理错误。
     *
     * @throws IllegalStateException 引擎尚未完成释放。
     */
    public func requireNativeRetirement(): Unit {
        retirement.requireNativeRetirement()
    }

    /**
     * 将已认证传输一次性移交给 HTTP/1.1 客户端；构造失败撤销领取。
     *
     * @param limits HTTP/1 报文限制，默认 HttpLimits()。
     * @param readSize 读取块字节数，默认 8192。
     * @return 拥有该传输的 HTTP/1.1 连接。
     * @throws IllegalStateException 协议不匹配或传输已被领取。
     */
    public func intoHttp1(limits!: HttpLimits = HttpLimits(), readSize!: Int64 = 8192): HttpClientConnection {
        claimFor(HttpTlsProtocol.Http11)
        try {
            HttpClientConnection(origin, wire, ownership: Http1ConnectionOwnership.Owned, limits: limits,
                readSize: readSize)
        } catch (error: Exception) {
            releaseClaim()
            throw error
        } catch (error: Error) {
            releaseClaim()
            throw error
        }
    }

    /**
     * 将传输一次性移交给 HTTP/2 客户端；构造失败撤销领取。
     *
     * @param connectionLimits HTTP/2 连接资源限制，默认 Http2ConnectionLimits()。
     * @return 由调用方启动并终结的 HTTP/2 连接。
     * @throws IllegalStateException 协议不匹配或传输已被领取。
     */
    public func intoHttp2(connectionLimits!: Http2ConnectionLimits = Http2ConnectionLimits()): Http2Connection {
        claimFor(HttpTlsProtocol.Http2)
        try {
            Http2Connection.client(wire, connectionLimits: connectionLimits)
        } catch (error: Exception) {
            releaseClaim()
            throw error
        } catch (error: Error) {
            releaseClaim()
            throw error
        }
    }

    /* One decision, one transfer: a second owner would run a second protocol
     * engine over the same handshake. */
    private func claimFor(expected: HttpTlsProtocol): Unit {
        synchronized(gate) {
            if (protocol != expected) {
                throw IllegalStateException("TLS selected ${protocol}; this result cannot be read as ${expected}")
            }
            if (transferred) {
                throw IllegalStateException("the authenticated TLS duplex was already transferred")
            }
            transferred = true
        }
    }

    private func releaseClaim(): Unit {
        synchronized(gate) {
            transferred = false
        }
    }

    /* After a transfer the new owner and this value name the same stream, so
     * both terminals are idempotent at the TLS layer rather than refusable. */
    /**
     * 关闭 TLS 双工传输；移交后与新所有者指向同一传输。
     *
     * @param options 本次操作的截止时间和取消选项，默认使用 IOOptions()。
     * @throws IOException 传输失败、操作取消或超过期限。
     */
    public func close(options!: IOOptions = IOOptions()): Unit {
        wire.resource.close(options: options)
    }
    /**
     * 直接中止同一 TLS 传输，不另行发起握手。
     *
     * @throws IOException 传输失败、操作取消或超过期限。
     */
    public func abort(): Unit {
        wire.resource.abort()
    }
    /**
     * 查询传输而非领取标志。
     *
     * @return 底层资源关闭时为 true。
     */
    public func isClosed(): Bool {
        wire.resource.isClosed()
    }
}

/**
 * 协议选择失败且无法确认退役。主失败保留在 primary，清理失败须显式重抛。
 */
public class HttpTlsSelectionRetirementFailure <: Exception {
    /**
     * 保留选择失败的原始原因。
     *
     * @return 未被退役异常替换的主异常。
     */
    public let primary: Exception
    private let raiseRetirement: () -> Nothing

    init(primary: Exception, raiseRetirement: () -> Nothing) {
        super("TLS selection was rejected and its retirement could not be proven")
        this.primary = primary
        this.raiseRetirement = raiseRetirement
    }

    /**
     * 重新抛出单独保存的原始退役故障，不正常返回。
     *
     * @return 此调用不会返回，控制流由原故障转移。
     */
    public func rethrowRetirement(): Nothing {
        raiseRetirement()
    }
}

/**
 * 优先协商 h2，仅未协商 ALPN 时按 HTTP/1.1 处理。信任或身份失败不重试另一协议。
 */
public class HttpTlsProtocolSelector {
    private let channel: AuthenticatedHttpChannel

    /**
     * 借用提供方与拨号器。上下文须按 h2、http/1.1 的顺序提供协议并启用 optionalAlpnSelection()。
     *
     * @param provider 借用的 TLS 提供方。
     * @param context 与协议角色匹配的客户端 TLS 上下文。
     * @param dialer 借用的 TCP 拨号器。
     * @param resolver 可选名称解析器，默认不指定。
     * @param timeouts 网络分阶段超时策略，默认 NetworkTimeoutPolicy()。
     * @param observer 借用的网络观察者，默认不启用。
     * @param race 可选 TCP 竞速拨号策略，默认不指定。
     * @throws IllegalArgumentException ALPN 列表或可选性不符合该角色。
     */
    public init(provider: TlsProvider, context: TlsClientContext, dialer: TcpDialer, resolver!: ?Resolver = None,
        timeouts!: NetworkTimeoutPolicy = NetworkTimeoutPolicy(), observer!: ?NetworkObserver = None,
        race!: ?TcpRacePolicy = None) {
        let connector = TcpConnector(dialer, resolver: resolver, timeouts: timeouts, observer: observer, race: race)
        channel = AuthenticatedHttpChannel(provider, context, connector, timeouts, TlsHttpProfile.Selected)
    }

    /**
     * 沿用拨号器的时钟。
     *
     * @return 解析、拨号及握手使用的时钟。
     */
    public prop clock: Clock {
        get() {
            channel.clock
        }
    }

    /**
     * 解析并拨号，完成一次认证握手；拒绝握手时终结引擎和 TCP 流。
     *
     * @param origin 需认证的 HTTPS 源站。
     * @param options 本次操作的截止时间和取消选项，默认使用 IOOptions()。
     * @return 由调用方转换、关闭或中止的协议选择结果。
     * @throws HttpAssemblyException 目标不是 HTTPS 源站。
     * @throws TlsException 握手、身份验证或协议选择失败。
     * @throws IOException 传输失败、操作取消或超过期限。
     * @throws HttpTlsSelectionRetirementFailure 选择失败并且无法确认退役。
     */
    public func select(origin: HttpOrigin, options!: IOOptions = IOOptions()): HttpTlsProtocolSelection {
        channel.select(origin, options)
    }
}

/**
 * 对路由已取得的直连或 CONNECT 传输协商协议，自身不拨号。
 */
public class HttpAdaptiveTlsAssembly <: HttpAdaptiveSecuringAssembly {
    private let handshaker: HttpTlsHandshaker
    private var admission: ?HttpTlsRouteLease = None

    /**
     * 校验优先 h2、其次 http/1.1 且允许无 ALPN 选择的上下文。
     *
     * @param provider 借用的 TLS 提供方。
     * @param context 与协议角色匹配的客户端 TLS 上下文。
     * @param timeouts 网络分阶段超时策略，默认 NetworkTimeoutPolicy()。
     * @throws IllegalArgumentException ALPN 列表或可选性不符合该角色。
     */
    public init(provider: TlsProvider, context: TlsClientContext,
        timeouts!: NetworkTimeoutPolicy = NetworkTimeoutPolicy()) {
        handshaker = HttpTlsHandshaker(provider, context, timeouts, TlsHttpProfile.Selected)
    }

    /* The profile and the exact lease that published this assembly are bound
     * here. The plain constructors stay usable without either, as before. */
    func bindAdmission(lease: HttpTlsRouteLease): Unit {
        admission = Some(lease)
    }

    /**
     * 在已有传输上认证。未选择协议按 HTTP/1.1 处理，未知选值或身份失败不回退。
     *
     * @param origin 需认证的 HTTPS 源站。
     * @param wire 已建立的双工传输。
     * @param registerRetirementCheck 在创建引擎前登记原生退役核验函数的回调。
     * @param options 认证过程使用的期限和取消选项。
     * @return 带认证传输和协议分支的选择结果。
     * @throws HttpAssemblyException 目标不是 HTTPS 源站。
     * @throws TlsException 握手、身份验证或协议选择失败。
     * @throws IOException 传输失败、操作取消或超过期限。
     */
    public func authenticateAdaptive(origin: HttpOrigin, wire: HttpDuplex,
        registerRetirementCheck: (() -> Unit) -> Unit, options: IOOptions): HttpAuthenticatedSelection {
        handshaker.authenticateSupplied(origin, wire, registerRetirementCheck, options, admission)
    }
}

/**
 * 使用借用的提供方和拨号器组装 HTTPS 上的 HTTP/1.1。
 */
public class HttpsAssembly <: HttpTcpRetirementGuardedDirectSecuringAssembly & HttpTunnelSecuringAssembly {
    private let channel: AuthenticatedHttpChannel
    private var admission: ?HttpTlsRouteLease = None

    /**
     * 要求严格上下文，ALPN 留空或仅提供 http/1.1；仅留空时允许对端不选择协议。
     *
     * @param provider 借用的 TLS 提供方。
     * @param context 与协议角色匹配的客户端 TLS 上下文。
     * @param dialer 借用的 TCP 拨号器。
     * @param resolver 可选名称解析器，默认不指定。
     * @param timeouts 网络分阶段超时策略，默认 NetworkTimeoutPolicy()。
     * @param observer 借用的网络观察者，默认不启用。
     * @param race 可选 TCP 竞速拨号策略，默认不指定。
     * @throws IllegalArgumentException ALPN 列表或可选性不符合该角色。
     */
    public init(provider: TlsProvider, context: TlsClientContext, dialer: TcpDialer, resolver!: ?Resolver = None,
        timeouts!: NetworkTimeoutPolicy = NetworkTimeoutPolicy(), observer!: ?NetworkObserver = None,
        race!: ?TcpRacePolicy = None) {
        let connector = TcpConnector(dialer, resolver: resolver, timeouts: timeouts, observer: observer, race: race)
        channel = AuthenticatedHttpChannel(provider, context, connector, timeouts, TlsHttpProfile.ExplicitHttp11)
    }

    /**
     * 沿用拨号器的时钟。
     *
     * @return 适用于组装操作的时钟。
     */
    public prop clock: Clock {
        get() {
            channel.clock
        }
    }

    /**
     * 声明此组装器唯一支持的协议，每次握手均核对。
     *
     * @return 协议名 http/1.1。
     */
    public prop negotiatedProtocol: String {
        get() {
            "http/1.1"
        }
    }

    func bindAdmission(lease: HttpTlsRouteLease): Unit {
        admission = Some(lease)
    }

    /* Gate 1: before this assembly's own resolution or dial. An unbound
     * assembly keeps the previous behaviour. */
    /**
     * 拨号并认证目标，拒绝不符合上下文的 ALPN 结果。
     *
     * @param origin 需认证的 HTTPS 源站。
     * @param options 本次操作的截止时间和取消选项，默认使用 IOOptions()。
     * @return 由调用方管理的 HTTP/1.1 安全双工传输。
     * @throws HttpAssemblyException 目标不是 HTTPS 源站。
     * @throws TlsException 握手、身份验证或协议选择失败。
     * @throws IOException 传输失败、操作取消或超过期限。
     */
    public func assemble(origin: HttpOrigin, options!: IOOptions = IOOptions()): HttpDuplex {
        if (admission.isNone()) {
            return channel.openHttp11(origin, options)
        }
        assembleCharged(origin, options, HttpTlsOpening(), tlsClientRetirement(admission))
    }

    /**
     * 将拨号结果交由保护回调包装，再注册引擎退役检查并执行握手。
     *
     * @param origin 需认证的 HTTPS 源站。
     * @param guardWire 为新建 TCP 传输附加所有权保护的回调。
     * @param registerRetirementCheck 在创建引擎前登记原生退役核验函数的回调。
     * @param options 认证过程使用的期限和取消选项。
     * @return 受保护的已认证 HTTP/1.1 传输。
     * @throws HttpAssemblyException 目标不是 HTTPS 源站。
     * @throws TlsException 握手、身份验证或协议选择失败。
     * @throws IOException 传输失败、操作取消或超过期限。
     */
    public func assembleGuarded(origin: HttpOrigin, guardWire: (HttpDuplex) -> HttpDuplex,
        registerRetirementCheck: (() -> Unit) -> Unit, options: IOOptions): HttpDuplex {
        let retirement = tlsClientRetirement(admission)
        registerRetirementCheck(retirement.requireNativeRetirement)
        assembleCharged(origin, options, HttpTlsOpening(guardWire: Some(guardWire)), retirement)
    }

    /**
     * 分别跟踪 TCP 拨号资源与 TLS 引擎的实际退役。
     *
     * @param origin 需认证的 HTTPS 源站。
     * @param tcpRetirement 记录底层拨号退役结果的凭据。
     * @param guardWire 为新建 TCP 传输附加所有权保护的回调。
     * @param registerRetirementCheck 在创建引擎前登记原生退役核验函数的回调。
     * @param options 认证过程使用的期限和取消选项。
     * @return 受保护的已认证 HTTP/1.1 传输。
     * @throws HttpAssemblyException 目标不是 HTTPS 源站。
     * @throws TlsException 握手、身份验证或协议选择失败。
     * @throws IOException 传输失败、操作取消或超过期限。
     */
    protected func assembleGuardedWithTcpRetirement(origin: HttpOrigin, tcpRetirement: TcpDialRetirement,
        guardWire: (HttpDuplex) -> HttpDuplex, registerRetirementCheck: (() -> Unit) -> Unit,
        options: IOOptions): HttpDuplex {
        let retirement = tlsClientRetirement(admission)
        registerRetirementCheck(retirement.requireNativeRetirement)
        assembleCharged(origin, options,
            HttpTlsOpening(guardWire: Some(guardWire), tcpRetirement: Some(tcpRetirement)), retirement)
    }

    private func assembleCharged(origin: HttpOrigin, options: IOOptions, opening: HttpTlsOpening,
        retirement: TlsConnectRetirement): HttpDuplex {
        let use = admission.map {lease => lease.openUse()}
        let wire = try {
            channel.openHttp11(origin, options, retirement, opening)
        } catch (failure: Exception) {
            opening.fail(use, retirement);
            throw failure
        } catch (failure: Error) {
            opening.fail(use, retirement);
            throw failure
        }
        handOffAdmission(use, Some(retirement), wire)
    }

    /**
     * 在既有隧道上认证 HTTP/1.1，创建引擎前注册退役检查。
     *
     * @param origin 需认证的 HTTPS 源站。
     * @param wire 已建立的双工传输。
     * @param registerRetirementCheck 在创建引擎前登记原生退役核验函数的回调。
     * @param options 认证过程使用的期限和取消选项。
     * @return 绑定目标身份的安全双工传输。
     * @throws HttpAssemblyException 目标不是 HTTPS 源站。
     * @throws TlsException 握手、身份验证或协议选择失败。
     * @throws IOException 传输失败、操作取消或超过期限。
     */
    public func authenticateTunnel(origin: HttpOrigin, wire: HttpDuplex, registerRetirementCheck: (() -> Unit) -> Unit,
        options: IOOptions): HttpDuplex {
        channel.authenticateSupplied(origin, wire, registerRetirementCheck, options, admission).duplex
    }
}

/**
 * 仅在 TLS 明确选定 h2 后交付安全传输，不降级到 HTTP/1.1 或明文先验模式。
 */
public class Http2TlsConnector <: HttpTunnelSecuringAssembly {
    private let channel: AuthenticatedHttpChannel
    private var admission: ?HttpTlsRouteLease = None

    /**
     * 配置严格的 h2 客户端上下文并借用提供方和拨号器。
     *
     * @param provider 借用的 TLS 提供方。
     * @param context 与协议角色匹配的客户端 TLS 上下文。
     * @param dialer 借用的 TCP 拨号器。
     * @param resolver 可选名称解析器，默认不指定。
     * @param timeouts 网络分阶段超时策略，默认 NetworkTimeoutPolicy()。
     * @param observer 借用的网络观察者，默认不启用。
     * @param race 可选 TCP 竞速拨号策略，默认不指定。
     * @throws IllegalArgumentException ALPN 列表或可选性不符合该角色。
     */
    public init(provider: TlsProvider, context: TlsClientContext, dialer: TcpDialer, resolver!: ?Resolver = None,
        timeouts!: NetworkTimeoutPolicy = NetworkTimeoutPolicy(), observer!: ?NetworkObserver = None,
        race!: ?TcpRacePolicy = None) {
        let connector = TcpConnector(dialer, resolver: resolver, timeouts: timeouts, observer: observer, race: race)
        channel = AuthenticatedHttpChannel(provider, context, connector, timeouts, TlsHttpProfile.ExplicitHttp2)
    }

    /**
     * 沿用拨号器的时钟。
     *
     * @return 解释连接期限的时钟。
     */
    public prop clock: Clock {
        get() {
            channel.clock
        }
    }

    /**
     * 声明每次握手都必须实际协商的协议。
     *
     * @return 协议名 h2。
     */
    public prop negotiatedProtocol: String {
        get() {
            "h2"
        }
    }

    func bindAdmission(lease: HttpTlsRouteLease): Unit {
        admission = Some(lease)
    }

    /**
     * 为目标建立并验证 h2 传输。
     *
     * @param origin 需认证的 HTTPS 源站。
     * @param options 本次操作的截止时间和取消选项，默认使用 IOOptions()。
     * @param connectionLimits HTTP/2 连接资源限制，默认 Http2ConnectionLimits()。
     * @return 调用方须在作用域中启动并终结的 HTTP/2 连接。
     * @throws HttpAssemblyException 目标不是 HTTPS 源站。
     * @throws TlsException 握手、身份验证或协议选择失败。
     * @throws IOException 传输失败、操作取消或超过期限。
     */
    public func connect(
        origin: HttpOrigin,
        options!: IOOptions = IOOptions(),
        connectionLimits!: Http2ConnectionLimits = Http2ConnectionLimits()
    ): Http2Connection {
        let wire = assemble(origin, options: options)
        checkedH2(wire, options, {=> Http2Connection.client(wire, connectionLimits: connectionLimits)})
    }

    /**
     * 为自行创建连接的连接池提供传输，拒绝缺失的 ALPN 选择。
     *
     * @param origin 需认证的 HTTPS 源站。
     * @param options 本次操作的截止时间和取消选项，默认使用 IOOptions()。
     * @return 已验证的 h2 双工传输。
     * @throws HttpAssemblyException 目标不是 HTTPS 源站。
     * @throws TlsException 握手、身份验证或协议选择失败。
     * @throws IOException 传输失败、操作取消或超过期限。
     */
    public func assemble(origin: HttpOrigin, options!: IOOptions = IOOptions()): HttpDuplex {
        match (admission) {
            case Some(lease) =>
                let retirement = TlsConnectRetirement(lease.claimEngine)
                let opening = HttpTlsOpening()
                let use = Some(lease.openUse())
                let wire = try {
                    channel.openHttp2(origin, options, retirement, opening)
                } catch (failure: Exception) {
                    opening.fail(use, retirement);
                    throw failure
                } catch (failure: Error) {
                    opening.fail(use, retirement);
                    throw failure
                }
                handOffAdmission(use, Some(retirement), wire)
            case None => channel.openHttp2(origin, options)
        }
    }

    /**
     * 在既有隧道上严格协商 h2，创建引擎前注册退役检查。
     *
     * @param origin 需认证的 HTTPS 源站。
     * @param wire 已建立的双工传输。
     * @param registerRetirementCheck 在创建引擎前登记原生退役核验函数的回调。
     * @param options 认证过程使用的期限和取消选项。
     * @return 仅在协商成功后交付的 h2 传输。
     * @throws HttpAssemblyException 目标不是 HTTPS 源站。
     * @throws TlsException 握手、身份验证或协议选择失败。
     * @throws IOException 传输失败、操作取消或超过期限。
     */
    public func authenticateTunnel(origin: HttpOrigin, wire: HttpDuplex, registerRetirementCheck: (() -> Unit) -> Unit,
        options: IOOptions): HttpDuplex {
        channel.authenticateSupplied(origin, wire, registerRetirementCheck, options, admission).duplex
    }
}

// The use keeps the credential alive during a dial. It is not permission to
// enter the native factory if the issuing lease was sealed in the meantime.
private func tlsClientRetirement(admission: ?HttpTlsRouteLease): TlsConnectRetirement {
    if (let Some(lease) <- admission) {
        return TlsConnectRetirement(lease.claimEngine)
    }
    TlsConnectRetirement()
}

private func checkedH2(wire: HttpDuplex, options: IOOptions, create: () -> Http2Connection): Http2Connection {
    try {
        options.checkActive(wire.clock)
        create()
    } catch (error: Exception) {
        discard(wire.resource);
        throw error
    } catch (error: Error) {
        discard(wire.resource);
        throw error
    }
}

/*
 * The three ALPN profiles Oros can build. `ExplicitHttp11` and `ExplicitHttp2`
 * keep one required protocol each; `Selected` is the h2-first pair whose
 * outcome may be either implementation. A profile is checked against the
 * context before any I/O, so a context can never negotiate a protocol no branch
 * consumes.
 */
enum TlsHttpProfile {
    | ExplicitHttp11
    | ExplicitHttp2
    | Selected

    /* Value equality so the channel can key on the profile without matching twice. */
    operator func ==(other: TlsHttpProfile): Bool {
        match ((this, other)) {
            case (ExplicitHttp11, ExplicitHttp11) => true
            case (ExplicitHttp2, ExplicitHttp2) => true
            case (Selected, Selected) => true
            case _ => false
        }
    }
}

private func validateHttpProfile(profile: TlsHttpProfile, offered: Array<String>): Unit {
    match (profile) {
        case TlsHttpProfile.ExplicitHttp11 =>
            if (!(offered.isEmpty() || (offered.size == 1 && offered[0] == "http/1.1"))) {
                throw IllegalArgumentException("TLS assembly requires ALPN http/1.1")
            }
        case TlsHttpProfile.ExplicitHttp2 =>
            if (offered.size != 1 || offered[0] != "h2") {
                throw IllegalArgumentException("TLS assembly requires ALPN h2")
            }
        case TlsHttpProfile.Selected =>
            if (offered.size != 2 || offered[0] != "h2" || offered[1] != "http/1.1") {
                throw IllegalArgumentException(
                    "TLS protocol selection requires the h2-first ALPN profile [\"h2\", \"http/1.1\"]")
            }
    }
}

private func checkedHttpAlpn(profile: TlsHttpProfile, context: TlsClientContext): Array<String> {
    let offered = context.alpnProtocols()
    validateHttpProfile(profile, offered)
    if (profile == TlsHttpProfile.Selected && !context.alpnOptional) {
        throw IllegalArgumentException("TLS protocol selection requires a context built with optionalAlpnSelection()")
    }
    if (!(profile == TlsHttpProfile.Selected) && context.alpnOptional) {
        throw IllegalArgumentException("explicit ALPN assemblies require a strict ALPN context")
    }
    offered
}

private func referenceFor(origin: HttpOrigin): TlsReferenceIdentity {
    if (!origin.isSecure) {
        throw HttpAssemblyException(HttpAssemblyErrorCode.InvalidOrigin, "TLS assembly requires an https origin")
    }
    let host = origin.endpointHost
    match (IPAddress.tryParse(host)) {
        case Some(address) => TlsReferenceIdentity.ip(address)
        case None => TlsReferenceIdentity.dns(host)
    }
}

/* One completed handshake and the stage budget still in force. */
class SecureHandshake {
    let session: TlsSession
    let expectedIdentity: ?String
    let options: IOOptions
    init(session: TlsSession, expectedIdentity: ?String, options: IOOptions) {
        this.session = session
        this.expectedIdentity = expectedIdentity
        this.options = options
    }
}

private class AuthenticatedHttpChannel {
    private let handshaker: HttpTlsHandshaker
    private let connector: TcpConnector

    init(provider: TlsProvider, context: TlsClientContext, connector: TcpConnector, timeouts: NetworkTimeoutPolicy,
        profile: TlsHttpProfile) {
        handshaker = HttpTlsHandshaker(provider, context, timeouts, profile)
        this.connector = connector
    }

    public prop clock: Clock {
        get() {
            connector.clock
        }
    }

    /* Explicit HTTP/1.1: one required protocol, with the documented empty-offer
     * tolerance. Never yields an `h2` duplex. */
    func openHttp11(origin: HttpOrigin, options: IOOptions): HttpDuplex {
        let handshake = openSession(origin, options)
        authenticatedDuplex(handshake.session, handshake.expectedIdentity, "http/1.1", handshaker.tolerateAbsentAlpn,
            handshake.options)
    }

    /* The same opening with retirement evidence. The receipt registers before
     * any engine exists and is completed by the session's real release, so an
     * admitted caller can settle on proof instead of guessing. */
    func openHttp11(origin: HttpOrigin, options: IOOptions, retirement: TlsConnectRetirement,
        opening: HttpTlsOpening): HttpDuplex {
        let handshake = openSession(origin, options, retirement: retirement, ownedOpening: opening)
        authenticatedDuplex(handshake.session, handshake.expectedIdentity, "http/1.1", handshaker.tolerateAbsentAlpn,
            handshake.options, retirement: retirement)
    }

    /* Explicit HTTP/2: absence is not accepted, because a peer that selects
     * nothing did not agree to speak `h2`. */
    func openHttp2(origin: HttpOrigin, options: IOOptions): HttpDuplex {
        let handshake = openSession(origin, options)
        authenticatedDuplex(handshake.session, handshake.expectedIdentity, "h2", false, handshake.options)
    }

    func openHttp2(origin: HttpOrigin, options: IOOptions, retirement: TlsConnectRetirement,
        opening: HttpTlsOpening): HttpDuplex {
        let handshake = openSession(origin, options, retirement: retirement, ownedOpening: opening)
        authenticatedDuplex(handshake.session, handshake.expectedIdentity, "h2", false, handshake.options,
            retirement: retirement)
    }

    /* H2-first selection: the handshake decides, and only a selection this
     * client offered is routed. */
    func select(origin: HttpOrigin, options: IOOptions): HttpTlsProtocolSelection {
        /* One receipt per selector call: it is the native-half evidence the
         * caller can query after a refusal, and it never stands in for the
         * Direct/TCP stop below. */
        let retirement = TlsConnectRetirement()
        let handshake = openSession(origin, options, retirement: retirement)
        let session = handshake.session
        try {
            let info = verifiedHandshake(session, handshake.expectedIdentity)
            let protocol = selectedHttpProtocol(info.negotiatedAlpn)
            handshake.options.checkActive(session.clock)
            HttpTlsProtocolSelection(origin, protocol, info, secureDuplex(session), retirement)
        } catch (error: Exception) {
            retireSelection(session, retirement, error)
        } catch (error: Error) {
            failSelection(session, retirement, error)
        }
    }

    /* Resolve, dial and authenticate once; the caller owns the session. */
    func openSession(origin: HttpOrigin, options: IOOptions, retirement!: ?TlsConnectRetirement = None,
        ownedOpening!: ?HttpTlsOpening = None): SecureHandshake {
        let opening = if (let Some(existing) <- ownedOpening) {
            existing
        } else {
            HttpTlsOpening()
        }
        try {
            let reference = referenceFor(origin)
            let connection = if (let Some(witness) <- opening.tcpRetirement) {
                connector.connect(origin.endpointHost, UInt16(origin.port), witness, options: options)
            } else {
                connector.connect(origin.endpointHost, UInt16(origin.port), options: options)
            }
            let direct = connection.views.direct
            opening.unconsumed = Some(direct)
            let raw = HttpDuplex.of(direct)
            let wire = opening.guardWire(raw)
            let budget = handshaker.budget(options, wire.clock)
            handshaker.onWire(origin, reference, wire, budget, retirement: retirement, opening: opening)
        } catch (failure: Exception) {
            if (ownedOpening.isNone()) {
                opening.fail(None, retirement)
            }
            throw failure
        } catch (failure: Error) {
            if (ownedOpening.isNone()) {
                opening.fail(None, retirement)
            }
            throw failure
        }
    }

    func authenticateSupplied(origin: HttpOrigin, wire: HttpDuplex, register: (() -> Unit) -> Unit, options: IOOptions,
        admission: ?HttpTlsRouteLease): HttpAuthenticatedSelection {
        handshaker.authenticateSupplied(origin, wire, register, options, admission)
    }
}

// All TLS profiles share the same configured handshake over a guarded wire.
// This owner has no resolver or dialer, including when used through CONNECT.
class HttpTlsHandshaker {
    private let provider: TlsProvider
    private let context: TlsClientContext
    let policy: NetworkTimeoutPolicy
    private let role: TlsHttpProfile
    let tolerateAbsentAlpn: Bool

    init(provider: TlsProvider, context: TlsClientContext, policy: NetworkTimeoutPolicy, role: TlsHttpProfile) {
        let offered = checkedHttpAlpn(role, context)
        this.role = role
        tolerateAbsentAlpn = role == TlsHttpProfile.ExplicitHttp11 && offered.isEmpty()
        this.provider = provider
        this.context = context
        this.policy = policy
    }

    // The caller owns the one raw acquisition and registers its independent native receipt.
    func authenticateSupplied(origin: HttpOrigin, wire: HttpDuplex, register: (() -> Unit) -> Unit, options: IOOptions,
        admission: ?HttpTlsRouteLease): HttpAuthenticatedSelection {
        let retirement = tlsClientRetirement(admission)
        let use = admission.map {lease => lease.openUse()}
        authenticateWire(origin, wire, register, options, use, retirement, retirement.requireNativeRetirement)
    }

    /* The prepared path: the pool already activated this generation's pin and
     * supplies the opening's original authority. Both are read by the claim
     * this receipt carries, immediately before the provider's factory.
     *
     * The registered check is this exact attempt's, not a native-only half:
     * the pool's rollback must not report the generation retired while this
     * attempt's counted use is still outstanding. */
    func authenticatePrepared(origin: HttpOrigin, wire: HttpDuplex, register: (() -> Unit) -> Unit, options: IOOptions,
        use: HttpTlsUse, retirement: TlsConnectRetirement,
        check: () -> Unit): HttpAuthenticatedSelection {
        authenticateWire(origin, wire, register, options, Some(use), retirement, check)
    }

    private func authenticateWire(origin: HttpOrigin, wire: HttpDuplex, register: (() -> Unit) -> Unit,
        options: IOOptions, use: ?HttpTlsUse, retirement: TlsConnectRetirement,
        registered: () -> Unit): HttpAuthenticatedSelection {
        let opening = HttpTlsOpening(unconsumed: Some(wire.resource))
        let handshake = try {
            if (role == TlsHttpProfile.Selected) {
                let stage = budget(options, wire.clock)
                register(registered)
                onWire(origin, referenceFor(origin), wire, stage, retirement: Some(retirement), opening: opening)
            } else {
                register(registered)
                let reference = referenceFor(origin)
                onWire(origin, reference, wire, budget(options, wire.clock), retirement: Some(retirement),
                    opening: opening)
            }
        } catch (failure: Exception) {
            opening.fail(use, retirement);
            throw failure
        } catch (failure: Error) {
            opening.fail(use, retirement);
            throw failure
        }
        try {
            finishSupplied(handshake, use, retirement)
        } catch (failure: Exception) {
            retireRejectedHandshake(handshake.session, use, retirement);
            throw failure
        } catch (failure: Error) {
            retireRejectedHandshake(handshake.session, use, retirement);
            throw failure
        }
    }

    private func retireRejectedHandshake(session: TlsSession, use: ?HttpTlsUse,
        retirement: TlsConnectRetirement): Unit {
        discardSession(session)
        if (!(role == TlsHttpProfile.Selected)) {
            recordFailure(Some(retirement))
        }
        admissionAfterFailure(use, Some(retirement))
    }

    private func finishSupplied(handshake: SecureHandshake, use: ?HttpTlsUse,
        retirement: TlsConnectRetirement): HttpAuthenticatedSelection {
        let session = handshake.session
        let info = verifiedHandshake(session, handshake.expectedIdentity)
        let protocol = match (role) {
            case TlsHttpProfile.Selected => selectedHttpProtocol(info.negotiatedAlpn)
            case TlsHttpProfile.ExplicitHttp11 =>
                requireHttpAlpn(info.negotiatedAlpn, "http/1.1", tolerateAbsentAlpn)
                HttpTlsProtocol.Http11
            case TlsHttpProfile.ExplicitHttp2 =>
                requireHttpAlpn(info.negotiatedAlpn, "h2", false)
                HttpTlsProtocol.Http2
        }
        handshake.options.checkActive(session.clock)
        let wire = admittedDuplex(use, Some(retirement), secureDuplex(session, retirement: Some(retirement)))
        match (protocol) {
            case HttpTlsProtocol.Http11 => HttpAuthenticatedSelection.Http1(wire)
            case HttpTlsProtocol.Http2 => HttpAuthenticatedSelection.Http2(wire)
        }
    }

    /* The handshake stage budget for a wire that already exists. */
    func budget(options: IOOptions, clock: Clock): IOOptions {
        let stage = NetworkBudget(clock, options: options, policy: policy).forStage(NetworkStage.TlsHandshake)
        stage.options.checkActive(clock)
        stage.options
    }

    // Passing the precomputed arguments to connect transfers the raw owner.
    func onWire(origin: HttpOrigin, reference: TlsReferenceIdentity, wire: HttpDuplex, options: IOOptions,
        retirement!: ?TlsConnectRetirement = None, opening!: HttpTlsOpening): SecureHandshake {
        let sni = match (reference) {
            case TlsReferenceIdentity.Dns(name) => Some(name)
            case TlsReferenceIdentity.Ip(_) => None<String>
        }
        let peerPort = Some(UInt16(origin.port))
        let terminal = checkedCiphertextTerminal(wire.resource)
        let expected = Some(reference.text)
        options.checkActive(wire.clock)
        opening.transfer()
        let session = TlsSession
            .connect(provider, context, reference, wire.reader, wire.writer, terminal, serverName: sni,
                peerPort: peerPort, options: options, retirement: retirement)
        try {
            SecureHandshake(session, expected, options)
        } catch (failure: Exception) {
            discardSession(session);
            throw failure
        } catch (failure: Error) {
            discardSession(session);
            throw failure
        }
    }
}

// A successful stop passed to TLS includes any HTTP wrapper's physical
// verdict, without a reverse dependency from oros.tls to HTTP.
private func checkedCiphertextTerminal(resource: DirectResource): DirectResource {
    if (let Some(evidence) <- (resource as HttpPhysicalRetirementEvidence)) {
        return VerifiedCiphertextTerminal(resource, evidence)
    }
    resource
}

private class VerifiedCiphertextTerminal <: DirectResource {
    private let terminal: DirectResource
    private let evidence: HttpPhysicalRetirementEvidence

    init(terminal: DirectResource, evidence: HttpPhysicalRetirementEvidence) {
        this.terminal = terminal
        this.evidence = evidence
    }

    public prop clock: Clock {
        get() {
            terminal.clock
        }
    }
    public func isClosed(): Bool {
        evidence.physicalRetirementConfirmed()
    }

    public func close(options!: IOOptions): Unit {
        terminal.close(options: options)
        requirePhysicalStop()
    }

    public func abort(): Unit {
        terminal.abort()
        requirePhysicalStop()
    }

    private func requirePhysicalStop(): Unit {
        if (!evidence.physicalRetirementConfirmed()) {
            throw IllegalStateException("TLS ciphertext transport retirement was not confirmed")
        }
    }
}

/*
 * A refused selection must retire both halves and must not report either as
 * the other. `TlsSession.abort` releases the engine once (proven through the
 * receipt) and stops the Direct transport once; a refused stop is recorded in
 * `transportStopFailure` and surfaced here instead of being folded into the
 * selection failure.
 *
 * Wirestack kept these apart too: its handshaker aborted the transport with
 * `AbortReason.ProtocolFailure` and rethrew the original error.
 */
private func retireSelection(session: TlsSession, retirement: TlsConnectRetirement, primary: Exception): Nothing {
    // Check native evidence even if abort already reported a Direct failure.
    var refusal: ?() -> Nothing = None
    try {
        session.abort()
    } catch (failure: Exception) {
        refusal = Some({=> throw failure})
    } catch (failure: Error) {
        refusal = Some({=> throw failure})
    }
    try {
        retirement.requireNativeRetirement()
    } catch (failure: Exception) {
        if (refusal.isNone()) {
            refusal = Some({=> throw failure})
        }
    } catch (failure: Error) {
        if (refusal.isNone()) {
            refusal = Some({=> throw failure})
        }
    }
    if (refusal.isNone() && let Some(error) <- session.transportStopFailure) {
        refusal = Some({=> throw error})
    }
    if (let Some(raise) <- refusal) {
        throw HttpTlsSelectionRetirementFailure(primary, raise)
    }
    throw primary
}

/* An Error is not an Exception: it keeps its own identity and is rethrown after
 * the same one-shot retirement attempt. */
private func failSelection(session: TlsSession, retirement: TlsConnectRetirement, primary: Error): Nothing {
    try {
        try {
            session.abort()
        } catch (_: Exception) {} catch (_: Error) {}
        retirement.requireNativeRetirement()
    } catch (_: Exception) {} catch (_: Error) {}
    throw primary
}

func verifiedHandshake(session: TlsSession, expected: ?String): TlsHandshakeInfo {
    let info = session
        .handshakeInfo()
        .getOrThrow({
            => TlsException(TlsErrorCode.UnsupportedCapability, "provider does not attest its handshake")
        })
    if (expected.isSome() && info.verifiedReferenceIdentity != expected) {
        throw TlsException(TlsErrorCode.IdentityMismatch, "provider did not authenticate this origin")
    }
    info
}

/* The validated post-handshake step for one explicitly pinned protocol. */
private func authenticatedDuplex(session: TlsSession, expected: ?String, protocol: String, allowAbsent: Bool,
    options: IOOptions, retirement!: ?TlsConnectRetirement = None): HttpDuplex {
    try {
        let info = verifiedHandshake(session, expected)
        requireHttpAlpn(info.negotiatedAlpn, protocol, allowAbsent)
        options.checkActive(session.clock)
        secureDuplex(session, retirement: retirement)
    } catch (error: Exception) {
        discardSession(session);
        recordFailure(retirement);
        throw error
    } catch (error: Error) {
        discardSession(session);
        recordFailure(retirement);
        throw error
    }
}

private func requireHttpAlpn(negotiated: ?String, protocol: String, allowAbsent: Bool): Unit {
    if (negotiated != Some(protocol) && !(allowAbsent && negotiated.isNone())) {
        throw TlsException(TlsErrorCode.NoSharedAlpn, "TLS peer did not negotiate ${protocol}")
    }
}

/* A refused post-handshake step still leaves a release to prove; the next
 * `requireNativeRetirement` reports whatever the session could not finish. */
private func recordFailure(retirement: ?TlsConnectRetirement): Unit {
    match (retirement) {
        case Some(receipt) => try {
            receipt.requireNativeRetirement()
        } catch (_: Exception) {} catch (_: Error) {}
        case None => ()
    }
}

/* One stream, three capabilities: the session is the reader, the writer and the
 * terminal, so no second transport object is introduced. */
func secureDuplex(session: TlsSession, retirement!: ?TlsConnectRetirement = None): HttpDuplex {
    let stream = SecureStream(session, retirement)
    HttpDuplex(stream, stream, stream)
}

private class SecureStream <: DirectReader & DirectWriter & DirectResource & HttpPhysicalRetirementRecovery {
    private let session: TlsSession
    private let retirement: ?TlsConnectRetirement
    init(session: TlsSession, retirement: ?TlsConnectRetirement) {
        this.session = session
        this.retirement = retirement
    }
    public prop clock: Clock {
        get() {
            session.clock
        }
    }
    public func read(destination: Array<Byte>, options!: IOOptions): Int64 {
        session.read(destination, options: options)
    }
    public func write(source: ByteView, options!: IOOptions): Int64 {
        session.write(source, options: options)
    }
    public func close(options!: IOOptions): Unit {
        session.close(options: options)
    }
    public func abort(): Unit {
        session.abort()
    }
    public func isClosed(): Bool {
        session.isClosed()
    }
    /* The TLS session's own record: engine released *and* the underlying
     * duplex really stopped. A wrapper close alone is not this proof. */
    public func physicalRetirementConfirmed(): Bool {
        if (let Some(receipt) <- retirement) {
            return receipt.combinedRetirementConfirmed()
        }
        session.physicalRetirementConfirmed()
    }

    public func retryPhysicalRetirement(): Bool {
        if (let Some(receipt) <- retirement) {
            return receipt.retryCombinedRetirement()
        }
        session.physicalRetirementConfirmed()
    }
}

// A secondary cleanup failure cannot replace the validation/acquisition exception.
func discard(resource: DirectResource): Unit {
    try {
        resource.abort()
    } catch (_: Exception) {} catch (_: Error) {}
}

func discardSession(session: TlsSession): Unit {
    try {
        session.abort()
    } catch (_: Exception) {} catch (_: Error) {}
}
