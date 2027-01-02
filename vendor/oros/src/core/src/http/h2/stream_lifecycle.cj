/*
 * Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea,
 * src/internal/http2/stream_lifecycle.cj and the terminal fan-out types from
 * src/internal/http2/reader_loop.cj, under Apache-2.0. Modified for Oros: final
 * package `oros.http.h2`; the reader-loop type is replaced by a transport-free
 * exactly-once terminal registry so stream state does not import a connection
 * reader or any I/O type.
 *
 * One stream has one state machine. Local END_STREAM half-closes the sending
 * side, peer END_STREAM half-closes the receiving side, and the stream closes
 * when both happened or when RST_STREAM / connection termination wins. A
 * half-closed application direction is not a TCP half-close: it changes this
 * state machine only.
 */
internal package oros.http.h2

import std.collection.ArrayList
import std.collection.HashMap
import std.sync.{AtomicBool, Monitor}

/**
 * HTTP/2 流相对本端的协议状态。
 */
public enum Http2StreamState {
    /**
     * 尚未开放或预留。
     */
    | Idle
    /**
     * 本端已承诺推送，尚未发出响应首部。
     */
    | ReservedLocal
    /**
     * 对端已承诺推送，尚未收到响应首部。
     */
    | ReservedRemote
    /**
     * 两个方向均可传输。
     */
    | Open
    /**
     * 本端发送方向已结束，仍可接收。
     */
    | HalfClosedLocal
    /**
     * 对端发送方向已结束，仍可发送。
     */
    | HalfClosedRemote
    /**
     * 流已终结，不再接收新数据。
     */
    | Closed
}

/**
 * 标识最初创建逻辑流的端点。
 */
public enum Http2StreamInitiator {
    /**
     * 流由本端发起。
     */
    | Local
    /**
     * 流由对端发起。
     */
    | Peer
}

/**
 * 流从登记表移除后仍可读取的终结凭据。
 */
public class Http2StreamCompletion {
    /**
     * 区分正常结束、重置和连接故障。
     *
     * @return 流终结时记录的协议错误码。
     */
    public let code: Http2ErrorCode
    /**
     * 补充流终结的诊断信息。
     *
     * @return 终结时记录的原因文本。
     */
    public let reason: String

    /**
     * 按错误码和原因保存流终结记录。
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
 * 本地开流、推送预留、监听或流控账户达到容量限制时的准入异常。
 */
public class Http2StreamLimitException <: Exception {
    /**
     * 创建说明准入受限原因的异常。
     *
     * @param message 供诊断使用的错误说明。
     */
    public init(message: String) { super(message) }
    /**
     * 标识异常的诊断类型。
     *
     * @return 类名 Http2StreamLimitException。
     */
    protected override func getClassName(): String { "Http2StreamLimitException" }
}

/**
 * 单流状态机，独立同步两个方向的 END_STREAM 与连接终结，终结记录至多写入一次。
 */
public class Http2StreamStateMachine {
    /**
     * 定位此流在连接中的身份。
     *
     * @return 非零流编号。
     */
    public let id: Http2StreamId
    /**
     * 标明创建流的一方。
     *
     * @return 本端或对端发起标识。
     */
    public let initiator: Http2StreamInitiator
    private let gate = Monitor()
    private var current = Http2StreamState.Idle
    private var terminal: ?Http2StreamCompletion = None<Http2StreamCompletion>
    private var terminalTransitions: Int64 = 0

    /**
     * 观察两个方向及推送预留状态。
     *
     * @return 读取时刻的流阶段。
     */
    public prop state: Http2StreamState { get() { synchronized(gate) { current } } }
    /**
     * 检查是否已有流终结证据。
     *
     * @return 完成记录，未结束时为 None。
     */
    public prop completion: ?Http2StreamCompletion { get() { synchronized(gate) { terminal } } }
    /**
     * 统计实际写入的终结记录。
     *
     * @return 未终结时为零，终结后为一。
     */
    public prop completionCount: Int64 { get() { synchronized(gate) { terminalTransitions } } }

    internal init(id: Http2StreamId, initiator: Http2StreamInitiator) {
        if (!id.isStream()) { throw IllegalArgumentException("HTTP/2 stream id must be non-zero") }
        this.id = id
        this.initiator = initiator
    }

