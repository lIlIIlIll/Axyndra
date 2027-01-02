/*
 * Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea,
 * src/internal/http2/connection_state.cj and the PING codec from
 * src/internal/http2/health_close.cj, under Apache-2.0. Modified for Oros:
 * final package `oros.http.h2`; transport I/O, the reader loop and timers are
 * not part of this slice, so this state machine is driven by already-decoded
 * frames and returns frames the caller must write.
 *
 * `receive` returning an ACK frame proves only that the ACK was produced. It
 * is not evidence that any frame reached the peer, and no method here calls a
 * transport.
 */
internal package oros.http.h2

import oros.binary.{getU32BE, putU32BE}
import oros.bytes.ByteView
import std.sync.Monitor

/**
 * 确定连接前言方向及流编号奇偶性的端点角色。
 */
public enum Http2ConnectionRole {
    /**
     * 发送客户端魔数，以奇数编号发起流。
     */
    | Client
    /**
     * 接收客户端魔数，以偶数编号发起推送。
     */
    | Server
}

/**
 * 规定连接能否接收新流的阶段。
 */
public enum Http2ConnectionPhase {
    /**
     * 等待连接前言和初始 SETTINGS。
     */
    | Preface
    /**
     * 已接收初始设置，可准入新流。
     */
    | Open
    /**
     * 已开始 GOAWAY 排空，不再准入新流。
     */
    | Draining
    /**
     * 终结结果已确定。
     */
    | Closed
}

/**
 * 仅记录一次的连接终结凭据。
 */
public class Http2ConnectionCompletion {
    /**
     * 标识连接终结的协议原因。
     *
     * @return HTTP/2 错误码，正常结束为 NoError。
     */
    public let code: Http2ErrorCode
    /**
     * 补充连接结束诊断。
     *
     * @return 记录终结原因的文本。
     */
    public let reason: String

    /**
     * 保存连接终结码和诊断。
     *
     * @param code 操作对应的 HTTP/2 错误码。
     * @param reason 供终结诊断使用的原因。
     */
    public init(code: Http2ErrorCode, reason: String) {
        this.code = code
        this.reason = reason
    }
}

/**
 * 带八字节独立载荷的 PING 消息。
 */
public class Http2Ping {
    /**
     * 区分 PING 请求与应答。
     *
     * @return 设置 ACK 位时为 true。
     */
    public let ack: Bool
    private let ownedOpaqueData: Array<Byte>

    /**
     * 隔离 PING 载荷的外部修改。
     *
     * @return 八字节载荷的副本。
     */
    public prop opaqueData: Array<Byte> { get() { ownedOpaqueData.clone() } }

    /**
     * 复制八字节不透明数据并记录确认标志。
     *
     * @param opaqueData 须恰好八字节的不透明回显数据。
     * @param ack 是否构造确认消息，默认 false。
     * @throws IllegalArgumentException 不透明载荷长度不为八。
     */
    public init(opaqueData: Array<Byte>, ack!: Bool = false) {
        if (opaqueData.size != 8) {
            throw IllegalArgumentException("HTTP/2 PING requires eight opaque bytes")
        }
        ownedOpaqueData = opaqueData.clone()
        this.ack = ack
    }
}

/**
 * 构造连接级 PING 帧。
 *
 * @param opaqueData 须恰好八字节的不透明回显数据。
 * @param ack 是否构造确认消息，默认 false。
 * @return 持有载荷副本的 PING 帧。
 * @throws IllegalArgumentException 不透明载荷长度不为八。
 */
public func encodeHttp2Ping(opaqueData: Array<Byte>, ack!: Bool = false): Http2Frame {
    let value = Http2Ping(opaqueData, ack: ack)
    Http2Frame(
        Http2FrameHeader(
            8u32,
            Http2FrameType.Ping,
            Http2Flags(raw: if (value.ack) { 0x01u8 } else { 0u8 }),
            Http2StreamId(0u32)
        ),
        value.opaqueData
    )
}

/**
 * 解析 PING 的应答位与不透明内容。
 *
 * @param frame 待解析的完整 HTTP/2 帧。
 * @return 拥有八字节副本的消息。
 * @throws IllegalArgumentException 输入帧类型与解码目标不符。
 */
