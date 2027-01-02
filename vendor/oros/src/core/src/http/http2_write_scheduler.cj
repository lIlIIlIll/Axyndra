/*
 * Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea,
 * src/internal/http2/write_scheduler.cj, under Apache-2.0. Modified for Oros:
 *
 *   - Final package is `oros.http`, beside the HTTP/1.1 assembly. The pure
 *     frame package `oros.http.h2` stays free of I/O and waiting.
 *   - The transport is the existing public `DirectWriter` plus an optional
 *     `DirectResource` terminal. No second transport SPI is introduced.
 *   - Wirestack's host `HttpResourceBudget`, `HttpResourceLease` and
 *     `Http2StreamBufferOwners` are replaced by scheduler-owned accounting:
 *     `Http2ConnectionLimits` bounds queued items, queued bytes and retained
 *     per-stream bytes. Nothing here reads or depends on `oros.net` quotas.
 *   - `OperationContext` becomes `IOOptions`: stop sources are the caller
 *     token, the ambient `TaskScope`, and the absolute deadline scheduled on
 *     the writer's own `Clock`.
 *   - Observable success is published only after the queue slot, the retained
 *     buffer bytes and the stream attribution of that write are released, so a
 *     caller that observes `Written` cannot find the queue still `Busy`.
 *   - `finishTransport` closes the injected terminal at most once and only
 *     after the queue drained; a failed graceful close upgrades to one abort.
 */
package oros.http

import std.collection.{ArrayList, HashMap}
import std.sync.Monitor
import oros.bytes.ByteView
import oros.http.h2.{
    Http2ConnectionReceiveResult,
    Http2Flags,
    Http2Frame,
    Http2FrameEnvelopeBytes,
    Http2FrameHeader,
    Http2FrameType,
    Http2Limits,
    Http2SendPermit,
    Http2StreamId,
    allocateHttp2Frame,
    decodeHttp2WindowUpdate,
    http2FrameTypeCode,
    serializeHttp2Frame
}
import oros.io.{DirectResource, DirectWriter, IOErrorKind, IOException, IOOptions}
import oros.time.{Clock, SystemClock}

enum Http2AckSlot { Settings | Ping }

/**
 * 单个帧写入票据的生命周期。
 */
public enum Http2WriteState {
    /**
     * 已接纳，等待调度。
     */
    | Queued
    /**
     * 写入器已取得该帧。
     */
    | Writing
    /**
     * 该帧已经写完。
     */
    | Written
    /**
     * 帧在可取消阶段被撤销。
     */
    | Cancelled
    /**
     * 写入失败或被中止。
     */
    | Failed
}

/**
 * 单写入器调度队列的接纳及终止状态。
 */
public enum Http2WriteSchedulerState {
    /**
     * 可接纳新写入。
     */
    | Open
    /**
     * 停止接纳，等待排空已接纳帧。
     */
    | Closing
    /**
     * 队列已正常排空。
     */
    | Closed
    /**
     * 写入器已失败或中止。
     */
    | Failed
}

private let Http2MaxControlBurst: Int64 = 8
private let Http2WriteEnvelopeBytes = UInt64(Http2FrameEnvelopeBytes)

/**
 * 队列无法在配置的条数或字节边界内接纳写入。
 */
public class Http2WriteQueueFullException <: Exception {
    /**
     * 说明本次帧接纳失败的原因。
     * @param message 容量诊断信息。
     */
    public init(message: String) { super(message) }
    /**
     * 提供异常显示名称。
     * @return 写入队列已满的异常类名。
     */
    protected override func getClassName(): String { "Http2WriteQueueFullException" }
}

/**
 * 独立于帧格式的连接接纳限制；DATA 不可用控制预留区，控制及收尾帧可使用全部字节预算。
 */
public class Http2ConnectionLimits {
    /**
     * 记录可同时排队的写入数上限。
     * @return 可同时排队的写入数上限。
     */
    public let maxPendingWrites: UInt32
    /**
     * 记录待写入队列的总字节上限。
     * @return 待写入队列的总字节上限。
     */
    public let maxPendingWriteBytes: UInt64
    /**
     * 记录仅限制 DATA 的控制预留字节数，最多为队列总额一半。
     * @return 仅限制 DATA 的控制预留字节数，最多为队列总额一半。
     */
    public let reservedControlBytes: UInt64
    /**
     * 记录每条流可保留的 DATA 字节上限。
     * @return 每条流可保留的 DATA 字节上限。
     */
    public let maxRetainedDataBytes: UInt64
    /**
     * 记录单连接并发流上限。
     * @return 单连接并发流上限。
     */
    public let maxConcurrentStreams: UInt32
    /**
     * 记录单连接并发推送上限。
     * @return 单连接并发推送上限。
     */
    public let maxConcurrentPushes: UInt32
    /**
     * 记录单个请求允许的推送数上限。
     * @return 单个请求允许的推送数上限。
     */
    public let maxPushesPerRequest: UInt32
    /**
     * 记录接收响应时的信息头和声明长度策略。
     * @return 接收响应时的信息头和声明长度策略。
     */
    public let responsePolicy: Http2ResponsePolicy

    /**
     * 只替换客户端响应头策略。
     * @param policy 新的响应策略。
     * @param base 保留其余连接限制，默认新建。
     */
    public init(policy: Http2ResponsePolicy, base!: Http2ConnectionLimits = Http2ConnectionLimits()) {
        responsePolicy = policy
        maxPendingWrites = base.maxPendingWrites
        maxPendingWriteBytes = base.maxPendingWriteBytes
        reservedControlBytes = base.reservedControlBytes
        maxRetainedDataBytes = base.maxRetainedDataBytes
        maxConcurrentStreams = base.maxConcurrentStreams
        maxConcurrentPushes = base.maxConcurrentPushes
        maxPushesPerRequest = base.maxPushesPerRequest
    }

    /**
     * 设置连接的排队和流资源边界。
     * @param maxPendingWrites 排队数，默认 256。
     * @param maxPendingWriteBytes 排队字节数，默认 1048576。
     * @param reservedControlBytes 控制预留字节数，默认 16384，过大时下调至总额一半。
     * @param maxRetainedDataBytes 单流保留字节数，默认 1048576。
     * @param maxConcurrentStreams 并发流数，默认 100。
     * @param maxConcurrentPushes 并发推送数，默认 8。
     * @param maxPushesPerRequest 单请求推送数，默认 8。
     * @throws IllegalArgumentException 排队数、队列或保留字节、并发流数为零，或单请求推送超过并发推送上限。
     */
    public init(
        maxPendingWrites!: UInt32 = 256u32,
        maxPendingWriteBytes!: UInt64 = 1048576u64,
        reservedControlBytes!: UInt64 = 16384u64,
        maxRetainedDataBytes!: UInt64 = 1048576u64,
        maxConcurrentStreams!: UInt32 = 100u32,
        maxConcurrentPushes!: UInt32 = 8u32,
        maxPushesPerRequest!: UInt32 = 8u32
    ) {
        if (maxPendingWrites == 0u32) {
            throw IllegalArgumentException("HTTP/2 pending write limit must be positive")
        }
        if (maxPendingWriteBytes == 0u64 || maxRetainedDataBytes == 0u64) {
            throw IllegalArgumentException("HTTP/2 buffer limits must be positive")
        }
        if (maxConcurrentStreams == 0u32) {
            throw IllegalArgumentException("HTTP/2 concurrent stream limit must be positive")
        }
        if (maxPushesPerRequest > maxConcurrentPushes) {
            throw IllegalArgumentException("HTTP/2 per-request push limit cannot exceed concurrent pushes")
        }
        this.maxPendingWrites = maxPendingWrites
        this.maxPendingWriteBytes = maxPendingWriteBytes
        // The reserve is a policy floor, not a partition: with a small total
        // limit it shrinks so ordinary control still has room to be written.
        // DATA is capped at total minus this reserve, so the reserve is itself
        // capped to keep DATA progress possible in small budgets.
        this.reservedControlBytes = min(reservedControlBytes, maxPendingWriteBytes / 2u64)
        this.maxRetainedDataBytes = maxRetainedDataBytes
        this.maxConcurrentStreams = maxConcurrentStreams
        this.maxConcurrentPushes = maxConcurrentPushes
        this.maxPushesPerRequest = maxPushesPerRequest
        responsePolicy = Http2ResponsePolicy()
    }
}

/**
 * 跟踪一次已接纳的帧写入，入队不表示已经发送。
 */
public class Http2WriteTicket {
    /**
     * 记录调度器分配的写入标识。
     * @return 调度器分配的写入标识。
     */
    public let id: Int64
    /**
     * 记录该帧关联的流标识。
     * @return 该帧关联的流标识。
     */
    public let streamId: Http2StreamId
    private let scheduler: Http2WriteScheduler
    private let gate = Monitor()
    private var current = Http2WriteState.Queued
    private var failureReason = ""
    private var raiseFailure: ?() -> Unit = None
    private var retryCredit = false
    private var completion: Option<(Http2WriteState) -> Unit> = None<(Http2WriteState) -> Unit>

    /**
     * 读取此刻排队、写入或终止的状态。
     * @return 此刻排队、写入或终止的状态。
     */
    public prop state: Http2WriteState { get() { synchronized(gate) { current } } }
    /**
     * 读取调度器保留的失败原因文本。
     * @return 调度器保留的失败原因文本。
     */
    public prop failure: String { get() { synchronized(gate) { failureReason } } }

