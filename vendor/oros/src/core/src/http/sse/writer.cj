/* Adapted from Wirestack src/sse/writer.cj at d496a242fec98cc3271f8f71b5a79a3aba60feea
 * (Apache-2.0). Oros's managed pipe, not the protocol, owns queued bytes,
 * backpressure, deadlines and byte consumption. */
package oros.http.sse

import oros.bytes.ByteView
import oros.concurrent.{CancellationSource, CancellationToken, TaskScope}
import oros.http.{Http1MessageBody, Http1Release, Http1ServerConnection, Http1ServerResponse,
    Http2Connection, Http2Stream, HttpAssemblyErrorCode, HttpAssemblyException, HttpHeaders, HttpHeadersBuilder,
    sendHttp2StreamingResponse}
import oros.io.{DirectPipeReader, DirectPipeWriter, DirectReader, IOFailureReason, IOErrorKind, IOException, IOOptions,
    pipeDirectOnClock}
import oros.time.{Clock, MonotonicInstant, SystemClock}
import std.sync.Monitor
import std.collection.ArrayList

/**
 * 有界单生产者、单读取者的 SSE 正文。构造不启动任务；读写操作须在 Oros 任务作用域内进行。
 */
public class SseWriter <: DirectReader {
    private let input: DirectPipeReader
    private let output: DirectPipeWriter
    private let encoder: SseEncoder
    private let lifetimeToken: ?CancellationToken
    private let lifetimeDeadline: ?MonotonicInstant
    private let gate = Monitor()
    private var producer: ?Thread = None
    private var reader: ?Thread = None
    private var serving = false
    private var servingStop: ?CancellationSource = None
    private var completed = false
    private var closed = false
    private var releasing: ?Thread = None
    private var released = false
    private var readCleanup: ?SseEndpointFault = None
    private var writeCleanup: ?SseEndpointFault = None

    /**
     * 限定正文队列大小。
     *
     * @return 固定容量，单位为字节。
     */
    public let maximumBufferBytes: Int64

    /**
     * 创建有界正文队列，并为后续操作设置共同的取消和时间边界。
     *
     * @param maximumBufferBytes 队列字节数，1 字节至 1 MiB，默认 64 KiB。
     * @param limits 编解码限额，默认使用 SseLimits()。
     * @param clock 队列时钟，默认系统时钟。
     * @param lifetimeToken 贯穿写入器生命周期的取消令牌，默认无。
     * @param lifetimeDeadline 生命周期的绝对截止时间，默认无。
     * @throws IllegalArgumentException 限额或时长不满足上述约束。
     */
    public init(maximumBufferBytes!: Int64 = 64 * 1024, limits!: SseLimits = SseLimits(),
        clock!: Clock = SystemClock(), lifetimeToken!: ?CancellationToken = None,
        lifetimeDeadline!: ?MonotonicInstant = None) {
        if (maximumBufferBytes < 1 || maximumBufferBytes > 1024 * 1024) {
            throw IllegalArgumentException("SSE writer capacity must be from 1 through 1048576 bytes")
        }
        IOOptions(deadline: lifetimeDeadline).checkClock(clock)
        let (read, write) = pipeDirectOnClock(maximumBufferBytes, clock)
        input = read
        output = write
        encoder = SseEncoder(limits: limits)
        this.maximumBufferBytes = maximumBufferBytes
        this.lifetimeToken = lifetimeToken
        this.lifetimeDeadline = lifetimeDeadline
    }

    /**
     * 提供队列的计时时钟。
     *
     * @return 解释队列操作期限的时钟。
     */
    public prop clock: Clock { get() { output.clock } }
    /**
     * 统计已发布而未消费的正文。
     *
     * @return 当前排队的字节数。
     */
    public prop queuedBytes: Int64 { get() { output.queuedBytes } }
    /**
     * 判断两端是否已被关闭。
     *
     * @return 关闭标志已设置时为 true。
     */
    public func isClosed(): Bool { synchronized(gate) { closed } }

    /**
     * 编码并发布一个事件，队列空间不足时等待消费者。
     *
     * @param event 待发布事件，数据不得含 CR，事件名非空，名称和标识不得含 CR、LF 或 NUL。
     * @param options 本次操作的截止时间和取消选项，默认使用 IOOptions()。
     * @param retryMilliseconds 可选重试间隔，单位为毫秒，超限截断，默认不写。
     * @throws IllegalStateException 当前没有注册的 Oros 任务作用域。
     * @throws IOException 操作被取消、超时、端点已关闭或传输失败。
     * @throws SseException 调用与已占用的端点冲突或发生自等待。
     * @throws SseException 要编码的内容格式非法或超过限额。
     */
    public func write(event: SseEvent, options!: IOOptions = IOOptions(), retryMilliseconds!: ?UInt64 = None): Unit {
        produce({ => encoder.encode(event, retryMilliseconds: retryMilliseconds) }, options)
    }