    /** Opens an idle stream; an initial END_STREAM half-closes its sender. */
    internal func open(endStream: Bool): Unit {
        synchronized(gate) {
            if (!isStreamIdle(current)) {
                invalidLocalStreamState("HTTP/2 stream was already opened")
            }
            current = if (!endStream) { Http2StreamState.Open }
                else if (isLocalInitiator(initiator)) { Http2StreamState.HalfClosedLocal }
                else { Http2StreamState.HalfClosedRemote }
        }
    }

    /** Reserves an idle push stream without opening either direction. */
    internal func reserve(): Unit {
        synchronized(gate) {
            if (!isStreamIdle(current)) {
                invalidLocalStreamState("HTTP/2 stream was already reserved")
            }
            current = if (isLocalInitiator(initiator)) {
                Http2StreamState.ReservedLocal
            } else {
                Http2StreamState.ReservedRemote
            }
        }
    }

    /** Opens a reserved push stream when its response HEADERS is emitted or received. */
    internal func openReserved(endStream: Bool): Bool {
        synchronized(gate) {
            match (current) {
                case Http2StreamState.ReservedLocal =>
                    if (endStream) {
                        completeLocked(Http2ErrorCode.NoError, "HTTP/2 pushed stream completed on headers")
                    } else {
                        current = Http2StreamState.HalfClosedRemote
                        false
                    }
                case Http2StreamState.ReservedRemote =>
                    if (endStream) {
                        completeLocked(Http2ErrorCode.NoError, "HTTP/2 pushed stream completed on headers")
                    } else {
                        current = Http2StreamState.HalfClosedLocal
                        false
                    }
                case _ => invalidLocalStreamState("HTTP/2 stream is not reserved")
            }
        }
    }

    /** Applies a locally sent END_STREAM and returns whether this closed the stream. */
    internal func localEnd(): Bool {
        synchronized(gate) {
            match (current) {
                case Http2StreamState.Open => current = Http2StreamState.HalfClosedLocal; false
                case Http2StreamState.HalfClosedRemote => completeLocked(
                    Http2ErrorCode.NoError, "HTTP/2 stream completed normally"
                )
                case Http2StreamState.Idle =>
                    invalidLocalStreamState("HTTP/2 idle stream cannot send END_STREAM")
                case Http2StreamState.ReservedLocal | Http2StreamState.ReservedRemote =>
                    invalidLocalStreamState("HTTP/2 reserved stream cannot send DATA END_STREAM")
                case Http2StreamState.HalfClosedLocal =>
                    invalidLocalStreamState("HTTP/2 local stream side is already closed")
                case Http2StreamState.Closed =>
                    invalidLocalStreamState("HTTP/2 stream is closed")
            }
        }
    }

    /** Applies a peer END_STREAM and returns whether this closed the stream. */
    internal func peerEnd(): Bool {
        synchronized(gate) {
            match (current) {
                case Http2StreamState.Open => current = Http2StreamState.HalfClosedRemote; false
                case Http2StreamState.HalfClosedLocal => completeLocked(
                    Http2ErrorCode.NoError, "HTTP/2 stream completed normally"
                )
                case Http2StreamState.Idle => throw streamProtocolFailure(
                    id, Http2ErrorCode.ProtocolError, "HTTP/2 idle stream cannot receive END_STREAM"
                )
                case Http2StreamState.ReservedLocal | Http2StreamState.ReservedRemote =>
                    throw streamProtocolFailure(
                        id, Http2ErrorCode.ProtocolError,
                        "HTTP/2 reserved stream cannot receive DATA END_STREAM"
                    )
                case Http2StreamState.HalfClosedRemote => throw streamProtocolFailure(
                    id, Http2ErrorCode.StreamClosed, "HTTP/2 remote stream side is already closed"
                )
                case Http2StreamState.Closed => throw streamProtocolFailure(
                    id, Http2ErrorCode.StreamClosed, "HTTP/2 stream is closed"
                )
            }
        }
    }

    /** RST_STREAM is terminal and idempotent against all other terminal races. */
    internal func reset(code: Http2ErrorCode, reason: String): Bool {
        synchronized(gate) {
            if (isStreamIdle(current)) {
                throw streamProtocolFailure(
                    id, Http2ErrorCode.ProtocolError, "HTTP/2 idle stream cannot be reset"
                )
            }
            completeLocked(code, reason)
        }
    }