    internal init(id: Int64, streamId: Http2StreamId, scheduler: Http2WriteScheduler) {
        this.id = id
        this.streamId = streamId
        this.scheduler = scheduler
    }

    /**
     * 尝试撤销尚未开始且可撤销的写入。
     * @return 成功取消时为真，已开始、已终止或不可撤销时为假。
     */
    public func cancel(): Bool { scheduler.cancel(id) }

    /**
     * 等待票据终态；已终止时可直接查看，否则需要停止来源并在阻塞前检查时钟域。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @return 写完、取消或失败的最终状态。
     * @throws IllegalArgumentException 期限时钟域不符。
     * @throws IOException 等待超时或被取消，不表示帧已撤销。
     */
    public func wait(options!: IOOptions = IOOptions()): Http2WriteState {
        synchronized(gate) {
            if (isTerminalWriteState(current)) { return current }
        }
        let clock = scheduler.clock
        options.withStopNotifications(clock, { => synchronized(gate) { gate.notifyAll() } }, { =>
            synchronized(gate) {
                while (!isTerminalWriteState(current)) {
                    options.checkActive(clock)
                    gate.wait()
                }
                current
            }
        })
    }

    // Unlike a public ticket observer, a DirectWriter owns this submission. It may
    // retract a queued frame, but cannot return while a claimed DATA is still writing.
    internal func awaitData(count: Int64, options: IOOptions): ?Int64 {
        var stopped: ?IOException = None
        let outcome = try {
            let state = wait(options: options)
            options.checkActive(scheduler.clock)
            state
        } catch (error: IOException) {
            stopped = Some(error)
            cancelAndJoin()
        } catch (error: Exception) { let _ = cancelAndJoin(); throw error }
          catch (error: Error) { let _ = cancelAndJoin(); throw error }
        let accepted = match (outcome) {
            case Http2WriteState.Written => count
            case Http2WriteState.Cancelled => 0
            case _ =>
                if (let Some(raise) <- synchronized(gate) { raiseFailure }) {
                    try { raise() } catch (cause: IOException) {
                        // This entry is used only for unpadded DATA. Frame-header bytes
                        // are not body progress, even when the transport is TLS.
                        let causes: Array<Exception> = match (stopped) {
                            case Some(stop) => [cause, stop]
                            case None => [cause]
                        }
                        throw IOException(cause.kind, max(0, cause.transferred - Int64(Http2WriteEnvelopeBytes)),
                            nativeStatus: cause.nativeStatus, causes: causes)
                    }
                }
                throw IOException(IOErrorKind.BrokenPipe, failure, transferred: 0)
        }
        if (let Some(error) <- stopped) {
            throw IOException(error.kind, accepted, nativeStatus: error.nativeStatus, causes: [error])
        }
        if (let Http2WriteState.Cancelled <- outcome) {
            if (synchronized(gate) { retryCredit }) { return None }
            throw IOException(IOErrorKind.Cancelled, 0)
        }
        Some(accepted)
    }

    func failWithoutData(operation: String): Nothing {
        if (let Some(raise) <- synchronized(gate) { raiseFailure }) {
            try { raise() }
            catch (cause: IOException) {
                // Control-frame overhead is not message body progress.
                throw cause.rebasedTransfer(0)
            }
        }
        throw IOException(IOErrorKind.BrokenPipe, "HTTP/2 ${operation} failed: ${failure}")
    }

    private func cancelAndJoin(): Http2WriteState {
        let _ = cancel()
        synchronized(gate) {
            while (!isTerminalWriteState(current)) { gate.wait() }
            current
        }
    }

    /** Retains at most one pending observer and invokes it outside every lock. */
    internal func whenTerminal(callback: (Http2WriteState) -> Unit): Unit {
        let finished = synchronized(gate) {
            if (isTerminalWriteState(current)) { Some(current) }
            else {
                if (completion.isSome()) {
                    throw IllegalStateException("HTTP/2 write already has a completion observer")
                }
                completion = Some(callback)
                None<Http2WriteState>
            }
        }
        if (let Some(state) <- finished) { callback(state) }
    }

    internal func markWriting(): Unit { transition(Http2WriteState.Writing) }
    internal func markWritten(): Unit { transition(Http2WriteState.Written) }
    internal func markCancelled(retryCredit!: Bool = false): Unit {
        transition(Http2WriteState.Cancelled, retry: retryCredit)
    }
    internal func markFailed(reason: String, cause!: ?() -> Unit = None): Unit {
        transition(Http2WriteState.Failed, reason: reason, cause: cause)
    }

    private func transition(next: Http2WriteState, reason!: String = "", cause!: ?() -> Unit = None,
        retry!: Bool = false): Unit {
        let observer = synchronized(gate) {
            if (isTerminalWriteState(current)) { None<(Http2WriteState) -> Unit> }
            else {
                current = next
                failureReason = reason
                raiseFailure = cause
                retryCredit = retry
                let claimed = if (isTerminalWriteState(next)) {
                    let value = completion
                    completion = None<(Http2WriteState) -> Unit>
                    value
                } else { None<(Http2WriteState) -> Unit> }
                gate.notifyAll()
                claimed
            }
        }
        if (let Some(callback) <- observer) { callback(next) }
    }

    internal func wake(): Unit { synchronized(gate) { gate.notifyAll() } }
}

/**
 * 多生产者单写入器的有界队列。控制帧优先，但有 DATA 等待时最多连续调度八个控制帧，DATA 按流轮转。致命传输失败只向活动及排队票据报告一次。
 */
public class Http2WriteScheduler {
    private let transport: DirectWriter
    private let terminal: ?DirectResource
    private let frameLimits: Http2Limits
    private let limits: Http2ConnectionLimits
    private let clockSource: Clock
    private let outbound: ?Http2OutboundLedger
    private let gate = Monitor()
    private let controls = ArrayList<Http2QueuedWrite>()
    private let dataStreams = ArrayList<Http2DataWriteQueue>()
    private var nextId: Int64 = 1
    private var queuedCount: Int64 = 0
    private var queuedBytes: UInt64 = 0u64
    private var reservedQueueCount: Int64 = 0
    private var reservedQueueBytes: UInt64 = 0u64
    private var terminalCount: Int64 = 0
    private var terminalBytes: UInt64 = 0
    private var streamRetirementCount: Int64 = 0
    private var refusalQueued = false
    private var settingsAckReserved = false
    private var pingAckReserved = false
    private var readerAnswering = false
    private var localDrainTicket: ?Http2WriteTicket = None<Http2WriteTicket>
    private var fatalDrainTicket: ?Http2WriteTicket = None
    private var queuedResets: Int64 = 0
    private var retainedByStream = HashMap<Int64, UInt64>()
    private var retainedBytes: UInt64 = 0u64
    private var schedulerState = Http2WriteSchedulerState.Open
    private var writerClaimed = false
    private var runningWriter: ?Thread = None
    private var controlBurst: Int64 = 0
    private var active: ?Http2QueuedWrite = None<Http2QueuedWrite>
    private var startedControlBatch: ?Int64 = None<Int64>
    private var maximumQueuedCount: Int64 = 0
    private var maximumQueuedBytes: UInt64 = 0u64
    private var graceful: ?Http2TerminalAttempt = None
    private var aborting: ?Http2TerminalAttempt = None
    private var pushPermission = Http2PushPermission.Disabled
    private var unclaimedPushes: Int64 = 0

    /**
     * 读取调度器当前接纳及排空状态。
     * @return 调度器当前接纳及排空状态。
     */
    public prop state: Http2WriteSchedulerState { get() { synchronized(gate) { schedulerState } } }
    /**
     * 读取当前排队的写入数量。
     * @return 当前排队的写入数量。
     */
    public prop pendingWrites: Int64 { get() { synchronized(gate) { queuedCount } } }

    @When[test]
    internal func reservedSlotsForTest(): Int64 { synchronized(gate) { reservedQueueCount } }

    @When[test]
    internal func activeTicketForTest(): Http2WriteTicket {
        synchronized(gate) { active.getOrThrow().ticket }
    }

    @When[test]
    internal var beforeDataPermitForTest: ?() -> Unit = None

    @When[test]
    private func observeDataPermit(control: Bool): Unit {
        if (!control && let Some(pause) <- beforeDataPermitForTest) { pause() }
    }

    @When[!test]
    private func observeDataPermit(_: Bool): Unit { () }

    @When[test]
    internal func awaitQueuedForTest(minimum!: Int64 = 1): Unit {
        synchronized(gate) { while (queuedCount < minimum) { gate.wait() } }
    }
    /**
     * 读取当前排队帧占用的字节数。
     * @return 当前排队帧占用的字节数。
     */
    public prop pendingBytes: UInt64 { get() { synchronized(gate) { queuedBytes } } }
    /**
     * 读取曾同时排队的写入数量峰值。
     * @return 曾同时排队的写入数量峰值。
     */
    public prop maximumPendingWrites: Int64 { get() { synchronized(gate) { maximumQueuedCount } } }
    /**
     * 读取曾同时排队的字节数峰值。
     * @return 曾同时排队的字节数峰值。
     */
    public prop maximumPendingBytes: UInt64 { get() { synchronized(gate) { maximumQueuedBytes } } }
    func pendingStreamResets(): Int64 { synchronized(gate) { queuedResets } }
    /**
     * 读取唯一的写入任务是否仍在运行。
     * @return 唯一的写入任务是否仍在运行。
     */
    public prop isWriterRunning: Bool { get() { synchronized(gate) { runningWriter.isSome() } } }
    /**
     * 读取当前实际保留的缓冲区字节数。
     * @return 当前实际保留的缓冲区字节数。
     */
    public prop retainedBufferBytes: UInt64 {
        get() { synchronized(gate) { retainedBytes } }
    }
    /**
     * 读取调度器用于等待和判断期限的时钟。
     * @return 调度器用于等待和判断期限的时钟。
     */
    public prop clock: Clock { get() { clockSource } }

