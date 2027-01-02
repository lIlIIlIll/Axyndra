package oros.net

import oros.time.MonotonicInstant

/* Adapted for Oros from Wirestack src/{network_event,network_error,operation_context}.cj at
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0).
 * Secret-safe event values only: use the Oros stage and monotonic instant. */
/**
 * 关联网络观察事件的追踪标识，调用方应避免写入敏感信息。
 */
public struct NetworkTraceContext {
    /**
     * 跨事件的追踪标识。
     *
     * @return 最多 128 字节的非空字符串。
     */
    public let traceId: String
    /**
     * 同一追踪内的跨度标识。
     *
     * @return 最多 128 字节，未指定时为空串。
     */
    public let spanId: String

    /**
     * 校验两个标识的字节长度并保留原文。
     *
     * @param traceId 非空追踪标识，最多 128 字节。
     * @param spanId 跨度标识，最多 128 字节，默认为空串。
     * @throws IllegalArgumentException 追踪标识为空或任一标识超过 128 字节。
     */
    public init(traceId: String, spanId!: String = "") {
        if (traceId.isEmpty()) {
            throw IllegalArgumentException("traceId must not be empty")
        }
        if (traceId.size > 128 || spanId.size > 128) {
            throw IllegalArgumentException("trace identifiers must not exceed 128 bytes")
        }
        this.traceId = traceId
        this.spanId = spanId
    }
}

/**
 * 标注观察事件或传输失败所处的网络环节。
 */
public enum NetworkPhase {
    /**
     * 查询域名与地址记录。
     */
    | Dns
    /**
     * 选择待连接的候选地址。
     */
    | AddressSelection
    /**
     * 建立 TCP 连接。
     */
    | TcpConnect
    /**
     * 从 TCP 字节流读取。
     */
    | TcpRead
    /**
     * 向 TCP 字节流写入。
     */
    | TcpWrite
    /**
     * 终结底层传输。
     */
    | TransportClose
    /**
     * 通过代理建立隧道。
     */
    | ProxyConnect
    /**
     * 协商 TLS 会话。
     */
    | TlsHandshake
    /**
     * 读取 TLS 保护的数据。
     */
    | TlsRead
    /**
     * 写入 TLS 保护的数据。
     */
    | TlsWrite
    /**
     * 处理 HTTP 首部。
     */
    | HttpHeaders
    /**
     * 传输 HTTP 正文。
     */
    | HttpBody
    /**
     * 从连接池获取可用连接。
     */
    | PoolAcquire
    /**
     * 服务端监听与接收连接。
     */
    | ServerAccept
    /**
     * 发送一条数据报。
     */
    | DatagramSend
    /**
     * 接收一条数据报。
     */
    | DatagramReceive
    /**
     * 操作 Unix 域套接字。
     */
    | UnixSocket
    /**
     * 操作原始套接字。
     */
    | RawSocket
}

/**
 * 网络失败原因分类，与底层 I/O 类别和原生状态分别记录。
 */
public enum NetworkErrorCode {
    /**
     * 名称解析失败，未进一步分类。
     */
    | Resolve
    /**
     * 查询的名称不存在。
     */
    | NameNotFound
    /**
     * 名称存在但没有请求的记录。
     */
    | NoData
    /**
     * 发生临时解析故障。
     */
    | TemporaryFailure
    /**
     * 名称不符合解析要求。
     */
    | InvalidName
    /**
     * 地址族不受支持。
     */
    | UnsupportedFamily
    /**
     * 目标拒绝建立连接。
     */
    | ConnectRefused
    /**
     * 目标网络不可达。
     */
    | NetworkUnreachable
    /**
     * 目标主机不可达。
     */
    | HostUnreachable
    /**
     * 已建立的连接被复位。
     */
    | ConnectionReset
    /**
     * 写入时管道或连接已断开。
     */
    | BrokenPipe
    /**
     * 操作期限已到。
     */
    | TimedOut
    /**
     * 操作被取消。
     */
    | Cancelled
    /**
     * 所用资源已关闭。
     */
    | Closed
    /**
     * 请求绑定的地址已占用。
     */
    | AddressInUse
    /**
     * 系统拒绝访问权限。
     */
    | PermissionDenied
    /**
     * 操作所需资源已耗尽。
     */
    | ResourceExhausted
    /**
     * 与在途操作发生并发冲突。
     */
    | ConcurrentOperation
    /**
     * 预期数据读取完成前遇到流结束。
     */
    | UnexpectedEof
    /**
     * 所需网络能力不受支持。
     */
    | Unsupported
    /**
     * 底层系统操作失败。
     */
    | SystemFailure
    /**
     * 当前状态不允许该操作。
     */
    | InvalidState
    /**
     * 操作参数无效。
     */
    | InvalidArgument
    /**
     * 载荷无法放入单条数据报。
     */
    | MessageTooLarge
    /**
     * 操作要求已连接的默认对端。
     */
    | NotConnected
}

