/*
 * Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea,
 * src/internal/http2/stream_reset.cj, under Apache-2.0. Modified for Oros:
 * final package `oros.http.h2`; the write scheduler is not part of this slice,
 * so this manager returns the RST_STREAM and credit frames the caller must
 * write instead of enqueueing them. Admission is still bounded and still
 * happens before local cancellation becomes visible.
 */
internal package oros.http.h2

import oros.binary.{getU32BE, putU32BE}
import oros.bytes.ByteView
import std.collection.ArrayList
import std.sync.{AtomicBool, Monitor}

private let Http2ResetReasonLimit: Int64 = 256

/**
 * 本端与对端重置竞争后交付给流所有者的不可变记录。
 */
public class Http2StreamResetEvent {
    /**
     * 标明本次重置的对象。
     *
     * @return 被终结的逻辑流编号。
     */
    public let streamId: Http2StreamId
    /**
     * 标识重置原因。
     *
     * @return RST_STREAM 的协议错误码。
     */
    public let code: Http2ErrorCode
    /**
     * 保留本地诊断，不作为 RST_STREAM 载荷。
     *
     * @return 供流所有者查看的原因文本。
     */
    public let reason: String
    /**
     * 区分本地取消和对端重置。
     *
     * @return 由对端发起时为 true。
     */
    public let peerInitiated: Bool

    /**
     * 保存流编号、原因和发起方向。
     *
     * @param streamId 操作对应的流编号。
     * @param code 操作对应的 HTTP/2 错误码。
     * @param reason 供终结诊断使用的原因。
     * @param peerInitiated 是否由对端发起重置。
     */
    public init(streamId: Http2StreamId, code: Http2ErrorCode, reason: String, peerInitiated: Bool) {
        this.streamId = streamId
        this.code = code
        this.reason = reason
        this.peerInitiated = peerInitiated
    }
}

/**
 * 单流重置唤醒接口，实现不得阻塞连接读取循环。
 */
public interface Http2StreamResetListener {
    /**
     * 在重置生效后通知流所有者，不能等待连接读取方。
     *
     * @param event 本流已经生效的重置记录。
     */
    func streamReset(event: Http2StreamResetEvent): Unit
}

/**
 * 持有可移除的流重置通知登记。
 */
public class Http2StreamResetRegistration {
    private let manager: Http2StreamResetManager
    private let streamId: Http2StreamId
    private let removed = AtomicBool(false)

    internal init(manager: Http2StreamResetManager, streamId: Http2StreamId) {
        this.manager = manager
        this.streamId = streamId
    }

    /**
     * 幂等注销尚未领取的重置监听。
     */
    public func unregister(): Unit {
        if (!removed.swap(true)) { manager.unregister(streamId) }
    }
}

/**
 * 一次生效重置的通知及待发控制帧。
 */
public class Http2StreamResetOutcome {
    private let ownedOutbound: Array<Http2Frame>
    /**
     * 标识赢得重置竞争的方向与原因。
     *
     * @return 可选的重置事件，无则为 None。
     */
    public let event: ?Http2StreamResetEvent

    /**
     * 提供重置与归还额度所需的帧。
     *
     * @return 待发控制帧数组的副本。
     */
    public prop outbound: Array<Http2Frame> { get() { ownedOutbound.clone() } }

    /**
     * 复制待发数组并关联可选通知。
     *
     * @param outbound 按发送顺序排列的回写帧。
     * @param event 本次关联的重置记录，无则为 None。
     */
    public init(outbound: Array<Http2Frame>, event: ?Http2StreamResetEvent) {
        ownedOutbound = outbound.clone()
        this.event = event
    }
}

/**
 * 协调 RST_STREAM、流生命周期及流控释放，不终结所属连接。实际发送由调用方负责。
 */
public class Http2StreamResetManager {
    private let registry: Http2StreamRegistry
    private let flow: Http2FlowController
    private let listenerLimit: Int64
    private let gate = Monitor()
    private let listeners = ArrayList<Http2ResetListenerEntry>()

    /**
     * 统计仍等待重置的流。
     *
     * @return 正在生效的监听登记数。
     */
    public prop activeListenerCount: Int64 { get() { synchronized(gate) { listeners.size } } }

