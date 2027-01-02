/*
 * Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea,
 * src/internal/http2/flow_control.cj, under Apache-2.0. Modified for Oros:
 * final package `oros.http.h2`.
 *
 * Protocol credit and fair reservation eligibility share one monitor.
 * Only the parent connection waits; the frame package never parks a task.
 */
internal package oros.http.h2

import oros.binary.{getU32BE, putU32BE}
import oros.bytes.ByteView
import std.collection.ArrayList
import std.sync.Monitor

private let Http2DefaultWindow: Int64 = 65535
private let Http2MaxWindow: Int64 = 2147483647
private let Http2ConnectionUpdateThreshold: Int64 = Http2DefaultWindow / 2

/**
 * 区分 DATA 发送额度的预留、实际扣减和归还。
 */
public enum Http2SendPermitState {
    /**
     * 已占用可预留额度，尚未扣减协议窗口。
     */
    | Reserved
    /**
     * 额度已扣减，可交给写入方。
     */
    | Sending
    /**
     * 预留已撤销，不可再发送。
     */
    | Cancelled
}

/**
 * 一次无阻塞的发送准入结果。
 */
public enum Http2SendAdmission {
    /**
     * 即时获得发送许可，携带已预留的 DATA 额度凭据。
     */
    | Granted(Http2SendPermit)
    /**
     * 尚未取得额度，携带用于轮询和退出等待的登记凭据。
     */
    | Enrolled(Http2SendEnrollment)
    /**
     * 流或发送方向已退役。
     */
    | Retired
    /**
     * 有界等待队列已满。
     */
    | Full
}

/**
 * 持锁检查发送等待者的结果。
 */
public enum Http2SendPoll {
    /**
     * 等待者已获准发送，携带预留 DATA 额度的许可。
     */
    | Granted(Http2SendPermit)
    /**
     * 当前仍需等待。
     */
    | Pending
    /**
     * 该流已不能继续发送。
     */
    | Retired
}

/**
 * 单个受阻生产者的登记凭据，检查和休眠共用流控监视器。
 */
public struct Http2SendEnrollment {
    /**
     * 标识等待额度时必须持有的锁。
     *
     * @return 与窗口和唤醒共用的监视器。
     */
    public let monitor: Monitor
    private let flow: Http2FlowController
    private let stream: Http2FlowStream
    private let requested: Int64

    init(flow: Http2FlowController, stream: Http2FlowStream, requested: Int64, monitor: Monitor) {
        this.flow = flow
        this.stream = stream
        this.requested = requested
        this.monitor = monitor
    }

    /**
     * 持有 monitor 时检查额度，以免检查与挂起之间丢失唤醒。
     *
     * @return 已获许可、等待中或已退役。
     */
    public func pollLocked(): Http2SendPoll { flow.pollSendLocked(stream, requested) }

    /**
     * 撤销等待登记并通知其他等待者。
     *
     * @param publishGrant 是否将授予次序计入后续调度，默认 false。
     */
    public func withdraw(publishGrant!: Bool = false): Unit { flow.withdrawSend(stream, publishGrant) }
}

/**
 * 单条流在同一时点的窗口与缓冲计账。
 */
public class Http2FlowSnapshot {
    /**
     * 记录发送协议窗口，缩窗后可能为负。
     *
     * @return 当前发送窗口字节数，尚未扣除预留。
     */
    public let sendWindow: Int64
    /**
     * 记录接收协议窗口。
     *
     * @return 当前接收窗口字节数。
     */
    public let receiveWindow: Int64
    /**
     * 记录已预留但尚未发送的容量。
     *
     * @return 等待扣减的发送字节数。
     */
    public let reservedSendBytes: Int64
    /**
     * 记录尚未归还的接收额度。
     *
     * @return 已接收而未消费的字节数。
     */
    public let bufferedReceiveBytes: Int64

    /**
     * 保存指定流的窗口与占用读数。
     *
     * @param sendWindow 流发送窗口字节数。
     * @param receiveWindow 流接收窗口字节数。
     * @param reservedSendBytes 尚未扣减的发送预留字节数。
     * @param bufferedReceiveBytes 未消费的接收字节数。
     */
    public init(
        sendWindow: Int64,
        receiveWindow: Int64,
        reservedSendBytes: Int64,
        bufferedReceiveBytes: Int64
    ) {
        this.sendWindow = sendWindow
        this.receiveWindow = receiveWindow
        this.reservedSendBytes = reservedSendBytes
        this.bufferedReceiveBytes = bufferedReceiveBytes
    }
}

/**
 * 有限的 DATA 发送预留，不缓存正文。真正发帧前调用 beginSend，放弃时调用 cancel。
 */
