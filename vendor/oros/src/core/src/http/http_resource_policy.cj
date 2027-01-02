package oros.http

import oros.time.MonotonicInstant

/**
 * 同类资源在组、源站和具体路由上的三级容量。
 */
public struct HttpResourceCaps {
    /**
     * 记录组内该类资源的总额度。
     * @return 组内该类资源的总额度。
     */
    public let total: Int64
    /**
     * 记录单个源站跨路由的额度。
     * @return 单个源站跨路由的额度。
     */
    public let perOrigin: Int64
    /**
     * 记录每个源站及所选代理组合的额度。
     * @return 每个源站及所选代理组合的额度。
     */
    public let perRoute: Int64

    /**
     * 设置从路由到全组逐级不减的上限。
     * @param total 全组额度，至多 65536。
     * @param perOrigin 单源站额度，不超过总额度。
     * @param perRoute 单路由正额度，不超过单源站额度。
     * @throws IllegalArgumentException 未满足范围或层次约束。
     */
    public init(total: Int64, perOrigin: Int64, perRoute: Int64) {
        if (perRoute < 1 || perRoute > perOrigin || perOrigin > total || total > 65536) {
            throw IllegalArgumentException("Invalid HTTP resource caps")
        }
        this.total = total
        this.perOrigin = perOrigin
        this.perRoute = perRoute
    }
}

/**
 * 共享连接、完整请求及本地 HTTP/2 流的限制，不为纯等待者创建所有者行。
 */
public class HttpResourcePolicy {
    /**
     * 记录连接槽位的分层限制。
     * @return 连接槽位的分层限制。
     */
    public let connections: HttpResourceCaps
    /**
     * 记录完整逻辑请求的分层限制。
     * @return 完整逻辑请求的分层限制。
     */
    public let requests: HttpResourceCaps
    /**
     * 记录本地打开的 HTTP/2 流的分层限制。
     * @return 本地打开的 HTTP/2 流的分层限制。
     */
    public let streams: HttpResourceCaps
    /**
     * 记录非空源站和所选代理组合的数量上限。
     * @return 非空源站和所选代理组合的数量上限。
     */
    public let maximumOwners: Int64

    /**
     * 配置组内共享的三类资源及所有者上限。
     * @param connections 连接限制。
     * @param requests 请求限制。
     * @param streams 本地流限制。
     * @param maximumOwners 最多同时保留的非空路由行数。
     * @throws IllegalArgumentException 所有者上限不在 1 至 65536。
     */
    public init(connections: HttpResourceCaps, requests: HttpResourceCaps, streams: HttpResourceCaps,
        maximumOwners: Int64) {
        if (maximumOwners < 1 || maximumOwners > 65536) {
            throw IllegalArgumentException("Invalid HTTP resource owner limit")
        }
        this.connections = connections
        this.requests = requests
        this.streams = streams
        this.maximumOwners = maximumOwners
    }

    func caps(kind: HttpResourceKind): HttpResourceCaps {
        match (kind) {
            case Connection => connections
            case HttpResourceKind.Request => requests
            case Stream => streams
        }
    }
}

/**
 * 按全组、源站或路由汇总的当前占用与峰值。
 */
public struct HttpResourceCounts {
    /**
     * 记录已预留的连接槽位数。
     * @return 已预留的连接槽位数。
     */
    public let reservedConnections: Int64
    /**
     * 记录已激活且仍计费的连接数。
     * @return 已激活且仍计费的连接数。
     */
    public let activeConnections: Int64
    /**
     * 记录仍占额度的逻辑请求数。
     * @return 仍占额度的逻辑请求数。
     */
    public let activeRequests: Int64
    /**
     * 记录已预留的本地流槽位数。
     * @return 已预留的本地流槽位数。
     */
    public let reservedStreams: Int64
    /**
     * 记录已激活的本地流数。
     * @return 已激活的本地流数。
     */
    public let activeStreams: Int64
    /**
     * 记录连接占用峰值。
     * @return 连接占用峰值。
     */
    public let highWaterConnections: Int64
    /**
     * 记录请求占用峰值。
     * @return 请求占用峰值。
     */
    public let highWaterRequests: Int64
    /**
     * 记录本地流占用峰值。
     * @return 本地流占用峰值。
     */
    public let highWaterStreams: Int64

    init(row: HttpResourceRow) {
        reservedConnections = row.connections - row.liveConnections
        activeConnections = row.liveConnections
        activeRequests = row.requests
        reservedStreams = row.streams - row.liveStreams
        activeStreams = row.liveStreams
        highWaterConnections = row.peakConnections
        highWaterRequests = row.peakRequests
        highWaterStreams = row.peakStreams
    }
}

/**
 * 一个源站跨不同代理路径的资源使用量。
 */
public struct HttpOriginUsage {
    /**
     * 记录聚合计数对应的敏感源站标识。
     * @return 聚合计数对应的敏感源站标识。
     */
    public let origin: String
    /**
     * 记录当前源站跨路径统计。
     * @return 当前源站跨路径统计。
     */
    public let counts: HttpResourceCounts

    init(key: HttpOriginKey, row: HttpResourceRow) {
        origin = canonicalMeterOrigin(key)
        counts = HttpResourceCounts(row)
    }
}

/**
 * 一个源站和代理组合的资源使用量。
 */
public struct HttpRouteUsage {
    /**
     * 记录路由对应的敏感源站标识。
     * @return 路由对应的敏感源站标识。
     */
    public let origin: String
    /**
     * 记录选中的代理标识，直连为 None。
     * @return 选中的代理标识，直连为 None。
     */
    public let proxy: ?String
    /**
     * 记录当前路由的资源统计。
     * @return 当前路由的资源统计。
     */
    public let counts: HttpResourceCounts

    init(key: HttpResourceKey, row: HttpResourceRow) {
        origin = canonicalMeterOrigin(key.origin)
        proxy = key.proxy
        counts = HttpResourceCounts(row)
    }
}

private func canonicalMeterOrigin(key: HttpOriginKey): String {
    let scheme = if (key.secure) { "https" } else { "http" }
    "${scheme}://${key.host}:${key.port}"
}

/**
 * 接纳组原子快照；数组无序、独立且归调用方，源站和代理标识应保密，行消失时对应峰值失效。
 */
public struct HttpResourceSnapshot {
    /**
     * 记录使用系统单调时钟采样的时刻。
     * @return 使用系统单调时钟采样的时刻。
     */
    public let sampledAt: MonotonicInstant
    /**
     * 记录接纳组是否已停止新授权。
     * @return 接纳组是否已停止新授权。
     */
    public let isSealed: Bool
    /**
     * 记录组内当前的等待者数量。
     * @return 组内当前的等待者数量。
     */
    public let waiting: Int64
    /**
     * 记录组内全部资源占用与峰值。
     * @return 组内全部资源占用与峰值。
     */
    public let total: HttpResourceCounts
    /**
     * 记录按非空源站汇总的独立数组。
     * @return 按非空源站汇总的独立数组。
     */
    public let origins: Array<HttpOriginUsage>
    /**
     * 记录按非空路由汇总的独立数组。
     * @return 按非空路由汇总的独立数组。
     */
    public let routes: Array<HttpRouteUsage>

    init(at: MonotonicInstant, state: HttpAdmissionSnapshot, total: HttpResourceCounts,
        origins: Array<HttpOriginUsage>, routes: Array<HttpRouteUsage>) {
        sampledAt = at
        isSealed = state.isSealed
        waiting = state.waiting
        this.total = total
        this.origins = origins
        this.routes = routes
    }
}
