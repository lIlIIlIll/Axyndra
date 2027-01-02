/*
 * Streaming reader for one HTTP/1.1 message body.
 *
 * The reader borrows the transport for the body only. It never closes the
 * borrowed reader and never accumulates the whole body: at most one decoded
 * batch of bounded size is held while a caller reads with a smaller
 * destination. Framing bytes are consumed but never delivered, so
 * `bodyBytesRead` is payload progress and nothing else.
 *
 * The prefetched head remainder is snapshotted at construction, because the
 * caller usually reuses its head buffer while the body is still streaming.
 *
 * Completion and failure are separate facts. `isComplete` means the framing
 * was consumed exactly; `isReusable` additionally means the stream stopped at
 * a boundary another message may follow. A truncation, a framing violation or
 * a transport failure leaves `isReusable` false, so a connection is never
 * handed back for reuse after a partial message. `messageRemainder` holds the
 * bytes this reader already pulled past the body end; any further bytes of the
 * next message are still unread on the borrowed reader.
 */

package oros.http

import oros.bytes.ByteView
import oros.concurrent.CancellationSource
import oros.io.{DirectReader, IOErrorKind, IOException, IOOptions}
import oros.time.Clock
import std.sync.Monitor

/**
 * 底层输入在完整 HTTP 消息到达前结束时报告的 I/O 异常。
 */
public class Http1TruncatedMessage <: IOException {
    internal init(message: String, causes!: Array<Exception> = []) {
        super(IOErrorKind.UnexpectedEof, message, causes: causes)
    }
}

func httpPayloadFailure(error: IOException, delivered: Int64): IOException {
    if (error.transferred == delivered) { return error }
    error.rebasedTransfer(delivered)
}

private class HttpStopDelivery {
    let owner = Thread.currentThread
    var source: ?CancellationSource = None
    var next: ?HttpStopDelivery = None
}

/* A single HTTP-owned admission. Stop the child, not the borrowed transport;
 * the parent may return its borrow only after the outer admission leaves. */
class HttpMessageLease {
    private let gate = Monitor()
    private var ended = false
    private var task: Option<Thread> = None
    private var participant: ?Thread = None
    private var active: Option<CancellationSource> = None
    private var notifying: ?HttpStopDelivery = None

    func enter(): Unit {
        synchronized(gate) {
            if (ended) { throw IOException(IOErrorKind.Closed, 0) }
            if (task.isSome()) { throw IOException(IOErrorKind.Busy, 0) }
            task = Some(Thread.currentThread)
        }
    }

    func leave(): Unit {
        synchronized(gate) { task = None; gate.notifyAll() }
    }

    // The admission joins this scoped parser before it can leave.
    func withParticipant<T>(action: () -> T): T {
        synchronized(gate) {
            if (ended) { throw IOException(IOErrorKind.Closed, 0) }
            participant = Some(Thread.currentThread)
        }
        try { action() } finally { synchronized(gate) { participant = None } }
    }

    func stopParticipant(source: CancellationSource): Unit { forwardStop(source) }

    func duringStopCallback(action: () -> Unit): Unit {
        let entry = HttpStopDelivery()
        synchronized(gate) { beginNotification(entry, None) }
        try { action() } finally { removeNotification(entry) }
    }

    func withOptions<T>(options: IOOptions, action: (IOOptions) -> T): T {
        let stop = CancellationSource()
        let registration = options.token.subscribe({ => forwardStop(stop) })
        try {
            synchronized(gate) {
                if (ended) { throw IOException(IOErrorKind.Closed, 0) }
                active = Some(stop)
            }
            action(options.withToken(stop.token))
        } finally {
            try { registration.unsubscribe() }
            finally { synchronized(gate) { active = None } }
        }
    }

    func checkOpen(): Unit {
        synchronized(gate) { if (ended) { throw IOException(IOErrorKind.Closed, 0) } }
    }