public class Http2SendPermit {
    internal let id: Int64
    /**
     * 标识额度所属的流。
     *
     * @return 已预留发送额度的流编号。
     */
    public let streamId: Http2StreamId
    /**
     * 限定一次许可的发送量。
     *
     * @return 连接和流共同预留的字节数。
     */
    public let amount: Int64
    private let controller: Http2FlowController
    internal var current = Http2SendPermitState.Reserved

    /**
     * 查看许可的使用情况。
     *
     * @return 当前预留、发送或撤销状态。
     */
    public prop state: Http2SendPermitState { get() { controller.permitState(this) } }

    internal init(
        id: Int64,
        controller: Http2FlowController,
        streamId: Http2StreamId,
        amount: Int64
    ) {
        this.id = id
        this.controller = controller
        this.streamId = streamId
        this.amount = amount
    }

    /**
     * 立即尝试扣减两个窗口，不等待；缩窗导致额度不足时保留预留。
     *
     * @return 本次成功转为发送状态时为 true。
     */
    public func beginSend(): Bool { controller.beginPermit(this) }

    /**
     * 归还未发送的预留，重复调用无效。
     *
     * @return 本次实际撤销预留时为 true。
     */
    public func cancel(): Bool { controller.cancelPermit(this) }
}

/* Only the original body holder can return this detached window debit. */
/**
 * 保留正常结束流尚可读取的后缀所占连接额度。
 */
public class Http2BodyCredit {
    private let controller: Http2FlowController
    internal var remaining: Int64
    internal var settled = false
    internal init(controller: Http2FlowController, remaining: Int64) {
        this.controller = controller; this.remaining = remaining
    }
    /**
     * 按已消费的后缀归还连接额度。
     *
     * @param bytes 本次消费的字节数，不得超过未消费的余额。
     * @return 需回写的窗口更新帧，无需发送时为空。
     * @throws IllegalArgumentException 消费量为负或超过保留后缀。
     */
    public func consume(bytes: Int64): Array<Http2Frame> { controller.releaseBody(this, bytes, false) }
    /**
     * 放弃剩余后缀并归还连接额度。
     *
     * @return 需回写的连接窗口更新帧。
     */
    public func discard(): Array<Http2Frame> { controller.releaseBody(this, 0, true) }
}

/**
 * 原子协调连接和流的发送与接收窗口，无阻塞且不保存 DATA，只记录字节占用。
 */
public class Http2FlowController {
    private let limits: Http2Limits
    private let maximumStreamCount: Int64
    private let gate = Monitor()
    private let streams = ArrayList<Http2FlowStream>()
    private let permits = ArrayList<Http2SendPermit>()
    private let waiting = ArrayList<Http2FlowStream>()
    private var sendStopped = false
    private var sendConnectionWindow: Int64 = Http2DefaultWindow
    private var receiveConnectionWindow: Int64 = Http2DefaultWindow
    private var pendingConnectionReceiveCredit: Int64 = 0
    private var detachedBytes: Int64 = 0
    private var reservedConnectionBytes: Int64 = 0
    private var sendInitialStreamWindow: Int64 = Http2DefaultWindow
    private var receiveInitialStreamWindow: Int64
    private var streamUpdateThreshold: Int64
    private var peerMaxFrameSize: Int64 = 16384
    private var sendStallCount: Int64 = 0
    private var nextPermitId: Int64 = 1
    private var closed = false

    /**
     * 扣除预留计算连接可发送量。
     *
     * @return 当前未预留的连接发送字节数。
     */
    public prop sendConnectionAvailable: Int64 {
        get() { synchronized(gate) { sendConnectionWindow - reservedConnectionBytes } }
    }
    /**
     * 查询连接还能接收的 DATA 总量。
     *
     * @return 剩余连接接收窗口字节数。
     */
    public prop receiveConnectionAvailable: Int64 {
        get() { synchronized(gate) { receiveConnectionWindow } }
    }
    /**
     * 统计已开户且尚未移出的流。
     *
     * @return 活动流控账户数量。
     */
    public prop activeStreamCount: Int64 { get() { synchronized(gate) { streams.size } } }
    /**
     * 统计未消费的许可。
     *
     * @return 尚在预留状态的许可数。
     */
    public prop pendingPermitCount: Int64 { get() { synchronized(gate) { permits.size } } }
    /**
     * 统计因发送额度等条件受阻的次数。
     *
     * @return 流控停顿累计次数。
     */
    public prop flowControlStalls: Int64 { get() { synchronized(gate) { sendStallCount } } }
    /**
     * 统计仍占用连接接收额度的正文。
     *
     * @return 含已分离后缀的缓冲字节数。
     */
    public prop bufferedReceiveBytes: Int64 {
        get() {
            synchronized(gate) {
                var total = detachedBytes
                for (stream in streams) { total += stream.bufferedReceiveBytes }
                total
            }
        }
    }