public func decodeHttp2Ping(frame: Http2Frame): Http2Ping {
    if (http2FrameTypeCode(frame.header.frameType) != 6u8) {
        throw IllegalArgumentException("expected HTTP/2 PING frame")
    }
    Http2Ping(frame.payload, ack: frame.header.flags.isAck())
}

/**
 * 保留 GOAWAY 处理边界、错误和独立调试数据。
 */
public class Http2GoAway {
    /**
     * 标明发送方可能处理过的最后一个流。
     *
     * @return 边界编号，零表示没有这样的流。
     */
    public let lastStreamId: Http2StreamId
    /**
     * 描述发送 GOAWAY 的原因。
     *
     * @return 对端给出的 HTTP/2 错误码。
     */
    public let errorCode: Http2ErrorCode
    private let ownedDebugData: Array<Byte>

    /**
     * 隔离 GOAWAY 调试载荷。
     *
     * @return 调试字节的副本。
     */
    public prop debugData: Array<Byte> { get() { ownedDebugData.clone() } }

    /**
     * 保存处理边界与错误码并复制调试数据。
     *
     * @param lastStreamId GOAWAY 的最后处理边界。
     * @param errorCode GOAWAY 携带的错误码。
     * @param debugData 随帧附带的调试字节。
     */
    public init(lastStreamId: Http2StreamId, errorCode: Http2ErrorCode, debugData: Array<Byte>) {
        this.lastStreamId = lastStreamId
        this.errorCode = errorCode
        ownedDebugData = debugData.clone()
    }
}

/**
 * 处理一帧后需交由调用方消费的连接级结果。
 */
public class Http2ConnectionReceiveResult {
    private let ownedOutbound: Array<Http2Frame>
    /**
     * 提供本帧完成的首部块。
     *
     * @return 无完整块时为 None。
     */
    public let headerBlock: ?Http2HeaderBlock
    /**
     * 提供本次收到的 GOAWAY。
     *
     * @return 非 GOAWAY 帧为 None。
     */
    public let peerGoAway: ?Http2GoAway
    /**
     * 指明对端设置的已生效变更。
     *
     * @return 未应用新设置时为 None。
     */
    public let appliedSettings: ?Http2SettingsUpdate

    /**
     * 列出协议要求回写的帧。
     *
     * @return 按发送顺序复制的帧数组。
     */
    public prop outbound: Array<Http2Frame> { get() { ownedOutbound.clone() } }

    /**
     * 复制待发送列表并保存本次接收产生的可选结果。
     *
     * @param outbound 按发送顺序排列的回写帧。
     * @param headerBlock 本步完成的首部块，默认无。
     * @param peerGoAway 收到的对端排空通知，默认无。
     * @param appliedSettings 对端设置更新，默认无。
     */
    public init(
        outbound: Array<Http2Frame>,
        headerBlock!: ?Http2HeaderBlock = None<Http2HeaderBlock>,
        peerGoAway!: ?Http2GoAway = None<Http2GoAway>,
        appliedSettings!: ?Http2SettingsUpdate = None<Http2SettingsUpdate>
    ) {
        ownedOutbound = outbound.clone()
        this.headerBlock = headerBlock
        this.peerGoAway = peerGoAway
        this.appliedSettings = appliedSettings
    }
}

/**
 * 由调用方驱动单一读取循环的连接状态机，不执行传输 I/O。准入与 GOAWAY、终结决定串行化。
 */
public class Http2ConnectionStateMachine {
    private let role: Http2ConnectionRole
    private let limits: Http2Limits
    private let gate = Monitor()
    private let settingsState: Http2SettingsState
    private let headerAssembler: Http2HeaderBlockAssembler
    private var phaseState = Http2ConnectionPhase.Preface
    private var localStarted = false
    private var prefaceReceived: Int64
    private var peerInitialSettings = false
    private var terminalState: ?Http2ConnectionCompletion = None<Http2ConnectionCompletion>
    private var terminalTransitions: Int64 = 0
    private var terminalGoAway: ?Http2Frame = None<Http2Frame>
    private var localGoAwayLast: ?Http2StreamId = None<Http2StreamId>
    private var remoteGoAwayState: ?Http2GoAway = None<Http2GoAway>
    private var lastProcessedPeerStream = Http2StreamId(0u32)