    func checkEndAllowed(): Unit {
        synchronized(gate) {
            var notifyingHere = notifying
            while (let Some(entry) <- notifyingHere) {
                if (entry.owner.id == Thread.currentThread.id) {
                    throw IllegalStateException("HTTP stop callback cannot await its own notification")
                }
                notifyingHere = entry.next
            }
            if (let Some(reader) <- participant && reader.id == Thread.currentThread.id) {
                throw IllegalStateException("HTTP parser cannot join its own exchange")
            }
            if (let Some(owner) <- task) {
                if (owner.id == Thread.currentThread.id) {
                    throw IllegalStateException("HTTP cannot await its own active operation")
                }
            }
        }
    }

    private func seal(entry: HttpStopDelivery): Unit {
        synchronized(gate) {
            ended = true
            if (active.isSome()) { beginNotification(entry, active) }
        }
    }

    private func forwardStop(source: CancellationSource): Unit {
        duringStopCallback({ => source.cancel() })
    }

    private func beginNotification(entry: HttpStopDelivery, source: ?CancellationSource): Unit {
        // Distinct stop sources may both be required to retire this lease.
        // CancellationSource itself deduplicates repeated delivery of one source.
        entry.source = source
        entry.next = notifying
        notifying = Some(entry)
    }

    private func notifyStop(entry: HttpStopDelivery): Unit {
        if (let Some(source) <- entry.source) {
            try { source.cancel() } finally { removeNotification(entry) }
        }
    }

    private func removeNotification(entry: HttpStopDelivery): Unit {
        synchronized(gate) {
            var previous: ?HttpStopDelivery = None
            var cursor = notifying
            while (let Some(current) <- cursor) {
                if (refEq(current, entry)) {
                    if (let Some(prior) <- previous) { prior.next = current.next }
                    else { notifying = current.next }
                    gate.notifyAll()
                    return
                }
                previous = cursor
                cursor = current.next
            }
            throw IllegalStateException("HTTP notification has no active owner")
        }
    }

    private func waitQuiet(): Unit {
        synchronized(gate) { while (task.isSome() || notifying.isSome()) { gate.wait() } }
    }

    /* When no exchange was published, seal and notify an active receiver.
     * Its owner or the terminal path still joins the operation. */
    func stopAdmission(): Unit {
        let stop = HttpStopDelivery()
        seal(stop)
        notifyStop(stop)
    }

    /* An exchange's user opener can synchronously read the outstanding body
     * under a different token. Seal both admissions and stop both children
     * before joining either one. Never mutate either lease on self-join. */
    func end(other!: Option<HttpMessageLease> = None): Unit {
        checkEndAllowed()
        if (let Some(body) <- other) { body.checkEndAllowed() }
        let outer = HttpStopDelivery()
        let inner = other.map { _ => HttpStopDelivery() }
        seal(outer)
        if (let Some(body) <- other && let Some(entry) <- inner) { body.seal(entry) }
        try { notifyStop(outer) }
        finally {
            try { if (let Some(body) <- other && let Some(entry) <- inner) { body.notifyStop(entry) } }
            finally {
                waitQuiet()
                if (let Some(body) <- other) { body.waitQuiet() }
            }
        }
    }
}

/* Which framing rule this reader applies; decided once at construction. */
private enum Http1BodyMode {
    | NoBody
    | Fixed
    | ChunkedBody
    | UntilClose
}

private func bodyModeOf(framing: Http1BodyFraming): Http1BodyMode {
    match (framing) {
        case Http1BodyFraming.Empty => Http1BodyMode.NoBody
        case Http1BodyFraming.ContentLength(_) => Http1BodyMode.Fixed
        case Http1BodyFraming.Chunked => Http1BodyMode.ChunkedBody
        case Http1BodyFraming.CloseDelimited => Http1BodyMode.UntilClose
        case Http1BodyFraming.Tunnel => Http1BodyMode.NoBody
    }
}