    /**
     * 配置窗口和有界流账户，许可数受 maxConcurrentStreams 约束。
     *
     * @param limits HTTP/2 资源限额，默认 Http2Limits()。
     * @param maximumStreams 流控账户总数上限，默认取本地并发流上限，不得更小。
     * @throws IllegalArgumentException 流控容量小于本地并发准入上限。
     */
    public init(limits!: Http2Limits = Http2Limits(), maximumStreams!: UInt32 = limits.maxConcurrentStreams) {
        if (maximumStreams < limits.maxConcurrentStreams) {
            throw IllegalArgumentException("HTTP/2 total flow stream capacity cannot reduce local admission")
        }
        this.limits = limits
        maximumStreamCount = Int64(maximumStreams)
        // The peer may have sent under the RFC default before seeing our
        // initial SETTINGS. Accept that prefix until ACK, but return consumed
        // credit at the advertised cadence even if consumption precedes ACK.
        let advertised = Int64(limits.initialWindowSize)
        receiveInitialStreamWindow = max(Http2DefaultWindow, advertised)
        streamUpdateThreshold = max(1, advertised / 2)
    }

    /**
     * 为非零流建立独立收发账户。
     *
     * @param streamId 操作对应的流编号。
     * @throws IllegalArgumentException 流编号为零。
     * @throws Http2StreamLimitException 流控账户已满。
     * @throws IllegalStateException 已开户或控制器已关闭。
     */
    public func openStream(streamId: Http2StreamId): Unit {
        if (!streamId.isStream()) {
            throw IllegalArgumentException("HTTP/2 flow stream id must be non-zero")
        }
        synchronized(gate) {
            requireFlowOpenLocked()
            if (findFlowStreamLocked(streamId).isSome()) {
                throw IllegalStateException("HTTP/2 flow stream is already open")
            }
            if (streams.size >= maximumStreamCount) {
                throw Http2StreamLimitException("HTTP/2 total owned flow stream limit reached")
            }
            streams.add(Http2FlowStream(streamId, sendInitialStreamWindow, receiveInitialStreamWindow))
        }
    }

    /**
     * 移除流、撤销未发许可并归还丢弃数据的连接额度，不再更新该流窗口。
     *
     * @param streamId 操作对应的流编号。
     * @return 应回写的连接窗口更新帧。
     */
    public func closeStream(streamId: Http2StreamId): Array<Http2Frame> {
        let discarded = synchronized(gate) {
            let index = findFlowStreamIndexLocked(streamId)
            if (index < 0) { 0 }
            else {
                let stream = streams.remove(at: index)
                stream.active = false
                gate.notifyAll()
                cancelStreamPermitsLocked(streamId)
                // A stream boundary is a natural flush point for all coalesced
                // connection credit, including credit consumed on other streams.
                let returned = stream.bufferedReceiveBytes + pendingConnectionReceiveCredit
                pendingConnectionReceiveCredit = 0
                receiveConnectionWindow += returned
                returned
            }
        }
        if (discarded == 0) { [] }
        else { [encodeHttp2WindowUpdate(Http2StreamId(0u32), UInt32(discarded), limits: limits)] }
    }

    /**
     * 移除正常结束流的账户但保留可读后缀的连接借记。
     *
     * @param id 目标逻辑流的编号。
     * @return 由正文持有并负责消费或丢弃的额度凭据。
     * @throws IllegalStateException 目标流不在活动账户中。
     */
    public func detachBody(id: Http2StreamId): Http2BodyCredit {
        synchronized(gate) {
            let index = findFlowStreamIndexLocked(id)
            if (index < 0) { throw IllegalStateException("HTTP/2 flow stream is not active") }
            let receipt = Http2BodyCredit(this, streams[index].bufferedReceiveBytes)
            streams[index].active = false
            gate.notifyAll()
            let _ = streams.remove(at: index)
            cancelStreamPermitsLocked(id)
            detachedBytes += receipt.remaining
            receipt
        }
    }

    internal func releaseBody(receipt: Http2BodyCredit, count: Int64, discard: Bool): Array<Http2Frame> {
        synchronized(gate) {
            let bytes = if (discard) { receipt.remaining } else { count }
            if (bytes < 0 || bytes > receipt.remaining) {
                throw IllegalArgumentException("HTTP/2 body credit exceeds retained suffix")
            }
            if (receipt.settled) { return [] }
            receipt.remaining -= bytes
            receipt.settled = receipt.remaining == 0
            if (closed) { return [] }
            detachedBytes -= bytes
            returnConnectionCreditLocked(bytes, receipt.remaining == 0)
        }
    }

    /**
     * 对已关闭流迟到的 DATA 仍按连接窗口计账，不重新开户。
     *
     * @param bytes 迟到的 DATA 载荷字节数，含填充。
     * @return 归还所弃字节所需的窗口更新帧。
     * @throws IllegalArgumentException DATA 长度为负。
     * @throws Http2ProtocolException 接收窗口不足。
     */
    public func discardClosedData(bytes: Int64): Array<Http2Frame> {
        synchronized(gate) {
            requireFlowOpenLocked()
            if (bytes < 0) { throw IllegalArgumentException("negative DATA length") }
            if (bytes > receiveConnectionWindow) {
                throw flowConnectionError("late DATA exceeded the connection receive window")
            }
            receiveConnectionWindow -= bytes
            returnConnectionCreditLocked(bytes, false)
        }
    }