/**
 * 网络请求、协议尝试和资源生命周期中的观察点。
 */
public enum NetworkEventKind {
    /**
     * 开始名称解析。
     */
    | DnsStarted
    /**
     * 结束名称解析，未运行时可标记 NotExecuted。
     */
    | DnsCompleted
    /**
     * 开始一次候选地址拨号。
     */
    | ConnectAttemptStarted
    /**
     * 结束一次候选地址尝试。
     */
    | ConnectAttemptCompleted
    /**
     * 已向调用方移交可用 TCP 绑定，竞速时落选任务已退役。
     */
    | TcpConnected
    /**
     * 代理隧道已建立。
     */
    | ProxyTunnelEstablished
    /**
     * 开始 TLS 握手。
     */
    | TlsHandshakeStarted
    /**
     * TLS 握手阶段结束。
     */
    | TlsHandshakeCompleted
    /**
     * 已取得供 HTTP 使用的连接。
     */
    | HttpConnectionAcquired
    /**
     * 已释放本次 HTTP 连接占用。
     */
    | HttpConnectionReleased
    /**
     * 已打开 HTTP/2 流。
     */
    | Http2StreamOpened
    /**
     * 已关闭 HTTP/2 流。
     */
    | Http2StreamClosed
    /**
     * 物理连接已关闭。
     */
    | ConnectionClosed
    /**
     * stage 指定的阶段实际开始。
     */
    | StageStarted
    /**
     * stage 指定的阶段实际完成或失败。
     */
    | StageCompleted
    /**
     * 逻辑请求开始，客户端在接纳前报告。
     */
    | RequestStarted
    /**
     * 逻辑请求终结，跨多次重试只报告一次。
     */
    | RequestCompleted
    /**
     * 开始一次协议尝试。
     */
    | AttemptStarted
    /**
     * 一次协议尝试已产生响应头或失败。
     */
    | AttemptCompleted
    /**
     * 返回的响应正文开始其生命周期。
     */
    | BodyStarted
    /**
     * 正文因消费完毕、关闭或失败而终结。
     */
    | BodyCompleted
    /**
     * 物理连接停止接纳新交换，等待已有工作结束。
     */
    | ConnectionDraining
    /**
     * 新的 TLS 或解析器配置代次已发布。
     */
    | ConfigurationRotated
    /**
     * 实际开始等待本地协议流控额度。
     */
    | LocalBackpressureStarted
    /**
     * 本地协议流控额度等待结束。
     */
    | LocalBackpressureCompleted
}

/**
 * 一次被观察操作的进度或结果。
 */
public enum NetworkEventOutcome {
    /**
     * 操作已经开始，尚无终态。
     */
    | Started
    /**
     * 被观察操作正常完成，不保证其后续步骤成功。
     */
    | Succeeded
    /**
     * 被观察操作失败。
     */
    | Failed
    /**
     * 本次使用已有资源。
     */
    | Reused
    /**
     * 本次占用已释放。
     */
    | Released
    /**
     * 资源已被丢弃，不再复用。
     */
    | Discarded
    /**
     * 该阶段没有执行，例如复用连接时跳过 DNS 与 TLS。
     */
    | NotExecuted
}

/**
 * 已证实到期的有效预算归属。
 */
public enum NetworkTimeoutReason {
    /**
     * 调用方或实例的总绝对期限到期。
     */
    | TotalDeadline
    /**
     * 阶段上限严格缩短总期限且已经到期。
     */
    | StageLimit
}

/**
 * 用于关联请求、连接和尝试的结构化事件，不携带 URL、首部或正文。
 */