    /**
     * 按流查看当前计入的缓冲占用。
     * @param streamId 待查询的流标识。
     * @return 该流保留的字节数，无记录时为零。
     */
    public func retainedBytesFor(streamId: Http2StreamId): UInt64 {
        let key = Int64(streamId.value)
        synchronized(gate) { retainedByStream.get(key).getOrDefault({ => 0u64 }) }
    }

    /**
     * 绑定写入端，调用方另行驱动唯一的 run 循环。
     * @param transport 实际发送帧的写入端。
     * @param frameLimits 帧格式限制，默认 Http2Limits()。
     * @param limits 连接队列限制，默认 Http2ConnectionLimits()。
     * @param terminal 可选的自有终止资源，默认无。
     * @param clock 判断期限的时钟，默认系统时钟。
     */
    public init(
        transport: DirectWriter,
        frameLimits!: Http2Limits = Http2Limits(),
        limits!: Http2ConnectionLimits = Http2ConnectionLimits(),
        terminal!: ?DirectResource = None<DirectResource>,
        clock!: Clock = SystemClock()
    ) {
        this(transport, frameLimits, limits, terminal, clock, None<Http2OutboundLedger>)
    }

    internal init(transport: DirectWriter, frameLimits: Http2Limits, limits: Http2ConnectionLimits,
        terminal: ?DirectResource, clock: Clock, outbound: ?Http2OutboundLedger
    ) {
        this.transport = transport
        this.terminal = terminal
        this.frameLimits = frameLimits
        this.limits = limits
        clockSource = clock
        this.outbound = outbound
    }

    // ---- admission -------------------------------------------------------

    /**
     * 立即尝试接纳一帧，不等待可用容量。
     * @param frame 待发送的帧。
     * @return 可观察实际写入结果的票据。
     * @throws Http2WriteQueueFullException 排队数量或字节超限。
     * @throws IllegalStateException 当前状态不允许该操作。
     */
    public func enqueue(frame: Http2Frame): Http2WriteTicket {
        enqueueOwned(frame.header, Http2WritePayload.Frame(frame), None)
    }

    internal func enqueueEndStream(id: Http2StreamId, options: IOOptions, after!: ?Http2WriteTicket = None):
        Http2WriteTicket {
        let frame = Http2Frame(Http2FrameHeader(0u32, Http2FrameType.Data, Http2Flags(raw: 0x01u8), id), [])
        enqueueStreamControl(frame, check: Some({ => options.checkActive(clockSource) }), after: after)
    }

    // A saturated ordinary queue must not stall stream retirement. Small
    // cleanup frames use bounded extra admission in the same scheduler.
    func enqueueStreamControl(frame: Http2Frame, check!: ?() -> Unit = None, after!: ?Http2WriteTicket = None,
        fenced!: Bool = false): Http2WriteTicket {
        if (let Some(ticket) <- tryEnqueueStreamControl(frame, check: check, after: after, fenced: fenced)) {
            return ticket
        }
        throw IllegalStateException("HTTP/2 write scheduler is not accepting frames")
    }

    // None means admission has stopped, never saturation or a failed write.
    func tryEnqueueStreamControl(frame: Http2Frame, check!: ?() -> Unit = None, after!: ?Http2WriteTicket = None,
        fenced!: Bool = false): ?Http2WriteTicket {
        let kind = http2FrameTypeCode(frame.header.frameType)
        let creditOrReset = (kind == 3u8 || kind == 8u8) && frame.header.length == 4u32
        let end = kind == 0u8 && frame.header.length == 0u32 && frame.header.flags.isEndStream()
        if (!creditOrReset && !end) {
            throw IllegalArgumentException("invalid HTTP/2 stream retirement frame")
        }
        synchronized(gate) {
            if (!isSchedulerOpen(schedulerState)) { return None }
            if (let Some(validate) <- check) { validate() }
            if (kind == 8u8 && let Some(existing) <- queuedCreditLocked(frame.header.streamId)) {
                existing.addCredit(decodeHttp2WindowUpdate(frame))
                return Some(existing.ticket)
            }
            let size = UInt64(frame.header.length) + Http2WriteEnvelopeBytes
            let ordinary = queueCapacityAvailableLocked(1, size, true) && chargeOutbound(size, None)
            var published = false
            try {
                if (!ordinary) { requireRetirementSlot(limits, streamRetirementCount) }
                let ticket = publishStreamControlLocked(frame, serializeHttp2Frame(frame), !ordinary,
                    after: after, fenced: fenced)
                published = true
                Some(ticket)
            } finally { if (ordinary && !published) { returnOutbound(size, None) } }
        }
    }

    // One reader, one bounded reply per kind. Backpressure precedes the
    // connection lock; the writer cannot retire between wakeup and publication.
    func withPeerAckSlot<T>(slot: Http2AckSlot, publish: () -> T): T {
        try {
            synchronized(gate) {
                readerAnswering = true
                while (!isSchedulerTerminal(schedulerState) && ackBusyLocked(slot)) { gate.wait() }
            }
            publish()
        } finally {
            synchronized(gate) { readerAnswering = false; gate.notifyAll() }
        }
    }

    private func ackBusyLocked(slot: Http2AckSlot): Bool {
        match (slot) {
            case Http2AckSlot.Settings => settingsAckReserved
            case Http2AckSlot.Ping => pingAckReserved
        }
    }

    // Mandatory replies race the writer's final empty-queue check under the same gate.
    // SETTINGS uses its reserve first so readiness leaves even a one-slot queue usable.
    func enqueuePeerAck(frame: Http2Frame, activation!: ?Http2StreamActivation = None): ?Http2WriteTicket {
        let kind = http2FrameTypeCode(frame.header.frameType)
        if (!frame.header.flags.isAck() || (kind != 4u8 && kind != 6u8)) {
            throw IllegalArgumentException("expected HTTP/2 SETTINGS or PING acknowledgement")
        }
        let size = UInt64(frame.header.length) + Http2WriteEnvelopeBytes
        synchronized(gate) {
            if (isSchedulerClosed(schedulerState)) { return None }
            if (isSchedulerFailed(schedulerState)) { throw IllegalStateException("HTTP/2 writer failed") }
            let ordinary = (kind == 6u8 || settingsAckReserved) && queueCapacityAvailableLocked(1, size, true) &&
                chargeOutbound(size, None)
            if (!ordinary && ackBusyLocked(if (kind == 4u8) { Http2AckSlot.Settings } else { Http2AckSlot.Ping })) {
                throw Http2WriteQueueFullException("HTTP/2 acknowledgement queue exhausted")
            }
            var published = false
            try {
                let ticket = publishStreamControlLocked(frame, serializeHttp2Frame(frame), !ordinary)
                published = true
                if (let Some(charge) <- activation) { charge.activate() }
                Some(ticket)
            } finally { if (ordinary && !published) { returnOutbound(size, None) } }
        }
    }

    // A graceful drain and a later reader failure are distinct wire facts.
    // Each owns one bounded GOAWAY slot independent of ordinary control.
    internal func enqueueLocalGoAway(frame: Http2Frame, terminal!: Bool = false): ?Http2WriteTicket {
        if (http2FrameTypeCode(frame.header.frameType) != 7u8 || frame.header.length != 8u32) {
            throw IllegalArgumentException("HTTP/2 local drain requires a GOAWAY frame")
        }
        synchronized(gate) {
            if (!isSchedulerOpen(schedulerState)) { return None }
            let previous = if (terminal) { fatalDrainTicket } else { localDrainTicket }
            if (previous.isSome()) { return previous }
            let ticket = publishStreamControlLocked(frame, serializeHttp2Frame(frame), true)
            if (terminal) { fatalDrainTicket = Some(ticket) } else { localDrainTicket = Some(ticket) }
            Some(ticket)
        }
    }

    // One separate 13-byte refusal slot, even when the configured ordinary
    // byte budget is smaller than a reset frame. The reader waits unlocked.
    func enqueuePeerRefusal(frame: Http2Frame): Unit {
        if (http2FrameTypeCode(frame.header.frameType) != 3u8 || frame.header.length != 4u32) {
            throw IllegalArgumentException("HTTP/2 refusal slot requires RST_STREAM")
        }
        synchronized(gate) {
            while (refusalQueued && isSchedulerOpen(schedulerState)) { gate.wait() }
            if (!isSchedulerOpen(schedulerState)) { return }
            let _ = publishStreamControlLocked(frame, serializeHttp2Frame(frame), true, refusal: true)
        }
    }