    private func returnConnectionCreditLocked(bytes: Int64, flush: Bool): Array<Http2Frame> {
        pendingConnectionReceiveCredit += bytes
        let credit = pendingConnectionReceiveCredit
        if (credit == 0 || (!flush && receiveConnectionWindow != 0 && credit < Http2ConnectionUpdateThreshold)) {
            return []
        }
        let frame = encodeHttp2WindowUpdate(Http2StreamId(0u32), UInt32(credit), limits: limits)
        pendingConnectionReceiveCredit = 0
        receiveConnectionWindow += credit
        [frame]
    }

    /**
     * 幂等撤销所有未发许可，清空流控状态并唤醒等待者。
     */
    public func close(): Unit {
        synchronized(gate) {
            if (closed) { return }
            closed = true
            gate.notifyAll()
            for (permit in permits) { permit.current = Http2SendPermitState.Cancelled }
            permits.clear()
            streams.clear()
            reservedConnectionBytes = 0
            detachedBytes = 0
            pendingConnectionReceiveCredit = 0
        }
    }

    /**
     * 读取单流的窗口和占用情况。
     *
     * @param streamId 操作对应的流编号。
     * @return 指定流的独立计账快照。
     * @throws IllegalStateException 目标流不在活动账户中。
     */
    public func snapshot(streamId: Http2StreamId): Http2FlowSnapshot {
        synchronized(gate) {
            let stream = requireFlowStreamLocked(streamId)
            Http2FlowSnapshot(
                stream.sendWindow, stream.receiveWindow,
                stream.reservedSendBytes, stream.bufferedReceiveBytes
            )
        }
    }

    /**
     * 不排队地尝试预留两个发送窗口中的可用部分。
     *
     * @param streamId 操作对应的流编号。
     * @param requested 期望发送的正字节数，实际准许量可能更小。
     * @return 发送许可；无额度、已有优先等待者或停止发送等情况下为 None。
     * @throws IllegalStateException 目标流不在活动账户中。
     * @throws IllegalArgumentException 请求字节数非正。
     */
    public func tryReserveSend(streamId: Http2StreamId, requested: Int64): ?Http2SendPermit {
        requirePositiveFlowBytes(requested)
        synchronized(gate) {
            requireFlowOpenLocked()
            if (sendStopped || permits.size >= Int64(limits.maxConcurrentStreams) || eligibleWaiterLocked().isSome()) {
                return None<Http2SendPermit>
            }
            let stream = requireFlowStreamLocked(streamId)
            let amount = reservableLocked(stream, requested)
            if (amount <= 0) { None<Http2SendPermit> }
            else { Some(reserveLocked(stream, amount)) }
        }
    }

    /**
     * 立即获取许可或登记一个有界等待者，不挂起调用者。
     *
     * @param id 目标逻辑流的编号。
     * @param requested 期望发送的正字节数，实际准许量可能更小。
     * @return 准许、登记、退役或队列满的结果。
     * @throws IllegalArgumentException 请求字节数非正。
     * @throws IllegalStateException 同一流已登记等待。
     */
    public func tryReserveOrEnroll(id: Http2StreamId, requested: Int64): Http2SendAdmission {
        requirePositiveFlowBytes(requested)
        synchronized(gate) {
            if (closed || sendStopped) { return Http2SendAdmission.Retired }
            let stream = match (findFlowStreamLocked(id)) {
                case Some(value) => value
                case None => return Http2SendAdmission.Retired
            }
            if (stream.waiting) { throw IllegalStateException("duplicate HTTP/2 send waiter") }
            let amount = reservableLocked(stream, requested)
            if (amount > 0 && permits.size < Int64(limits.maxConcurrentStreams) && eligibleWaiterLocked().isNone()) {
                return Http2SendAdmission.Granted(reserveLocked(stream, amount))
            }
            if (waiting.size >= maximumStreamCount) { return Http2SendAdmission.Full }
            let admission = Http2SendAdmission.Enrolled(Http2SendEnrollment(this, stream, requested, gate))
            waiting.add(stream)
            stream.waiting = true
            sendStallCount++
            gate.notifyAll()
            admission
        }
    }

    func pollSendLocked(stream: Http2FlowStream, requested: Int64): Http2SendPoll {
        if (closed || sendStopped || !stream.active) { return Http2SendPoll.Retired }
        if (permits.size < Int64(limits.maxConcurrentStreams) &&
            let Some(chosen) <- eligibleWaiterLocked() && refEq(chosen, stream)) {
            let permit = reserveLocked(stream, reservableLocked(stream, requested), publishOrder: false)
            stream.waitingGrantId = permit.id
            return Http2SendPoll.Granted(permit)
        }
        Http2SendPoll.Pending
    }