    /**
     * 按行发布注释心跳，不派发事件。
     *
     * @param value 注释文本，可含 LF，不得含 CR 或 NUL。
     * @param options 本次操作的截止时间和取消选项，默认使用 IOOptions()。
     * @throws IllegalStateException 当前没有注册的 Oros 任务作用域。
     * @throws IOException 操作被取消、超时、端点已关闭或传输失败。
     * @throws SseException 调用与已占用的端点冲突或发生自等待。
     * @throws SseException 要编码的内容格式非法或超过限额。
     */
    public func comment(value: String, options!: IOOptions = IOOptions()): Unit {
        produce({ => encoder.comment(value) }, options)
    }

    /**
     * 等待消费者取走已发布字节，不保证 TCP 已发送。
     *
     * @param options 本次操作的截止时间和取消选项，默认使用 IOOptions()。
     * @throws IllegalStateException 当前没有注册的 Oros 任务作用域。
     * @throws IOException 操作被取消、超时、端点已关闭或传输失败。
     * @throws SseException 调用与已占用的端点冲突或发生自等待。
     */
    public func flush(options!: IOOptions = IOOptions()): Unit {
        runProducer(options, { child => output.awaitConsumed(options: child) }, drain: true)
    }

    /**
     * 结束生产但不等待消费；读取方先读完队列再收到 EOF。
     *
     * @param options 本次操作的截止时间和取消选项，默认使用 IOOptions()。
     * @throws IllegalStateException 当前没有注册的 Oros 任务作用域。
     * @throws IOException 操作被取消、超时、端点已关闭或传输失败。
     * @throws SseException 调用与已占用的端点冲突或发生自等待。
     */
    public func complete(options!: IOOptions = IOOptions()): Unit {
        if (synchronized(gate) { completed || closed }) { return }
        runProducer(options, finishOutput, completing: true)
    }

    private func finishOutput(options: IOOptions): Unit {
        try { output.shutdownWrite(options: options) }
        catch (error: IOException) { throw error }
        catch (error: Exception) {
            abortEndpoints()
            throw error
        } catch (error: Error) {
            abortEndpoints()
            throw error
        }
        synchronized(gate) { if (!closed) { completed = true } }
    }

