/* Adapted from Wirestack src/network_pool_snapshot.cj at
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0). */
package oros.net

import oros.time.MonotonicInstant

/**
 * 单个连接池所有者的计数，不含端点、首部或标识。排空中的连接可能仍计入租用或连接中数量。
 */
public struct NetworkConnectionPoolSnapshot {
    /**
     * 正在租用的连接数。
     *
     * @return 采样时的非负正在租用的连接数。
     */
    public let leasedConnections: Int64
    /**
     * 空闲连接数。
     *
     * @return 采样时的非负空闲连接数。
     */
    public let idleConnections: Int64
    /**
     * 正在建立的连接数。
     *
     * @return 采样时的非负正在建立的连接数。
     */
    public let connectingConnections: Int64
    /**
     * 排队等待的请求数。
     *
     * @return 采样时的非负排队等待的请求数。
     */
    public let queuedRequests: Int64
    /**
     * 活跃协议流数。
     *
     * @return 采样时的非负活跃协议流数。
     */
    public let activeStreams: Int64
    /**
     * 预留的协议流数。
     *
     * @return 采样时的非负预留的协议流数。
     */
    public let reservedStreams: Int64
    /**
     * 已停止接纳但尚未退役的连接数。
     *
     * @return 采样时的非负已停止接纳但尚未退役的连接数。
     */
    public let drainingConnections: Int64
    /**
     * 标记本次计数的采样时间。
     *
     * @return 所有者时钟上的单调时刻。
     */
    public let sampledAt: MonotonicInstant

    /**
     * 校验并记录同一所有者的连接和协议流占用。
     *
     * @param sampledAt 计数采样的单调时刻。
     * @param leasedConnections 正在租用的连接数，默认 0。
     * @param idleConnections 空闲连接数，默认 0。
     * @param connectingConnections 正在建立的连接数，默认 0。
     * @param queuedRequests 排队等待的请求数，默认 0。
     * @param activeStreams 活跃协议流数，默认 0。
     * @param reservedStreams 预留的协议流数，默认 0。
     * @param drainingConnections 已停止接纳但尚未退役的连接数，默认 0。
     * @throws IllegalArgumentException 任一计数为负。
     */
    public init(sampledAt: MonotonicInstant, leasedConnections!: Int64 = 0, idleConnections!: Int64 = 0,
        connectingConnections!: Int64 = 0, queuedRequests!: Int64 = 0, activeStreams!: Int64 = 0,
        reservedStreams!: Int64 = 0, drainingConnections!: Int64 = 0) {
        if (leasedConnections < 0 || idleConnections < 0 || connectingConnections < 0 || queuedRequests < 0 ||
            activeStreams < 0 || reservedStreams < 0 || drainingConnections < 0) {
            throw IllegalArgumentException("Network connection pool snapshot counts must not be negative")
        }
        this.sampledAt = sampledAt
        this.leasedConnections = leasedConnections
        this.idleConnections = idleConnections
        this.connectingConnections = connectingConnections
        this.queuedRequests = queuedRequests
        this.activeStreams = activeStreams
        this.reservedStreams = reservedStreams
        this.drainingConnections = drainingConnections
    }

    /**
     * 逐项累加同一时钟域中不同所有者的计数，不构成跨所有者的原子观测。
     *
     * @param other 另一所有者在同一时钟域中的样本。
     * @return 采用两个采样时刻中较晚者的汇总快照。
     */
    public func combinedWith(other: NetworkConnectionPoolSnapshot): NetworkConnectionPoolSnapshot {
        let latest = if (other.sampledAt - sampledAt > Duration.Zero) { other.sampledAt } else { sampledAt }
        NetworkConnectionPoolSnapshot(latest, leasedConnections: leasedConnections + other.leasedConnections,
            idleConnections: idleConnections + other.idleConnections,
            connectingConnections: connectingConnections + other.connectingConnections,
            queuedRequests: queuedRequests + other.queuedRequests, activeStreams: activeStreams + other.activeStreams,
            reservedStreams: reservedStreams + other.reservedStreams,
            drainingConnections: drainingConnections + other.drainingConnections)
    }
}