    func withdrawSend(stream: Http2FlowStream, publishGrant: Bool): Unit {
        synchronized(gate) {
            for (index in 0..waiting.size) {
                if (refEq(waiting[index], stream)) { let _ = waiting.remove(at: index); break }
            }
            if (publishGrant) {
                stream.lastSendGrantOrder = max(stream.lastSendGrantOrder, stream.waitingGrantId)
            }
            stream.waiting = false
            stream.waitingGrantId = 0
            gate.notifyAll()
        }
    }

    private func eligibleWaiterLocked(): ?Http2FlowStream {
        if (sendConnectionWindow <= reservedConnectionBytes) { return None }
        var best: ?Http2FlowStream = None
        for (stream in waiting) {
            if (!stream.active || stream.waitingGrantId != 0 || stream.sendWindow <= stream.reservedSendBytes) { continue }
            if (let Some(previous) <- best) {
                if (previous.lastSendGrantOrder < stream.lastSendGrantOrder ||
                    (previous.lastSendGrantOrder == stream.lastSendGrantOrder && previous.id.value < stream.id.value)) { continue }
            }
            best = Some(stream)
        }
        best
    }

    /**
     * 停止新的发送准入，保留已交付正文占用的接收额度。
     */
    public func stopSending(): Unit {
        synchronized(gate) { sendStopped = true; gate.notifyAll() }
    }

    @When[test]
    public func sendMonitorForTest(): Monitor { gate }

    @When[test]
    public func sendEnrollmentsForTestLocked(): Int64 { waiting.size }

    /**
     * 将收到的 WINDOW_UPDATE 增量应用于连接或流的发送窗口。
     *
     * @param frame 待解析的完整 HTTP/2 帧。
     * @throws Http2ProtocolException 帧长度无效、增量为零或适用窗口溢出。
     */
    public func receiveWindowUpdate(frame: Http2Frame): Unit {
        let increment = decodeHttp2WindowUpdate(frame)
        synchronized(gate) {
            requireFlowOpenLocked()
            if (frame.header.streamId.isConnection()) {
                if (sendConnectionWindow > Http2MaxWindow - Int64(increment)) {
                    throw flowConnectionError("HTTP/2 connection send window overflow")
                }
                sendConnectionWindow += Int64(increment)
            } else {
                let stream = requireFlowStreamProtocolLocked(frame.header.streamId)
                if (stream.sendWindow > Http2MaxWindow - Int64(increment)) {
                    throw flowStreamError(frame.header.streamId, "HTTP/2 stream send window overflow")
                }
                stream.sendWindow += Int64(increment)
            }
            gate.notifyAll()
        }
    }

    /**
     * 原子调整所有活动流的发送窗口，不改变连接窗口。允许缩为负值，任一溢出时不提交。
     *
     * @param update 对端设置更新，含初始窗口差值。
     * @throws Http2ProtocolException 应用后至少一个流窗口溢出。
     */
    public func applyPeerSettings(update: Http2SettingsUpdate): Unit {
        synchronized(gate) {
            requireFlowOpenLocked()
            let nextInitial = Int64(update.peer.initialWindowSize)
            let delta = nextInitial - sendInitialStreamWindow
            for (stream in streams) {
                let next = stream.sendWindow + delta
                if (next > Http2MaxWindow || next < -Http2MaxWindow) {
                    throw flowConnectionError("HTTP/2 SETTINGS caused a stream send window overflow")
                }
            }
            for (stream in streams) { stream.sendWindow += delta }
            sendInitialStreamWindow = nextInitial
            peerMaxFrameSize = Int64(update.peer.maxFrameSize)
            gate.notifyAll()
        }
    }

    /**
     * 按本端通告的新初始窗口调整各流接收额度。
     *
     * @param value 不超过 31 位的新初始窗口字节数。
     * @throws IllegalArgumentException 初始窗口超过 31 位。
     * @throws IllegalStateException 调整后接收窗口溢出。
     */
    public func updateLocalInitialWindowSize(value: UInt32): Unit {
        if (value > UInt32(Http2MaxWindow)) {
            throw IllegalArgumentException("HTTP/2 local initial window must fit 31 bits")
        }
        synchronized(gate) {
            requireFlowOpenLocked()
            let nextInitial = Int64(value)
            let delta = nextInitial - receiveInitialStreamWindow
            if (delta == 0) { return }
            for (stream in streams) {
                let next = stream.receiveWindow + delta
                if (next > Http2MaxWindow || next < -Http2MaxWindow) {
                    throw IllegalStateException("HTTP/2 local SETTINGS caused a receive window overflow")
                }
            }
            for (stream in streams) { stream.receiveWindow += delta }
            receiveInitialStreamWindow = nextInitial
            streamUpdateThreshold = max(1, nextInitial / 2)
        }
    }