    /**
     * 观察当前连接阶段。
     *
     * @return 该时点的状态，不能替代原子准入。
     */
    public prop phase: Http2ConnectionPhase { get() { synchronized(gate) { phaseState } } }
    /**
     * 检查是否已收齐客户端魔数，不包含 SETTINGS 判断。
     *
     * @return 客户端一侧始终为 true，服务端收满魔数后为 true。
     */
    public prop peerPrefaceComplete: Bool {
        get() { synchronized(gate) { prefaceReceived == http2ClientPreface().size } }
    }
    /**
     * 检查初始设置与首部续帧边界。
     *
     * @return 已收到初始设置且没有未闭合首部块时为 true。
     */
    public func inputAtBoundary(): Bool {
        synchronized(gate) { peerInitialSettings && !headerAssembler.hasOpenBlock() }
    }
    /**
     * 查询唯一终结结果。
     *
     * @return 终结前为 None。
     */
    public prop completion: ?Http2ConnectionCompletion { get() { synchronized(gate) { terminalState } } }
    /**
     * 统计实际发生的终结转换。
     *
     * @return 终结前为零，之后为一。
     */
    public prop completionCount: Int64 { get() { synchronized(gate) { terminalTransitions } } }
    /**
     * 查询对端最近生效的限制。
     *
     * @return 应用后对端设置的快照。
     */
    public prop peerSettings: Http2SettingsSnapshot { get() { synchronized(gate) { settingsState.peer } } }
    /**
     * 查询本端已通告的设置。
     *
     * @return 含尚未确认变更的本端快照。
     */
    public prop localSettings: Http2SettingsSnapshot {
        get() { synchronized(gate) { settingsState.advertisedLocal } }
    }
    /**
     * 判断对端已确认的本地推送开关。
     *
     * @return 已确认快照允许推送时为 true。
     */
    public prop acknowledgedPush: Bool { get() { synchronized(gate) { settingsState.acknowledgedLocal.enablePush } } }
    /**
     * 查询对端最近发送的排空边界。
     *
     * @return 未收到 GOAWAY 时为 None。
     */
    public prop remoteGoAway: ?Http2GoAway { get() { synchronized(gate) { remoteGoAwayState } } }

    /**
     * 判断是否可忽略对端流的业务处理，仍须核算连接流控和 HPACK 状态。
     *
     * @param id 目标逻辑流的编号。
     * @return 仅对超过本地 GOAWAY 边界的对端流返回 true。
     */
    public func excludesPeerStreamAfterLocalGoAway(id: Http2StreamId): Bool {
        if (!id.isStream() || ((id.value & 1u32) != 0u32) == isClient(role)) { return false }
        synchronized(gate) {
            if (let Some(last) <- localGoAwayLast) { id.value > last.value } else { false }
        }
    }

    /**
     * 按端点角色创建等待前言的连接状态机。
     *
     * @param role 当前端点的客户端或服务端角色。
     * @param limits HTTP/2 资源限额，默认 Http2Limits()。
     */
    public init(role: Http2ConnectionRole, limits!: Http2Limits = Http2Limits()) {
        this.role = role
        this.limits = limits
        settingsState = Http2SettingsState(role, limits: limits)
        headerAssembler = Http2HeaderBlockAssembler(limits: limits)
        prefaceReceived = if (isClient(role)) { http2ClientPreface().size } else { 0 }
    }

    /**
     * 仅一次地产生初始 SETTINGS；客户端在前面附加魔数字节。
     *
     * @param settings 初始通告项，默认空列表。
     * @return 可直接发送的前言与设置字节。
     * @throws IllegalStateException 连接已启动或已关闭。
     */
    public func start(settings!: Array<Http2Setting> = []): Array<Byte> {
        synchronized(gate) {
            requireNotClosedLocked()
            if (localStarted) {
                throw IllegalStateException("HTTP/2 connection was already started")
            }
            localStarted = true
            let prefix = if (isClient(role)) { http2ClientPreface() } else { Array<Byte>() }
            let frame = settingsState.sendLocal(settings)
            let encoded = serializeHttp2Frame(frame)
            let output = Array<Byte>(prefix.size + encoded.size, repeat: 0u8)
            for (index in 0..prefix.size) { output[index] = prefix[index] }
            for (index in 0..encoded.size) { output[prefix.size + index] = encoded[index] }
            output
        }
    }

