package oros.http

import std.deriving.Derive
import std.sync.Mutex

/**
 * 单个监听器的协议接纳授权，服务端装配负责发布，连接只持有代际标识。
 */
public class HttpServerAdmission {
    let outbound: Http2OutboundLedger
    let secure: Bool
    private let gate = Mutex()
    private var active: UInt64 = 1
    private var securityCutoff: UInt64 = 0
    private var stopped = false

    /**
     * 建立监听器共享的接纳与发送额度。
     * @param outboundLimits HTTP/2 出站限制，默认服务端配置。
     * @param secure 是否使用安全传输，默认否。
     */
    public init(outboundLimits!: Http2OutboundLimits = Http2OutboundLimits.serverDefault(), secure!: Bool = false) {
        outbound = Http2OutboundLedger(outboundLimits, listener: true)
        this.secure = secure
    }

    /**
     * 读取当前发布的代际。
     * @return 绑定本监听器的代际标识。
     */
    public func current(): HttpServerGeneration {
        synchronized(gate) { HttpServerGeneration(this, active) }
    }

    /**
     * 原子发布下一代和可选安全撤销界限，不在发布锁中调用协议或应用回调。
     * @param expected 预期的当前代号。
     * @param security 为真时同时撤销所有旧代，否则只停止旧代的新交换。
     * @return 新发布的代际。
     * @throws IllegalStateException 已撤销、预期代号不匹配或代号耗尽。
     */
    public func publish(expected: UInt64, security!: Bool): HttpServerGeneration {
        synchronized(gate) {
            if (stopped || active != expected || active == UInt64.Max) {
                throw IllegalStateException("HTTP server generation cannot be published")
            }
            active++
            if (security) { securityCutoff = active }
            HttpServerGeneration(this, active)
        }
    }

    /**
     * 永久撤销所有代际并禁止继续发布。
     */
    public func revoke(): Unit { synchronized(gate) { stopped = true } }

    func stateOf(id: UInt64): HttpServerGenerationState {
        synchronized(gate) {
            if (stopped || id < securityCutoff) { HttpServerGenerationState.Revoked }
            else if (id == active) { HttpServerGenerationState.Accepting }
            else { HttpServerGenerationState.Draining }
        }
    }
}

/**
 * 在 TCP 接纳时固定的代际标识，状态随后续发布变化。
 */
public struct HttpServerGeneration {
    private let admission: HttpServerAdmission
    /**
     * 记录本次接纳所属的代号。
     * @return 本次接纳所属的代号。
     */
    public let id: UInt64

    init(admission: HttpServerAdmission, id: UInt64) {
        this.admission = admission
        this.id = id
    }

    /**
     * 按当前发布及安全撤销界限检查权限。
     * @return 接纳中、仅排空或已撤销。
     */
    public func state(): HttpServerGenerationState { admission.stateOf(id) }

    func outboundLedger(): Http2OutboundLedger { admission.outbound }
    func outboundIsSecure(): Bool { admission.secure }
}

/**
 * 服务端连接所在代际的请求接纳状态。
 */
@Derive[Equatable]
public enum HttpServerGenerationState {
    /** 当前代际，允许接纳新请求。 */ | Accepting /** 停止新交换，允许已接纳请求完成。 */ | Draining /** 已撤销，既有视图也不再授权。 */ | Revoked
}
