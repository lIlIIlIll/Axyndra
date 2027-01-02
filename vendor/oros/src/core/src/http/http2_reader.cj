/*
 * Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea,
 * src/internal/http2/reader_loop.cj, under Apache-2.0. Modified for Oros: final
 * package `oros.http`; the duplex transport becomes the public `DirectReader`
 * plus `IOOptions`; the handler interface is the connection's own dispatch
 * callback; and termination fan-out uses `oros.http.h2`'s stream termination
 * registry rather than the reader-loop copy.
 *
 * Exactly one reader may be claimed per connection. Every decoded frame is
 * delivered on the claiming task, in wire order. EOF, a read error, an invalid
 * transport progress report or a handler failure terminates the connection and
 * wakes every registered stream exactly once.
 */
package oros.http

import std.sync.Monitor
import oros.http.h2.{Http2ConnectionCompletion, Http2ConnectionReceiveResult, Http2ConnectionStateMachine,
    Http2DataClaim, Http2ErrorCode, Http2ErrorScope, Http2Frame, Http2FrameParser, Http2Limits,
    Http2ProtocolException, Http2ReceiveAdmission, Http2StreamId, Http2StreamTerminationRegistry, http2ClientPreface}
import oros.io.{DirectReader, IOFailureReason, IOErrorKind, IOException, IOOptions}
import oros.time.Clock

/**
 * 处理单个连接的入站帧及读取循环终止通知。
 */
public interface Http2InboundFrameHandler {
    /**
     * 接收已交给连接状态机的帧及处理结果。
     * @param frame 当前入站帧。
     * @param result 状态机对该帧的接收决定。
     */
    func handleFrame(frame: Http2Frame, result: Http2ConnectionReceiveResult): Unit
    /**
     * 处理读取循环结束事件。
     * @param completion 连接最终结果。
     * @param terminalGoAway 可选的终止 GOAWAY 帧，无需发送时为 None。
     */
    func readerTerminated(completion: Http2ConnectionCompletion, terminalGoAway: ?Http2Frame): Unit
}

/**
 * 单条 HTTP/2 连接唯一的入站读取循环。由调用方提供执行任务，本对象不另启任务。客户端先等待对端 SETTINGS，服务端先消费客户端连接前言。
 */
public class Http2ConnectionReader {
    private let reader: DirectReader
    private let machine: Http2ConnectionStateMachine
    private let handler: Http2InboundFrameHandler
    private let parser: Http2FrameParser
    private let terminations: Http2StreamTerminationRegistry
    private let lifecycle = Monitor()
    private var claimed = false
    private var running = false
    // A client never receives the client magic, so it starts already consumed;
    // only a server consumes the peer's 24-byte preface.
    private var prefaceConsumed: Int64
    private let readSize: Int64

    /**
     * 读取读取循环当前是否正在运行。
     * @return 读取循环当前是否正在运行。
     */
    public prop isRunning: Bool { get() { synchronized(lifecycle) { running } } }
    /**
     * 读取输入源用于判断期限的时钟。
     * @return 输入源用于判断期限的时钟。
     */
    public prop clock: Clock { get() { reader.clock } }

    internal init(
        reader: DirectReader,
        machine: Http2ConnectionStateMachine,
        handler: Http2InboundFrameHandler,
        terminations: Http2StreamTerminationRegistry,
        limits!: Http2Limits = Http2Limits(),
        admission!: ?Http2ReceiveAdmission = None<Http2ReceiveAdmission>,
        readSize!: Int64 = 16384
    ) {
        if (readSize <= 0) { throw IllegalArgumentException("HTTP/2 read size must be positive") }
        this.reader = reader
        this.machine = machine
        this.handler = handler
        this.terminations = terminations
        this.readSize = readSize
        parser = Http2FrameParser(limits, admission)
        // `peerPrefaceComplete` is true from construction for a client, which
        // never receives the magic.
        prefaceConsumed = if (machine.peerPrefaceComplete) { http2ClientPreface().size } else { 0 }
    }

    /**
     * 持续读取并分发帧，直至连接结束。
     * @param options 读取循环使用的 I/O 预算。
     * @return 保留的连接完成结果，可区分正常关闭与失败。
     * @throws IllegalStateException 已启动过该连接的读取循环。
     */
    public func run(options!: IOOptions): Http2ConnectionCompletion {
        runOwned(options, { => false })
    }