    /** Connection termination closes every live stream exactly once. */
    internal func connectionTerminated(completion: Http2ConnectionCompletion): Bool {
        synchronized(gate) { completeLocked(completion.code, completion.reason) }
    }

    private func completeLocked(code: Http2ErrorCode, reason: String): Bool {
        if (isStreamClosed(current)) { return false }
        current = Http2StreamState.Closed
        terminal = Some(Http2StreamCompletion(code, reason))
        terminalTransitions += 1
        true
    }
}

/**
 * 单连接有界登记表。关闭即移除流，依靠递增编号拒绝已消耗的编号，无需保留所有关闭记录。
 */
public class Http2StreamRegistry {
    private let role: Http2ConnectionRole
    private let hardMaximum: UInt32
    private let gate = Monitor()
    private let streams = ArrayList<Http2ManagedStream>()
    private var localMaximum: UInt32
    private var peerMaximum: UInt32
    private var nextLocalId: UInt32
    private var localIdsExhausted = false
    private var greatestPeerId: UInt32 = 0u32
    private var terminal: ?Http2ConnectionCompletion = None<Http2ConnectionCompletion>
    private var terminations: ?Http2StreamTerminationRegistry = None<Http2StreamTerminationRegistry>
    private var readerRegistration: ?Http2StreamTerminationRegistration =
        None<Http2StreamTerminationRegistration>

    /**
     * 统计当前登记表中的流。
     *
     * @return 含预留推送流的条目总数。
     */
    public prop activeCount: Int64 { get() { synchronized(gate) { streams.size } } }
    /**
     * 统计占用本端并发额度的流。
     *
     * @return 本端已开放且未关闭的流数，不含预留。
     */
    public prop activeLocalCount: Int64 { get() { synchronized(gate) { countInitiatorLocked(true) } } }
    /**
     * 统计占用对端并发额度的流。
     *
     * @return 对端已开放且未关闭的流数，不含预留。
     */
    public prop activePeerCount: Int64 { get() { synchronized(gate) { countInitiatorLocked(false) } } }
    /**
     * 指示对端允许本地发起的并发量。
     *
     * @return 经过本地硬上限截断的流数上限。
     */
    public prop peerMaxConcurrentStreams: UInt32 { get() { synchronized(gate) { peerMaximum } } }
    /**
     * 查询整条连接的终结原因。
     *
     * @return 登记表未关闭时为 None。
     */
    public prop completion: ?Http2ConnectionCompletion { get() { synchronized(gate) { terminal } } }

    /**
     * 按角色设置本地编号起点及双方并发容量。
     *
     * @param role 当前端点的客户端或服务端角色。
     * @param limits HTTP/2 资源限额，默认 Http2Limits()。
     */
    public init(role: Http2ConnectionRole, limits!: Http2Limits = Http2Limits()) {
        this.role = role
        hardMaximum = limits.maxConcurrentStreams
        localMaximum = limits.maxConcurrentStreams
        peerMaximum = limits.maxConcurrentStreams
        nextLocalId = if (isStreamClient(role)) { 1u32 } else { 2u32 }
    }

    /**
     * 关联连接级终结通知，使连接结束时所有活动流均被关闭。
     *
     * @param role 当前端点的客户端或服务端角色。
     * @param limits HTTP/2 资源限额，默认 Http2Limits()。
     * @param terminationRegistry 与此连接共享的终结通知表。
     * @throws IllegalStateException 连接终结通知表容量已满。
     */
    public init(
        role: Http2ConnectionRole,
        limits!: Http2Limits = Http2Limits(),
        terminationRegistry!: Http2StreamTerminationRegistry
    ) {
        this.role = role
        hardMaximum = limits.maxConcurrentStreams
        localMaximum = limits.maxConcurrentStreams
        peerMaximum = limits.maxConcurrentStreams
        nextLocalId = if (isStreamClient(role)) { 1u32 } else { 2u32 }
        terminations = Some(terminationRegistry)
        let registration = terminationRegistry.register(RegistryTerminationBridge(this))
        let discard = synchronized(gate) {
            if (terminal.isSome()) { true }
            else { readerRegistration = Some(registration); false }
        }
        if (discard) { registration.unregister() }
    }

