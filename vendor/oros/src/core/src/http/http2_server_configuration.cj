package oros.http

/**
 * 明文及 TLS 服务端共享的 HTTP/2 限制与可选能力。
 */
public struct Http2ServerConfiguration {
    /**
     * 记录每条连接使用的接收及协议限制。
     * @return 每条连接使用的接收及协议限制。
     */
    public let connectionLimits: Http2ConnectionLimits
    /**
     * 记录可选的连接健康检查策略。
     * @return 可选的连接健康检查策略。
     */
    public let healthPolicy: ?Http2HealthPolicy
    /**
     * 记录是否通告支持扩展 CONNECT。
     * @return 是否通告支持扩展 CONNECT。
     */
    public let allowExtendedConnect: Bool
    /**
     * 记录是否允许服务端推送。
     * @return 是否允许服务端推送。
     */
    public let allowPush: Bool
    /**
     * 记录服务端共用的出站缓冲额度。
     * @return 服务端共用的出站缓冲额度。
     */
    public let outboundLimits: Http2OutboundLimits

    /**
     * 配置服务端 HTTP/2 协议能力。
     * @param connectionLimits 连接限制，默认 Http2ConnectionLimits()。
     * @param healthPolicy 健康检查策略，默认无。
     * @param allowExtendedConnect 默认不通告扩展 CONNECT。
     * @param allowPush 默认不推送。
     * @param outboundLimits 默认服务端发送额度，DATA 总量 63 MiB，单所有者 16 MiB。
     * @throws IllegalArgumentException 开启推送但每请求推送上限为零。
     */
    public init(connectionLimits!: Http2ConnectionLimits = Http2ConnectionLimits(), healthPolicy!: ?Http2HealthPolicy = None,
        allowExtendedConnect!: Bool = false, allowPush!: Bool = false,
        outboundLimits!: Http2OutboundLimits = Http2OutboundLimits.serverDefault()) {
        if (allowPush && connectionLimits.maxPushesPerRequest == 0u32) {
            throw IllegalArgumentException("HTTP/2 Push requires positive configured limits")
        }
        this.connectionLimits = connectionLimits
        this.healthPolicy = healthPolicy
        this.allowExtendedConnect = allowExtendedConnect
        this.allowPush = allowPush
        this.outboundLimits = outboundLimits
    }
}

enum Http2ConnectionFeatures {
    | Client(?Http2HealthPolicy, ?Http2PushReception, ?(Http2OutboundLedger, Http2OutboundOwner))
    | Server(Http2ServerConfiguration, ?HttpServerGeneration)
}