    // The Push owner holds at most one PING until the peer acknowledges it.
    func enqueuePushFence(frame: Http2Frame): Http2WriteTicket {
        if (http2FrameTypeCode(frame.header.frameType) != 6u8 || frame.header.length != 8u32) {
            throw IllegalArgumentException("HTTP/2 push fence requires PING")
        }
        synchronized(gate) {
            if (!isSchedulerOpen(schedulerState)) { throw IllegalStateException("HTTP/2 writer is closing") }
            publishStreamControlLocked(frame, serializeHttp2Frame(frame), true)
        }
    }

    private func queuedCreditLocked(id: Http2StreamId): ?Http2QueuedWrite {
        for (item in controls) {
            if (item.streamId.value == id.value && item.credit != 0u32) { return Some(item) }
        }
        None<Http2QueuedWrite>
    }

    func discardStreamCredit(id: Http2StreamId): Unit {
        let removed = synchronized(gate) {
            var ticket: ?Http2WriteTicket = None
            for (index in 0..controls.size) {
                let item = controls[index]
                if (item.credit != 0u32 && item.streamId.value == id.value) {
                    let _ = controls.remove(at: index)
                    releaseQueuedLocked(item)
                    retireBufferLocked(item)
                    gate.notifyAll()
                    ticket = Some(item.ticket)
                    break
                }
            }
            ticket
        }
        if (let Some(ticket) <- removed) { ticket.markCancelled() }
    }

    private func publishStreamControlLocked(frame: Http2Frame, bytes: Array<Byte>, emergency: Bool,
        after!: ?Http2WriteTicket = None, refusal!: Bool = false, fenced!: Bool = false): Http2WriteTicket {
        let size = UInt64(bytes.size)
        let successor = nextId + 1
        let ticket = Http2WriteTicket(nextId, frame.header.streamId, this)
        let item = Http2QueuedWrite(nextId, frame.header.streamId, bytes, ticket, control: true)
        item.terminalReserve = emergency
        item.predecessor = after
        item.refusesPeer = refusal
        let kind = http2FrameTypeCode(frame.header.frameType)
        if (emergency && frame.header.flags.isAck() && (kind == 4u8 || kind == 6u8)) {
            item.ackSlot = Some(if (kind == 4u8) { Http2AckSlot.Settings } else { Http2AckSlot.Ping })
        }
        item.usesStreamReserve = emergency && !refusal && kind != 7u8 && item.ackSlot.isNone()
        if (!refusal && kind == 8u8) { item.credit = decodeHttp2WindowUpdate(frame) }
        item.admittedReset = !refusal && !fenced && kind == 3u8
        if (isDataFrame(frame.header.frameType)) { enqueueDataLocked(item) } else { controls.add(item) }
        if (item.refusesPeer) { refusalQueued = true }
        if (let Some(slot) <- item.ackSlot) { setAckBusyLocked(slot, true) }
        if (item.admittedReset) { queuedResets++ }
        nextId = successor
        if (emergency) { terminalCount++; terminalBytes += size }
        if (item.usesStreamReserve) { streamRetirementCount++ }
        queuedCount++
        queuedBytes += size
        recordQueueHighWaterLocked()
        gate.notifyAll()
        ticket
    }

    /**
     * 将 DATA 与流量许可绑定，写入器在首个传输字节前才消耗额度。
     * @param frame 与许可对应的 DATA 帧。
     * @param permit 预留的发送信用。
     * @return 写入票据，接纳不等于信用已消费。
     * @throws IllegalArgumentException 类型、流或长度与许可不符。
     * @throws Http2WriteQueueFullException 队列额度不足。
     * @throws IllegalStateException 当前状态不允许该操作。
     */
    public func enqueueReservedData(frame: Http2Frame, permit: Http2SendPermit): Http2WriteTicket {
        if (!isDataFrame(frame.header.frameType) ||
            frame.header.streamId.value != permit.streamId.value ||
            Int64(frame.header.length) != permit.amount) {
            throw IllegalArgumentException("HTTP/2 DATA frame does not match its flow permit")
        }
        var admitted = false
        try {
            let ticket = enqueueOwned(frame.header, Http2WritePayload.Frame(frame), Some(permit))
            admitted = true
            ticket
        } finally { if (!admitted) { let _ = permit.cancel() } }
    }

    // Admission consumes the permit even on rejection. Only the owned wire
    // buffer is published; the borrowed source never escapes this call.
    internal func enqueueDataChecked(source: ByteView, permit: Http2SendPermit, check: () -> Unit,
        owner!: ?Http2OutboundOwner = None): Http2WriteTicket {
        var admitted = false
        try {
            let payload = source.slice(0, permit.amount)
            let header = Http2FrameHeader(UInt32(permit.amount), Http2FrameType.Data, Http2Flags(), permit.streamId)
            let ticket = enqueueOwned(header, Http2WritePayload.BorrowedData(payload), Some(permit),
                check: Some(check), owner: owner)
            admitted = true
            ticket
        } finally { if (!admitted) { let _ = permit.cancel() } }
    }

    /**
     * 原子接纳已推进 HPACK 表的控制序列；接纳后不可撤销，连续写到最后一个 CONTINUATION。
     * @param frames 按发送次序排列的头块帧。
     * @return 与各帧对应的票据数组。
     * @throws Http2WriteQueueFullException 整批无法入队。
     * @throws IllegalStateException 当前状态不允许该操作。
     */
    public func enqueueControlBatch(frames: Array<Http2Frame>): Array<Http2WriteTicket> {
        enqueueHeaderBatch(frames, failClosed: true)
    }

    // encodeAndPublish stages HPACK updates until this batch commits, so a
    // pure precommit admission refusal does not desynchronize the connection.
    func enqueueTransactionalHeaderBatch(frames: Array<Http2Frame>, cancellation!: ?Http2HeadCancellation = None,
        activation!: ?Http2StreamActivation = None): Array<Http2WriteTicket> {
        enqueueHeaderBatch(frames, failClosed: false, cancellation: cancellation, activation: activation)
    }

    // SETTINGS withdrawal and the first-frame claim share the writer gate.
    // After eager HPACK publication, an unstarted batch cannot simply vanish.
    func arbitratePeerPushSettings(receive: () -> Http2ConnectionReceiveResult): Http2ConnectionReceiveResult {
        synchronized(gate) {
            let result = receive()
            if (let Some(update) <- result.appliedSettings) { applyPushSettingLocked(update.peer.enablePush) }
            result
        }
    }

    private func applyPushSettingLocked(allowed: Bool): Unit {
        if (let Http2PushPermission.RevokedWithPending <- pushPermission) {
            throw IllegalStateException("HTTP/2 push writer has already been fenced")
        }
        if (!allowed && unclaimedPushes != 0) {
            pushPermission = Http2PushPermission.RevokedWithPending
            gate.notifyAll()
            throw IllegalStateException("peer disabled push before a committed promise started")
        }
        pushPermission = if (allowed) { Http2PushPermission.Enabled } else { Http2PushPermission.Disabled }
    }

    private func enqueueHeaderBatch(frames: Array<Http2Frame>, failClosed!: Bool,
        cancellation!: ?Http2HeadCancellation = None, activation!: ?Http2StreamActivation = None): Array<Http2WriteTicket> {
        try {
            let batch = prepareHeaderBatch(frames)
            try { publishHeaderBatch(batch, cancellation: cancellation, activation: activation) }
            finally { discardHeaderBatch(batch) }
        } catch (error: Exception) {
            if (failClosed) { try { abort() } catch (_: Exception) {} catch (_: Error) {} }
            throw error
        }
    }

    // Private to the admission owner. No pending batch advances the queue,
    // the ticket sequence, or the encoder until it is actually committed.
    func prepareHeaderBatch(frames: Array<Http2Frame>): Http2PreparedHeaderBatch {
        if (frames.isEmpty()) { throw IllegalArgumentException("HTTP/2 control batch cannot be empty") }
        var totalBytes = 0u64
        for (frame in frames) {
            if (isDataFrame(frame.header.frameType)) {
                throw IllegalArgumentException("HTTP/2 control batch cannot contain DATA")
            }
            totalBytes += UInt64(frame.header.length) + Http2WriteEnvelopeBytes
        }
        if (frames.size > Int64(limits.maxPendingWrites) || totalBytes > limits.maxPendingWriteBytes) {
            throw Http2WriteQueueFullException("HTTP/2 control batch exceeds the configured queue bounds")
        }
        reserveQueueCapacityImmediately(frames.size, totalBytes, None, None)
        var ready = false
        try {
            let encoded = Array<Array<Byte>>(frames.size, { index => serializeHttp2Frame(frames[index]) })
            let batch = Http2PreparedHeaderBatch(frames, encoded, totalBytes)
            ready = true
            batch
        } finally { if (!ready) { releaseQueueCapacity(frames.size, totalBytes) } }
    }

    func discardHeaderBatch(batch: Http2PreparedHeaderBatch): Unit {
        if (batch.reserved) {
            batch.encoded = []
            batch.reserved = false
            releaseQueueCapacity(batch.frames.size, batch.totalBytes)
        }
    }

