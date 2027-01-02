/*
 * Bounded Server-Sent Events reading over one already-open HTTP/2 stream.
 *
 * Reference: Wirestack `d496a242fec98cc3271f8f71b5a79a3aba60feea`,
 * `src/sse/streaming_profile_test.cj` and `src/http/sse_profile_test.cj`
 * (`http2StreamsWithoutLifetimeAccumulationAndPreservesSibling`), plus the
 * cursor handling of `src/sse/session.cj`, Apache-2.0.
 *
 * Changed for Oros - this is deliberately not Wirestack's `SseSession`:
 *   - the transport is an existing public `oros.http.Http2Stream`. The caller
 *     opened it on its own pool/connection, so this session owns exactly one
 *     logical lease and never dials, never writes a request body, never closes
 *     the connection and never touches a sibling stream;
 *   - there is no automatic resubmission. `SseSessionPolicy.maximumReconnects`
 *     is refused instead of ignored, because a resubmitted GET is a *new*
 *     logical lease here and belongs to an explicit new session built from the
 *     cursor the previous one committed;
 *   - decoding, buffering, the close token, typed stops and the rule that an
 *     incomplete event is never dispatched are the existing `SseEventReader` and
 *     `SseDecoder`. This file adds only the HTTP/2 head check, the per-body-read
 *     idle cap and the retirement of this one stream.
 *
 * Retained from the pinned cases: a bounded read buffer with no per-event
 * growth, status 200 with one `text/event-stream` media type, 204 as a normal
 * end, the committed cursor surviving EOF, `Last-Event-ID` rejected before it
 * can be submitted when it is not a legal field value, and a concurrently live
 * sibling on the same TCP connection that is unaffected by this session's normal
 * completion, cancellation or protocol failure.
 */

package oros.http.sse

import std.collection.ArrayList
import oros.concurrent.CancellationSource
import std.sync.Monitor
import oros.http.{Http2HeaderList, Http2ResponseHead, Http2Stream, HttpHeader, HttpHeaders, HttpLimits}
import oros.io.{DirectReader, DirectResource, IOErrorKind, IOException, IOOptions}
import oros.time.Clock

private enum SseHttp2End {
    | Open
    | Retiring(SseHttp2Retirement)
    | ReleaseFailed
    | Eof(String)
    | Closed
}

// Result of one release attempt, retained by its concurrent observers.
private class SseHttp2Retirement {
    let owner = Thread.currentThread
    var finished = false
    var failure: ?() -> Nothing = None
}

/*
 * One SSE body as an event source over one open HTTP/2 stream.
 *
 * `nextEvent` is the only reader; nothing runs in the background between calls.
 * Close retires this stream's lease (RST_STREAM only if the peer has not already
 * ended it) and leaves the connection and every sibling stream alone. A failure
 * closes the session with the stream's own typed `IOException`.
 */
/**
 * 按需读取一条 HTTP/2 逻辑流上的事件；不自动重提请求，不拥有共享连接。
 */
public class SseHttp2Session <: DirectResource {
    private let stream: Http2Stream
    private let reader: SseEventReader
    private let retainedLimit: UInt64
    private let lifetime: IOOptions
    private let stop = CancellationSource()
    private let gate = Monitor()
    private var head: ?Http2ResponseHead = None
    private var end = SseHttp2End.Open
    private var active: ?Thread = None
    private var delivered: Int64 = 0

    private init(stream: Http2Stream, reader: SseEventReader, retainedLimit: UInt64, lifetime: IOOptions) {
        this.stream = stream
        this.reader = reader
        this.retainedLimit = retainedLimit
        this.lifetime = lifetime
    }