    /**
     * 扣减连接和流的接收窗口，计入 DATA 的全部填充开销。
     *
     * @param streamId 操作对应的流编号。
     * @param flowControlledBytes 包含填充的完整 DATA 载荷字节数。
     * @throws IllegalArgumentException DATA 长度为负。
     * @throws Http2ProtocolException 接收窗口不足。
     */
    public func receiveData(streamId: Http2StreamId, flowControlledBytes: Int64): Unit {
        if (flowControlledBytes < 0) {
            throw IllegalArgumentException("HTTP/2 DATA length must not be negative")
        }
        synchronized(gate) {
            requireFlowOpenLocked()
            let stream = requireFlowStreamProtocolLocked(streamId)
            if (flowControlledBytes > receiveConnectionWindow) {
                throw flowConnectionError("HTTP/2 DATA exceeded the connection receive window")
            }
            // A shrink can leave a negative window. Empty END_STREAM costs
            // nothing, unlike an empty body with a nonzero padding envelope.
            if (flowControlledBytes > 0 && flowControlledBytes > stream.receiveWindow) {
                throw flowStreamError(streamId, "HTTP/2 DATA exceeded the stream receive window")
            }
            receiveConnectionWindow -= flowControlledBytes
            stream.receiveWindow -= flowControlledBytes
            stream.bufferedReceiveBytes += flowControlledBytes
        }
    }

    /**
     * 按应用实际消费归还接收额度，小额更新合并到半窗口阈值。
     *
     * @param streamId 操作对应的流编号。
     * @param bytes 本次消费的字节数，必须为正且不得超过未消费的余额。
     * @return 当前须发送的 WINDOW_UPDATE 帧，合并等待时为空。
     * @throws IllegalStateException 目标流不在活动账户中。
     * @throws IllegalArgumentException 消费量为零、为负或超过未消费的余额。
     */
    public func consumeReceived(streamId: Http2StreamId, bytes: Int64): Array<Http2Frame> {
        consumeReceivedWithPolicy(streamId, bytes, false)
    }

    /**
     * 丢弃正文时立即归还已消费额度，避免占用共享窗口。
     *
     * @param streamId 操作对应的流编号。
     * @param bytes 本次消费的字节数，必须为正且不得超过未消费的余额。
     * @return 应立即发送的窗口更新帧。
     * @throws IllegalStateException 目标流不在活动账户中。
     * @throws IllegalArgumentException 消费量为零、为负或超过未消费的余额。
     */
    public func consumeReceivedNow(streamId: Http2StreamId, bytes: Int64): Array<Http2Frame> {
        consumeReceivedWithPolicy(streamId, bytes, true)
    }

    /**
     * 仅当对端已无法继续发送 DATA 时刷新合并中的连接额度。
     *
     * @return 需要发送的连接窗口更新帧，无需刷新时为空。
     */
    public func flushStalledConnectionReceiveCredit(): Array<Http2Frame> {
        let credit = synchronized(gate) {
            if (closed || receiveConnectionWindow != 0 || pendingConnectionReceiveCredit == 0) {
                0
            } else {
                let claimed = pendingConnectionReceiveCredit
                if (receiveConnectionWindow > Http2MaxWindow - claimed) {
                    throw IllegalStateException("HTTP/2 connection receive credit accounting overflow")
                }
                receiveConnectionWindow += claimed
                pendingConnectionReceiveCredit = 0
                claimed
            }
        }
        if (credit == 0) { [] }
        else { [encodeHttp2WindowUpdate(Http2StreamId(0u32), UInt32(credit), limits: limits)] }
    }

    private func consumeReceivedWithPolicy(
        streamId: Http2StreamId,
        bytes: Int64,
        force: Bool
    ): Array<Http2Frame> {
        requirePositiveFlowBytes(bytes)
        synchronized(gate) {
            requireFlowOpenLocked()
            let stream = requireFlowStreamLocked(streamId)
            if (bytes > stream.bufferedReceiveBytes) {
                throw IllegalArgumentException("HTTP/2 cannot consume more DATA than was received")
            }
            if (pendingConnectionReceiveCredit > Http2MaxWindow - bytes ||
                stream.pendingReceiveCredit > Http2MaxWindow - bytes) {
                throw IllegalStateException("HTTP/2 receive credit accounting overflow")
            }
            stream.bufferedReceiveBytes -= bytes
            pendingConnectionReceiveCredit += bytes
            stream.pendingReceiveCredit += bytes
            let updates = ArrayList<Http2Frame>()
            if (force || stream.pendingReceiveCredit >= streamUpdateThreshold) {
                let credit = stream.pendingReceiveCredit
                if (stream.receiveWindow > Http2MaxWindow - credit) {
                    throw IllegalStateException("HTTP/2 stream receive credit accounting overflow")
                }
                stream.receiveWindow += credit
                stream.pendingReceiveCredit = 0
                updates.add(encodeHttp2WindowUpdate(streamId, UInt32(credit), limits: limits))
            }
            if (force || pendingConnectionReceiveCredit >= Http2ConnectionUpdateThreshold) {
                let credit = pendingConnectionReceiveCredit
                if (receiveConnectionWindow > Http2MaxWindow - credit) {
                    throw IllegalStateException("HTTP/2 connection receive credit accounting overflow")
                }
                receiveConnectionWindow += credit
                pendingConnectionReceiveCredit = 0
                updates.add(encodeHttp2WindowUpdate(Http2StreamId(0u32), UInt32(credit), limits: limits))
            }
            updates.toArray()
        }
    }

