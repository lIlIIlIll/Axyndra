/*
 * Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea,
 * src/internal/http2/goaway.cj, under Apache-2.0. Modified for Oros: final
 * package `oros.http.h2`; the write scheduler is absent from this slice, so
 * drain and cleanup return the frames to emit rather than enqueueing them.
 * Listener registration remains bounded by the concurrent stream limit.
 */
internal package oros.http.h2

import std.collection.ArrayList
import std.sync.{AtomicBool, Monitor}

/**
 * 由请求所有者实现的 GOAWAY 通知接口，不得阻塞连接读取循环。
 */
public interface Http2GoAwayListener {
    /**
     * 接收请求未被处理的判定，回调中不应等待连接读取方。
     *
     * @param evidence 该请求相对排空边界的处理证据。
     */
    func connectionGoAway(evidence: Http2GoAwayRetryEvidence): Unit
}

/**
 * 允许移除某一请求的 GOAWAY 监听。
 */
public class Http2GoAwayRegistration {
    private let manager: Http2GoAwayManager
    private let streamId: Http2StreamId
    private let removed = AtomicBool(false)

    internal init(manager: Http2GoAwayManager, streamId: Http2StreamId) {
        this.manager = manager
        this.streamId = streamId
    }

    /**
     * 注销该监听，不再参与后续排空通知。
     */
    public func unregister(): Unit {
        if (removed.compareAndSwap(false, true)) { manager.unregister(streamId) }
    }
}

/**
 * 将新准入的流与对应的通知登记一起移交。
 */
public class Http2GoAwayStreamAdmission {
    /**
     * 定位新开请求流。
     *
     * @return 已登记的流状态机。
     */
    public let stream: Http2StreamStateMachine
    /**
     * 提供请求结束时的注销入口。
     *
     * @return 该流对应的监听登记。
     */
    public let registration: Http2GoAwayRegistration

    internal init(stream: Http2StreamStateMachine, registration: Http2GoAwayRegistration) {
        this.stream = stream
        this.registration = registration
    }
}

/**
 * 应用对端 GOAWAY 后的唤醒及额度归还结果。
 */
public class Http2GoAwayAcceptance {
    /**
     * 统计本次需通知的请求。
     *
     * @return 已触发通知的登记数。
     */
    public let notified: Int64
    private let ownedOutbound: Array<Http2Frame>

    /**
     * 列出清理未处理流后应归还的额度。
     *
     * @return 待发送控制帧的数组副本。
     */
    public prop outbound: Array<Http2Frame> { get() { ownedOutbound.clone() } }

    /**
     * 记录通知数量并复制回写列表。
     *
     * @param notified 已通知请求方的数量。
     * @param outbound 按发送顺序排列的回写帧。
     */
    public init(notified: Int64, outbound: Array<Http2Frame>) {
        this.notified = notified
        ownedOutbound = outbound.clone()
    }
}

/**
 * 协调新流准入、未处理流清理和重试依据；监听有界，回调在锁外执行。
 */
public class Http2GoAwayManager {
    private let machine: Http2ConnectionStateMachine
    private let registry: Http2StreamRegistry
    private let flow: Http2FlowController
    private let listenerLimit: Int64
    private let gate = Monitor()
    private let listeners = ArrayList<Http2GoAwayListenerEntry>()
    private var remote: ?Http2GoAway = None<Http2GoAway>

    /**
     * 统计尚未移除的监听。
     *
     * @return 当前登记的请求监听数。
     */
    public prop activeListenerCount: Int64 { get() { synchronized(gate) { listeners.size } } }
    /**
     * 查询协调器已应用的排空边界。
     *
     * @return 最近接受的 GOAWAY，尚无则为 None。
     */
    public prop remoteGoAway: ?Http2GoAway { get() { synchronized(gate) { remote } } }
    /**
     * 检查连接是否处于开放阶段，不保证仍有容量。
     *
     * @return 允许尝试新开流时为 true。
     */
    public prop acceptingNewStreams: Bool {
        get() {
            synchronized(gate) {
                match (machine.phase) { case Http2ConnectionPhase.Open => true; case _ => false }
            }
        }
    }