    /**
     * 接管调用方已发送无正文请求的流。应预先协商 text/event-stream；此调用不执行 I/O，参数校验失败不接管流。
     *
     * @param stream 要接管的请求流，调用方仍持有物理连接。
     * @param limits 编解码限额，默认使用 SseLimits()。
     * @param policy 会话寿命和读取策略，默认 SseSessionPolicy()。
     * @param readBufferBytes 读取缓冲字节数，范围 1 字节至 1 MiB，默认 16 KiB。
     * @param lastEventId 事件游标，默认空串。
     * @param options 会话的父期限和取消选项，默认 IOOptions()。
     * @return 由调用方关闭的单流会话。
     * @throws SseException 游标含禁用字符或超出适用的标识限制。
     * @throws IllegalArgumentException 读取缓冲超限或配置了非零重连次数。
     */
    public static func attach(stream: Http2Stream, limits!: SseLimits = SseLimits(),
        policy!: SseSessionPolicy = SseSessionPolicy(), readBufferBytes!: Int64 = 16 * 1024,
        lastEventId!: String = "", options!: IOOptions = IOOptions()): SseHttp2Session {
        if (policy.maximumReconnects != 0) {
            throw IllegalArgumentException(
                "HTTP/2 SSE never resubmits automatically; attach a new stream with the committed cursor")
        }
        if (readBufferBytes < 1 || readBufferBytes > 1024 * 1024) {
            throw IllegalArgumentException("SSE read buffer must be between 1 byte and 1 MiB")
        }
        if (lastEventId.size > limits.maximumIdBytes) {
            throw SseException(SseErrorCode.IdLimit, "initial SSE cursor exceeds limit")
        }
        sseHttp2CursorField(lastEventId)
        let lifetime = options.withTimeout(policy.maximumDuration, stream.clock)
        lifetime.checkClock(stream.clock)
        let body = SseHttp2IdleBody(stream.reader(), policy.bodyReadIdle)
        let reader = SseEventReader(body, limits, lastEventId, readBufferBytes, SseSourceMode.OpenStream, policy.buffers)
        SseHttp2Session(stream, reader, reader.reservationBytes, lifetime)
    }

    /**
     * 构造供 openRequest 使用的 accept 字段及非空游标对应的 last-event-id 字段。
     *
     * @param lastEventId 事件游标，默认空串。
     * @return 小写普通请求字段数组。
     * @throws SseException 游标含禁用字符或超出适用的标识限制。
     */
    public static func resumeFields(lastEventId!: String = ""): Array<(String, String)> {
        sseHttp2CursorField(lastEventId)
        if (lastEventId.isEmpty()) { [("accept", "text/event-stream")] }
        else { [("accept", "text/event-stream"), ("last-event-id", lastEventId)] }
    }

    /**
     * 返回最近完整块提交的游标，包含纯 id 块；正常流结束不提交残块中的 id。
     *
     * @return 当前事件标识，空串表示没有续传位置。
     */
    public prop lastEventId: String {
        get() {
            synchronized(gate) {
                if (let SseHttp2End.Eof(cursor) <- end) { return cursor }
            }
            reader.lastEventId
        }
    }
    /**
     * 统计底层读取进度。
     *
     * @return 含预读在内的累计字节数。
     */
    public prop sourceBytesRead: Int64 { get() { reader.sourceBytesRead } }
    /**
     * 统计获准交付的事件，不计关闭抢先时丢弃的事件。
     *
     * @return 会话已交付事件数。
     */
    public prop eventCount: Int64 { get() { synchronized(gate) { delivered } } }
    /**
     * 记录纯数字 retry 行给出的重试提示。
     *
     * @return 经上限截断的毫秒数，未收到有效提示时为 None。
     */
    public prop retryMilliseconds: ?UInt64 { get() { reader.retryMilliseconds } }

    /**
     * 保留首次拉取时接收的最终响应首部。
     *
     * @return 未收到时为 None，否则为线上字段列表。
     */
    public prop responseHeaders: ?Http2HeaderList {
        get() {
            match (synchronized(gate) { head }) {
                case Some(value) => Some(value.fields)
                case None => None<Http2HeaderList>
            }
        }
    }

    /**
     * 报告最终响应的状态码。
     *
     * @return 未收到首部时为零，否则为 HTTP 状态码。
     */
    public prop status: Int64 {
        get() {
            match (synchronized(gate) { head }) {
                case Some(value) => value.status
                case None => 0
            }
        }
    }

    /**
     * 标识会话接管的逻辑流。
     *
     * @return HTTP/2 流编号。
     */
    public prop streamId: UInt32 { get() { stream.id.value } }

    /**
     * 估算此流需要预留的缓冲。
     *
     * @return 解码器上限和读取块大小之和，单位为字节。
     */
    public prop reservedBufferBytes: UInt64 { get() { retainedLimit } }

    /**
     * 沿用 HTTP/2 流的时钟。
     *
     * @return 判断会话和读取期限的时钟。
     */
    public prop clock: Clock { get() { stream.clock } }

    /**
     * 判断是否仍能拉取事件。
     *
     * @return 已开始退役时即为 false。
     */
    public prop isLive: Bool { get() { synchronized(gate) { isOpenLocked() } } }

    /**
     * 区分已结束状态和退役中状态。
     *
     * @return EOF 或关闭完成时为 true。
     */
    public func isClosed(): Bool {
        synchronized(gate) {
            match (end) {
                case SseHttp2End.Eof(_) | SseHttp2End.Closed => true
                case _ => false
            }
        }
    }

