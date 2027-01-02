/*
 * Incremental SSE event extraction from an already-open byte stream.
 *
 * Adapted from the pull loop of Wirestack `src/sse/session.cj` at commit
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; see
 * THIRD_PARTY_NOTICES.md and docs/oros/wirestack-content.md).
 *
 * Changed for Oros — this is deliberately not Wirestack's `SseSession`:
 *   - there is no HTTP client, no request submission, no `Accept:
 *     text/event-stream` negotiation, no status/content-type check, no
 *     `Last-Event-ID` header and no reconnection or backoff. Those belong to a
 *     session assembled over `oros.http`, which is a separate review;
 *   - the source is a borrowed `oros.io.DirectReader`. Each read inherits the
 *     caller's deadline and stops, with this reader's close token added;
 *   - there is no event queue: one event is decoded per call and the caller
 *     pulls the next one;
 *   - a borrowed source stays open unless the caller transferred ownership.
 *
 * The decoder commits IDs at block boundaries and retry hints at line boundaries.
 */

package oros.http.sse

import oros.concurrent.CancellationSource
import oros.http.{HttpBufferBudget, HttpBufferLease}
import oros.io.{DirectReader, DirectResource, IOErrorKind, IOException, IOOptions}
import oros.time.Clock
import std.sync.Monitor

enum SseSourceMode {
    | Borrowed
    | Owned
    | OpenStream
    | Resumable(SseReconnect)
}

/*
 * One SSE body as an event source. It never waits on its own: `nextEvent` reads
 * only when its decoded buffer is empty, so the caller controls pacing.
 */
/**
 * 按需从读取器拉取字节，保留未消费后缀，不发 HTTP 请求也不重连。
 */
public class SseEventReader {
    private let source: DirectReader
    private let clockValue: Clock
    private let leaveOpen: Bool
    private let decoder: SseDecoder

    private let gate = Monitor()
    private let reconnect: ?SseReconnect
    private let stop = CancellationSource()
    private var active: ?Thread = None
    private var closed = false
    private var released = false
    private var atEof = false
    private var firstFailure: ?Exception = None
    private var firstError: ?Error = None
    private var releaseFailure: ?Exception = None
    private var releaseError: ?Error = None

    private let readBufferBytes: Int64
    private let buffers: ?HttpBufferBudget
    private let reserveForOpenStream: Bool
    private var reservation: ?HttpBufferLease = None
    let reservationBytes: UInt64
    private var buffer = Array<Byte>()
    private var offset: Int64 = 0
    private var count: Int64 = 0
    private var pulled: Int64 = 0
    private var events: Int64 = 0

    private var pendingFailure: ?SseReadFailure = None
    private var submitted = false
    private var reconnects: Int64 = 0
    private var lastDisconnect: ?Exception = None
    /*
     * Wraps one already-open response body.
     * @param source Borrowed body reader; bounded by the caller's HTTP framing.
     * @param limits Codec bounds.
     * @param lastEventId Cursor to resume from, as an application decision.
     * @param readBufferBytes Maximum unread wire chunk held between events.
     * @param leaveOpen Keep the source open at close (default) or own it.
     */
    /**
     * 为单个直接读取器绑定事件解码器和有界预读缓冲。
     *
     * @param source 提供事件流字节的读取器。
     * @param limits 编解码限额，默认使用 SseLimits()。
     * @param lastEventId 事件游标，默认空串。
     * @param readBufferBytes 读取缓冲字节数，范围 1 字节至 1 MiB，默认 16 KiB。
     * @param leaveOpen 默认 true 表示借用；false 时接管可关闭的源。
     * @throws SseException 游标含禁用字符或超出适用的标识限制。
     * @throws IllegalArgumentException 缓冲大小越界或接管的源未实现 DirectResource。
     */
    public init(source: DirectReader, limits!: SseLimits = SseLimits(), lastEventId!: String = "",
        readBufferBytes!: Int64 = 16 * 1024, leaveOpen!: Bool = true) {
        this(source, limits, lastEventId, readBufferBytes,
            if (leaveOpen) { SseSourceMode.Borrowed } else { SseSourceMode.Owned }, None)
    }