    /**
     * 服务端增量核对 24 字节客户端魔数，剩余字节须交给帧解析器。
     *
     * @param input 从尚未处理的前言字节开始的输入。
     * @return 本次从输入开头消费的字节数。
     * @throws IllegalStateException 端点不是服务端、已关闭或已收齐前言。
     * @throws Http2ProtocolException 输入与客户端魔数不符。
     */
    public func acceptClientPreface(input: Array<Byte>): Int64 {
        try {
            synchronized(gate) {
                requireNotClosedLocked()
                if (isClient(role)) {
                    throw IllegalStateException("HTTP/2 clients do not receive client prefaces")
                }
                let expected = http2ClientPreface()
                if (prefaceReceived == expected.size) {
                    throw IllegalStateException("HTTP/2 client preface is already complete")
                }
                let count = min(input.size, expected.size - prefaceReceived)
                for (index in 0..count) {
                    if (input[index] != expected[prefaceReceived + index]) {
                        throw Http2ProtocolException(
                            Http2ErrorCode.ProtocolError,
                            Http2ErrorScope.Connection,
                            "HTTP/2 client preface does not match the required magic"
                        )
                    }
                }
                prefaceReceived += count
                count
            }
        } catch (error: Http2ProtocolException) {
            synchronized(gate) { failLocked(error.code, error.message) }
            throw error
        }
    }

    /**
     * 由唯一读取方输入一个已通过帧结构检查的帧。
     *
     * @param frame 待解析的完整 HTTP/2 帧。
     * @return 首部块、对端设置或排空信息及待发控制帧。
     * @throws Http2ProtocolException 初始帧、续帧、设置或连接控制顺序违反协议。
     */
    public func receive(frame: Http2Frame): Http2ConnectionReceiveResult {
        try {
            synchronized(gate) { receiveLocked(frame) }
        } catch (error: Http2ProtocolException) {
            synchronized(gate) { failLocked(error.code, error.message) }
            throw error
        } catch (error: HpackException) {
            synchronized(gate) { failLocked(Http2ErrorCode.CompressionError, error.message) }
            throw Http2ProtocolException(
                Http2ErrorCode.CompressionError, Http2ErrorScope.Connection, error.message
            )
        }
    }

    /**
     * 按非递减顺序记录已完整接受的对端流，作为本地排空的默认边界。
     *
     * @param streamId 操作对应的流编号。
     * @throws IllegalArgumentException 编号不是对端发起的流或边界回退。
     */
    public func markPeerStreamProcessed(streamId: Http2StreamId): Unit {
        synchronized(gate) {
            requireNotClosedLocked()
            requirePeerInitiatedStream(streamId)
            if (streamId.value < lastProcessedPeerStream.value) {
                throw IllegalArgumentException("HTTP/2 processed peer stream ids must be monotonic")
            }
            lastProcessedPeerStream = streamId
        }
    }

    /**
     * 仅在开放阶段原子准入本地流。
     *
     * @param registry 当前连接的流登记表。
     * @param endStream 首部是否同时结束发起方方向，默认 false。
     * @return 新登记的本地流状态机。
     * @throws IllegalStateException 连接尚未开放或已停止准入。
     * @throws Http2StreamLimitException 登记数量或可用流编号达到上限。
     */
    public func openLocalStream(
        registry: Http2StreamRegistry,
        endStream!: Bool = false
    ): Http2StreamStateMachine {
        synchronized(gate) {
            requireOpenForNewStreamLocked()
            registry.openLocal(endStream: endStream)
        }
    }

    /**
     * 尝试准入本地流，过期容量通知不提交编号或首部。
     *
     * @param registry 当前连接的流登记表。
     * @param endStream 首部是否同时结束发起方方向，默认 false。
     * @return 准入成功的流，阶段不允许或容量不足时为 None。
     */
    public func tryOpenLocalStream(registry: Http2StreamRegistry, endStream!: Bool = false): ?Http2StreamStateMachine {
        synchronized(gate) {
            match (phaseState) {
                case Http2ConnectionPhase.Open =>
                    try { Some(registry.openLocal(endStream: endStream)) }
                    catch (_: Http2StreamLimitException) { None<Http2StreamStateMachine> }
                case _ => None<Http2StreamStateMachine>
            }
        }
    }