    func publishHeaderBatch(batch: Http2PreparedHeaderBatch, cutoff!: ?Http2WriteCutoff = None,
        cancellation!: ?Http2HeadCancellation = None, activation!: ?Http2StreamActivation = None): Array<Http2WriteTicket> {
        synchronized(gate) {
            requireSchedulerOpen(schedulerState)
            if (batch.startsPush) {
                if (let Http2PushPermission.Enabled <- pushPermission) { () }
                else { throw IllegalStateException("peer did not permit HTTP/2 server push") }
            }
            let before = controls.size
            var published = false
            try {
                let output = stageHeaderControls(batch)
                // The staged controls are still invisible to the writer.
                if (let Some(stop) <- cancellation) { stop.check() }
                if (let Some(writing) <- cutoff) { writing.checkActive() }
                commitQueueCapacityLocked(batch.frames.size, batch.totalBytes)
                batch.reserved = false
                nextId += batch.frames.size
                queuedCount += batch.frames.size
                queuedBytes += batch.totalBytes
                if (batch.startsPush) { unclaimedPushes++ }
                recordQueueHighWaterLocked()
                published = true
                if (let Some(charge) <- activation) { charge.activate() }
                gate.notifyAll()
                output
            } finally {
                if (!published) {
                    while (controls.size > before) { let _ = controls.remove(at: controls.size - 1) }
                }
            }
        }
    }

    private func stageHeaderControls(batch: Http2PreparedHeaderBatch): Array<Http2WriteTicket> {
        let batchId = nextId
        Array<Http2WriteTicket>(batch.frames.size, { index =>
            let stream = batch.frames[index].header.streamId
            let ticket = Http2WriteTicket(batchId + index, stream, this)
            let item = Http2QueuedWrite(batchId + index, stream, batch.encoded[index], ticket, control: true,
                controlBatchId: Some(batchId), endsControlBatch: index == batch.frames.size - 1)
            item.startsPush = batch.startsPush && index == 0
            controls.add(item)
            ticket
        })
    }

    private func enqueueOwned(
        header: Http2FrameHeader, payload: Http2WritePayload,
        permit: ?Http2SendPermit, check!: ?() -> Unit = None, owner!: ?Http2OutboundOwner = None
    ): Http2WriteTicket {
        let size = UInt64(header.length) + Http2WriteEnvelopeBytes
        let data = isDataFrame(header.frameType)
        let control = !data || isCleanupFrame(header)
        let dataStream = if (control) { None<Int64> } else { Some(Int64(header.streamId.value)) }
        var queueReserved = false
        try {
            reserveQueueCapacityImmediately(1, size, dataStream, owner)
            queueReserved = true
            let bytes = payload.serialize(header)
            let ticket = synchronized(gate) {
                requireSchedulerOpen(schedulerState)
                if (let Some(validate) <- check) { validate() }
                let id = nextId
                let successor = id + 1
                let created = Http2WriteTicket(id, header.streamId, this)
                let item = Http2QueuedWrite(
                    id, header.streamId, bytes, created,
                    control: control, permit: permit
                )
                item.outboundOwner = owner
                if (data) { enqueueDataLocked(item) }
                else { controls.add(item) }
                // After insertion, only the counters change: rollback still
                // owns the whole reservation if any earlier step throws.
                commitQueueCapacityLocked(1, size)
                queueReserved = false
                nextId = successor
                queuedCount++
                queuedBytes += size
                recordQueueHighWaterLocked()
                gate.notifyAll()
                created
            }
            ticket
        } finally {
            if (queueReserved) {
                releaseQueueCapacity(1, size, dataStream: dataStream, owner: owner)
            }
        }
    }

    private func reserveQueueCapacityImmediately(
        count: Int64,
        bytes: UInt64,
        dataStream: ?Int64,
        owner: ?Http2OutboundOwner
    ): Unit {
        synchronized(gate) {
            requireSchedulerOpen(schedulerState)
            if (let Some(stream) <- dataStream) {
                let held = retainedByStream.get(stream).getOrDefault({ => 0u64 })
                if (bytes > limits.maxRetainedDataBytes - min(held, limits.maxRetainedDataBytes)) {
                    throw Http2WriteQueueFullException("HTTP/2 stream retained-buffer limit reached")
                }
            }
            if (!queueCapacityAvailableLocked(count, bytes, dataStream.isNone())) {
                throw Http2WriteQueueFullException("HTTP/2 pending write limit reached")
            }
            if (dataStream.isSome() && outbound.isSome() && owner.isNone()) {
                throw IllegalStateException("HTTP/2 DATA was not attributed to its admitted source")
            }
            if (!chargeOutbound(bytes, owner)) {
                throw Http2WriteQueueFullException("HTTP/2 shared outbound byte limit reached")
            }
            var reserved = false
            try {
                if (let Some(stream) <- dataStream) { retainLocked(stream, bytes) }
                reservedQueueCount += count
                reservedQueueBytes += bytes
                reserved = true
            } finally { if (!reserved) { returnOutbound(bytes, owner) } }
        }
    }

    // Select a representable prefix before claiming flow credit. Queue
    // occupancy is still arbitrated at publication.
    func dataPayloadLimit(requested: Int64): Int64 {
        var frameBytes = min(limits.maxRetainedDataBytes, dataByteCeiling())
        if (let Some(ledger) <- outbound) { frameBytes = min(frameBytes, ledger.limits.dataBytesPerOwner) }
        if (frameBytes <= Http2WriteEnvelopeBytes) {
            throw Http2WriteQueueFullException("HTTP/2 DATA header leaves no payload capacity")
        }
        Int64(min(UInt64(requested), frameBytes - Http2WriteEnvelopeBytes))
    }

    private func dataByteCeiling(): UInt64 { limits.maxPendingWriteBytes - limits.reservedControlBytes }

    private func queueCapacityAvailableLocked(count: Int64, bytes: UInt64, control: Bool): Bool {
        let pendingCount = queuedCount - terminalCount + reservedQueueCount
        let pendingByteCount = queuedBytes - terminalBytes + reservedQueueBytes
        let maximumCount = Int64(limits.maxPendingWrites)
        let maximumBytes = limits.maxPendingWriteBytes
        let byteCeiling = if (control) {
            maximumBytes
        } else {
            dataByteCeiling()
        }
        count <= maximumCount - min(pendingCount, maximumCount) &&
            bytes <= byteCeiling - min(pendingByteCount, byteCeiling)
    }

    private func commitQueueCapacityLocked(count: Int64, bytes: UInt64): Unit {
        reservedQueueCount -= count
        reservedQueueBytes -= bytes
    }

    private func releaseQueueCapacity(count: Int64, bytes: UInt64, dataStream!: ?Int64 = None,
        owner!: ?Http2OutboundOwner = None): Unit {
        synchronized(gate) {
            commitQueueCapacityLocked(count, bytes)
            if (let Some(stream) <- dataStream) { releaseRetainedLocked(stream, bytes) }
            returnOutbound(bytes, owner)
            gate.notifyAll()
        }
    }

    private func chargeOutbound(bytes: UInt64, owner: ?Http2OutboundOwner): Bool {
        if (let Some(ledger) <- outbound) {
            if (let Some(origin) <- owner) { return ledger.tryChargeData(origin, bytes) }
            return ledger.tryChargeControl(bytes)
        }
        true
    }

    private func returnOutbound(bytes: UInt64, owner: ?Http2OutboundOwner): Unit {
        if (let Some(ledger) <- outbound) {
            if (let Some(origin) <- owner) { ledger.returnData(origin, bytes) }
            else { ledger.returnControl(bytes) }
        }
    }

    private func retainLocked(stream: Int64, bytes: UInt64): Unit {
        retainedByStream[stream] = retainedByStream.get(stream).getOrDefault({ => 0u64 }) + bytes
        retainedBytes += bytes
    }

    private func releaseRetainedLocked(stream: Int64, bytes: UInt64): Unit {
        if (bytes == 0) { return }
        let held = retainedByStream.get(stream).getOrDefault({ => 0u64 })
        let next = if (held > bytes) { held - bytes } else { 0u64 }
        if (next == 0u64) { let _ = retainedByStream.remove(stream) } else { retainedByStream[stream] = next }
        retainedBytes -= min(retainedBytes, bytes)
    }

    private func recordQueueHighWaterLocked(): Unit {
        maximumQueuedCount = max(maximumQueuedCount, queuedCount)
        maximumQueuedBytes = max(maximumQueuedBytes, queuedBytes)
    }

    // ---- lifecycle -------------------------------------------------------

    /**
     * 停止接纳新帧，已接纳的写入仍由写入循环排空。
     */
    public func close(): Unit {
        synchronized(gate) {
            if (isSchedulerOpen(schedulerState)) {
                schedulerState = Http2WriteSchedulerState.Closing
                gate.notifyAll()
            }
        }
    }

    /**
     * 立即使排队票据失败并中断活动传输写入。
     */
    public func abort(): Unit {
        let failed = synchronized(gate) {
            if (isSchedulerTerminal(schedulerState)) {
                Array<Http2QueuedWrite>()
            } else {
                schedulerState = Http2WriteSchedulerState.Failed
                let claimed = drainQueuedLocked()
                gate.notifyAll()
                claimed
            }
        }
        for (item in failed) {
            item.cancelPermit()
            item.ticket.markFailed("HTTP/2 write scheduler aborted")
        }
        abortTransportOnce(retryRefusal: true)
    }

