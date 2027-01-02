/* Physical limits and the public observation of a shared HTTP/2 pool. */

package oros.http

/**
 * 控制 HTTP/2 物理连接、排队、出站字节和可选请求额度。
 */
public class Http2PoolPolicy {
    /**
     * 记录全池的连接数上限。
     * @return 全池的连接数上限。
     */
    public let maximumConnections: Int64
    /**
     * 记录单源站的连接数上限。
     * @return 单源站的连接数上限。
     */
    public let maximumConnectionsPerOrigin: Int64
    /**
     * 记录等待可用连接或流的人数上限。
     * @return 等待可用连接或流的人数上限。
     */
    public let maximumWaiters: Int64
    /**
     * 记录空闲连接可保留的时间。
     * @return 空闲连接可保留的时间。
     */
    public let idleTimeout: Duration
    /**
     * 记录单条连接用于接纳的最长寿命。
     * @return 单条连接用于接纳的最长寿命。
     */
    public let connectionLifetime: Duration
    /**
     * 记录跨池内连接共享的发送缓冲限制。
     * @return 跨池内连接共享的发送缓冲限制。
     */
    public let outboundLimits: Http2OutboundLimits
    /**
     * 记录完整请求计数策略，None 不启用。
     * @return 完整请求计数策略，None 不启用。
     */
    public let requests: ?HttpRequestPolicy
    let group: ?HttpAdmissionGroup

    /**
     * 在基础策略上设置逻辑请求额度。
     * @param requests 新的请求策略。
     * @param base 保留连接、共享组及出站限制，默认新建基础策略。
     */
    public init(requests: HttpRequestPolicy, base!: Http2PoolPolicy = Http2PoolPolicy()) {
        this(base, Some(requests), base.group)
    }

    /**
     * 为严格或自适应客户端绑定共享接纳，不改变 DATA 或请求限制。
     * @param group 共享接纳组。
     * @param base 默认新建的基础策略。
     * @throws IllegalArgumentException 基础策略已绑定组。
     */
    public init(group: HttpAdmissionGroup, base!: Http2PoolPolicy = Http2PoolPolicy()) {
        this(base, base.requests, Some(group))
        if (base.group.isSome()) { throw IllegalArgumentException("HTTP/2 admission group already bound") }
    }

    private init(base: Http2PoolPolicy, requests: ?HttpRequestPolicy, group: ?HttpAdmissionGroup) {
        maximumConnections = base.maximumConnections
        maximumConnectionsPerOrigin = base.maximumConnectionsPerOrigin
        maximumWaiters = base.maximumWaiters
        idleTimeout = base.idleTimeout
        connectionLifetime = base.connectionLifetime
        outboundLimits = base.outboundLimits
        this.requests = requests
        this.group = group
    }

    /**
     * 配置物理连接和出站预算。
     * @param maximumConnections 总连接数，默认 128。
     * @param maximumConnectionsPerOrigin 单源站连接数，默认 16。
     * @param maximumWaiters 等待人数，默认 256，零不排队。
     * @param idleTimeout 默认 90 秒。
     * @param connectionLifetime 默认 600 秒。
     * @param outboundLimits 出站缓冲限制，默认客户端配置。
     * @throws IllegalArgumentException 总数不在 1 至 65536、单源站数非正或超过总数、队列不在零至 65536 或任一时长非正。
     */
    public init(maximumConnections!: Int64 = 128, maximumConnectionsPerOrigin!: Int64 = 16,
        maximumWaiters!: Int64 = 256, idleTimeout!: Duration = 90 * Duration.second,
        connectionLifetime!: Duration = 600 * Duration.second,
        outboundLimits!: Http2OutboundLimits = Http2OutboundLimits()) {
        if (maximumConnections < 1 || maximumConnections > 65536 || maximumConnectionsPerOrigin < 1 ||
            maximumConnectionsPerOrigin > maximumConnections || maximumWaiters < 0 || maximumWaiters > 65536 ||
            idleTimeout <= Duration.Zero || connectionLifetime <= Duration.Zero) {
            throw IllegalArgumentException("Invalid HTTP/2 pool limits")
        }
        this.maximumConnections = maximumConnections
        this.maximumConnectionsPerOrigin = maximumConnectionsPerOrigin
        this.maximumWaiters = maximumWaiters
        this.idleTimeout = idleTimeout
        this.connectionLifetime = connectionLifetime
        this.outboundLimits = outboundLimits
        requests = None
        group = None
    }
}

/**
 * HTTP/2 池各连接阶段及并发流占用快照。
 */
public struct Http2PoolSnapshot {
    /**
     * 记录正在建立的连接数。
     * @return 正在建立的连接数。
     */
    public let connecting: Int64
    /**
     * 记录可继续接纳流的连接数。
     * @return 可继续接纳流的连接数。
     */
    public let reusable: Int64
    /**
     * 记录不再接纳新流、正在排空的连接数。
     * @return 不再接纳新流、正在排空的连接数。
     */
    public let draining: Int64
    /**
     * 记录处于隔离状态的连接数。
     * @return 处于隔离状态的连接数。
     */
    public let quarantined: Int64
    /**
     * 记录已占用的流租约数。
     * @return 已占用的流租约数。
     */
    public let streamLeases: Int64
    /**
     * 记录采样时仍可用的流槽位数。
     * @return 采样时仍可用的流槽位数。
     */
    public let availableStreams: Int64
    /**
     * 记录等待接纳的人数。
     * @return 等待接纳的人数。
     */
    public let waiting: Int64

    init(connecting: Int64, reusable: Int64, draining: Int64, quarantined: Int64,
        streamLeases: Int64, availableStreams: Int64, waiting: Int64) {
        this.connecting = connecting
        this.reusable = reusable
        this.draining = draining
        this.quarantined = quarantined
        this.streamLeases = streamLeases
        this.availableStreams = availableStreams
        this.waiting = waiting
    }
}
