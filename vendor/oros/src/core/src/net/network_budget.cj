package oros.net

import oros.io.IOOptions
import oros.time.Clock

/* Adapted from Wirestack src/{operation_context,deadline}.cj at
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0).
 * Network stages own policy and attribution only. The endpoint's clock,
 * cancellation and inherited stop remain the authority for the actual I/O. */
/**
 * 可独立限制时长的网络操作阶段。
 */
public enum NetworkStage {
    /**
     * 等待请求接纳。
     */
    | RequestAdmission
    /**
     * 从连接池获取连接。
     */
    | ConnectionPool
    /**
     * 解析主机名。
     */
    | Dns
    /**
     * 尝试整组 TCP 目标。
     */
    | TcpConnect
    /**
     * 建立代理隧道。
     */
    | ProxyConnect
    /**
     * 完成 TLS 握手。
     */
    | TlsHandshake
    /**
     * 写入请求。
     */
    | RequestWrite
    /**
     * 等待响应头。
     */
    | ResponseHeaders
    /**
     * 响应正文读取空闲。
     */
    | BodyReadIdle
    /**
     * 流读取空闲。
     */
    | StreamReadIdle
}

/**
 * 为各网络阶段设置可选的正时长上限；阶段限额不会延长父级期限。
 */
public struct NetworkTimeoutPolicy {
    private let requestAdmission: ?Duration
    private let connectionPool: ?Duration
    private let dns: ?Duration
    private let tcpConnect: ?Duration
    private let proxyConnect: ?Duration
    private let tlsHandshake: ?Duration
    private let requestWrite: ?Duration
    private let responseHeaders: ?Duration
    private let bodyReadIdle: ?Duration
    private let streamReadIdle: ?Duration

    /**
     * 配置各阶段的相对时长，未指定的阶段沿用父级预算。
     *
     * @param requestAdmission 等待请求接纳的时长上限，默认 None。
     * @param connectionPool 从连接池获取连接的时长上限，默认 None。
     * @param dns 解析主机名的时长上限，默认 None。
     * @param tcpConnect 尝试整组 TCP 目标的时长上限，默认 None。
     * @param proxyConnect 建立代理隧道的时长上限，默认 None。
     * @param tlsHandshake 完成 TLS 握手的时长上限，默认 None。
     * @param requestWrite 写入请求的时长上限，默认 None。
     * @param responseHeaders 等待响应头的时长上限，默认 None。
     * @param bodyReadIdle 响应正文读取空闲的时长上限，默认 None。
     * @param streamReadIdle 流读取空闲的时长上限，默认 None。
     * @throws IllegalArgumentException 任一显式上限不大于零。
     */
    public init(requestAdmission!: ?Duration = None, connectionPool!: ?Duration = None,
        dns!: ?Duration = None, tcpConnect!: ?Duration = None, proxyConnect!: ?Duration = None,
        tlsHandshake!: ?Duration = None, requestWrite!: ?Duration = None, responseHeaders!: ?Duration = None,
        bodyReadIdle!: ?Duration = None, streamReadIdle!: ?Duration = None) {
        this.requestAdmission = positiveCap(requestAdmission)
        this.connectionPool = positiveCap(connectionPool)
        this.dns = positiveCap(dns)
        this.tcpConnect = positiveCap(tcpConnect)
        this.proxyConnect = positiveCap(proxyConnect)
        this.tlsHandshake = positiveCap(tlsHandshake)
        this.requestWrite = positiveCap(requestWrite)
        this.responseHeaders = positiveCap(responseHeaders)
        this.bodyReadIdle = positiveCap(bodyReadIdle)
        this.streamReadIdle = positiveCap(streamReadIdle)
    }

    /**
     * 查询策略中单独配置的限额，不计算剩余时间。
     *
     * @param stage 要检查的网络阶段。
     * @return 该阶段的正时长上限，未配置时为 None。
     */
    public func cap(stage: NetworkStage): ?Duration {
        match (stage) {
            case RequestAdmission => requestAdmission
            case ConnectionPool => connectionPool
            case Dns => dns
            case TcpConnect => tcpConnect
            case ProxyConnect => proxyConnect
            case TlsHandshake => tlsHandshake
            case RequestWrite => requestWrite
            case ResponseHeaders => responseHeaders
            case BodyReadIdle => bodyReadIdle
            case StreamReadIdle => streamReadIdle
        }
    }
}

private func positiveCap(cap: ?Duration): ?Duration {
    if (let Some(value) <- cap) {
        if (value <= Duration.Zero) { throw IllegalArgumentException("Network stage caps must be positive") }
    }
    cap
}

/**
 * 在同一时钟和取消上下文中逐层缩短截止时间。并列阶段从根预算派生，子等待从所在阶段派生，不创建定时器或任务。
 */
public struct NetworkBudget {
    /**
     * 当前阶段应传给 I/O 的选项。
     *
     * @return 保留取消上下文和有效期限的选项。
     */
    public let options: IOOptions
    /**
     * 最后严格缩短期限的阶段。
     *
     * @return 未发生阶段缩短时为 None。
     */
    public let deadlineStage: ?NetworkStage
    private let clock: Clock
    private let policy: NetworkTimeoutPolicy

    /**
     * 校验时钟并建立根预算，初始期限不归属于任何阶段。
     *
     * @param clock 与调用方期限同域的端点时钟。
     * @param options 调用方的取消和截止选项，默认使用 IOOptions()。
     * @param policy 阶段时长上限，默认不另设上限。
     */
    public init(clock: Clock, options!: IOOptions = IOOptions(), policy!: NetworkTimeoutPolicy = NetworkTimeoutPolicy()) {
        options.checkClock(clock)
        this.clock = clock
        this.options = options
        this.policy = policy
        this.deadlineStage = None
    }

    private init(parent: NetworkBudget, options: IOOptions, owner: NetworkStage) {
        this.clock = parent.clock
        this.options = options
        this.policy = parent.policy
        this.deadlineStage = Some(owner)
    }

    func trackingDeadline(): NetworkBudget {
        let tracked = options.trackingDeadline()
        if (let Some(owner) <- deadlineStage) {
            return NetworkBudget(this, tracked, owner)
        }
        NetworkBudget(clock, options: tracked, policy: policy)
    }

    /**
     * 以当前时刻加阶段上限与父级期限中的较早者作为有效期限，相等时不改变归属。
     *
     * @param stage 即将进入的阶段。
     * @return 期限严格缩短时归属于新阶段的预算，否则沿用原预算。
     */

    public func forStage(stage: NetworkStage): NetworkBudget {
        if (let Some(duration) <- policy.cap(stage)) {
            let child = options.withTimeout(duration, clock)
            if (child.deadline == options.deadline) { return this }
            return NetworkBudget(this, child, stage)
        }
        this
    }
}