    /**
     * 关联同一连接的协议状态、流登记表和流控账户。
     *
     * @param machine 驱动连接接收和排空的状态机。
     * @param registry 当前连接的流登记表。
     * @param flow 同一连接的流控器。
     * @param limits HTTP/2 资源限额，默认 Http2Limits()。
     */
    public init(
        machine: Http2ConnectionStateMachine,
        registry: Http2StreamRegistry,
        flow: Http2FlowController,
        limits!: Http2Limits = Http2Limits()
    ) {
        this.machine = machine
        this.registry = registry
        this.flow = flow
        listenerLimit = Int64(limits.maxConcurrentStreams)
    }

    /**
     * 原子开立流生命周期和流控状态，并登记有界通知。
     *
     * @param listener 非阻塞的请求通知接收方。
     * @param endStream 首部是否同时结束发起方方向，默认 false。
     * @return 新流及可移除的监听登记。
     * @throws IllegalStateException 连接尚未开放或已停止准入。
     * @throws Http2StreamLimitException 登记数量或可用流编号达到上限。
     */
    public func openLocal(
        listener: Http2GoAwayListener,
        endStream!: Bool = false
    ): Http2GoAwayStreamAdmission {
        synchronized(gate) {
            if (listeners.size >= listenerLimit) {
                throw Http2StreamLimitException("HTTP/2 GOAWAY listener limit reached")
            }
            let stream = machine.openLocalStream(registry, endStream: endStream)
            try {
                flow.openStream(stream.id)
            } catch (error: Exception) {
                let _ = registry.reset(
                    stream.id, Http2ErrorCode.InternalError, "HTTP/2 stream admission rolled back"
                )
                throw error
            }
            listeners.add(Http2GoAwayListenerEntry(stream.id, listener))
            Http2GoAwayStreamAdmission(stream, Http2GoAwayRegistration(this, stream.id))
        }
    }

    /**
     * 开始本地排空，停止接纳新请求。
     *
     * @param lastStreamId 对端发起的流编号或零，默认用最近记录的已处理边界。
     * @param code 排空原因，默认 NoError。
     * @param debugData 调试字节，默认为空。
     * @return 须由调用方发送的 GOAWAY 帧。
     * @throws IllegalArgumentException 边界方向错误、边界增大或调试数据超限。
     * @throws IllegalStateException 连接已关闭。
     */
    public func beginLocalDrain(
        lastStreamId!: ?Http2StreamId = None<Http2StreamId>,
        code!: Http2ErrorCode = Http2ErrorCode.NoError,
        debugData!: Array<Byte> = []
    ): Http2Frame {
        synchronized(gate) {
            machine.beginDrain(lastStreamId: lastStreamId, code: code, debugData: debugData)
        }
    }