    /**
     * 更新新开本地流适用的对端并发上限，不超过本地硬上限。
     *
     * @param value 新的并发流数上限，零表示暂停新流。
     */
    public func updatePeerMaxConcurrentStreams(value: UInt32): Unit {
        synchronized(gate) { peerMaximum = min(value, hardMaximum) }
    }

    /**
     * 更新后续对端开流适用的本地通告上限，不追溯关闭活动流。
     *
     * @param value 新的并发流数上限，零表示暂停新流。
     */
    public func updateLocalMaxConcurrentStreams(value: UInt32): Unit {
        synchronized(gate) { localMaximum = min(value, hardMaximum) }
    }

    /**
     * 查看下一候选编号，不占用编号也不保证准入。
     *
     * @return 候选流编号，容量不足、编号耗尽或登记表关闭时为 None。
     */
    public func nextLocalStreamCandidate(): ?Http2StreamId {
        synchronized(gate) {
            if (localIdsExhausted || terminal.isSome() || countInitiatorLocked(true) >= Int64(peerMaximum)) {
                None
            } else { Some(Http2StreamId(nextLocalId)) }
        }
    }

    /**
     * 在对端并发限制内分配符合端点奇偶规则的新编号。
     *
     * @param endStream 首部是否同时结束发起方方向，默认 false。
     * @return 已开放的本地流状态机。
     * @throws IllegalStateException 登记表已关闭。
     * @throws Http2StreamLimitException 并发或预留额度不足，或本地编号已耗尽。
     */
    public func openLocal(endStream!: Bool = false): Http2StreamStateMachine {
        synchronized(gate) {
            requireRegistryOpenLocked()
            if (countInitiatorLocked(true) >= Int64(peerMaximum)) {
                throw Http2StreamLimitException("HTTP/2 peer concurrent stream limit reached")
            }
            let id = claimNextLocalIdLocked()
            addStreamLocked(Http2StreamId(id), Http2StreamInitiator.Local, endStream)
        }
    }

    /**
     * 服务端按独立的应用限额预留推送编号。
     *
     * @param maxReserved 允许同时保留的推送流数量上限。
     * @return 尚未占用开放并发数的本地预留流。
     * @throws IllegalStateException 登记表已关闭。
     * @throws Http2StreamLimitException 并发或预留额度不足，或本地编号已耗尽。
     * @throws IllegalStateException 客户端不能发起推送承诺。
     */
    public func reserveLocal(maxReserved: UInt32): Http2StreamStateMachine {
        synchronized(gate) {
            requireRegistryOpenLocked()
            if (isStreamClient(role)) { invalidLocalStreamState("an HTTP/2 client cannot issue PUSH_PROMISE") }
            if (countInitiatorLocked(true, reserved: true) >= Int64(maxReserved)) {
                throw Http2StreamLimitException("HTTP/2 local reserved push limit reached")
            }
            let id = claimNextLocalIdLocked()
            addReservedStreamLocked(Http2StreamId(id), Http2StreamInitiator.Local)
        }
    }

    /**
     * 消费严格递增的对端编号并检查本地并发上限；因容量被拒仍消耗编号。
     *
     * @param streamId 操作对应的流编号。
     * @param endStream 首部是否同时结束发起方方向，默认 false。
     * @return 已开放的对端流状态机。
     * @throws IllegalStateException 登记表已关闭。
     * @throws Http2ProtocolException 对端编号为零、奇偶方向错误或没有严格递增。
     * @throws Http2ProtocolException 对端开流或预留推送超过相应限额。
     */
    public func openPeer(streamId: Http2StreamId, endStream!: Bool = false): Http2StreamStateMachine {
        synchronized(gate) {
            consumePeerIdLocked(streamId)
            if (countInitiatorLocked(false) >= Int64(localMaximum)) {
                throw streamProtocolFailure(
                    streamId, Http2ErrorCode.RefusedStream,
                    "HTTP/2 local concurrent stream limit reached"
                )
            }
            addStreamLocked(streamId, Http2StreamInitiator.Peer, endStream)
        }
    }

    /**
     * 对首个 HEADERS 畸形的流只消耗对端编号，不分配流对象。
     *
     * @param streamId 操作对应的流编号。
     * @throws IllegalStateException 登记表已关闭。
     * @throws Http2ProtocolException 对端编号为零、奇偶方向错误或没有严格递增。
     */
    public func discardUnadmittedPeer(streamId: Http2StreamId): Unit {
        synchronized(gate) { consumePeerIdLocked(streamId) }
    }