    internal init(source: DirectReader, limits: SseLimits, lastEventId: String,
        readBufferBytes: Int64, mode: SseSourceMode, buffers: ?HttpBufferBudget) {
        let leaveOpen = match (mode) { case Borrowed | OpenStream => true; case _ => false }
        let reserveForOpenStream = match (mode) { case OpenStream => true; case _ => false }
        if (readBufferBytes < 1 || readBufferBytes > 1024 * 1024) {
            throw IllegalArgumentException("SSE read buffer must be between 1 byte and 1 MiB")
        }
        if (!leaveOpen && !(source is DirectResource)) {
            throw IllegalArgumentException("A transferred SSE source must be a DirectResource")
        }
        this.source = source
        this.clockValue = source.clock
        this.leaveOpen = leaveOpen
        this.decoder = SseDecoder(limits: limits, lastEventId: lastEventId)
        this.readBufferBytes = readBufferBytes
        this.reserveForOpenStream = reserveForOpenStream
        this.reconnect = match (mode) { case Resumable(driver) => Some(driver); case _ => None<SseReconnect> }
        this.buffers = buffers
        reservationBytes = limits.maximumRetainedBytes + UInt64(readBufferBytes)
    }

    /**
     * 沿用读取源的时钟。
     *
     * @return 解释读取期限的时钟。
     */
    public prop clock: Clock { get() { clockValue } }

    /* Last cursor the decoder committed, including from an id-only block. */
    /**
     * 返回最近完整块提交的游标，包含纯 id 块，不代表应用已处理事件。
     *
     * @return 当前事件标识，空串表示没有续传位置。
     */
    public prop lastEventId: String { get() { synchronized(gate) { decoder.lastEventId } } }

    /* Last valid retry hint, clamped by the codec; None if none was seen. */
    /**
     * 记录纯数字 retry 行给出的重试提示。
     *
     * @return 经上限截断的毫秒数，未收到有效提示时为 None。
     */
    public prop retryMilliseconds: ?UInt64 { get() { synchronized(gate) { decoder.retryMilliseconds } } }

    /* Wire bytes actually pulled from the source so far. */
    /**
     * 统计底层读取进度。
     *
     * @return 含预读在内的累计字节数。
     */
    public prop sourceBytesRead: Int64 { get() { synchronized(gate) { pulled } } }

    /* Events returned so far. */
    /**
     * 统计已交付的完整事件。
     *
     * @return 成功返回的事件数量。
     */
    public prop eventCount: Int64 { get() { synchronized(gate) { events } } }

    /* True once the source reported EOF or this reader was closed. */
    /**
     * 判断读取器是否已终止。
     *
     * @return 关闭标记已设置时为 true。
     */
    public prop isClosed: Bool { get() { synchronized(gate) { closed } } }

    /* True when EOF was observed; an event still in the buffer can follow. */
    /**
     * 区分正常读完和主动关闭。
     *
     * @return 已观察到源 EOF 时为 true。
     */
    public prop isAtEof: Bool { get() { synchronized(gate) { atEof } } }

    /* The failure that terminated this reader, if any; repeated calls rethrow it. */
    /**
     * 记录首次读取失败。
     *
     * @return 原始异常，无失败则为 None。
     */
    public prop lastFailure: ?Exception { get() { synchronized(gate) { firstFailure } } }

    internal prop reconnectCount: Int64 { get() { synchronized(gate) { reconnects } } }

    internal prop sessionFailure: ?Exception {
        get() { synchronized(gate) {
            if (let Some(error) <- firstFailure) {
                if (let Some(limit) <- (error as SseException) && limit.code == SseErrorCode.ReconnectLimit) {
                    return lastDisconnect
                }
                return firstFailure
            }
            lastDisconnect
        } }
    }