/* Empty and a zero Content-Length are complete before the first read. */
private func bodyStartsComplete(framing: Http1BodyFraming): Bool {
    match (framing) {
        case Http1BodyFraming.Empty => true
        case Http1BodyFraming.ContentLength(length) => length == 0
        case _ => false
    }
}

/**
 * 按固定边界从预读数据及输入源交付正文，剔除分帧字节。
 */
public class Http1BodyReader <: DirectReader {
    /**
     * 记录构造时确定的正文边界，不随读取改变。
     * @return 构造时确定的正文边界，不随读取改变。
     */
    public let framing: Http1BodyFraming

    private let source: DirectReader
    private let clockValue: Clock
    private let mode: Http1BodyMode
    private let prefetchedBytes: Array<Byte>
    private let readSize: Int64
    private let maxBodyBytes: Int64
    private let scratch: Array<Byte>
    private let scratchView: ByteView
    private let decoder: Option<Http1ChunkedDecoder>

    private var prefetchedOffset: Int64 = 0
    private var remaining: Int64 = 0
    private var pending: ByteView = ByteView.empty
    private var pendingOffset: Int64 = 0
    private var remainderView: ByteView = ByteView.empty
    private var trailerValue: Option<HttpTrailer> = None<HttpTrailer>
    private var bodyBytes: Int64 = 0
    private var completeFlag = false
    private var reusableFlag = false
    private var failedFlag = false
    private var firstFailure: Option<Exception> = None<Exception>
    private var invalidOrUncheckedFraming = false

    /**
     * 失败时已读前缀的分帧是否允许考虑重放。
     * @return 分帧非法或尚未检查时为假；真不单独授权重试，也不替代原始错误。
     */
    public prop failurePrefixAllowsReplay: Bool { get() { !invalidOrUncheckedFraming } }
    private var lease: Option<HttpMessageLease> = None

    private var afterReadFailure: ?() -> Unit = None
    private var revocation: ?HttpConfigurationFence = None
    private var serverGeneration: ?HttpServerGeneration = None

    func startLease(afterFailure!: ?() -> Unit = None, revocation!: ?HttpConfigurationFence = None,
        serverGeneration!: ?HttpServerGeneration = None): Unit {
        this.revocation = revocation
        this.serverGeneration = serverGeneration
        afterReadFailure = afterFailure
        lease = Some(HttpMessageLease())
    }

    func checkReleaseAllowed(): Unit { if (let Some(owner) <- lease) { owner.checkEndAllowed() } }
    func endLease(): Unit { if (let Some(owner) <- lease) { owner.end() } }

    func endWithExchange(exchange: HttpMessageLease): Unit { exchange.end(other: lease) }

    private func pull(destination: Array<Byte>, options: IOOptions): Int64 {
        if (let Some(owner) <- lease) {
            return owner.withOptions(options, { child => source.read(destination, options: child) })
        }
        source.read(destination, options: options)
    }