    private func consumePeerIdLocked(streamId: Http2StreamId): Unit {
        requireRegistryOpenLocked()
        requirePeerStreamIdLocked(streamId)
        if (streamId.value <= greatestPeerId) {
            throw streamConnectionFailure("HTTP/2 peer stream ids must increase monotonically")
        }
        // Refused and malformed streams consume their IDs without tombstones.
        greatestPeerId = streamId.value
    }

    /**
     * 接收推送承诺，即使因应用预留上限拒绝也消费编号。
     *
     * @param streamId 操作对应的流编号。
     * @param maxReserved 允许同时保留的推送流数量上限。
     * @return 对端预留的推送流。
     * @throws IllegalStateException 登记表已关闭。
     * @throws Http2ProtocolException 对端编号为零、奇偶方向错误或没有严格递增。
     * @throws Http2ProtocolException 对端开流或预留推送超过相应限额。
     * @throws Http2ProtocolException 服务端收到推送承诺。
     */
    public func reservePeer(streamId: Http2StreamId, maxReserved: UInt32): Http2StreamStateMachine {
        synchronized(gate) {
            if (!isStreamClient(role)) { throw streamConnectionFailure("an HTTP/2 server cannot receive PUSH_PROMISE") }
            consumePeerIdLocked(streamId)
            if (countInitiatorLocked(false, reserved: true) >= Int64(maxReserved)) {
                throw streamProtocolFailure(
                    streamId, Http2ErrorCode.RefusedStream,
                    "HTTP/2 peer reserved push limit reached"
                )
            }
            addReservedStreamLocked(streamId, Http2StreamInitiator.Peer)
        }
    }

    /**
     * 检查本地预留流能否发送首部，不改变状态。
     *
     * @param streamId 操作对应的流编号。
     * @throws Http2StreamLimitException 对端允许的并发流数已满。
     * @throws IllegalStateException 流不在活动表中或状态不允许本地操作。
     */
    public func checkReservedLocalOpening(streamId: Http2StreamId): Unit {
        synchronized(gate) { let _ = requireReservedOpeningLocked(streamId, true) }
    }

    /**
     * 发送响应 HEADERS 时启用本地承诺的流。
     *
     * @param streamId 操作对应的流编号。
     * @param endStream 响应首部是否同时结束推送正文，默认 false。
     * @throws Http2StreamLimitException 对端允许的并发流数已满。
     * @throws IllegalStateException 流不在活动表中或状态不允许本地操作。
     */
    public func openReservedLocal(streamId: Http2StreamId, endStream!: Bool = false): Unit {
        openReservedStream(streamId, true, endStream)
    }

    /**
     * 收到响应 HEADERS 时启用对端承诺的流。
     *
     * @param streamId 操作对应的流编号。
     * @param endStream 响应首部是否同时结束推送正文，默认 false。
     * @throws Http2ProtocolException 流编号或流状态不允许此次操作。
     * @throws Http2ProtocolException 已达到本地允许的并发上限。
     * @throws IllegalStateException 现有流不是对端预留流。
     */
    public func openReservedPeer(streamId: Http2StreamId, endStream!: Bool = false): Unit {
        openReservedStream(streamId, false, endStream)
    }

    /**
     * 按编号查询仍在登记表中的流。
     *
     * @param streamId 操作对应的流编号。
     * @return 共享的流状态机，不存在或已移除时为 None。
     */
    public func stream(streamId: Http2StreamId): ?Http2StreamStateMachine {
        synchronized(gate) {
            match (findStreamLocked(streamId)) {
                case Some(value) => Some(value.machine)
                case None => None<Http2StreamStateMachine>
            }
        }
    }

    /**
     * 记录本端发送结束，双向均结束则移除流。
     *
     * @param streamId 操作对应的流编号。
     * @throws IllegalStateException 流不在活动表中或状态不允许本地操作。
     */
    public func localEnd(streamId: Http2StreamId): Unit {
        let managed = requireActiveStream(streamId, false)
        let _ = managed.machine.localEnd()
        cleanupClosed(streamId, managed.machine)
    }