public struct NetworkEvent {
    /**
     * 生命周期观察点。
     *
     * @return 发生的网络事件类型。
     */
    public let kind: NetworkEventKind
    /**
     * 操作进度或结果。
     *
     * @return 该事件对应的状态。
     */
    public let outcome: NetworkEventOutcome
    /**
     * 调用方提供的追踪上下文。
     *
     * @return 未提供时为 None。
     */
    public let trace: ?NetworkTraceContext
    /**
     * 所处网络环节。
     *
     * @return 不适用时为 None。
     */
    public let phase: ?NetworkPhase
    /**
     * 分类后的失败原因。
     *
     * @return 未分类时为 None。
     */
    public let errorCode: ?NetworkErrorCode
    /**
     * 观察器内的连接标识。
     *
     * @return 可提前预留，否则在 TCP 移交时分配；未分配时为 None。
     */
    public let connectionId: ?Int64
    /**
     * 跨尝试共享的逻辑请求标识。
     *
     * @return 未关联请求时为 None。
     */
    public let requestId: ?Int64
    /**
     * 单次协议或拨号尝试标识。
     *
     * @return 未关联尝试时为 None。
     */
    public let attemptId: ?Int64
    /**
     * 同一连接内的 HTTP/2 流标识。
     *
     * @return 未关联流时为 None。
     */
    public let streamId: ?Int64
    /**
     * 从 1 开始的拨号候选位置。
     *
     * @return 不适用时为 None，不等于从零开始的计划序号。
     */
    public let connectionAttemptIndex: ?Int64
    /**
     * 当前操作阶段。
     *
     * @return 不适用时为 None。
     */
    public let stage: ?NetworkStage
    /**
     * 已证实到期的有效预算归属。
     *
     * @return 原生或汇总超时无法归因时为 None。
     */
    public let timeoutReason: ?NetworkTimeoutReason
    /**
     * 曾缩短期限的阶段。
     *
     * @return 不一定是失败阶段，未缩短时为 None。
     */
    public let timeoutStage: ?NetworkStage
    /**
     * 事件发出时的单调时刻。
     *
     * @return 未记录发出时间时为 None。
     */
    public let occurredAt: ?MonotonicInstant

    /**
     * 组装一次网络观察，校验已提供的关联标识和候选位置。
     *
     * @param kind 生命周期观察点。
     * @param outcome 操作进度或结果。
     * @param trace 调用方提供的追踪上下文，默认 None。
     * @param phase 所处网络环节，默认 None。
     * @param errorCode 分类后的失败原因，默认 None。
     * @param connectionId 观察器内的连接标识，默认 None。
     * @param requestId 跨尝试共享的逻辑请求标识，默认 None。
     * @param attemptId 单次协议或拨号尝试标识，默认 None。
     * @param streamId 同一连接内的 HTTP/2 流标识，默认 None。
     * @param connectionAttemptIndex 从 1 开始的拨号候选位置，默认 None。
     * @param stage 当前操作阶段，默认 None。
     * @param timeoutReason 已证实到期的有效预算归属，默认 None。
     * @param timeoutStage 曾缩短期限的阶段，默认 None。
     * @param occurredAt 事件发出时的单调时刻，默认 None。
     * @throws IllegalArgumentException 连接、请求、尝试、流的标识或候选位置不为正。
     */
    public init(kind: NetworkEventKind, outcome: NetworkEventOutcome,
        trace!: ?NetworkTraceContext = None<NetworkTraceContext>,
        phase!: ?NetworkPhase = None<NetworkPhase>, errorCode!: ?NetworkErrorCode = None<NetworkErrorCode>,
        connectionId!: ?Int64 = None<Int64>, requestId!: ?Int64 = None<Int64>,
        attemptId!: ?Int64 = None<Int64>, streamId!: ?Int64 = None<Int64>,
        connectionAttemptIndex!: ?Int64 = None<Int64>,
        stage!: ?NetworkStage = None<NetworkStage>,
        timeoutReason!: ?NetworkTimeoutReason = None<NetworkTimeoutReason>,
        timeoutStage!: ?NetworkStage = None<NetworkStage>,
        occurredAt!: ?MonotonicInstant = None<MonotonicInstant>
    ) {
        requireNetworkCorrelationId(connectionId)
        requireNetworkCorrelationId(requestId)
        requireNetworkCorrelationId(attemptId)
        requireNetworkCorrelationId(streamId)
        requireNetworkCorrelationId(connectionAttemptIndex)
        this.kind = kind; this.outcome = outcome; this.trace = trace
        this.phase = phase; this.errorCode = errorCode; this.connectionId = connectionId
        this.requestId = requestId
        this.attemptId = attemptId
        this.streamId = streamId
        this.connectionAttemptIndex = connectionAttemptIndex
        this.stage = stage
        this.timeoutReason = timeoutReason
        this.timeoutStage = timeoutStage
        this.occurredAt = occurredAt
    }
}

/**
 * 接收只含结构化诊断信息的网络事件。
 */
public interface NetworkEventSink {
    /**
     * 在资源所有者的锁外接收事件；实现应及时返回，不阻塞网络进度。
     *
     * @param event 不含 URL、首部、正文或秘密字段的单条事件。
     */
    func emit(event: NetworkEvent): Unit
}

internal func requireNetworkCorrelationId(identifier: ?Int64): Unit {
    if (let Some(value) <- identifier) {
        if (value <= 0) { throw IllegalArgumentException("network correlation identifiers must be positive") }
    }
}