    /**
     * 仅应用连接状态机已接收的 GOAWAY。超出边界的请求在本地取消并各通知一次，其余继续排空。
     *
     * @param result 来自同一状态机的单帧接收结果。
     * @return 通知数量与窗口归还帧，无 GOAWAY 时均为空或零。
     * @throws IllegalStateException 缺少状态机接收 GOAWAY 的依据。
     * @throws IllegalArgumentException 边界增大或结果与连接状态不一致。
     */
    public func acceptPeer(result: Http2ConnectionReceiveResult): Http2GoAwayAcceptance {
        let goAway = match (result.peerGoAway) {
            case Some(value) => value
            case None => return Http2GoAwayAcceptance(0, [])
        }
        var notifications = ArrayList<Http2GoAwayNotification>()
        let credit = synchronized(gate) {
            let observed = match (machine.remoteGoAway) {
                case Some(value) => value
                case None => throw IllegalStateException(
                    "HTTP/2 GOAWAY manager requires state-machine receive evidence"
                )
            }
            if (observed.lastStreamId.value != goAway.lastStreamId.value ||
                http2ErrorCodeToWire(observed.errorCode) !=
                    http2ErrorCodeToWire(goAway.errorCode)) {
                throw IllegalArgumentException(
                    "HTTP/2 GOAWAY result does not match connection state"
                )
            }
            if (let Some(previous) <- remote) {
                if (goAway.lastStreamId.value > previous.lastStreamId.value) {
                    throw IllegalArgumentException("HTTP/2 GOAWAY boundary cannot increase")
                }
            }
            remote = Some(goAway)
            let claimed = ArrayList<Http2GoAwayNotification>()
            var index: Int64 = listeners.size - 1
            while (index >= 0) {
                let entry = listeners[index]
                if (entry.streamId.value > goAway.lastStreamId.value) {
                    let removed = listeners.remove(at: index)
                    claimed.add(Http2GoAwayNotification(
                        removed.listener,
                        Http2GoAwayRetryEvidence(
                            removed.streamId,
                            goAway.lastStreamId,
                            goAway.errorCode,
                            Http2GoAwayRequestDisposition.DefinitelyNotProcessed
                        )
                    ))
                }
                index -= 1
            }
            notifications = claimed
            let released = ArrayList<Http2Frame>()
            for (notification in claimed) {
                let streamId = notification.evidence.streamId
                if (registry.stream(streamId).isSome()) {
                    try {
                        let _ = registry.reset(
                            streamId, Http2ErrorCode.RefusedStream,
                            "HTTP/2 peer GOAWAY did not process this stream"
                        )
                    } catch (error: Http2ProtocolException) {
                        if (http2ErrorCodeToWire(error.code) !=
                            http2ErrorCodeToWire(Http2ErrorCode.StreamClosed)) {
                            throw error
                        }
                    }
                }
                for (frame in flow.closeStream(streamId)) { released.add(frame) }
            }
            released.toArray()
        }
        for (notification in notifications) {
            try { notification.listener.connectionGoAway(notification.evidence) }
            catch (_: Exception) {}
        }
        Http2GoAwayAcceptance(notifications.size, credit)
    }

    /**
     * 按已应用的对端边界分类请求，结果不表示授权重试。
     *
     * @param streamId 操作对应的流编号。
     * @return 重试判定凭据，尚无 GOAWAY 时为 None。
     */
    public func evidenceFor(streamId: Http2StreamId): ?Http2GoAwayRetryEvidence {
        synchronized(gate) {
            match (remote) {
                case None => None<Http2GoAwayRetryEvidence>
                case Some(value) => Some(Http2GoAwayRetryEvidence(
                    streamId,
                    value.lastStreamId,
                    value.errorCode,
                    if (streamId.value > value.lastStreamId.value) {
                        Http2GoAwayRequestDisposition.DefinitelyNotProcessed
                    } else {
                        Http2GoAwayRequestDisposition.MayHaveBeenProcessed
                    }
                ))
            }
        }
    }

    func unregister(streamId: Http2StreamId): Unit {
        synchronized(gate) {
            let index = findListenerIndexLocked(streamId)
            if (index >= 0) { let _ = listeners.remove(at: index) }
        }
    }

    private func findListenerIndexLocked(streamId: Http2StreamId): Int64 {
        for (index in 0..listeners.size) {
            if (listeners[index].streamId.value == streamId.value) { return index }
        }
        -1
    }
}

private class Http2GoAwayListenerEntry {
    let streamId: Http2StreamId
    let listener: Http2GoAwayListener
    init(streamId: Http2StreamId, listener: Http2GoAwayListener) {
        this.streamId = streamId
        this.listener = listener
    }
}

private class Http2GoAwayNotification {
    let listener: Http2GoAwayListener
    let evidence: Http2GoAwayRetryEvidence
    init(listener: Http2GoAwayListener, evidence: Http2GoAwayRetryEvidence) {
        this.listener = listener
        this.evidence = evidence
    }
}