    /**
     * 记录对端发送结束，双向均结束则移除流。
     *
     * @param streamId 操作对应的流编号。
     * @throws Http2ProtocolException 流编号或流状态不允许此次操作。
     */
    public func peerEnd(streamId: Http2StreamId): Unit {
        let managed = requireActiveStream(streamId, true)
        let _ = managed.machine.peerEnd()
        cleanupClosed(streamId, managed.machine)
    }

    /**
     * 竞争重置流的终结权并移除已关闭流，不负责发送 RST_STREAM。
     *
     * @param streamId 操作对应的流编号。
     * @param code 操作对应的 HTTP/2 错误码。
     * @param reason 供终结诊断使用的原因。
     * @return 本次赢得终结时为 true，其他终结先完成时为 false。
     * @throws Http2ProtocolException 流编号或流状态不允许此次操作。
     */
    public func reset(streamId: Http2StreamId, code: Http2ErrorCode, reason: String): Bool {
        let managed = requireActiveStream(streamId, true)
        let won = managed.machine.reset(code, reason)
        cleanupClosed(streamId, managed.machine)
        won
    }

    /**
     * 封闭登记表并终结移除所有活动流，重复调用不覆盖结果。
     *
     * @param completion 连接终结时确定的错误码及原因。
     * @return 本次首次关闭登记表时为 true。
     */
    public func closeConnection(completion: Http2ConnectionCompletion): Bool {
        let (won, claimed) = synchronized(gate) {
            if (terminal.isSome()) { (false, Array<Http2ManagedStream>()) }
            else {
                terminal = Some(completion)
                let result = streams.toArray()
                streams.clear()
                (true, result)
            }
        }
        let registration = synchronized(gate) {
            let current = readerRegistration
            readerRegistration = None<Http2StreamTerminationRegistration>
            current
        }
        if (let Some(value) <- registration) { value.unregister() }
        for (managed in claimed) {
            let _ = managed.machine.connectionTerminated(completion)
        }
        won
    }

    /** Entry point used by the bound termination registry. */
    func readerTerminated(completion: Http2ConnectionCompletion): Unit {
        closeConnection(completion)
    }

    /** Transitions a reserved stream without admitting a second owner. */
    private func openReservedStream(streamId: Http2StreamId, local: Bool, endStream: Bool): Unit {
        synchronized(gate) {
            let managed = requireReservedOpeningLocked(streamId, local)
            if (managed.machine.openReserved(endStream)) { removeClosedLocked(streamId) }
            else { managed.reserved = false }
        }
    }

    private func requireReservedOpeningLocked(streamId: Http2StreamId, local: Bool): Http2ManagedStream {
        let managed = requireActiveStreamLocked(streamId, !local)
        if (isLocalInitiator(managed.machine.initiator) != local || !managed.reserved) {
            invalidLocalStreamState("HTTP/2 stream is not reserved for this initiator")
        }
        let limit = if (local) { peerMaximum } else { localMaximum }
        if (countInitiatorLocked(local) >= Int64(limit)) {
            if (local) { throw Http2StreamLimitException("HTTP/2 peer concurrent stream limit reached") }
            throw streamProtocolFailure(streamId, Http2ErrorCode.RefusedStream,
                "HTTP/2 local concurrent stream limit reached")
        }
        managed
    }

    private func addStreamLocked(
        id: Http2StreamId,
        initiator: Http2StreamInitiator,
        endStream: Bool
    ): Http2StreamStateMachine {
        let machine = Http2StreamStateMachine(id, initiator)
        machine.open(endStream)
        streams.add(Http2ManagedStream(machine))
        machine
    }

    private func addReservedStreamLocked(
        id: Http2StreamId,
        initiator: Http2StreamInitiator
    ): Http2StreamStateMachine {
        let machine = Http2StreamStateMachine(id, initiator)
        machine.reserve()
        streams.add(Http2ManagedStream(machine, reserved: true))
        machine
    }

    private func claimNextLocalIdLocked(): UInt32 {
        if (localIdsExhausted) {
            throw Http2StreamLimitException("HTTP/2 local stream ids are exhausted")
        }
        let id = nextLocalId
        if (id > 2147483645u32) { localIdsExhausted = true } else { nextLocalId += 2u32 }
        id
    }