    /**
     * 先复制预读字节，再按需从输入源读取；构造时不消耗源数据。
     * @param framing 不含隧道的正文边界。
     * @param source 后续字节的输入源。
     * @param prefetched 头解析后已收到的字节，默认空。
     * @param limits 默认使用 HttpLimits 的正文及分块限制。
     * @param readSize 从源读取的暂存区字节数，默认 8192。
     * @param streamingResponse 默认关闭；启用则跳过定长声明上限及分块累计上限，仍限制单块。
     * @throws IllegalArgumentException 读取大小非正、长度为负或传入隧道。
     * @throws Http1FramingException 非流式定长正文超过上限。
     */
    public init(
        framing: Http1BodyFraming,
        source: DirectReader,
        prefetched!: ByteView = ByteView.empty,
        limits!: HttpLimits = HttpLimits(),
        readSize!: Int64 = 8192,
        streamingResponse!: Bool = false
    ) {
        if (readSize <= 0) { throw IllegalArgumentException("HTTP body read size must be positive") }
        this.framing = framing
        this.source = source
        this.clockValue = source.clock
        this.prefetchedBytes = prefetched.toArray()
        this.readSize = readSize
        let storage = Array<Byte>(readSize, repeat: 0)
        this.scratch = storage
        this.scratchView = ByteView(storage)
        match (framing) {
            case Http1BodyFraming.Tunnel =>
                throw IllegalArgumentException("HTTP/1 CONNECT tunnel bytes are not a message body")
            case Http1BodyFraming.ContentLength(length) =>
                if (length < 0) { throw IllegalArgumentException("HTTP/1 Content-Length cannot be negative") }
                /*
                 * A declared length is known before any byte moves, so an
                 * oversized non-streaming message is rejected here instead of
                 * being discovered after the caller consumed it.
                 */
                if (!streamingResponse && length > limits.maxBodyBytes) {
                    throw Http1FramingException(Http1FramingErrorCode.InvalidContentLength,
                        "HTTP/1 Content-Length exceeds the configured body limit")
                }
                this.remaining = length
            case _ => ()
        }
        this.maxBodyBytes = limits.maxBodyBytes
        this.mode = bodyModeOf(framing)
        this.decoder = match (framing) {
            case Http1BodyFraming.Chunked =>
                Some(Http1ChunkedDecoder(limits, streamingResponse: streamingResponse))
            case _ => None<Http1ChunkedDecoder>
        }
        this.completeFlag = bodyStartsComplete(framing)
        this.reusableFlag = this.completeFlag
    }

    /**
     * 读取输入源用于判断期限的时钟。
     * @return 输入源用于判断期限的时钟。
     */
    public prop clock: Clock {
        get() { clockValue }
    }

    /**
     * 读取累计交付给调用方的正文净字节数。
     * @return 累计交付给调用方的正文净字节数。
     */
    public prop bodyBytesRead: Int64 {
        get() { bodyBytes }
    }

    /**
     * 读取是否已确定消息末端并交付全部正文。
     * @return 是否已确定消息末端并交付全部正文。
     */
    public prop isComplete: Bool {
        get() { completeFlag && pendingOffset == pending.size }
    }

    /**
     * 读取是否已读到允许下一条消息开始的边界。
     * @return 是否已读到允许下一条消息开始的边界。
     */
    public prop isReusable: Bool {
        get() { reusableFlag && isComplete && !failedFlag }
    }

    /**
     * 读取解出终块后的尾部字段，尚不可用时为 None。
     * @return 解出终块后的尾部字段，尚不可用时为 None。
     */
    public prop trailer: Option<HttpTrailer> {
        get() { trailerValue }
    }

    /**
     * 读取下一条消息的已预读字节视图，未读完或读至关闭时为空。
     * @return 下一条消息的已预读字节视图，未读完或读至关闭时为空。
     */
    public prop messageRemainder: ByteView {
        get() {
            match (mode) {
                case Http1BodyMode.ChunkedBody => if (isComplete) { remainderView } else { ByteView.empty }
                case Http1BodyMode.UntilClose => ByteView.empty
                case _ =>
                    if (completeFlag) {
                        ByteView(prefetchedBytes).slice(prefetchedOffset, prefetchedBytes.size - prefetchedOffset)
                    } else {
                        ByteView.empty
                    }
            }
        }
    }