    /*
     * Returns the next dispatched event, or None at EOF. An incomplete trailing
     * event and its pending ID are discarded at EOF.
     * @param options Caller budget, forwarded unchanged to the next source read.
     */
    /**
     * 先消费缓冲，再按需读取；EOF 丢弃未完成事件。
     *
     * @param options 本次操作的截止时间和取消选项，默认使用 IOOptions()。
     * @return 下一个完整事件，正常结束为 None。
     * @throws SseException 并发拉取或事件解析超限。
     * @throws IOException 底层操作失败、被取消或超过期限。
     */
    public func nextEvent(options!: IOOptions = IOOptions()): ?SseEvent {
        options.checkActive(clockValue)
        nextBoundedEvent(options)
    }

    /* A fixed session settles its terminal result before inspecting its old
     * budget. The public per-call entry still checks the caller's options first. */
    internal func nextBoundedEvent(options: IOOptions): ?SseEvent {
        synchronized(gate) {
            if (active.isSome()) {
                throw SseException(SseErrorCode.ConcurrentOperation, "SSE event reader already has an active call")
            }
            if (let Some(error) <- firstFailure) { throw error }
            if (let Some(error) <- firstError) { throw error }
            if (closed) {
                checkRelease()
                if (atEof) { return None<SseEvent> }
                throw closedState()
            }
            active = Some(Thread.currentThread)
        }
        try {
            options.withAdditionalCancellation(stop.token, { child => pull(child) })
        } catch (error: Exception) {
            let failure: Exception = synchronized(gate) {
                if (closed && !atEof && stop.token.isCancellationRequested && isCancel(error)) {
                    closedState()
                } else { error }
            }
            synchronized(gate) { closed = true }
            try { release(); None<SseEvent> } finally {
                synchronized(gate) { firstFailure = Some(failure) }
                throw failure
            }
        } catch (error: Error) {
            synchronized(gate) { closed = true }
            try { release(); None<SseEvent> } finally {
                synchronized(gate) { firstError = Some(error) }
                throw error
            }
        } finally { releaseCall() }
    }

    private func isCancel(error: Exception): Bool {
        if (let Some(io) <- (error as IOException)) { return io.kind == IOErrorKind.Cancelled }
        false
    }

    private func pull(options: IOOptions): ?SseEvent {
        while (true) {
            options.checkActive(clockValue)
            if (offset < count) {
                let decoded = decoder.decode(buffer, offset: offset, length: count - offset)
                offset += decoded.consumed
                if (let Some(event) <- decoded.event) {
                    synchronized(gate) {
                        checkPublication(options)
                        events++
                    }
                    return Some(event)
                }
                continue
            }
            if (let Some(failure) <- pendingFailure) {
                pendingFailure = None
                let driver = reconnect.getOrThrow()
                if (!failure.mayReconnect) { throw failure.error }
                synchronized(gate) { lastDisconnect = Some(failure.error) }
                resumeAfter(driver, Some(failure.error), options)
                continue
            }
            if (buffer.isEmpty()) {
                if (let Some(budget) <- buffers) {
                    reservation = Some(if (reserveForOpenStream) {
                        budget.reserveForOpenStream(reservationBytes, clockValue, options: options)
                    } else {
                        budget.reserve(reservationBytes, clockValue, options: options)
                    })
                }
                buffer = Array<Byte>(readBufferBytes, repeat: 0u8)
            }
            let result = readNext(options)
            let filled = result.count
            if (filled < 0 || filled > buffer.size) { throw IllegalStateException("Reader returned an invalid byte count") }
            if (filled > 0) { synchronized(gate) { pulled += filled } }
            if (let Some(failure) <- result.failure) {
                pendingFailure = Some(failure)
                offset = 0
                count = filled
                continue
            }
            if (filled == 0) {
                if (let Some(driver) <- reconnect && !driver.body.isNoContent && driver.maximum > 0) {
                    resumeAfter(driver, None, options)
                    continue
                }
                synchronized(gate) {
                    checkPublication(options)
                    atEof = true
                    closed = true
                }
                release()
                return None<SseEvent>
            }
            offset = 0
            count = filled
        }
        None<SseEvent>
    }