    private func requireActiveStream(streamId: Http2StreamId, peerOperation: Bool): Http2ManagedStream {
        synchronized(gate) { requireActiveStreamLocked(streamId, peerOperation) }
    }

    private func requireActiveStreamLocked(streamId: Http2StreamId, peerOperation: Bool): Http2ManagedStream {
        match (findStreamLocked(streamId)) {
            case Some(value) => value
            case None =>
                if (peerOperation) { throw missingPeerStreamFailureLocked(streamId) }
                invalidLocalStreamState("HTTP/2 stream is not active")
        }
    }

    private func cleanupClosed(streamId: Http2StreamId, machine: Http2StreamStateMachine): Unit {
        if (!isStreamClosed(machine.state)) { return }
        synchronized(gate) { removeClosedLocked(streamId) }
    }

    private func removeClosedLocked(streamId: Http2StreamId): Unit {
        for (index in 0..streams.size) {
            if (streams[index].machine.id.value == streamId.value) {
                let _ = streams.remove(at: index)
                return
            }
        }
    }

    private func findStreamLocked(streamId: Http2StreamId): ?Http2ManagedStream {
        for (managed in streams) {
            if (managed.machine.id.value == streamId.value) { return Some(managed) }
        }
        None<Http2ManagedStream>
    }

    private func countInitiatorLocked(local: Bool, reserved!: Bool = false): Int64 {
        var count: Int64 = 0
        for (managed in streams) {
            if (managed.reserved == reserved && isLocalInitiator(managed.machine.initiator) == local) { count += 1 }
        }
        count
    }

    private func requireRegistryOpenLocked(): Unit {
        if (terminal.isSome()) {
            throw IllegalStateException("HTTP/2 connection stream registry is closed")
        }
    }

    private func requirePeerStreamIdLocked(streamId: Http2StreamId): Unit {
        if (!streamId.isStream()) {
            throw streamConnectionFailure("HTTP/2 peer stream id must be non-zero")
        }
        let expectedOdd = !isStreamClient(role)
        if (((streamId.value & 1u32) == 1u32) != expectedOdd) {
            throw streamConnectionFailure("HTTP/2 peer stream id has the wrong initiator parity")
        }
    }

    private func missingPeerStreamFailureLocked(streamId: Http2StreamId): Http2ProtocolException {
        if (!streamId.isStream()) {
            return streamConnectionFailure("HTTP/2 frame cannot end stream zero")
        }
        let peerOdd = !isStreamClient(role)
        let actualOdd = (streamId.value & 1u32) == 1u32
        let isUnused = if (actualOdd == peerOdd) { streamId.value > greatestPeerId }
            else { !localIdsExhausted && streamId.value >= nextLocalId }
        if (isUnused) { return streamConnectionFailure("HTTP/2 frame referenced an idle stream") }
        streamProtocolFailure(streamId, Http2ErrorCode.StreamClosed, "HTTP/2 stream is not active")
    }
}

/**
 * 用于将一次连接终结通知分发给流所有者的接口，不执行传输。
 */
public interface Http2StreamTerminationListener {
    /**
     * 接收连接的首次终结结果，每个有效登记至多调用一次。
     *
     * @param completion 连接终结时确定的错误码及原因。
     */
    func streamTerminated(completion: Http2ConnectionCompletion): Unit
}

/**
 * 持有可撤销的连接终结通知登记。
 */
public class Http2StreamTerminationRegistration {
    private let registry: Http2StreamTerminationRegistry
    private let id: Int64
    private let removed = AtomicBool(false)

    internal init(registry: Http2StreamTerminationRegistry, id: Int64) {
        this.registry = registry
        this.id = id
    }

    /**
     * 幂等移除尚未被终结方领取的监听。
     */
    public func unregister(): Unit {
        if (!removed.swap(true)) { registry.unregister(id) }
    }
}

/**
 * 有界的连接终结通知表。终结后同步通知新登记者，避免错过连接关闭。
 */
public class Http2StreamTerminationRegistry {
    private let limit: Int64
    private let gate = Monitor()
    private var nextId: Int64 = 1
    private var listeners = HashMap<Int64, Http2StreamTerminationListener>()
    private var terminal: ?Http2ConnectionCompletion = None<Http2ConnectionCompletion>

    /**
     * 统计尚未领取或注销的监听。
     *
     * @return 当前等待连接终结的登记数。
     */
    public prop activeCount: Int64 { get() { synchronized(gate) { listeners.size } } }