    internal func permitState(permit: Http2SendPermit): Http2SendPermitState {
        synchronized(gate) { permit.current }
    }

    /** Consumes credit without waiting; returns false while still reserved. */
    internal func beginPermit(permit: Http2SendPermit): Bool {
        synchronized(gate) {
            if (!isPermitReserved(permit.current)) { return false }
            requireFlowOpenLocked()
            let stream = requireFlowStreamLocked(permit.streamId)
            if (sendConnectionWindow >= permit.amount && stream.sendWindow >= permit.amount) {
                sendConnectionWindow -= permit.amount
                stream.sendWindow -= permit.amount
                reservedConnectionBytes -= permit.amount
                stream.reservedSendBytes -= permit.amount
                removePermitLocked(permit)
                permit.current = Http2SendPermitState.Sending
                gate.notifyAll()
                return true
            }
            sendStallCount += 1
            false
        }
    }

    internal func cancelPermit(permit: Http2SendPermit): Bool {
        synchronized(gate) {
            if (!isPermitReserved(permit.current)) { return false }
            permit.current = Http2SendPermitState.Cancelled
            if (let Some(value) <- findFlowStreamLocked(permit.streamId)) {
                value.reservedSendBytes -= permit.amount
            }
            reservedConnectionBytes -= permit.amount
            removePermitLocked(permit)
            gate.notifyAll()
            true
        }
    }

    private func reserveLocked(stream: Http2FlowStream, amount: Int64, publishOrder!: Bool = true): Http2SendPermit {
        let successor = nextPermitId + 1
        let permit = Http2SendPermit(nextPermitId, this, stream.id, amount)
        // Allocation precedes charging the windows: no unpublished debit on failure.
        permits.add(permit)
        nextPermitId = successor
        if (publishOrder) { stream.lastSendGrantOrder = permit.id }
        stream.reservedSendBytes += amount
        reservedConnectionBytes += amount
        permit
    }

    private func reservableLocked(stream: Http2FlowStream, requested: Int64): Int64 {
        minFlow(
            minFlow(requested, peerMaxFrameSize),
            minFlow(sendConnectionWindow - reservedConnectionBytes, stream.sendWindow - stream.reservedSendBytes)
        )
    }

    private func cancelStreamPermitsLocked(streamId: Http2StreamId): Unit {
        var index: Int64 = permits.size - 1
        while (index >= 0) {
            let permit = permits[index]
            if (permit.streamId.value == streamId.value && isPermitReserved(permit.current)) {
                permit.current = Http2SendPermitState.Cancelled
                reservedConnectionBytes -= permit.amount
                let _ = permits.remove(at: index)
            }
            index -= 1
        }
    }

    private func removePermitLocked(target: Http2SendPermit): Unit {
        for (index in 0..permits.size) {
            if (permits[index].id == target.id) {
                let _ = permits.remove(at: index)
                return
            }
        }
    }

    private func findFlowStreamLocked(streamId: Http2StreamId): ?Http2FlowStream {
        for (stream in streams) {
            if (stream.id.value == streamId.value) { return Some(stream) }
        }
        None<Http2FlowStream>
    }

    private func findFlowStreamIndexLocked(streamId: Http2StreamId): Int64 {
        for (index in 0..streams.size) {
            if (streams[index].id.value == streamId.value) { return index }
        }
        -1
    }

    private func requireFlowStreamLocked(streamId: Http2StreamId): Http2FlowStream {
        match (findFlowStreamLocked(streamId)) {
            case Some(value) => value
            case None => throw IllegalStateException("HTTP/2 flow stream is not active")
        }
    }

    private func requireFlowStreamProtocolLocked(streamId: Http2StreamId): Http2FlowStream {
        match (findFlowStreamLocked(streamId)) {
            case Some(value) => value
            case None => throw Http2ProtocolException(
                Http2ErrorCode.StreamClosed, Http2ErrorScope.Stream(streamId),
                "HTTP/2 flow stream is not active"
            )
        }
    }