    /**
     * 在开放阶段原子预留本地推送流。
     *
     * @param registry 当前连接的流登记表。
     * @param maxReserved 允许同时保留的推送流数量上限。
     * @return 已占用编号的预留流。
     * @throws IllegalStateException 连接尚未开放或已停止准入。
     * @throws Http2StreamLimitException 登记数量或可用流编号达到上限。
     */
    public func reserveLocalStream(registry: Http2StreamRegistry, maxReserved: UInt32): Http2StreamStateMachine {
        synchronized(gate) {
            requireOpenForNewStreamLocked()
            registry.reserveLocal(maxReserved)
        }
    }

    /**
     * 在开始排空前原子接纳对端新流。
     *
     * @param registry 当前连接的流登记表。
     * @param streamId 操作对应的流编号。
     * @param endStream 首部是否同时结束发起方方向，默认 false。
     * @return 登记后的对端流状态机。
     * @throws IllegalStateException 连接尚未开放或已停止准入。
     * @throws Http2ProtocolException 对端流编号无效或已达到本地并发上限。
     */
    public func openPeerStream(
        registry: Http2StreamRegistry,
        streamId: Http2StreamId,
        endStream!: Bool = false
    ): Http2StreamStateMachine {
        synchronized(gate) {
            requireOpenForNewStreamLocked()
            registry.openPeer(streamId, endStream: endStream)
        }
    }

    /**
     * 在开放阶段消费对端承诺的推送编号。
     *
     * @param registry 当前连接的流登记表。
     * @param streamId 操作对应的流编号。
     * @param maxReserved 允许同时保留的推送流数量上限。
     * @return 已登记的对端预留流。
     * @throws IllegalStateException 连接尚未开放或已停止准入。
     * @throws Http2ProtocolException 角色或流编号不合法，或达到预留流上限。
     */
    public func reservePeerStream(
        registry: Http2StreamRegistry,
        streamId: Http2StreamId,
        maxReserved: UInt32
    ): Http2StreamStateMachine {
        synchronized(gate) {
            requireOpenForNewStreamLocked()
            registry.reservePeer(streamId, maxReserved)
        }
    }

    /**
     * 开始排空或收窄已声明的处理边界。
     *
     * @param lastStreamId 对端发起的流编号或零，默认用最近记录的已处理边界。
     * @param code 排空原因，默认 NoError。
     * @param debugData 调试字节，默认为空。
     * @return 由调用方发送的 GOAWAY 帧。
     * @throws IllegalArgumentException 边界方向错误、边界增大或调试数据超限。
     * @throws IllegalStateException 连接已关闭。
     */
    public func beginDrain(
        lastStreamId!: ?Http2StreamId = None<Http2StreamId>,
        code!: Http2ErrorCode = Http2ErrorCode.NoError,
        debugData!: Array<Byte> = []
    ): Http2Frame {
        synchronized(gate) {
            requireNotClosedLocked()
            beginDrainLocked(lastStreamId ?? lastProcessedPeerStream, code, debugData)
        }
    }

    /**
     * 在同一次状态检查中尝试启动正常排空。
     *
     * @return 正常 GOAWAY 帧，终结已抢先时为 None。
     */
    public func tryBeginDrain(): ?Http2Frame {
        synchronized(gate) {
            if (let Http2ConnectionPhase.Closed <- phaseState) { return None }
            Some(beginDrainLocked(localGoAwayLast ?? lastProcessedPeerStream, Http2ErrorCode.NoError, []))
        }
    }

    private func beginDrainLocked(boundary: Http2StreamId, code: Http2ErrorCode, debugData: Array<Byte>): Http2Frame {
        requirePeerInitiatedStreamOrZero(boundary)
        if (let Some(previous) <- localGoAwayLast && boundary.value > previous.value) {
            throw IllegalArgumentException("HTTP/2 GOAWAY boundary cannot increase while draining")
        }
        let frame = encodeHttp2GoAway(Http2GoAway(boundary, code, debugData), limits: limits)
        localGoAwayLast = Some(boundary)
        phaseState = Http2ConnectionPhase.Draining
        frame
    }