    /**
     * 在常规监听数量之外增加预留容量。
     *
     * @param maxListeners 常规监听数量上限，须为正。
     * @param reservedListeners 额外预留数量，默认零。
     * @throws IllegalArgumentException 常规监听上限为零。
     */
    public init(maxListeners: UInt32, reservedListeners!: UInt32 = 0u32) {
        if (maxListeners == 0u32) {
            throw IllegalArgumentException("HTTP/2 stream listener limit must be positive")
        }
        limit = Int64(maxListeners) + Int64(reservedListeners)
    }

    /**
     * 登记终结回调；若连接已终结，在返回前用已保存的结果同步通知。
     *
     * @param listener 接收连接终结记录的监听者。
     * @return 可用于撤销未领取监听的登记凭据。
     * @throws IllegalStateException 活动登记已达到总容量。
     */
    public func register(
        listener: Http2StreamTerminationListener
    ): Http2StreamTerminationRegistration {
        var immediate: ?Http2ConnectionCompletion = None<Http2ConnectionCompletion>
        let id = synchronized(gate) {
            match (terminal) {
                case Some(value) => immediate = Some(value); 0
                case None =>
                    if (listeners.size >= limit) {
                        throw IllegalStateException("HTTP/2 stream listener limit reached")
                    }
                    let current = nextId
                    nextId += 1
                    listeners[current] = listener
                    current
            }
        }
        if (let Some(value) <- immediate) { notifyStreamListener(listener, value) }
        Http2StreamTerminationRegistration(this, id)
    }

    /**
     * 领取全部现有监听，在锁外逐个通知。单个回调的 Exception 不影响其余监听。
     *
     * @param completion 连接终结时确定的错误码及原因。
     * @return 首次发布终结结果时为 true。
     */
    public func terminate(completion: Http2ConnectionCompletion): Bool {
        let claimed = synchronized(gate) {
            if (terminal.isSome()) { return false }
            terminal = Some(completion)
            let result = ArrayList<Http2StreamTerminationListener>()
            for (listener in listeners.values()) { result.add(listener) }
            listeners = HashMap<Int64, Http2StreamTerminationListener>()
            result
        }
        for (listener in claimed) { notifyStreamListener(listener, completion) }
        true
    }

    func unregister(id: Int64): Unit {
        if (id == 0) { return }
        synchronized(gate) { listeners.remove(id) }
    }
}

private class RegistryTerminationBridge <: Http2StreamTerminationListener {
    private let registry: Http2StreamRegistry
    init(registry: Http2StreamRegistry) { this.registry = registry }
    public func streamTerminated(completion: Http2ConnectionCompletion): Unit {
        registry.readerTerminated(completion)
    }
}

private class Http2ManagedStream {
    let machine: Http2StreamStateMachine
    var reserved: Bool
    init(machine: Http2StreamStateMachine, reserved!: Bool = false) {
        this.machine = machine
        this.reserved = reserved
    }
}

private func notifyStreamListener(
    listener: Http2StreamTerminationListener,
    completion: Http2ConnectionCompletion
): Unit {
    try { listener.streamTerminated(completion) } catch (_: Exception) {}
}

private func invalidLocalStreamState(message: String): Nothing {
    throw IllegalStateException(message)
}

private func streamConnectionFailure(message: String): Http2ProtocolException {
    Http2ProtocolException(Http2ErrorCode.ProtocolError, Http2ErrorScope.Connection, message)
}

private func streamProtocolFailure(
    streamId: Http2StreamId,
    code: Http2ErrorCode,
    message: String
): Http2ProtocolException {
    Http2ProtocolException(code, Http2ErrorScope.Stream(streamId), message)
}

private func isLocalInitiator(value: Http2StreamInitiator): Bool {
    match (value) { case Http2StreamInitiator.Local => true; case _ => false }
}

private func isStreamClient(value: Http2ConnectionRole): Bool {
    match (value) { case Http2ConnectionRole.Client => true; case _ => false }
}

private func isStreamIdle(value: Http2StreamState): Bool {
    match (value) { case Http2StreamState.Idle => true; case _ => false }
}

private func isStreamClosed(value: Http2StreamState): Bool {
    match (value) { case Http2StreamState.Closed => true; case _ => false }
}