    /**
     * 关联流登记表与流控器，以并发上限加额外数量限制监听。
     *
     * @param registry 当前连接的流登记表。
     * @param flow 同一连接的流控器。
     * @param limits HTTP/2 资源限额，默认 Http2Limits()。
     * @param additionalStreamListeners 并发流数之外增加的监听容量，默认零。
     */
    public init(
        registry: Http2StreamRegistry,
        flow: Http2FlowController,
        limits!: Http2Limits = Http2Limits(),
        additionalStreamListeners!: UInt32 = 0u32
    ) {
        this.registry = registry
        this.flow = flow
        listenerLimit = Int64(limits.maxConcurrentStreams) + Int64(additionalStreamListeners)
    }

    /**
     * 为一个活动流登记唯一的非阻塞唤醒目标。
     *
     * @param streamId 操作对应的流编号。
     * @param listener 该流的重置唤醒目标。
     * @return 供注销使用的重置登记。
     * @throws IllegalStateException 流不在活动表内、已登记或达到容量上限。
     */
    public func register(
        streamId: Http2StreamId,
        listener: Http2StreamResetListener
    ): Http2StreamResetRegistration {
        synchronized(gate) {
            if (registry.stream(streamId).isNone()) {
                throw IllegalStateException("HTTP/2 reset listener requires an active stream")
            }
            if (findListenerIndexLocked(streamId) >= 0) {
                throw IllegalStateException("HTTP/2 stream already has a reset listener")
            }
            if (listeners.size >= listenerLimit) {
                throw IllegalStateException("HTTP/2 reset listener limit reached")
            }
            listeners.add(Http2ResetListenerEntry(streamId, listener))
        }
        Http2StreamResetRegistration(this, streamId)
    }

    /**
     * 本地重置时先生成 RST_STREAM，再附加归还窗口的帧并通知监听。
     *
     * @param streamId 操作对应的流编号。
     * @param code 待发送的重置码，默认 Cancel。
     * @param reason 本地诊断，最多 256 字节，默认说明本地取消。
     * @return 需发送的帧和事件；流已不在表中或已终结时为 None。
     * @throws IllegalArgumentException 原因文本超过 256 个 UTF-8 字节。
     */
    public func cancelLocal(
        streamId: Http2StreamId,
        code!: Http2ErrorCode = Http2ErrorCode.Cancel,
        reason!: String = "HTTP/2 stream cancelled locally"
    ): ?Http2StreamResetOutcome {
        validateResetReason(reason)
        var listener: ?Http2StreamResetListener = None<Http2StreamResetListener>
        var event: ?Http2StreamResetEvent = None<Http2StreamResetEvent>
        let won = synchronized(gate) {
            if (registry.stream(streamId).isNone()) { return None<Http2StreamResetOutcome> }
            let resetWon = try {
                registry.reset(streamId, code, reason)
            } catch (error: Http2ProtocolException) {
                if (isClosedReset(error)) { return None<Http2StreamResetOutcome> }
                throw error
            }
            if (!resetWon) { return None<Http2StreamResetOutcome> }
            listener = claimListenerLocked(streamId)
            event = Some(Http2StreamResetEvent(streamId, code, reason, false))
            true
        }
        if (!won) { return None<Http2StreamResetOutcome> }
        let frames = ArrayList<Http2Frame>()
        frames.add(encodeHttp2RstStream(streamId, code))
        for (frame in flow.closeStream(streamId)) { frames.add(frame) }
        let claimedEvent = event
        notifyResetListener(listener, claimedEvent)
        Some(Http2StreamResetOutcome(frames.toArray(), claimedEvent))
    }