    /**
     * 阻塞等待正常排空或终止失败，不轮询。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @return 关闭或失败的终态。
     * @throws IllegalArgumentException 期限与时钟域不符。
     * @throws IOException 操作被停止、超时或传输失败。
     */
    public func waitUntilTerminal(options!: IOOptions = IOOptions()): Http2WriteSchedulerState {
        let state = synchronized(gate) { schedulerState }
        if (isSchedulerTerminal(state)) { return state }
        let clock = clockSource
        options.withStopNotifications(clock, { => synchronized(gate) { gate.notifyAll() } }, { =>
            synchronized(gate) {
                while (!isSchedulerTerminal(schedulerState)) {
                    options.checkActive(clock)
                    gate.wait()
                }
                schedulerState
            }
        })
    }

    /**
     * 排空后关闭所拥有的终止资源，其他调用者等待同一次尝试。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @return 本次调用负责发起关闭时为真，加入既有尝试时为假。
     * @throws IllegalStateException 尚未排空或试图等待自身。
     * @throws IOException 关闭或等待失败。
     */
    public func finishTransport(options!: IOOptions = IOOptions()): Bool {
        let (attempt, owner) = synchronized(gate) {
            if (!isSchedulerClosed(schedulerState)) {
                throw IllegalStateException("HTTP/2 transport cannot close before writer drain")
            }
            if (let Some(first) <- graceful) {
                if (first.isSettled() && !first.provesDisposal() &&
                    let Some(retry) <- aborting && retry.retriedRefusal && retry.provesDisposal()) {
                    (retry, false)
                } else { (first, false) }
            } else if (let Some(current) <- aborting) { (current, false) }
            else {
                let current = Http2TerminalAttempt()
                graceful = Some(current)
                (current, true)
            }
        }
        if (owner) { completeGracefulTerminal(attempt, options) }
        // Fail immediately on callback reentry, before attempting either join.
        attempt.checkJoinAllowed()
        synchronized(gate) { if (let Some(upgrade) <- aborting) { upgrade.checkJoinAllowed() } }
        let outcome = captureHttpRetirementFailure({ => attempt.join(clockSource, options) })
        let concurrentAbort = synchronized(gate) { aborting }
        let abortOutcome = if (let Some(upgrade) <- concurrentAbort && !refEq(upgrade, attempt)) {
            captureHttpRetirementFailure({ => upgrade.join(clockSource, options) })
        } else { None<() -> Nothing> }
        if (let Some(raise) <- outcome) { raise() }
        if (let Some(raise) <- abortOutcome) { raise() }
        owner
    }

    private func completeGracefulTerminal(attempt: Http2TerminalAttempt, options: IOOptions): Unit {
        var failure: ?() -> Nothing = None
        var disposed = true
        if (let Some(resource) <- terminal) {
            failure = captureHttpRetirementFailure({ =>
                resource.close(options: options)
                requireHttpTransportRetired(resource)
            })
            disposed = failure.isNone() || confirmedHttpStreamRetirement(resource)
        }
        if (!disposed) {
            // The original graceful diagnostic is never replaced by abort.
            try { abortTransportOnce() } catch (_: Exception) {} catch (_: Error) {}
        }
        attempt.complete(failure, disposed)
    }

    internal func gracefulTransportCloseClaimed(): Bool {
        synchronized(gate) { graceful.isSome() && aborting.isNone() }
    }

    internal func transportRetired(): Bool {
        synchronized(gate) {
            let grace = if (let Some(attempt) <- graceful) {
                if (!attempt.isSettled()) { return false }
                attempt.provesDisposal()
            } else { false }
            if (let Some(attempt) <- aborting) {
                return attempt.isSettled() && (grace || attempt.provesDisposal())
            }
            grace
        }
    }

    func checkTerminalReentry(): Unit {
        synchronized(gate) {
            if (let Some(thread) <- runningWriter && thread.id == Thread.currentThread.id) {
                throw IllegalStateException("HTTP/2 connection writer cannot join itself")
            }
            if (let Some(attempt) <- aborting) { attempt.checkJoinAllowed() }
            if (let Some(attempt) <- graceful) { attempt.checkJoinAllowed() }
        }
    }

    /**
     * 由一个调用任务驱动写入，直到排空或终止失败；每个调度器只允许启动一次。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @return 写入循环退出时的调度器状态。
     * @throws IllegalStateException 已有任务取得写入循环。
     * @throws IllegalArgumentException 期限时钟域不匹配。
     */
    public func run(options!: IOOptions = IOOptions()): Http2WriteSchedulerState {
        runLoop(options, true, None, None, None)
    }

    // The connection owner joins the physical abort receipt independently
    // of the writer task, so a refused attempt cannot poison a later join.
    internal func runOwned(onWritten!: ?() -> Unit = None, onResetClaimed!: ?() -> Unit = None,
        generation!: ?HttpServerGeneration = None): Http2WriteSchedulerState {
        runLoop(IOOptions(), false, onWritten, onResetClaimed, generation)
    }

    private func runLoop(options: IOOptions, awaitAbort: Bool, onWritten: ?() -> Unit, onResetClaimed: ?() -> Unit,
        generation: ?HttpServerGeneration): Http2WriteSchedulerState {
        let clock = clockSource
        options.checkClock(clock)
        synchronized(gate) {
            if (writerClaimed) {
                throw IllegalStateException("HTTP/2 connection already has a writer loop")
            }
            writerClaimed = true
            runningWriter = Some(Thread.currentThread)
        }
        try {
            options.withStopNotifications(clock, { => synchronized(gate) { gate.notifyAll() } }, { =>
                runWriter(options, onWritten, onResetClaimed, generation)
            })
        } catch (error: Exception) {
            failWriter(error.message)
        } catch (error: Error) {
            try { failWriter(error.message) } catch (_: Exception) {} catch (_: Error) {}
            throw error
        } finally {
            synchronized(gate) {
                runningWriter = None
                gate.notifyAll()
            }
        }
        let result = state
        if (!isSchedulerClosed(result)) { abortTransportOnce(awaitReceipt: awaitAbort) }
        result
    }

    internal func cancel(id: Int64): Bool {
        let removed = synchronized(gate) {
            let items = removeQueuedGroupLocked(id)
            for (item in items) {
                releaseQueuedLocked(item)
                retireBufferLocked(item)
            }
            if (!items.isEmpty()) { gate.notifyAll() }
            items
        }
        for (item in removed) {
            item.cancelPermit()
            item.ticket.markCancelled()
        }
        !removed.isEmpty()
    }

    /**
     * 撤销指定流的排队写入，保留不可撤销的 HPACK 批次和可选重置票据。
     * @param streamId 要取消的流。
     * @param preservingTicketId 需要保留的 RST 票据编号，默认无。
     * @return 实际撤销的写入数量。
     */
    public func cancelStream(
        streamId: Http2StreamId,
        preservingTicketId!: ?Int64 = None<Int64>
    ): Int64 {
        cancelStreamQueue(streamId, preservingTicketId, None)
    }

    internal func stopUpload(streamId: Http2StreamId, closure: Http2PeerUploadClosed): Unit {
        let _ = cancelStreamQueue(streamId, None, Some(closure))
    }

    private func cancelStreamQueue(streamId: Http2StreamId, preservingTicketId: ?Int64,
        uploadClosed: ?Http2PeerUploadClosed): Int64 {
        let removed = synchronized(gate) {
            if (uploadClosed.isSome() && let Some(writing) <- active &&
                writing.streamId.value == streamId.value && writing.controlBatchId.isNone()) {
                writing.uploadClosedBeforeSend = uploadClosed
            }
            let claimed = ArrayList<Http2QueuedWrite>()
            var controlIndex: Int64 = controls.size - 1
            while (controlIndex >= 0) {
                let item = controls[controlIndex]
                // Admitted header batches have already mutated the HPACK
                // encoder. They must reach the peer in full even after reset.
                if (item.controlBatchId.isNone() &&
                    item.streamId.value == streamId.value &&
                    !preservesWrite(item, preservingTicketId)) {
                    claimed.add(controls.remove(at: controlIndex))
                }
                controlIndex -= 1
            }
            var queueIndex: Int64 = dataStreams.size - 1
            while (queueIndex >= 0) {
                let queue = dataStreams[queueIndex]
                if (queue.streamId.value == streamId.value) {
                    for (item in queue.items) {
                        if (!preservesWrite(item, preservingTicketId)) { claimed.add(item) }
                    }
                    let _ = dataStreams.remove(at: queueIndex)
                }
                queueIndex -= 1
            }
            for (item in claimed) {
                releaseQueuedLocked(item)
                retireBufferLocked(item)
            }
            if (!claimed.isEmpty()) { gate.notifyAll() }
            claimed.toArray()
        }
        for (item in removed) {
            item.cancelPermit()
            completeUnsent(item, uploadClosed)
        }
        removed.size
    }

    private func completeUnsent(item: Http2QueuedWrite, uploadClosed: ?Http2PeerUploadClosed, shrunk!: Bool = false): Unit {
        if (let Some(closure) <- uploadClosed) {
            item.ticket.markFailed("peer ended the completed response", cause: Some({ => throw closure }))
        } else { item.ticket.markCancelled(retryCredit: shrunk) }
    }