    /**
     * 完成连接状态终结，不重复覆盖结果。
     *
     * @param code 结束原因，默认 NoError。
     * @param reason 终结诊断，默认 HTTP/2 connection closed。
     * @return 本次抢先记录终结时为 true。
     */
    public func finish(
        code!: Http2ErrorCode = Http2ErrorCode.NoError,
        reason!: String = "HTTP/2 connection closed"
    ): Bool {
        synchronized(gate) { completeLocked(code, reason) }
    }

    /**
     * 记录本地连接故障并准备一次尽力发送的终结 GOAWAY。
     *
     * @param code 操作对应的 HTTP/2 错误码。
     * @param reason 供终结诊断使用的原因。
     * @return 本次首次终结连接时为 true。
     */
    public func failConnection(code: Http2ErrorCode, reason: String): Bool {
        synchronized(gate) {
            if (terminalState.isSome()) { return false }
            failLocked(code, reason)
            true
        }
    }

    /**
     * 取走因连接故障生成的终结通知。
     *
     * @return 尚未取走的 GOAWAY 帧，无则为 None。
     */
    public func takeTerminalGoAway(): ?Http2Frame {
        synchronized(gate) {
            let frame = terminalGoAway
            terminalGoAway = None<Http2Frame>
            frame
        }
    }

    private func receiveLocked(frame: Http2Frame): Http2ConnectionReceiveResult {
        requireNotClosedLocked()
        if (prefaceReceived != http2ClientPreface().size) {
            connectionProtocolError("HTTP/2 frame arrived before the complete client preface")
        }
        if (!peerInitialSettings) {
            if (!isSettingsFrameType(frame.header.frameType) || frame.header.flags.isAck()) {
                connectionProtocolError("HTTP/2 peer's first frame must be a non-ACK SETTINGS frame")
            }
            let result = settingsState.receive(frame)
            let applied = match (result) {
                case Http2SettingsReceiveResult.Applied(update) => update
                case Http2SettingsReceiveResult.Acknowledged(_) =>
                    throw IllegalStateException("unreachable initial SETTINGS acknowledgement")
            }
            peerInitialSettings = true
            if (localGoAwayLast.isNone()) { phaseState = Http2ConnectionPhase.Open }
            return Http2ConnectionReceiveResult([applied.ack], appliedSettings: Some(applied))
        }

        if (let Http2FrameType.PushPromise <- frame.header.frameType &&
            (!isClient(role) || !settingsState.acknowledgedLocal.enablePush)) {
            connectionProtocolError("HTTP/2 PUSH_PROMISE is not permitted")
        }
        let headerBlock = headerAssembler.accept(frame)
        if (let Http2FrameType.Priority <- frame.header.frameType && frame.header.length != 5u32) {
            return Http2ConnectionReceiveResult([encodeHttp2RstStream(frame.header.streamId, Http2ErrorCode.FrameSizeError)])
        }
        if (isSettingsFrameType(frame.header.frameType)) {
            let result = settingsState.receive(frame)
            return match (result) {
                case Http2SettingsReceiveResult.Applied(update) =>
                    Http2ConnectionReceiveResult([update.ack], appliedSettings: Some(update))
                case Http2SettingsReceiveResult.Acknowledged(_) => Http2ConnectionReceiveResult([])
            }
        }
        if (isPingFrameType(frame.header.frameType)) {
            let ping = decodeHttp2Ping(frame)
            return if (ping.ack) { Http2ConnectionReceiveResult([]) }
                else { Http2ConnectionReceiveResult([encodeHttp2Ping(ping.opaqueData, ack: true)]) }
        }
        if (isGoAwayFrameType(frame.header.frameType)) {
            let decoded = decodeHttp2GoAway(frame)
            requireLocallyInitiatedStreamOrZero(decoded.lastStreamId)
            if (let Some(previous) <- remoteGoAwayState) {
                if (decoded.lastStreamId.value > previous.lastStreamId.value) {
                    connectionProtocolError("HTTP/2 peer GOAWAY boundary increased while draining")
                }
            }
            remoteGoAwayState = Some(decoded)
            phaseState = Http2ConnectionPhase.Draining
            return Http2ConnectionReceiveResult([], peerGoAway: Some(decoded))
        }
        Http2ConnectionReceiveResult([], headerBlock: headerBlock)
    }