    /**
     * 应用对端重置，释放流控并通知监听，不回送 RST_STREAM。
     *
     * @param frame 待解析的完整 HTTP/2 帧。
     * @return 事件与额度归还帧，重复重置已关闭的流时为 None。
     * @throws Http2ProtocolException 重置帧格式无效或指向空闲流。
     */
    public func acceptPeer(frame: Http2Frame): ?Http2StreamResetOutcome {
        let code = decodeHttp2RstStream(frame)
        let streamId = frame.header.streamId
        var listener: ?Http2StreamResetListener = None<Http2StreamResetListener>
        var event: ?Http2StreamResetEvent = None<Http2StreamResetEvent>
        let won = synchronized(gate) {
            let resetWon = try {
                registry.reset(streamId, code, "HTTP/2 stream reset by peer")
            } catch (error: Http2ProtocolException) {
                if (isClosedReset(error)) { return None<Http2StreamResetOutcome> }
                throw error
            }
            if (!resetWon) { return None<Http2StreamResetOutcome> }
            listener = claimListenerLocked(streamId)
            event = Some(Http2StreamResetEvent(streamId, code, "HTTP/2 stream reset by peer", true))
            true
        }
        if (!won) { return None<Http2StreamResetOutcome> }
        let credit = flow.closeStream(streamId)
        let claimedEvent = event
        notifyResetListener(listener, claimedEvent)
        Some(Http2StreamResetOutcome(credit, claimedEvent))
    }

    func unregister(streamId: Http2StreamId): Unit {
        synchronized(gate) {
            let index = findListenerIndexLocked(streamId)
            if (index >= 0) { let _ = listeners.remove(at: index) }
        }
    }

    private func claimListenerLocked(streamId: Http2StreamId): ?Http2StreamResetListener {
        let index = findListenerIndexLocked(streamId)
        if (index < 0) { None<Http2StreamResetListener> }
        else { Some(listeners.remove(at: index).listener) }
    }

    private func findListenerIndexLocked(streamId: Http2StreamId): Int64 {
        for (index in 0..listeners.size) {
            if (listeners[index].streamId.value == streamId.value) { return index }
        }
        -1
    }
}

private class Http2ResetListenerEntry {
    let streamId: Http2StreamId
    let listener: Http2StreamResetListener
    init(streamId: Http2StreamId, listener: Http2StreamResetListener) {
        this.streamId = streamId
        this.listener = listener
    }
}

/**
 * 将错误码编码为非零流的 RST_STREAM。
 *
 * @param streamId 操作对应的流编号。
 * @param code 操作对应的 HTTP/2 错误码。
 * @return 带四字节错误码的重置帧。
 * @throws IllegalArgumentException 流编号为零。
 */
public func encodeHttp2RstStream(streamId: Http2StreamId, code: Http2ErrorCode): Http2Frame {
    if (!streamId.isStream()) {
        throw IllegalArgumentException("HTTP/2 RST_STREAM requires a non-zero stream")
    }
    let payload = Array<Byte>(4, repeat: 0u8)
    putU32BE(payload, 0, http2ErrorCodeToWire(code))
    Http2Frame(Http2FrameHeader(4u32, Http2FrameType.RstStream, Http2Flags(), streamId), payload)
}

/**
 * 从 RST_STREAM 的四字节载荷恢复错误类别。
 *
 * @param frame 待解析的完整 HTTP/2 帧。
 * @return 保留未知线码的 HTTP/2 错误值。
 * @throws Http2ProtocolException 帧类型不是 RST_STREAM 或载荷长度不为四字节。
 */
public func decodeHttp2RstStream(frame: Http2Frame): Http2ErrorCode {
    if (http2FrameTypeCode(frame.header.frameType) != 3u8 || frame.payloadView().size != 4) {
        throw Http2ProtocolException(
            Http2ErrorCode.FrameSizeError, Http2ErrorScope.Connection,
            "HTTP/2 RST_STREAM payload must contain four bytes"
        )
    }
    http2ErrorCodeFromWire(getU32BE(ByteView(frame.payloadView()), 0))
}

private func notifyResetListener(
    listener: ?Http2StreamResetListener,
    event: ?Http2StreamResetEvent
): Unit {
    if (let Some(target) <- listener) {
        if (let Some(value) <- event) {
            try { target.streamReset(value) } catch (_: Exception) {}
        }
    }
}

private func validateResetReason(value: String): Unit {
    if (value.toArray().size > Http2ResetReasonLimit) {
        throw IllegalArgumentException("HTTP/2 reset reason exceeds its configured bound")
    }
}

private func isClosedReset(error: Http2ProtocolException): Bool {
    http2ErrorCodeToWire(error.code) == http2ErrorCodeToWire(Http2ErrorCode.StreamClosed)
}
