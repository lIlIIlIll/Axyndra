package oros.http

import oros.io.IOOptions
import std.deriving.Derive
import std.sync.Monitor

/**
 * 约束预先准备的客户端安全绑定可用于哪类连接池。
 */
@Derive[Equatable]
public enum HttpClientSecurityRole { /** 仅用于 HTTP/1.1 连接池。 */ | Http1 /** 仅用于 HTTP/2 连接池。 */ | Http2 /** 认证后在 HTTP/1.1 和 HTTP/2 之间选择。 */ | Adaptive }

/**
 * 单次物理连接的开启许可，TLS 提供方须紧邻实际引擎工厂调用前检查，而非仅在准备或唤醒时检查。
 */
public class HttpClientSecurityStart {
    private let authority: HttpConfigurationFence

    init(authority: HttpConfigurationFence) { this.authority = authority }

    /**
     * 核实池及所选配置仍允许创建引擎。
     * @throws IOException 权限已撤销时报 Closed，未传输字节。
     */
    public func requireOpen(): Unit { authority.requireOpen() }
}

/**
 * 离线校验后保留的单次安全绑定。只提交给匹配池一次或主动丢弃；发布被拒时归还预留，不因此退役源配置。
 */
public class HttpClientSecurityBinding {
    /**
     * 记录绑定可服务的协议角色。
     * @return 绑定可服务的协议角色。
     */
    public let role: HttpClientSecurityRole
    /**
     * 记录安全提供方准备的上下文版本。
     * @return 安全提供方准备的上下文版本。
     */
    public let contextVersion: UInt64
    private let pin: HttpClientSecurityPin
    private let release: () -> Unit
    private let authenticate: (HttpOrigin, HttpDuplex, HttpClientSecurityStart, (() -> Unit) -> Unit, IOOptions) ->
        HttpAuthenticatedSelection
    private let gate = Monitor()
    private var available = true

    /**
     * 将预留与认证过程关联，传输由池取得。
     * @param role 允许发布到的协议池角色。
     * @param contextVersion 已校验上下文的版本。
     * @param pin 此绑定保留的临时使用资格。
     * @param release 归还资格和相关资源的回调。
     * @param authenticate 在给定源站和传输上检查开启许可、登记退役检查并按 I/O 预算完成认证的回调。
     */
    public init(role: HttpClientSecurityRole, contextVersion: UInt64, pin: HttpClientSecurityPin,
        release: () -> Unit, authenticate: (HttpOrigin, HttpDuplex, HttpClientSecurityStart, (() -> Unit) -> Unit,
            IOOptions) -> HttpAuthenticatedSelection) {
        this.role = role
        this.contextVersion = contextVersion
        this.pin = pin
        this.release = release
        this.authenticate = authenticate
    }

    /**
     * 归还未使用的预留，不撤销已提交给池的有效资格。
     */
    public func discard(): Unit { if (take()) { release() } }

    func claim(): Unit {
        if (!take()) { throw IllegalStateException("The prepared TLS binding has already been used") }
    }

    private func take(): Bool {
        synchronized(gate) {
            if (!available) { return false }
            available = false
            true
        }
    }

    func activate(): Unit { pin.activate() }
    func retire(): Unit { release() }

    func onWire(origin: HttpOrigin, wire: HttpDuplex, retirement: HttpAssemblyRetirement, authority: HttpConfigurationFence,
        options: IOOptions): HttpAuthenticatedSelection {
        authenticate(origin, wire, HttpClientSecurityStart(authority), retirement.trackSecurity, options)
    }
}