    private func failLocked(code: Http2ErrorCode, reason: String): Unit {
        if (terminalState.isSome()) { return }
        let last = if (let Some(advertised) <- localGoAwayLast && advertised.value < lastProcessedPeerStream.value) {
            advertised
        } else { lastProcessedPeerStream }
        terminalGoAway = Some(encodeHttp2GoAway(
            Http2GoAway(last, code, []), limits: limits
        ))
        let _ = completeLocked(code, reason)
    }

    private func completeLocked(code: Http2ErrorCode, reason: String): Bool {
        if (terminalState.isSome()) { return false }
        terminalState = Some(Http2ConnectionCompletion(code, reason))
        terminalTransitions += 1
        phaseState = Http2ConnectionPhase.Closed
        true
    }

    private func requireNotClosedLocked(): Unit {
        if (isClosedPhase(phaseState)) {
            throw IllegalStateException("HTTP/2 connection is closed")
        }
    }

    private func requireOpenForNewStreamLocked(): Unit {
        match (phaseState) {
            case Http2ConnectionPhase.Open => ()
            case Http2ConnectionPhase.Preface =>
                throw IllegalStateException("HTTP/2 connection is not ready for new streams")
            case Http2ConnectionPhase.Draining =>
                throw IllegalStateException("HTTP/2 draining connection does not accept new streams")
            case Http2ConnectionPhase.Closed =>
                throw IllegalStateException("HTTP/2 connection is closed")
        }
    }

    private func requirePeerInitiatedStream(streamId: Http2StreamId): Unit {
        if (!streamId.isStream()) {
            throw IllegalArgumentException("HTTP/2 stream id must be non-zero")
        }
        requirePeerInitiatedStreamOrZero(streamId)
    }

    private func requirePeerInitiatedStreamOrZero(streamId: Http2StreamId): Unit {
        if (streamId.isConnection()) { return }
        let expectedOdd = !isClient(role)
        if (((streamId.value & 1u32) == 1u32) != expectedOdd) {
            throw IllegalArgumentException(
                "HTTP/2 GOAWAY boundary is not a peer-initiated stream"
            )
        }
    }

    private func requireLocallyInitiatedStreamOrZero(streamId: Http2StreamId): Unit {
        if (streamId.isConnection()) { return }
        let expectedOdd = isClient(role)
        if (((streamId.value & 1u32) == 1u32) != expectedOdd) {
            connectionProtocolError("HTTP/2 peer GOAWAY boundary is not a locally initiated stream")
        }
    }
}

/**
 * 构造客户端连接前言的固定魔数。
 *
 * @return 独立的 24 字节数组，不含 SETTINGS。
 */
public func http2ClientPreface(): Array<Byte> { "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n".toArray() }

/**
 * 把处理边界、错误码和调试数据编码为 GOAWAY。
 *
 * @param value 待发送的 GOAWAY 消息。
 * @param limits HTTP/2 资源限额，默认 Http2Limits()。
 * @return 待发送的连接级帧。
 * @throws IllegalArgumentException 载荷加上固定八字节后超出帧限制。
 */
public func encodeHttp2GoAway(value: Http2GoAway, limits!: Http2Limits = Http2Limits()): Http2Frame {
    if (UInt64(value.debugData.size) + 8u64 > UInt64(limits.maxFrameSize)) {
        throw IllegalArgumentException("HTTP/2 GOAWAY debug data exceeds the configured frame limit")
    }
    let payload = Array<Byte>(8 + value.debugData.size, repeat: 0u8)
    putU32BE(payload, 0, value.lastStreamId.value)
    putU32BE(payload, 4, http2ErrorCodeToWire(value.errorCode))
    let debug = value.debugData
    debug.copyTo(payload, 0, 8, debug.size)
    Http2Frame(
        Http2FrameHeader(
            UInt32(payload.size), Http2FrameType.GoAway, Http2Flags(), Http2StreamId(0u32), limits: limits
        ),
        payload
    )
}

