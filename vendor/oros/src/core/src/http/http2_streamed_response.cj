package oros.http

import std.sync.AtomicBool
import oros.concurrent.{CancellationSource, spawnScoped}
import oros.io.{DirectReader, DirectWriter, IOErrorKind, IOException, IOOptions, copyDirect}
import oros.time.Clock

/**
 * 为已领取且输入已读完的请求发送流式最终响应。提交 HEADERS 后接管并退役该流，预检失败仍归调用方。HEAD、204、205、304 不读正文；成功表示结束帧已写完。
 * @param connection 持有请求流的连接。
 * @param stream 已消费请求正文的流。
 * @param status 最终响应状态码。
 * @param body 借用的正文读取端，清理由调用方负责。
 * @param fields 普通字段名值对，默认空数组。
 * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
 * @throws IllegalArgumentException 状态、字段或时钟不匹配。
 * @throws IOException 复制或等待失败，复制进度仅计有效载荷不计帧头。
 * @throws IllegalStateException 当前状态不允许该操作。
 * @throws Http2WriteQueueFullException 写入队列容量不足。
 */
public func sendHttp2StreamingResponse(connection: Http2Connection, stream: Http2Stream, status: Int64,
    body: DirectReader, fields!: Array<(String, String)> = [], options!: IOOptions = IOOptions()): Unit {
    options.checkActive(connection.clock)
    if (status < 200) { throw IllegalArgumentException("HTTP/2 streaming response requires a final status") }
    let request = stream.request.getOrThrow({ => IllegalStateException("HTTP/2 stream has no server request") })
    let headOnly = request.method == "HEAD" || status == 204 || status == 205 || status == 304
    if (!headOnly) { options.checkClock(body.clock) }
    connection.commitStreamingHead(stream, status, fields, headOnly, options)
    try {
        let written = if (headOnly) { 0 }
            else {
                let (count, _) = copyInterruptibleHttp2Body(body, stream, stream.adoptedWriter(), options)
                count
            }
        try { stream.endOutput(options, adopted: true) }
        catch (failure: IOException) {
            if (written == 0) { throw failure }
            throw failure.rebasedTransfer(written)
        }
    } catch (failure: Exception) { discardStreamedResponse(stream); throw failure }
      catch (failure: Error) { discardStreamedResponse(stream); throw failure }
    stream.closeView(options, adopted: true)
}

private func copyInterruptibleHttp2Body(body: DirectReader, stream: Http2Stream, writer: DirectWriter,
    options: IOOptions, clientUpload!: Bool = false, duringWake!: (() -> Unit) -> Unit = { action => action() }):
    (Int64, ?IOException) {
    let finished = CancellationSource()
    let interruptible = Http2StreamingBody(body, stream, clientUpload, duringWake)
    options.withStopNotifications(stream.clock, { => interruptible.callerStopped() }, { =>
        let watch = spawnScoped { =>
            if (stream.awaitOutputInterruption(finished.token)) { duringWake(interruptible.peerStopped) }
        }
        let join = { => try { finished.cancel() } finally { watch.await() } }
        let copied = try { copyDirect(interruptible, writer, options: options) }
            catch (failure: Exception) { let _ = captureHttpRetirementFailure(join); throw failure }
            catch (failure: Error) { let _ = captureHttpRetirementFailure(join); throw failure }
        join()
        (copied, interruptible.exclusion)
    })
}

private class Http2StreamingBody <: DirectReader {
    private let body: DirectReader
    private let stream: Http2Stream
    private let stop = CancellationSource()
    private let decided = AtomicBool(false)
    private let clientUpload: Bool
    private let duringWake: (() -> Unit) -> Unit
    var exclusion: ?IOException = None

    init(body: DirectReader, stream: Http2Stream, clientUpload: Bool, duringWake: (() -> Unit) -> Unit) {
        this.body = body
        this.stream = stream
        this.clientUpload = clientUpload
        this.duringWake = duringWake
    }

    public prop clock: Clock { get() { body.clock } }

    func callerStopped(): Unit { let _ = decided.swap(true) }

    func peerStopped(): Unit {
        if (!decided.swap(true)) { stop.cancel() }
    }