    private func readNext(options: IOOptions): SseReadResult {
        if (let Some(driver) <- reconnect) {
            let body = driver.body
            if (body.needsResponse) {
                if (let Some(failure) <- body.openResumable(decoder.lastEventId, options, claimSubmission)) {
                    return SseReadResult(0, failure: Some(failure))
                }
            }
            return body.readResumable(buffer, options)
        }
        SseReadResult(source.read(buffer, options: options))
    }

    private func claimSubmission(options: IOOptions): Unit {
        synchronized(gate) {
            checkPublication(options)
            if (submitted) { reconnects++ } else { submitted = true }
        }
    }

    /* Publication (event or next GET claim) competes with close on this gate. */
    private func checkPublication(options: IOOptions): Unit {
        if (closed) { throw closedState() }
        options.checkActive(clockValue)
    }

    private func resumeAfter(driver: SseReconnect, primary: ?Exception, options: IOOptions): Unit {
        try { driver.body.retireResponse(options, discard: primary.isSome()) }
        catch (error: Exception) {
            releaseFailure = Some(error)
            if (let Some(original) <- primary) { throw original }
            throw error
        } catch (error: Error) {
            releaseError = Some(error)
            if (let Some(original) <- primary) { throw original }
            throw error
        }
        options.checkActive(clockValue)
        if (reconnects >= driver.maximum) {
            throw SseException(SseErrorCode.ReconnectLimit, "SSE reconnect budget exhausted", cause: primary)
        }
        driver.wait(options, decoder.responseRetry())
        decoder.resetResponse()
    }

    /*
     * Stops this reader. A borrowed source is not touched; a transferred source
     * is released exactly once, and its close failure is reported after the
     * reader is already sealed.
     */
    /**
     * 中断并等待活动读取，释放解码器和已接管的源。
     *
     * @throws IOException 底层操作失败、被取消或超过期限。
     */
    public func close(): Unit {
        synchronized(gate) {
            if (let Some(thread) <- active && thread.id == Thread.currentThread.id) {
                throw SseException(SseErrorCode.ConcurrentOperation, "SSE source cannot close its active reader")
            }
            closed = true
        }
        try { stop.cancel() }
        catch (error: Exception) { try { releaseWhenIdle() } finally { throw error } }
        catch (error: Error) { try { releaseWhenIdle() } finally { throw error } }
        releaseWhenIdle()
    }

    private func releaseWhenIdle(): Unit {
        synchronized(gate) {
            while (active.isSome()) { gate.wait() }
            active = Some(Thread.currentThread)
        }
        try { release() } finally { releaseCall() }
    }

    /* Called only by the active owner. EOF preserves the committed cursor. */
    private func release(): Unit {
        if (released) { checkRelease(); return }
        if (atEof || reconnect.isSome()) { decoder.finish() } else { decoder.close() }
        releaseBuffers()
        if (!leaveOpen) {
            try { (source as DirectResource).getOrThrow().close(options: IOOptions()) }
            catch (error: Exception) { releaseFailure = Some(error); throw error }
            catch (error: Error) { releaseError = Some(error); throw error }
        }
        checkRelease()
    }

    private func checkRelease(): Unit {
        if (let Some(error) <- releaseFailure) { throw error }
        if (let Some(error) <- releaseError) { throw error }
    }

    private func releaseBuffers(): Unit {
        if (released) { return }
        released = true
        buffer = Array<Byte>()
        offset = 0
        count = 0
        pendingFailure = None
        if (let Some(lease) <- reservation) {
            reservation = None
            lease.close()
        }
    }

    private func closedState(): IOException {
        IOException(IOErrorKind.Closed, "SSE event reader is closed", transferred: 0)
    }

    private func releaseCall(): Unit {
        synchronized(gate) { active = None; gate.notifyAll() }
    }
}