    private func runWriter(options: IOOptions, onWritten: ?() -> Unit, onResetClaimed: ?() -> Unit,
        generation: ?HttpServerGeneration): Unit {
        while (true) {
            let item = takeNext(options, generation)
            match (item) {
                case None => return
                case Some(value) =>
                    value.ticket.markWriting()
                    if (value.admittedReset && let Some(notify) <- onResetClaimed) { notify() }
                    observeDataPermit(value.control)
                    if (!synchronized(gate) { value.uploadClosedBeforeSend.isNone() && value.beginPermit() }) {
                        let peerStopped = synchronized(gate) {
                            retireActiveLocked(value)
                            value.uploadClosedBeforeSend
                        }
                        let shrunk = value.releaseUnsentPermit()
                        completeUnsent(value, peerStopped, shrunk: shrunk)
                        continue
                    }
                    var writeFailure: ?() -> Unit = None
                    var reason = ""
                    try {
                        writeQueued(value, options)
                    } catch (error: Exception) {
                        reason = error.message
                        writeFailure = Some({ => throw error })
                    } catch (error: Error) {
                        reason = error.message
                        writeFailure = Some({ => throw error })
                    }
                    // Observable success is published only after every
                    // per-write account is back: queue slot, retained bytes,
                    // stream attribution, control-batch bookkeeping.
                    var failed = false
                    synchronized(gate) {
                        retireActiveLocked(value)
                        failed = isSchedulerFailed(schedulerState)
                    }
                    match (writeFailure) {
                        case Some(raise) =>
                            // The active item was already removed from the
                            // queue, so fail it here before fanning out to the
                            // rest; otherwise its waiter would never wake.
                            value.ticket.markFailed(reason, cause: Some(raise))
                            try { raise() } catch (_: Exception) { failWriter(reason); return }
                        case None => ()
                    }
                    if (failed) {
                        let failure = IOException(IOErrorKind.Closed, value.bytes.size)
                        value.ticket.markFailed("HTTP/2 write scheduler aborted during an active write",
                            cause: Some({ => throw failure }))
                        return
                    }
                    try { if (let Some(activity) <- onWritten) { activity() } }
                    finally { value.ticket.markWritten() }
            }
        }
    }

    // Only the writer can return active storage. Abort owns queued items,
    // not an already-claimed frame or its in-flight transport call.
    private func retireActiveLocked(item: Http2QueuedWrite): Unit {
        active = None<Http2QueuedWrite>
        if (item.endsControlBatch) { startedControlBatch = None<Int64> }
        retireBufferLocked(item)
        gate.notifyAll()
    }

    private func retireBufferLocked(item: Http2QueuedWrite): Unit {
        releaseRetainedLocked(Int64(item.streamId.value), item.retainedBytes)
        if (!item.terminalReserve) { returnOutbound(UInt64(item.bytes.size), item.outboundOwner) }
        if (let Some(slot) <- item.ackSlot) { setAckBusyLocked(slot, false) }
    }

    private func setAckBusyLocked(slot: Http2AckSlot, busy: Bool): Unit {
        match (slot) {
            case Http2AckSlot.Settings => settingsAckReserved = busy
            case Http2AckSlot.Ping => pingAckReserved = busy
        }
    }

    private func takeNext(options: IOOptions, generation: ?HttpServerGeneration): ?Http2QueuedWrite {
        synchronized(gate) {
            while (queuedCount == 0 && (isSchedulerOpen(schedulerState) ||
                (isSchedulerClosing(schedulerState) && readerAnswering))) {
                options.checkActive(clockSource)
                gate.wait()
            }
            options.checkActive(clockSource)
            if (isSchedulerFailed(schedulerState)) { return None<Http2QueuedWrite> }
            if (let Http2PushPermission.RevokedWithPending <- pushPermission) {
                throw IllegalStateException("HTTP/2 push was withdrawn after HPACK commitment")
            }
            if (queuedCount == 0 && isSchedulerClosing(schedulerState)) {
                schedulerState = Http2WriteSchedulerState.Closed
                return None<Http2QueuedWrite>
            }
            // The generation read is the write claim. The writer lock already
            // excludes other write claims; revocation aborts unclaimed batches.
            if (let Some(permit) <- generation && permit.state() == HttpServerGenerationState.Revoked) {
                throw IOException(IOErrorKind.Closed, 0)
            }
            let item = selectNextLocked()
            if (item.startsPush) { unclaimedPushes-- }
            releaseQueuedLocked(item)
            active = Some(item)
            gate.notifyAll()
            Some(item)
        }
    }

    private func releaseQueuedLocked(item: Http2QueuedWrite): Unit {
        let size = UInt64(item.bytes.size)
        queuedCount--
        queuedBytes -= size
        if (item.terminalReserve) { terminalCount--; terminalBytes -= size }
        if (item.usesStreamReserve) { streamRetirementCount-- }
        if (item.refusesPeer) { refusalQueued = false }
        if (item.admittedReset) { queuedResets-- }
    }

    private func selectNextLocked(): Http2QueuedWrite {
        if (startedControlBatch.isSome()) {
            if (controls.isEmpty() ||
                !controls[0].belongsToControlBatch(startedControlBatch.getOrThrow())) {
                throw IllegalStateException("HTTP/2 control batch lost wire contiguity")
            }
            controlBurst += 1
            return controls.remove(at: 0)
        }
        let nextData = if (controls.isEmpty() || controlBurst >= Http2MaxControlBurst) { nextReadyDataLocked() }
            else { None<Int64> }
        let selected = if (let Some(index) <- nextData) {
            controlBurst = 0
            let queue = dataStreams.remove(at: index)
            let item = queue.items.remove(at: 0)
            if (!queue.items.isEmpty()) { dataStreams.add(queue) }
            item
        } else {
            controlBurst += 1
            controls.remove(at: 0)
        }
        if (selected.controlBatchId.isSome() && !selected.endsControlBatch) {
            startedControlBatch = selected.controlBatchId
        }
        selected
    }

    private func nextReadyDataLocked(): ?Int64 {
        for (index in 0..dataStreams.size) {
            let item = dataStreams[index].items[0]
            if (let Some(predecessor) <- item.predecessor) {
                if (let Http2WriteState.Written <- predecessor.state) { return Some(index) }
            } else { return Some(index) }
        }
        None<Int64>
    }

    private func enqueueDataLocked(item: Http2QueuedWrite): Unit {
        for (queue in dataStreams) {
            if (queue.streamId.value == item.streamId.value) {
                queue.items.add(item)
                return
            }
        }
        let queue = Http2DataWriteQueue(item.streamId)
        queue.items.add(item)
        dataStreams.add(queue)
    }

    private func removeQueuedGroupLocked(id: Int64): Array<Http2QueuedWrite> {
        for (index in 0..controls.size) {
            let target = controls[index]
            if (target.id == id) {
                // HPACK-bearing control batches are irrevocable once admitted.
                if (target.controlBatchId.isSome()) { return [] }
                return [controls.remove(at: index)]
            }
        }
        for (queueIndex in 0..dataStreams.size) {
            let queue = dataStreams[queueIndex]
            for (itemIndex in 0..queue.items.size) {
                if (queue.items[itemIndex].id == id) {
                    let item = queue.items.remove(at: itemIndex)
                    if (queue.items.isEmpty()) { let _ = dataStreams.remove(at: queueIndex) }
                    return [item]
                }
            }
        }
        []
    }

    private func drainQueuedLocked(): Array<Http2QueuedWrite> {
        let output = ArrayList<Http2QueuedWrite>()
        for (item in controls) { output.add(item) }
        controls.clear()
        for (queue in dataStreams) { for (item in queue.items) { output.add(item) } }
        dataStreams.clear()
        for (item in output) {
            retireBufferLocked(item)
        }
        queuedCount = 0
        queuedBytes = 0u64
        terminalCount = 0
        terminalBytes = 0
        streamRetirementCount = 0
        refusalQueued = false
        queuedResets = 0
        unclaimedPushes = 0
        startedControlBatch = None<Int64>
        output.toArray()
    }

    private func failWriter(reason: String): Unit {
        let (queued, writing) = synchronized(gate) {
            if (!isSchedulerFailed(schedulerState)) {
                schedulerState = Http2WriteSchedulerState.Failed
            }
            let pending = drainQueuedLocked()
            let current = active
            if (let Some(item) <- current) { retireActiveLocked(item) } else { gate.notifyAll() }
            (pending, current)
        }
        for (item in queued) {
            item.cancelPermit()
            item.ticket.markFailed(reason)
        }
        if (let Some(item) <- writing) {
            item.cancelPermit()
            item.ticket.markFailed(reason)
        }
        abortTransportOnce()
    }

    private func writeQueued(item: Http2QueuedWrite, options: IOOptions): Unit {
        var offset: Int64 = 0
        let view = ByteView(item.bytes)
        try {
            while (offset < item.bytes.size) {
                options.checkActive(clockSource)
                let remaining = view.slice(offset, item.bytes.size - offset)
                let count = transport.write(remaining, options: options)
                if (count < 0 || count > remaining.size) {
                    throw IOException(
                        IOErrorKind.Faulted,
                        "HTTP/2 transport returned invalid write progress",
                        transferred: 0
                    )
                }
                if (count == 0) {
                    throw IOException(IOErrorKind.WriteZero, "HTTP/2 transport accepted no bytes",
                        transferred: 0)
                }
                offset += count
            }
        } catch (error: IOException) {
            // Preserve the real prefix: this write's own bytes plus whatever
            // the transport reported for the failed call.
            if (error.transferred > item.bytes.size - offset) {
                throw IOException(IOErrorKind.Faulted, offset, causes: [error])
            }
            throw IOException(error.kind, offset + error.transferred, nativeStatus: error.nativeStatus, causes: [error])
        }
    }