    private func requireFlowOpenLocked(): Unit {
        if (closed) { throw IllegalStateException("HTTP/2 flow controller is closed") }
    }
}

class Http2FlowStream {
    let id: Http2StreamId
    var sendWindow: Int64
    var receiveWindow: Int64
    var reservedSendBytes: Int64 = 0
    var bufferedReceiveBytes: Int64 = 0
    var pendingReceiveCredit: Int64 = 0
    var lastSendGrantOrder: Int64 = 0
    var active = true
    var waiting = false
    var waitingGrantId: Int64 = 0

    init(id: Http2StreamId, sendWindow: Int64, receiveWindow: Int64) {
        this.id = id
        this.sendWindow = sendWindow
        this.receiveWindow = receiveWindow
    }
}

/**
 * 按指定作用域构造 WINDOW_UPDATE。
 *
 * @param streamId 目标流编号，零表示连接。
 * @param increment 增加的字节数，范围 1 至 2147483647。
 * @param limits HTTP/2 资源限额，默认 Http2Limits()。
 * @return 载荷为四字节增量的更新帧。
 * @throws IllegalArgumentException 增量为零或超过 31 位。
 */
public func encodeHttp2WindowUpdate(
    streamId: Http2StreamId,
    increment: UInt32,
    limits!: Http2Limits = Http2Limits()
): Http2Frame {
    if (increment == 0u32 || increment > UInt32(Http2MaxWindow)) {
        throw IllegalArgumentException("HTTP/2 WINDOW_UPDATE increment must be in [1, 2^31-1]")
    }
    let payload = Array<Byte>(4, repeat: 0u8)
    putU32BE(payload, 0, increment)
    Http2Frame(
        Http2FrameHeader(4u32, Http2FrameType.WindowUpdate, Http2Flags(), streamId, limits: limits),
        payload
    )
}

/**
 * 解码 WINDOW_UPDATE 并忽略保留位。
 *
 * @param frame 待解析的完整 HTTP/2 帧。
 * @return 非零的 31 位窗口增量。
 * @throws IllegalArgumentException 输入帧类型与解码目标不符。
 * @throws Http2ProtocolException 帧长度无效或增量为零。
 */
public func decodeHttp2WindowUpdate(frame: Http2Frame): UInt32 {
    if (!isWindowUpdateFrame(frame.header.frameType)) {
        throw IllegalArgumentException("expected HTTP/2 WINDOW_UPDATE frame")
    }
    let payload = frame.payloadView()
    if (payload.size != 4) {
        throw Http2ProtocolException(
            Http2ErrorCode.FrameSizeError, Http2ErrorScope.Connection,
            "HTTP/2 WINDOW_UPDATE payload must contain four bytes"
        )
    }
    let increment = getU32BE(ByteView(payload), 0) & 0x7fffffffu32
    if (increment == 0u32) {
        let scope = if (frame.header.streamId.isConnection()) { Http2ErrorScope.Connection }
            else { Http2ErrorScope.Stream(frame.header.streamId) }
        throw Http2ProtocolException(
            Http2ErrorCode.ProtocolError, scope, "HTTP/2 WINDOW_UPDATE increment must not be zero"
        )
    }
    increment
}

/**
 * 计算 DATA 需要占用的协议窗口。
 *
 * @param frame 待解析的完整 HTTP/2 帧。
 * @return 包含填充长度字段和填充的载荷字节数。
 * @throws IllegalArgumentException 输入帧类型与解码目标不符。
 */
public func http2DataFlowControlledBytes(frame: Http2Frame): Int64 {
    if (!isDataFrameForFlow(frame.header.frameType)) {
        throw IllegalArgumentException("expected HTTP/2 DATA frame")
    }
    Int64(frame.header.length)
}

private func requirePositiveFlowBytes(value: Int64): Unit {
    if (value <= 0) {
        throw IllegalArgumentException("HTTP/2 flow-control byte count must be positive")
    }
}

private func flowConnectionError(message: String): Http2ProtocolException {
    Http2ProtocolException(Http2ErrorCode.FlowControlError, Http2ErrorScope.Connection, message)
}

private func flowStreamError(streamId: Http2StreamId, message: String): Http2ProtocolException {
    Http2ProtocolException(Http2ErrorCode.FlowControlError, Http2ErrorScope.Stream(streamId), message)
}

private func minFlow(left: Int64, right: Int64): Int64 { if (left < right) { left } else { right } }

private func isPermitReserved(value: Http2SendPermitState): Bool {
    match (value) { case Http2SendPermitState.Reserved => true; case _ => false }
}

private func isWindowUpdateFrame(value: Http2FrameType): Bool {
    match (value) { case Http2FrameType.WindowUpdate => true; case _ => false }
}

private func isDataFrameForFlow(value: Http2FrameType): Bool {
    match (value) { case Http2FrameType.Data => true; case _ => false }
}