    internal func runOwned(options: IOOptions, endingReadLocally: () -> Bool,
        receive!: ?(Http2Frame) -> Http2ConnectionReceiveResult = None,
        onReadFailure!: ?(IOException) -> Unit = None): Http2ConnectionCompletion {
        synchronized(lifecycle) {
            if (claimed) { throw IllegalStateException("HTTP/2 connection already has a reader loop") }
            claimed = true
            running = true
        }
        var completion = Http2ConnectionCompletion(
            Http2ErrorCode.NoError, "HTTP/2 reader stopped"
        )
        try {
            completion = readLoop(options, endingReadLocally, receive.getOrDefault({ => machine.receive }),
                onReadFailure)
        } catch (error: Http2ProtocolException) {
            machine.failConnection(error.code, error.message)
            completion = machine.completion.getOrThrow()
        } catch (error: Exception) {
            machine.failConnection(Http2ErrorCode.InternalError, error.message)
            completion = machine.completion.getOrDefault({
                => Http2ConnectionCompletion(Http2ErrorCode.InternalError, error.message)
            })
        } finally {
            parser.releasePartialFrame()
            synchronized(lifecycle) { running = false }
            machine.finish(
                code: completion.code, reason: completion.reason
            )
            let retained = machine.completion.getOrThrow()
            let terminal = machine.takeTerminalGoAway()
            let _ = terminations.terminate(retained)
            try {
                handler.readerTerminated(retained, terminal)
            } catch (_: Exception) {}
        }
        completion
    }

    private func readLoop(options: IOOptions, endingReadLocally: () -> Bool,
        receive: (Http2Frame) -> Http2ConnectionReceiveResult,
        onReadFailure: ?(IOException) -> Unit): Http2ConnectionCompletion {
        let buffer = Array<Byte>(readSize, repeat: 0u8)
        while (true) {
            options.checkClock(reader.clock)
            let count = try { reader.read(buffer, options: options) }
                catch (failure: IOException) {
                    if (failure.kind == IOErrorKind.Closed && failure.transferred == 0 &&
                        failure.failureReason == Some(IOFailureReason.LocalReadRetired) && endingReadLocally()) {
                        return Http2ConnectionCompletion(Http2ErrorCode.NoError, "HTTP/2 transport closed locally")
                    }
                    if (let Some(record) <- onReadFailure) { record(failure) }
                    throw failure
                }
            if (count < 0 || count > buffer.size) {
                throw IOException(IOErrorKind.Faulted, "HTTP/2 transport returned invalid read progress")
            }
            if (count == 0) {
                if (parser.hasIncompleteFrame() || !machine.inputAtBoundary()) {
                    throw Http2ProtocolException(Http2ErrorCode.ProtocolError, Http2ErrorScope.Connection,
                        "EOF during HTTP/2 preface, frame or header block")
                }
                break
            }
            var offset: Int64 = 0
            if (prefaceConsumed < http2ClientPreface().size) {
                let prefix = buffer[0..count]
                let consumed = machine.acceptClientPreface(prefix)
                prefaceConsumed += consumed
                offset = consumed
            }
            if (offset < count) {
                parser.consume(buffer, offset, count, { frame =>
                    try { handler.handleFrame(frame, receive(frame)) }
                    finally { frame.releaseUnclaimedDataClaim() }
                })
            }
        }
        Http2ConnectionCompletion(Http2ErrorCode.NoError, "HTTP/2 peer closed the connection")
    }
}

/** Bridges reader callbacks to the connection without exposing them publicly. */
class InboundHandler <: Http2InboundFrameHandler & Http2ReceiveAdmission {
    private let connection: Http2Connection
    private var readFailure: ?IOException = None

    init(connection: Http2Connection) { this.connection = connection }

    public func tryAdmitData(id: Http2StreamId, bytes: UInt64): ?Http2DataClaim {
        connection.admitReceivedData(id, bytes)
    }

    public func handleFrame(frame: Http2Frame, result: Http2ConnectionReceiveResult): Unit {
        connection.dispatch(frame, result)
    }

    func recordReadFailure(failure: IOException): Unit { readFailure = Some(failure) }

    public func readerTerminated(
        completion: Http2ConnectionCompletion,
        terminalGoAway: ?Http2Frame
    ): Unit {
        connection.onReaderTerminated(completion, terminalGoAway, readFailure)
    }
}