    /**
     * 只交付正文。零容量不消费数据，应查看 isComplete 判断结束。
     * @param destination 从下标零开始填充的缓冲区。
     * @param options 默认使用 IOOptions 的停止及期限策略。
     * @return 本次交付字节数，空目标或正文结束时为零。
     * @throws IllegalArgumentException 期限不属于输入源时钟域。
     * @throws IOException 读取停止、关闭、失败或提前结束；transferred 仅计本次写入目标的有效正文前缀。
     * @throws Http1ChunkException 分块语法错误或超限。
     */
    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        checkDomain(options)
        if (let Some(fence) <- revocation) { fence.requireOpen() }
        if (let Some(permit) <- serverGeneration && permit.state() == HttpServerGenerationState.Revoked) {
            throw IOException(IOErrorKind.Closed, 0)
        }
        if (destination.size == 0) {
            if (let Some(owner) <- lease) { owner.checkOpen() }
            return 0
        }
        if (let Some(owner) <- lease) { return readLeased(destination, options, owner) }
        readAdmitted(destination, options)
    }

    private func readLeased(destination: Array<Byte>, options: IOOptions, owner: HttpMessageLease): Int64 {
        owner.enter()
        try {
            try { return readAdmitted(destination, options) } finally { owner.leave() }
        } catch (error: Exception) {
            if (let Some(retire) <- afterReadFailure) { retire() }
            throw error
        } catch (error: Error) {
            if (let Some(retire) <- afterReadFailure) { retire() }
            throw error
        }
    }

    private func readAdmitted(destination: Array<Byte>, options: IOOptions): Int64 {
        /* Stops are decided before any buffered byte is handed over. */
        checkEntry(options)
        if (let Some(fence) <- revocation) { fence.requireOpen() }
        if (failedFlag) { throw failedState() }
        match (mode) {
            case Http1BodyMode.NoBody => return 0
            case Http1BodyMode.Fixed => return readFixed(destination, options)
            case Http1BodyMode.ChunkedBody => return readChunked(destination, options)
            case Http1BodyMode.UntilClose => return readUntilClose(destination, options)
        }
    }

    /**
     * 不做 I/O，确认已完整消费正文。
     * @throws IOException 已失败或正文未读完；后者记录 UnexpectedEof 并使读取失败。
     */
    public func validateComplete(): Unit {
        if (failedFlag) { throw failedState() }
        if (isComplete) { return }
        let failure = IOException(IOErrorKind.UnexpectedEof, "HTTP/1 body framing was not fully consumed",
            transferred: 0)
        recordFailure(failure)
        throw failure
    }

    /* A deadline from another clock domain is an argument error, not a timeout. */
    private func checkDomain(options: IOOptions): Unit { options.checkClock(clockValue) }

    private func checkEntry(options: IOOptions): Unit {
        let stopped = httpStopKind(options, clockValue)
        if (stopped != 0) { throw IOException(IOErrorKind.fromStatusCode(stopped), 0) }
    }

    private func recordFailure(error: Exception): Unit {
        failedFlag = true
        reusableFlag = false
        if (firstFailure.isNone()) { firstFailure = Some(error) }
    }

    private func failedState(): IOException {
        let causes: Array<Exception> = match (firstFailure) {
            case Some(error) => [error]
            case None => []
        }
        IOException(IOErrorKind.Faulted, "HTTP/1 body stream already failed", transferred: 0, causes: causes)
    }

    /* ---- fixed length ---- */

    private func readFixed(destination: Array<Byte>, options: IOOptions): Int64 {
        if (remaining == 0) { return 0 }
        let want = min(destination.size, remaining)
        /* Array.slice shares storage, so the bounded view writes the caller prefix. */
        let target = if (want == destination.size) { destination } else { destination.slice(0, want) }
        if (prefetchedOffset < prefetchedBytes.size) {
            let available = prefetchedBytes.size - prefetchedOffset
            let count = min(available, want)
            ByteView(prefetchedBytes).slice(prefetchedOffset, count).copyTo(target, destinationOffset: 0)
            prefetchedOffset += count
            return acceptFixed(count)
        }
        let count = try {
            pull(target, options)
        } catch (error: IOException) {
            if (error.transferred < 0 || error.transferred > want) {
                throw IllegalStateException("Reader reported an invalid transferred count")
            }
            /* The child wrote that prefix into the caller's array: it is payload progress. */
            bodyBytes += error.transferred
            remaining -= error.transferred
            recordFailure(error)
            throw error
        }
        if (count < 0 || count > want) { throw IllegalStateException("Reader returned an invalid byte count") }
        if (count == 0) {
            let failure = Http1TruncatedMessage("HTTP/1 body ended before its Content-Length")
            recordFailure(failure)
            throw failure
        }
        acceptFixed(count)
    }

    private func acceptFixed(count: Int64): Int64 {
        bodyBytes += count
        remaining -= count
        if (remaining == 0 && !failedFlag) {
            completeFlag = true
            reusableFlag = true
        }
        count
    }

    /* ---- close delimited ---- */

    private func readUntilClose(destination: Array<Byte>, options: IOOptions): Int64 {
        if (completeFlag) { return 0 }
        /* Unknown length: never deliver a byte past the configured body ceiling. */
        let allowed = maxBodyBytes - bodyBytes
        if (allowed <= 0) {
            /* Prefetched bytes still present are already known to exceed the limit. */
            if (prefetchedOffset < prefetchedBytes.size) { throw closeDelimitedOverLimit() }
            return probeCloseDelimitedEnd(options)
        }
        if (prefetchedOffset < prefetchedBytes.size) {
            let available = prefetchedBytes.size - prefetchedOffset
            let count = min(min(available, destination.size), allowed)
            ByteView(prefetchedBytes).slice(prefetchedOffset, count).copyTo(destination, destinationOffset: 0)
            prefetchedOffset += count
            bodyBytes += count
            return count
        }
        let target = if (destination.size <= allowed) { destination } else { destination.slice(0, allowed) }
        let count = try {
            pull(target, options)
        } catch (error: IOException) {
            if (error.transferred < 0 || error.transferred > target.size) {
                throw IllegalStateException("Reader reported an invalid transferred count")
            }
            bodyBytes += error.transferred
            recordFailure(error)
            throw error
        }
        if (count < 0 || count > target.size) { throw IllegalStateException("Reader returned an invalid byte count") }
        if (count == 0) {
            /* A real EOF is the body end, but the connection itself is gone. */
            completeFlag = true
            reusableFlag = false
            return 0
        }
        bodyBytes += count
        count
    }

    /*
     * At the ceiling only EOF may follow. One byte is probed to tell a body
     * that ended exactly at the limit from one that continues; a byte that
     * continues is never delivered, and the message is terminally rejected.
     */
    private func probeCloseDelimitedEnd(options: IOOptions): Int64 {
        let count = try {
            pull(scratch.slice(0, 1), options)
        } catch (error: IOException) {
            if (error.transferred < 0 || error.transferred > 1) {
                throw IllegalStateException("Reader reported invalid probe progress")
            }
            let failure = httpPayloadFailure(error, 0)
            recordFailure(failure)
            throw failure
        }
        if (count < 0 || count > 1) { throw IllegalStateException("Reader returned an invalid probe count") }
        if (count == 0) {
            completeFlag = true
            reusableFlag = false
            return 0
        }
        throw closeDelimitedOverLimit()
    }

    private func closeDelimitedOverLimit(): IOException {
        let failure = IOException(IOErrorKind.LimitExceeded,
            "HTTP/1 close-delimited body exceeds the configured limit", transferred: 0)
        recordFailure(failure)
        failure
    }

    /* ---- chunked ---- */

    private func readChunked(destination: Array<Byte>, options: IOOptions): Int64 {
        /* A completed batch may still hold undelivered payload for a small destination. */
        if (pendingOffset < pending.size) { return deliverPending(destination) }
        if (completeFlag) { return 0 }
        while (true) {
            if (prefetchedOffset < prefetchedBytes.size) {
                let batch = decode(ByteView(prefetchedBytes), prefetchedOffset, prefetchedBytes.size - prefetchedOffset)
                prefetchedOffset = prefetchedBytes.size
                absorb(batch)
                if (pendingOffset < pending.size) { return deliverPending(destination) }
                if (completeFlag) { return 0 }
                continue
            }
            let count = try {
                pull(scratch, options)
            } catch (error: IOException) {
                chunkedFailure(error, destination)
            }
            if (count < 0 || count > readSize) { throw IllegalStateException("Reader returned an invalid byte count") }
            if (count == 0) { return chunkedEof() }
            let batch = decode(scratchView, 0, count)
            absorb(batch)
            if (pendingOffset < pending.size) { return deliverPending(destination) }
            if (completeFlag) { return 0 }
        }
        throw IllegalStateException("Unreachable HTTP/1 chunked read loop exit")
    }

    private func decode(input: ByteView, start: Int64, length: Int64): Http1ChunkDecodeBatch {
        try {
            decoder.getOrThrow().feed(input.slice(start, length))
        } catch (error: Http1ChunkException) {
            recordFailure(error)
            throw error
        }
    }

    private func absorb(batch: Http1ChunkDecodeBatch): Unit {
        pending = batch.data
        pendingOffset = 0
        if (let Some(value) <- batch.trailer) { trailerValue = Some(value) }
        if (batch.complete && !failedFlag) {
            completeFlag = true
            reusableFlag = true
            remainderView = batch.remaining
            decoder.getOrThrow().finish()
        }
    }

    private func deliverPending(destination: Array<Byte>): Int64 {
        let available = pending.size - pendingOffset
        let count = if (destination.size < available) { destination.size } else { available }
        pending.slice(pendingOffset, count).copyTo(destination, destinationOffset: 0)
        pendingOffset += count
        bodyBytes += count
        count
    }

    private func chunkedEof(): Int64 {
        try {
            decoder.getOrThrow().finish()
        } catch (error: Http1ChunkException) {
            match (error.code) {
                case Http1ChunkErrorCode.UnexpectedEof =>
                    let failure = Http1TruncatedMessage("HTTP/1 chunked body ended before the final chunk", causes: [error])
                    recordFailure(failure)
                    throw failure
                case _ =>
                    recordFailure(error)
                    throw error
            }
        }
        0
    }

    /*
     * Transport failure inside chunked framing. The lower layer's verified
     * prefix is fed back through the decoder so only decoded payload counts as
     * progress; the lower failure is the cause whenever the top-level count
     * differs from the byte count the child reported.
     *
     * The decoder batch also holds payload that arrived before the failure, so
     * that prefix is delivered here rather than reported as raw framing bytes.
     */
    private func chunkedFailure(error: IOException, destination: Array<Byte>): Nothing {
        let carried = error.transferred
        if (carried < 0 || carried > readSize) {
            throw IllegalStateException("Reader reported an invalid transferred count")
        }
        let codec = decoder.getOrThrow()
        let batch = if (carried == 0) { None<Http1ChunkDecodeBatch> } else {
            try { Some(codec.feed(scratchView.slice(0, carried))) }
            catch (_: Http1ChunkException) {
                invalidOrUncheckedFraming = true
                None<Http1ChunkDecodeBatch>
            }
        }
        if (!invalidOrUncheckedFraming) {
            try { invalidOrUncheckedFraming = !codec.validateBufferedAtCutoff() }
            catch (_: Http1ChunkException) { invalidOrUncheckedFraming = true }
        }
        recordFailure(error)
        var delivered: Int64 = 0
        if (let Some(value) <- batch) {
            if (let Some(trailer) <- value.trailer) { trailerValue = Some(trailer) }
            let count = min(destination.size, value.data.size)
            if (count > 0) {
                value.data.slice(0, count).copyTo(destination, destinationOffset: 0)
                bodyBytes += count
            }
            delivered = count
        }
        throw httpPayloadFailure(error, delivered)
    }
}