    private func abortTransportOnce(retryRefusal!: Bool = false, awaitReceipt!: Bool = true): Unit {
        let (attempt, owner) = synchronized(gate) {
            if (let Some(current) <- aborting) {
                let alreadyDisposed = if (let Some(grace) <- graceful) { grace.provesDisposal() } else { false }
                if (retryRefusal && !alreadyDisposed && current.wasRefused()) {
                    let next = Http2TerminalAttempt(retriedRefusal: true)
                    aborting = Some(next)
                    (next, true)
                } else { (current, false) }
            } else if (let Some(current) <- graceful && current.provesDisposal()) {
                return
            } else {
                let next = Http2TerminalAttempt()
                aborting = Some(next)
                (next, true)
            }
        }
        if (owner) { completeAbortTerminal(attempt) }
        // An abort must not await the graceful call it may need to interrupt.
        if (awaitReceipt) { attempt.joinUnconditionally() }
    }

    private func completeAbortTerminal(attempt: Http2TerminalAttempt): Unit {
        var failure: ?() -> Nothing = None
        var disposed = true
        var refused = false
        if (let Some(resource) <- terminal) {
            failure = captureHttpRetirementFailure({ =>
                resource.abort()
                requireHttpTransportRetired(resource)
            })
            disposed = failure.isNone() || confirmedHttpStreamRetirement(resource)
            if (!disposed) {
                // A broken observer cannot strand waiters or authorize a retry.
                refused = try { !resource.isClosed() } catch (_: Exception) { false } catch (_: Error) { false }
            }
        }
        attempt.complete(failure, disposed, refused: refused)
    }
}

/* Claiming a native operation and obtaining its retirement receipt are
 * separate events. A failed refusal may open a new generation, while prior
 * waiters continue to see their own generation and original cause. */
private class Http2TerminalAttempt {
    private let gate = Monitor()
    private let owner = Thread.currentThread
    private var done = false
    private var retryable = false
    private var failure: ?() -> Nothing = None
    private var disposed = false

    let retriedRefusal: Bool
    init(retriedRefusal!: Bool = false) { this.retriedRefusal = retriedRefusal }

    func complete(cause: ?() -> Nothing, hasReceipt: Bool, refused!: Bool = false): Unit {
        synchronized(gate) {
            failure = cause
            disposed = hasReceipt
            retryable = refused
            done = true
            gate.notifyAll()
        }
    }

    func provesDisposal(): Bool { synchronized(gate) { done && disposed } }
    func isSettled(): Bool { synchronized(gate) { done } }
    func wasRefused(): Bool { synchronized(gate) { done && retryable } }

    func checkJoinAllowed(): Unit {
        synchronized(gate) {
            if (!done && owner.id == Thread.currentThread.id) {
                throw IllegalStateException("HTTP/2 terminal callback cannot join its own transport")
            }
        }
    }

    func join(clock: Clock, options: IOOptions): Unit {
        checkJoinAllowed()
        if (synchronized(gate) { done }) { joinUnconditionally(); return }
        let outcome = options.withStopNotifications(clock, { => synchronized(gate) { gate.notifyAll() } }, { =>
            synchronized(gate) {
                while (!done) { options.checkActive(clock); gate.wait() }
                failure
            }
        })
        if (let Some(raise) <- outcome) { raise() }
    }

    func joinUnconditionally(): Unit {
        checkJoinAllowed()
        let outcome = synchronized(gate) {
            while (!done) { gate.wait() }
            failure
        }
        if (let Some(raise) <- outcome) { raise() }
    }
}


private enum Http2PushPermission { | Disabled | Enabled | RevokedWithPending }

private class Http2QueuedWrite {
    let id: Int64
    let streamId: Http2StreamId
    let bytes: Array<Byte>
    let ticket: Http2WriteTicket
    let control: Bool
    let controlBatchId: ?Int64
    let endsControlBatch: Bool
    let retainedBytes: UInt64
    var outboundOwner: ?Http2OutboundOwner = None
    var terminalReserve = false
    var usesStreamReserve = false
    var ackSlot: ?Http2AckSlot = None
    var startsPush = false
    var predecessor: ?Http2WriteTicket = None
    var refusesPeer = false
    var admittedReset = false
    // Read and written only under the scheduler gate.
    var uploadClosedBeforeSend: ?Http2PeerUploadClosed = None
    var credit: UInt32 = 0
    private let permit: ?Http2SendPermit

    init(
        id: Int64,
        streamId: Http2StreamId,
        bytes: Array<Byte>,
        ticket: Http2WriteTicket,
        control!: Bool = false,
        permit!: ?Http2SendPermit = None<Http2SendPermit>,
        controlBatchId!: ?Int64 = None<Int64>,
        endsControlBatch!: Bool = false
    ) {
        this.id = id
        this.streamId = streamId
        this.bytes = bytes
        this.ticket = ticket
        this.control = control
        this.permit = permit
        this.controlBatchId = controlBatchId
        this.endsControlBatch = endsControlBatch
        retainedBytes = if (control) { 0u64 } else { UInt64(bytes.size) }
    }

    // Only the scheduler edits these four payload bytes, before wire claim.
    func addCredit(increment: UInt32): Unit {
        let sum = UInt64(credit) + UInt64(increment)
        if (sum > 0x7fffffffu64) { throw IllegalStateException("HTTP/2 queued window credit overflow") }
        credit = UInt32(sum)
        bytes[9] = UInt8(credit >> 24)
        bytes[10] = UInt8((credit >> 16) & 0xffu32)
        bytes[11] = UInt8((credit >> 8) & 0xffu32)
        bytes[12] = UInt8(credit & 0xffu32)
    }

    func belongsToControlBatch(batchId: Int64): Bool {
        match (controlBatchId) {
            case Some(value) => value == batchId
            case None => false
        }
    }

    /** Consumes protocol credit without waiting; false leaves the permit reserved. */
    func beginPermit(): Bool {
        match (permit) {
            case Some(value) => value.beginSend()
            case None => true
        }
    }

    func releaseUnsentPermit(): Bool {
        match (permit) { case Some(value) => value.cancel(); case None => false }
    }

    func cancelPermit(): Unit {
        let _ = releaseUnsentPermit()
    }
}

private class Http2DataWriteQueue {
    let streamId: Http2StreamId
    let items = ArrayList<Http2QueuedWrite>()
    init(streamId: Http2StreamId) { this.streamId = streamId }
}

private func preservesWrite(item: Http2QueuedWrite, value: ?Int64): Bool {
    match (value) {
        case Some(id) => item.id == id
        case None => false
    }
}

private func requireRetirementSlot(limits: Http2ConnectionLimits, pending: Int64): Unit {
    // Stream END/credit, pending admitted RST, plus the coalesced
    // connection credit and one Push-parent fence.
    let bound = 2 * (Int64(limits.maxConcurrentStreams) + Int64(limits.maxConcurrentPushes)) + 2
    if (pending >= bound) {
        throw Http2WriteQueueFullException("HTTP/2 stream retirement reserve exhausted")
    }
}

private func isDataFrame(frameType: Http2FrameType): Bool {
    match (frameType) { case Http2FrameType.Data => true; case _ => false }
}

private func isCleanupFrame(header: Http2FrameHeader): Bool {
    match (header.frameType) {
        case Http2FrameType.RstStream => header.length == 4u32
        case Http2FrameType.GoAway => header.length == 8u32
        case Http2FrameType.Data => header.length == 0u32 && header.flags.isEndStream() && header.streamId.isStream()
        case _ => false
    }
}

private enum Http2WritePayload {
    | Frame(Http2Frame)
    | BorrowedData(ByteView)

    func serialize(header: Http2FrameHeader): Array<Byte> {
        match (this) {
            case Frame(frame) => serializeHttp2Frame(frame)
            case BorrowedData(source) =>
                let wire = allocateHttp2Frame(header)
                source.copyTo(wire, destinationOffset: Http2FrameEnvelopeBytes)
                wire
        }
    }
}

private func isTerminalWriteState(state: Http2WriteState): Bool {
    match (state) {
        case Http2WriteState.Written => true
        case Http2WriteState.Cancelled => true
        case Http2WriteState.Failed => true
        case _ => false
    }
}

private func requireSchedulerOpen(state: Http2WriteSchedulerState): Unit {
    if (!isSchedulerOpen(state)) {
        throw IllegalStateException("HTTP/2 write scheduler is not accepting frames")
    }
}

private func isSchedulerOpen(state: Http2WriteSchedulerState): Bool {
    match (state) { case Http2WriteSchedulerState.Open => true; case _ => false }
}

private func isSchedulerClosing(state: Http2WriteSchedulerState): Bool {
    match (state) { case Http2WriteSchedulerState.Closing => true; case _ => false }
}

private func isSchedulerClosed(state: Http2WriteSchedulerState): Bool {
    match (state) { case Http2WriteSchedulerState.Closed => true; case _ => false }
}

private func isSchedulerFailed(state: Http2WriteSchedulerState): Bool {
    match (state) { case Http2WriteSchedulerState.Failed => true; case _ => false }
}

private func isSchedulerTerminal(state: Http2WriteSchedulerState): Bool {
    isSchedulerClosed(state) || isSchedulerFailed(state)
}