    /**
     * 首次拉取校验响应：除 204 外须为 200 且只有一个 text/event-stream 类型，之后按需读取；EOF 丢弃未完成事件，保留已提交游标。取消或拒绝响应只退役该流。
     *
     * @param options 本次操作的截止时间和取消选项，默认使用 IOOptions()。
     * @return 下一条事件，204 或对端 EOF 时为 None。
     * @throws SseException 并发拉取或事件解析超限。
     * @throws SseException HTTP 响应不符合事件流要求。
     * @throws IOException 底层操作失败、被取消或超过期限。
     */
    public func nextEvent(options!: IOOptions = IOOptions()): ?SseEvent {
        options.checkClock(clock)
        synchronized(gate) {
            if (let SseHttp2End.Eof(_) <- end) { return None<SseEvent> }
            requireOpenLocked()
            if (active.isSome()) { throw concurrentCall() }
            active = Some(Thread.currentThread)
        }
        try {
            options.withAdditionalBudget(lifetime, clock, { parent =>
                parent.withAdditionalCancellation(stop.token, { child => pull(child) })
            })
        } catch (failure: IOException) {
            let closing = stop.token.isCancellationRequested
            retireAfterFailure()
            if (closing && failure.kind == IOErrorKind.Cancelled) { throw closedSession() }
            throw failure
        } catch (failure: Exception) { retireAfterFailure(); throw failure }
          catch (failure: Error) { retireAfterFailure(); throw failure }
        finally { synchronized(gate) { active = None; gate.notifyAll() } }
    }

    private func pull(options: IOOptions): ?SseEvent {
        let retained = match (synchronized(gate) { head }) {
            case Some(received) => received
            case None => receiveHead(options)
        }
        let produced = if (retained.status == 204) { None<SseEvent> } else { reader.nextEvent(options: options) }
        let eof = produced.isNone()
        let owner = synchronized(gate) {
            requireOpenLocked()
            options.checkActive(clock)
            if (eof) { Some(claimRetirementLocked()) }
            else { delivered++; None<SseHttp2Retirement> }
        }
        if (let Some(attempt) <- owner) { retire(attempt, options, eof: Some(reader.lastEventId), aborting: false) }
        produced
    }

    private func receiveHead(options: IOOptions): Http2ResponseHead {
        let retained = stream.awaitResponse(options: options)
        if (retained.status != 204 && !sseHttp2EventStream(retained)) {
            throw SseException(SseErrorCode.InvalidResponse,
                "SSE over HTTP/2 requires status 200 and one text/event-stream Content-Type")
        }
        synchronized(gate) {
            requireOpenLocked()
            options.checkActive(clock)
            head = Some(retained)
        }
        retained
    }

    /**
     * 禁止再交付事件，中断并等待当前拉取，最后释放此流。
     *
     * @param options 本次操作的截止时间和取消选项，默认使用 IOOptions()。
     * @throws IOException 底层操作失败、被取消或超过期限。
     */
    public func close(options!: IOOptions = IOOptions()): Unit { terminate(options, false) }

    /**
     * 放弃当前事件流并终止该逻辑流，不关闭共享连接。
     *
     * @throws IOException 底层操作失败、被取消或超过期限。
     */
    public func abort(): Unit { terminate(IOOptions(), true) }

    private func terminate(options: IOOptions, aborting: Bool): Unit {
        options.checkClock(clock)
        let current = Thread.currentThread
        let (attempt, owns) = synchronized(gate) {
            if (let Some(pulling) <- active && pulling.id == current.id) { throw concurrentCall() }
            match (end) {
                case SseHttp2End.Open | SseHttp2End.ReleaseFailed => (claimRetirementLocked(), true)
                case SseHttp2End.Retiring(older) =>
                    if (older.owner.id == current.id) { throw concurrentCall() }
                    (older, false)
                case _ => return
            }
        }
        if (!owns) { awaitRetirement(attempt, options); return }
        try { stop.cancel() }
        finally {
            synchronized(gate) { while (active.isSome()) { gate.wait() } }
            retire(attempt, options, aborting: aborting)
        }
    }

    private func awaitRetirement(attempt: SseHttp2Retirement, options: IOOptions): Unit {
        options.withStopNotifications(clock, { => synchronized(gate) { gate.notifyAll() } }, { =>
            let failure = synchronized(gate) {
                while (!attempt.finished) {
                    options.checkActive(clock)
                    gate.wait()
                }
                attempt.failure
            }
            if (let Some(raise) <- failure) { raise() }
        })
    }