    public func read(target: Array<Byte>, options!: IOOptions): Int64 {
        // Only the borrowed read sees this additional cancellation. The copy
        // tool retains the real reason and the exact source and target counts.
        if (observeExclusion(options)) { return 0 }
        let count = try { options.withAdditionalCancellation(stop.token,
            { active => body.read(target, options: active) }, duringNotify: duringWake) }
        catch (failure: IOException) {
            // A producer's exception has no proof it observed this stream's
            // GOAWAY, even if its linked stop token was also cancelled.
            if (failure.kind == IOErrorKind.Cancelled && stop.token.isCancellationRequested &&
                !(clientUpload && stream.permitsGoAwayReplay())) {
                throw stream.interruptedOutput(failure.transferred)
            }
            throw failure
        }
        // A confirmed cut is a normal end for the private copy. Its own and
        // the surrounding wake registrations must detach before it may replay.
        if (count >= 0 && count <= target.size && observeExclusion(options, readBytes: count)) { return 0 }
        count
    }

    private func observeExclusion(options: IOOptions, readBytes!: Int64 = 0): Bool {
        if (clientUpload && let Some(refusal) <- stream.exclusionBeforeUpload()) {
            // Sample the stop after obtaining the stream's exclusion evidence
            // but before committing to the private EOF and its cleanup.
            try { options.checkActive(stream.clock) }
            catch (failure: IOException) { throw failure.rebasedTransfer(readBytes) }
            exclusion = Some(refusal)
            return true
        }
        false
    }
}

private func discardStreamedResponse(stream: Http2Stream): Unit {
    // A stopped transfer cannot skip cleanup or replace the original failure.
    try { stream.closeView(IOOptions(), adopted: true) } catch (_: Exception) {} catch (_: Error) {}
}

enum Http2UploadCompletion {
    | Written(Int64)
    | Excluded(IOException)
}

func writeHttp2Upload(stream: Http2Stream, descriptor: Http1MessageBody, options: IOOptions,
    caller: IOOptions, duringWake: (() -> Unit) -> Unit): Http2UploadCompletion {
    let excluded = stream.exclusionBeforeUpload()
    options.checkActive(stream.clock)
    if (let Some(refusal) <- excluded) { return Http2UploadCompletion.Excluded(refusal) }
    if (let Some(bytes) <- descriptor.length && bytes == 0) {
        // Match the H1 ownership rule even when no payload needs reading.
        let _ = descriptor.open()
        return Http2UploadCompletion.Written(0)
    }
    let body = descriptor.open()
    caller.checkClock(body.clock)
    let source: DirectReader = if (caller.deadline != options.deadline) {
        HttpDeadlineBodySource(body, caller, stream.clock, stream.clock, duringWake)
    } else { body }
    let bounded: DirectReader = if (let Some(bytes) <- descriptor.length) { BoundedHttpUpload(source, bytes) }
        else { source }
    try {
        let (count, refusal) = copyInterruptibleHttp2Body(bounded, stream, stream.output(), options,
            clientUpload: true, duringWake: duringWake)
        if (let Some(reason) <- refusal) { return Http2UploadCompletion.Excluded(reason.rebasedTransfer(count)) }
        if (let Some(expected) <- descriptor.length && count != expected) {
            throw IOException(IOErrorKind.UnexpectedEof, count)
        }
        try { stream.endLocalStream(options: options) }
        catch (failure: IOException) { throw failure.rebasedTransfer(count) }
        Http2UploadCompletion.Written(count)
    } catch (failure: IOException) {
        if (!stream.ownsOrderlyUploadClosure(failure)) { throw failure }
        if (failure.kind == IOErrorKind.Cancelled || failure.kind == IOErrorKind.TimedOut) { throw failure }
        try { options.checkActive(stream.clock) }
        catch (stopped: IOException) {
            throw IOException(stopped.kind, failure.transferred, nativeStatus: stopped.nativeStatus,
                causes: [stopped, failure])
        }
        Http2UploadCompletion.Written(failure.transferred)
    }
}

private class BoundedHttpUpload <: DirectReader {
    private let body: DirectReader
    private var remaining: Int64

    init(body: DirectReader, bytes: Int64) { this.body = body; remaining = bytes }
    public prop clock: Clock { get() { body.clock } }

    public func read(destination: Array<Byte>, options!: IOOptions): Int64 {
        if (remaining == 0) { return 0 }
        let target = if (destination.size > remaining) { destination.slice(0, remaining) } else { destination }
        let read = body.read(target, options: options)
        if (read < 0 || read > target.size) { throw IOException(IOErrorKind.Faulted, 0) }
        remaining -= read
        read
    }
}