/**
 * 从 GOAWAY 载荷恢复边界和诊断。
 *
 * @param frame 待解析的完整 HTTP/2 帧。
 * @return 拥有调试数据副本的消息。
 * @throws IllegalArgumentException 输入帧类型与解码目标不符。
 */
public func decodeHttp2GoAway(frame: Http2Frame): Http2GoAway {
    if (!isGoAwayFrameType(frame.header.frameType)) {
        throw IllegalArgumentException("expected HTTP/2 GOAWAY frame")
    }
    let payload = frame.payloadView()
    let view = ByteView(payload)
    let last = Http2StreamId.fromWire(getU32BE(view, 0))
    let code = http2ErrorCodeFromWire(getU32BE(view, 4))
    let debug = Array<Byte>(payload.size - 8, repeat: 0u8)
    payload.copyTo(debug, 8, 0, debug.size)
    Http2GoAway(last, code, debug)
}

/**
 * 仅按对端 GOAWAY 判断请求是否可能已被处理。
 */
public enum Http2GoAwayRequestDisposition {
    /**
     * 请求流编号超过边界，确定未处理。
     */
    | DefinitelyNotProcessed
    /**
     * 请求流未超过边界，可能已经处理。
     */
    | MayHaveBeenProcessed
}

/**
 * 供重试策略判断的不可变凭据，不含调试数据，也不授权自动重放。
 */
public class Http2GoAwayRetryEvidence {
    /**
     * 标识被分类的请求。
     *
     * @return 请求所在的非零流编号。
     */
    public let streamId: Http2StreamId
    /**
     * 保留分类所依据的边界。
     *
     * @return 对端声明的最后流编号。
     */
    public let lastStreamId: Http2StreamId
    /**
     * 标识对端声明的排空原因。
     *
     * @return GOAWAY 携带的错误码。
     */
    public let errorCode: Http2ErrorCode
    /**
     * 区分确定未处理和可能已处理。
     *
     * @return 请求相对边界的分类。
     */
    public let disposition: Http2GoAwayRequestDisposition

    /**
     * 保存指定流及其处理分类。
     *
     * @param streamId 操作对应的流编号。
     * @param lastStreamId GOAWAY 的最后处理边界。
     * @param errorCode GOAWAY 携带的错误码。
     * @param disposition 请求相对处理边界的分类。
     * @throws IllegalArgumentException 请求的流编号为零。
     */
    public init(
        streamId: Http2StreamId,
        lastStreamId: Http2StreamId,
        errorCode: Http2ErrorCode,
        disposition: Http2GoAwayRequestDisposition
    ) {
        if (!streamId.isStream()) {
            throw IllegalArgumentException("HTTP/2 GOAWAY evidence requires a stream")
        }
        this.streamId = streamId
        this.lastStreamId = lastStreamId
        this.errorCode = errorCode
        this.disposition = disposition
    }

    /**
     * 判断证据能否排除对端已处理的可能。
     *
     * @return 分类为确定未处理时才为 true。
     */
    public prop definitelyNotProcessed: Bool {
        get() {
            match (disposition) {
                case Http2GoAwayRequestDisposition.DefinitelyNotProcessed => true
                case Http2GoAwayRequestDisposition.MayHaveBeenProcessed => false
            }
        }
    }
}

private func connectionProtocolError(message: String): Nothing {
    throw Http2ProtocolException(Http2ErrorCode.ProtocolError, Http2ErrorScope.Connection, message)
}

private func isClient(role: Http2ConnectionRole): Bool {
    match (role) { case Http2ConnectionRole.Client => true; case _ => false }
}

private func isClosedPhase(phase: Http2ConnectionPhase): Bool {
    match (phase) { case Http2ConnectionPhase.Closed => true; case _ => false }
}

private func isSettingsFrameType(frameType: Http2FrameType): Bool {
    match (frameType) { case Http2FrameType.Settings => true; case _ => false }
}

private func isGoAwayFrameType(frameType: Http2FrameType): Bool {
    match (frameType) { case Http2FrameType.GoAway => true; case _ => false }
}

private func isPingFrameType(frameType: Http2FrameType): Bool {
    match (frameType) { case Http2FrameType.Ping => true; case _ => false }
}