    /**
     * 从队列读取编码后的正文，HTTP 接管读取端后不能另行读取。
     *
     * @param destination 调用方提供的输出缓冲区，不保留引用。
     * @param options 本次操作的截止时间和取消选项，默认使用 IOOptions()。
     * @return 本次写入字节数，空目标或已排空并结束时为零。
     * @throws IllegalStateException 当前没有注册的 Oros 任务作用域。
     * @throws IOException 操作被取消、超时、端点已关闭或传输失败。
     * @throws SseException 调用与已占用的端点冲突或发生自等待。
     */
    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        readBody(destination, options, fromResponse: false)
    }

    private func readFromResponse(destination: Array<Byte>, options: IOOptions): Int64 {
        readBody(destination, options, fromResponse: true)
    }

    private func readBody(destination: Array<Byte>, options: IOOptions, fromResponse!: Bool): Int64 {
        let bounded = prepare(options)
        synchronized(gate) {
            requireOpen()
            if (serving && !fromResponse) {
                throw SseException(SseErrorCode.ConcurrentOperation, "HTTP owns this SSE body's reader")
            }
            if (reader.isSome()) { throw SseException(SseErrorCode.ConcurrentOperation, "SSE reader is active") }
            reader = Some(Thread.currentThread)
        }
        try { withLifetime(bounded, { child => input.read(destination, options: child) }) }
        catch (error: IOException) {
            failWithStopPolicy(error)
        } catch (error: Exception) {
            abortEndpoints()
            throw error
        } catch (error: Error) {
            abortEndpoints()
            throw error
        } finally { leave(reading: true) }
    }

    /**
     * 一次性发送 HTTP/1.1 事件响应。接管后即使 HEAD 或预检拒绝也终结正文，连接复用由 HTTP 层裁定。
     *
     * @param connection 承载当前请求的服务端连接，由调用方管理。
     * @param headers 附加 HTTP 首部，默认为空。
     * @param options 本次操作的截止时间和取消选项，默认使用 IOOptions()。
     * @return HTTP/1 响应释放结果。
     * @throws IllegalStateException 当前没有注册的 Oros 任务作用域。
     * @throws IOException 操作被取消、超时、端点已关闭或传输失败。
     * @throws SseException 调用与已占用的端点冲突或发生自等待。
     */
    public func sendHttp1Response(connection: Http1ServerConnection, headers!: HttpHeaders = HttpHeaders(),
        options!: IOOptions = IOOptions()): Http1Release {
        options.checkClock(clock)
        requireScope()
        claimResponse(None)
        try {
            let result = try {
                let response = Http1ServerResponse(200, reason: "OK", headers: sseResponseHeaders(headers),
                    body: Some(Http1MessageBody(None<Int64>, { => SseResponseReader(clock, readFromResponse) })))
                beforeHttp1Send()
                /* A close that already won cannot start a response, even for HEAD.
                 * After this authorization, close still owns only the body. */
                synchronized(gate) { requireOpen() }
                connection.sendResponse(response, options: options)
            } catch (error: Exception) {
                closeAfterSendFailure()
                throw error
            } catch (error: Error) {
                closeAfterSendFailure()
                throw error
            }
            close()
            return result
        } finally { synchronized(gate) { serving = false } }
    }

    /**
     * 在已读完请求正文的流上发送响应并等待实际 END_STREAM。取消或失败只退役该响应流。
     *
     * @param connection 承载当前请求的服务端连接，由调用方管理。
     * @param stream 已读完请求正文的响应流。
     * @param headers 附加 HTTP 首部，默认为空。
     * @param options 本次操作的截止时间和取消选项，默认使用 IOOptions()。
     * @throws IllegalStateException 当前没有注册的 Oros 任务作用域。
     * @throws IOException 操作被取消、超时、端点已关闭或传输失败。
     * @throws SseException 调用与已占用的端点冲突或发生自等待。
     */
    public func sendHttp2Response(connection: Http2Connection, stream: Http2Stream,
        headers!: HttpHeaders = HttpHeaders(), options!: IOOptions = IOOptions()): Unit {
        let bounded = prepare(options)
        bounded.checkClock(connection.clock)
        let stop = CancellationSource()
        claimResponse(Some(stop))
        try {
            try {
                let fields = ArrayList<(String, String)>()
                for (entry in sseResponseHeaders(headers).entries) { fields.add((entry.name.toAsciiLower(), entry.value)) }
                let body = SseResponseReader(clock, readFromResponse)
                withLifetime(bounded, { effective =>
                    effective.withAdditionalCancellation(stop.token, { active =>
                        sendHttp2StreamingResponse(connection, stream, 200, body, fields: fields.toArray(), options: active)
                    })
                })
            } catch (failure: Exception) { closeAfterSendFailure(); throw failure }
              catch (failure: Error) { closeAfterSendFailure(); throw failure }
            close()
        } finally {
            synchronized(gate) { serving = false; servingStop = None }
        }
    }

    private func claimResponse(stop: ?CancellationSource): Unit {
        synchronized(gate) {
            requireOpen()
            if (serving || reader.isSome() || isOwner(producer, Thread.currentThread)) {
                throw SseException(SseErrorCode.ConcurrentOperation, "SSE body already has a reader or active caller")
            }
            serving = true
            servingStop = stop
        }
    }

    private func sseResponseHeaders(headers: HttpHeaders): HttpHeaders {
        if (headers.contains("content-type")) {
            throw HttpAssemblyException(HttpAssemblyErrorCode.ReservedHeader, "SSE sets its own Content-Type")
        }
        let builder = HttpHeadersBuilder()
        builder.add("Content-Type", "text/event-stream")
        for (entry in headers.entries) { builder.add(entry.name, entry.value) }
        builder.build()
    }

    private func closeAfterSendFailure(): Unit {
        /* close() also records endpoint cleanup faults for an explicit join.
         * They never replace the existing HTTP or body failure. */
        try { close() } catch (_: Exception) {} catch (_: Error) {}
    }

    private func failWithStopPolicy(error: IOException): Nothing {
        if (requiresRetirement(error)) { abortEndpoints() }
        throw publicFailure(error)
    }

    private func requiresRetirement(error: IOException): Bool {
        if (error.kind == IOErrorKind.Closed) { return false }
        if (error.kind == IOErrorKind.Cancelled) {
            if (let Some(token) <- lifetimeToken) { return token.isCancellationRequested }
            return false
        }
        if (error.kind == IOErrorKind.TimedOut) {
            if (let Some(due) <- lifetimeDeadline) {
                /* Observation cannot replace the failure that already won. */
                try { return due <= clock.now() }
                catch (_: Exception) { return false } catch (_: Error) { return false }
            }
            return false
        }
        true
    }

    /**
     * 中止两端并等待活动生产和读取调用退出，不等待 TCP 写入。
     *
     * @throws SseException 调用与已占用的端点冲突或发生自等待。
     */
    public func close(): Unit {
        requireScope()
        let thread = Thread.currentThread
        synchronized(gate) {
            if (isOwner(reader, thread) || isOwner(producer, thread) || isOwner(releasing, thread)) {
                throw SseException(SseErrorCode.ConcurrentOperation, "SSE callback cannot close its own producer")
            }
        }
        abortEndpoints()
        let fault = synchronized(gate) {
            while (reader.isSome() || producer.isSome()) { gate.wait() }
            if (readCleanup.isSome()) { readCleanup } else { writeCleanup }
        }
        if (let Some(failure) <- fault) { failure.raise() }
    }

    private func produce(encode: () -> Array<Byte>, options: IOOptions): Unit {
        runProducer(options, { child => publishWire(ByteView(encode()), child) })
    }

    private func runProducer(options: IOOptions, action: (IOOptions) -> Unit, drain!: Bool = false,
        completing!: Bool = false): Unit {
        let bounded = prepare(options)
        if (!beginProducer(drain)) {
            /* No slot was acquired. The caller's bounded stop still decides
             * before a closed-body refusal, as in the producer contract. */
            if (!completing) { withLifetime<Unit>(bounded, { _ => throw IOException(IOErrorKind.Closed, 0) }) }
            return
        }
        try { withLifetime(bounded, action) }
        catch (error: IOException) { failWithStopPolicy(error) }
        finally { leave(reading: false) }
    }

    private func publishWire(packet: ByteView, options: IOOptions): Unit {
        /* Keep this event's own progress even when a later pipe call raises
         * a program error instead of an IOException. */
        var accepted: Int64 = 0
        try {
            while (accepted < packet.size) {
                let suffix = packet.slice(accepted, packet.size - accepted)
                accepted += output.write(suffix, options: options)
            }
        } catch (error: IOException) {
            let total = accepted + error.transferred
            if (total > 0) { beforeFailedWriteAbort(); abortEndpoints() }
            let cause = if (total == error.transferred) { error } else { error.rebasedTransfer(total) }
            throw cause
        } catch (error: Exception) {
            if (accepted > 0) { beforeFailedWriteAbort(); abortEndpoints() }
            throw error
        } catch (error: Error) {
            if (accepted > 0) { beforeFailedWriteAbort(); abortEndpoints() }
            throw error
        }
    }

    private func prepare(options: IOOptions): IOOptions {
        options.checkClock(clock)
        requireScope()
        if (let Some(due) <- lifetimeDeadline) { return options.withEarlierDeadline(due) }
        options
    }

    private func withLifetime<T>(options: IOOptions, call: (IOOptions) -> T): T {
        let active = { child: IOOptions => child.checkActive(clock); call(child) }
        if (let Some(token) <- lifetimeToken) { return options.withAdditionalCancellation(token, active) }
        active(options)
    }

    private func requireScope(): Unit {
        if (TaskScope.current().isNone()) { throw IllegalStateException("No registered Oros task scope") }
    }

    private func requireOpen(): Unit {
        if (closed) { throw IOException(IOErrorKind.Closed, 0) }
    }

    private func beginProducer(drain: Bool): Bool {
        synchronized(gate) {
            if (closed || (!drain && completed)) { return false }
            if (producer.isSome()) { throw SseException(SseErrorCode.ConcurrentOperation, "SSE producer is active") }
            producer = Some(Thread.currentThread)
            true
        }
    }

    private func isOwner(owner: ?Thread, current: Thread): Bool {
        if (let Some(thread) <- owner) { return thread.id == current.id }
        false
    }

    private func leave(reading!: Bool): Unit {
        try { if (!reading) { beforeProducerLeave() } } finally {
            synchronized(gate) {
                if (reading) { reader = None } else { producer = None }
                gate.notifyAll()
            }
        }
    }

    /* A reported Cancelled/TimedOut has already won in the pipe. Only the
     * private pair's peer-discard BrokenPipe projects to this body's Closed. */
    private func publicFailure(error: IOException): IOException {
        if (error.failureReason != Some(IOFailureReason.PipeReadAbandoned)) { return error }
        IOException(IOErrorKind.Closed, error.transferred, nativeStatus: error.nativeStatus, causes: [error])
    }

    private func abortEndpoints(): Unit {
        let stop = synchronized(gate) {
            if (released) { return }
            if (releasing.isSome()) {
                if (isOwner(releasing, Thread.currentThread)) {
                    throw SseException(SseErrorCode.ConcurrentOperation, "SSE release cannot wait for itself")
                }
                beforeEndpointJoin()
                while (!released) { gate.wait() }
                return
            }
            closed = true
            releasing = Some(Thread.currentThread)
            servingStop
        }
        var first: ?SseEndpointFault = None
        var second: ?SseEndpointFault = None
        try {
            try { if (let Some(cancel) <- stop) { cancel.cancel() } }
            catch (fault: Exception) { first = Some(SseEndpointFault.Failed(fault)) }
            catch (fault: Error) { first = Some(SseEndpointFault.Raised(fault)) }
            try { input.abort(); afterReadAbort() }
            catch (fault: Exception) { if (first.isNone()) { first = Some(SseEndpointFault.Failed(fault)) } }
            catch (fault: Error) { if (first.isNone()) { first = Some(SseEndpointFault.Raised(fault)) } }
            try { output.abort(); afterWriteAbort() }
            catch (fault: Exception) { second = Some(SseEndpointFault.Failed(fault)) }
            catch (fault: Error) { second = Some(SseEndpointFault.Raised(fault)) }
            beforeEndpointPublish()
        } finally {
            /* Publish both endpoint fates before anyone waits on call owners. */
            synchronized(gate) {
                readCleanup = first
                writeCleanup = second
                releasing = None
                released = true
                gate.notifyAll()
            }
        }
    }

    @When[!test]
    private func beforeFailedWriteAbort(): Unit { () }
    @When[!test]
    private func beforeEndpointJoin(): Unit { () }
    @When[!test]
    private func beforeEndpointPublish(): Unit { () }
    @When[!test]
    private func beforeProducerLeave(): Unit { () }
    @When[!test]
    private func afterReadAbort(): Unit { () }
    @When[!test]
    private func afterWriteAbort(): Unit { () }
    @When[!test]
    private func beforeHttp1Send(): Unit { () }

    @When[test]
    var writeFailureBoundary: () -> Unit = { => () }
    @When[test]
    var endpointJoinBoundary: () -> Unit = { => () }
    @When[test]
    var endpointPublishBoundary: () -> Unit = { => () }
    @When[test]
    var producerLeaveBoundary: () -> Unit = { => () }
    @When[test]
    var readAbortBoundary: () -> Unit = { => () }
    @When[test]
    var writeAbortBoundary: () -> Unit = { => () }
    @When[test]
    var http1SendBoundary: () -> Unit = { => () }

    @When[test]
    private func beforeFailedWriteAbort(): Unit { writeFailureBoundary() }
    @When[test]
    private func beforeEndpointJoin(): Unit { endpointJoinBoundary() }
    @When[test]
    private func beforeEndpointPublish(): Unit { endpointPublishBoundary() }
    @When[test]
    private func beforeProducerLeave(): Unit { producerLeaveBoundary() }
    @When[test]
    private func afterReadAbort(): Unit { readAbortBoundary() }
    @When[test]
    private func afterWriteAbort(): Unit { writeAbortBoundary() }
    @When[test]
    private func beforeHttp1Send(): Unit { http1SendBoundary() }
}

/* Only the HTTP body opener obtains this reader. Knowing the thread that
 * serves the response cannot grant an application callback the body lease. */
private class SseResponseReader <: DirectReader {
    private let timeSource: Clock
    private let pull: (Array<Byte>, IOOptions) -> Int64

    init(clock: Clock, pull: (Array<Byte>, IOOptions) -> Int64) {
        timeSource = clock
        this.pull = pull
    }

    public prop clock: Clock { get() { timeSource } }

    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        pull(destination, options)
    }
}

private enum SseEndpointFault {
    | Failed(Exception)
    | Raised(Error)

    func raise(): Nothing {
        match (this) {
            case Failed(fault) => throw fault
            case Raised(fault) => throw fault
        }
    }
}