    private func retireAfterFailure(): Unit {
        let attempt = synchronized(gate) {
            if (!isOpenLocked()) { return }
            claimRetirementLocked()
        }
        try { retire(attempt, IOOptions(), aborting: true) } catch (_: Exception) {} catch (_: Error) {}
    }

    private func retire(attempt: SseHttp2Retirement, options: IOOptions, eof!: ?String = None, aborting!: Bool): Unit {
        try {
            try { reader.close() }
            finally {
                if (aborting) { stream.abort() } else { stream.close(options: options) }
            }
            settleRetirement(attempt, eof, None)
        } catch (failure: Exception) { settleRetirement(attempt, None, Some({ => throw failure })); throw failure }
          catch (failure: Error) { settleRetirement(attempt, None, Some({ => throw failure })); throw failure }
    }

    private func settleRetirement(attempt: SseHttp2Retirement, eof: ?String, failure: ?() -> Nothing): Unit {
        synchronized(gate) {
            attempt.failure = failure
            attempt.finished = true
            end = if (failure.isSome()) { SseHttp2End.ReleaseFailed }
                else if (let Some(cursor) <- eof) { SseHttp2End.Eof(cursor) }
                else { SseHttp2End.Closed }
            gate.notifyAll()
        }
    }

    private func claimRetirementLocked(): SseHttp2Retirement {
        let attempt = SseHttp2Retirement()
        end = SseHttp2End.Retiring(attempt)
        attempt
    }

    private func isOpenLocked(): Bool {
        if (let SseHttp2End.Open <- end) { true } else { false }
    }

    private func requireOpenLocked(): Unit {
        if (!isOpenLocked()) { throw closedSession() }
    }

    private func closedSession(): IOException { IOException(IOErrorKind.Closed, "SSE HTTP/2 session is closed") }

    private func concurrentCall(): SseException {
        SseException(SseErrorCode.ConcurrentOperation, "SSE HTTP/2 session already has an active owner")
    }
}

/*
 * Applies the idle cap to a body read only, exactly like the HTTP/1.1 session
 * body: time the caller spends between events is never a body read.
 */
private class SseHttp2IdleBody <: DirectReader {
    private let body: DirectReader
    private let idle: ?Duration

    init(body: DirectReader, idle: ?Duration) {
        this.body = body
        this.idle = idle
    }

    public prop clock: Clock { get() { body.clock } }

    public func read(destination: Array<Byte>, options!: IOOptions): Int64 {
        let active = if (let Some(limit) <- idle) { options.withTimeout(limit, body.clock) } else { options }
        body.read(destination, options: active)
    }
}

/*
 * The SSE response rule for HTTP/2: status 200 and exactly one `Content-Type`
 * whose media type is `text/event-stream`. The media type grammar is the reviewed
 * `HttpHeaders.hasMediaType`, so only the field list is projected here and a value
 * the HTTP field model cannot hold is an invalid response, never a caller error.
 */
private func sseHttp2EventStream(head: Http2ResponseHead): Bool {
    if (head.status != 200) { return false }
    let fields = head.fields
    let entries = ArrayList<HttpHeader>()
    var widest: Int64 = 1
    var total: Int64 = 0
    for (index in 0..fields.size) {
        if (fields.nameAt(index) != "content-type") { continue }
        let value = fields.valueAt(index)
        let width = Int64("content-type".size + value.size) + 4
        widest = max(widest, width)
        total += width
        try { entries.add(HttpHeader("content-type", value)) }
        catch (_: IllegalArgumentException) { return false }
    }
    let limits = HttpLimits(maxHeaderLineBytes: widest, maxHeaderBytes: max(total, widest),
        maxHeaderCount: max(entries.size, 1))
    let headers = try { HttpHeaders(entries: entries.toArray(), limits: limits) }
        catch (_: IllegalArgumentException) { return false }
    headers.hasMediaType("text", "event-stream")
}

/* A cursor may never smuggle framing into a request field. */
private func sseHttp2CursorField(value: String): Unit {
    if (value.isEmpty()) { return }
    let field = { byte: Byte => byte == 32u8 || byte == 9u8 }
    try {
        let _ = HttpHeader("last-event-id", value)
        if (!field(value[0]) && !field(value[value.size - 1])) { return }
    } catch (_: IllegalArgumentException) {}
    throw SseException(SseErrorCode.InvalidMetadata, "invalid initial SSE cursor")
}
