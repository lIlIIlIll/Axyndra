package oros.http.secure

import oros.concurrent.{CancellationSource, ScopeTask, spawnScoped}
import oros.http.{Http1ConnectionOwnership, Http1Release, Http1ServerConnection, Http1ServerRequest,
    Http1ServerResponse, Http1ChunkException, Http1FramingException, Http1ParseException, HttpAssemblyException,
    Http2Connection, Http2Stream, HttpDuplex,
    HttpServerGeneration, HttpServerGenerationState}
import oros.io.{DirectStream, IOErrorKind, IOException, IOOptions}
import oros.net.{NetworkEventKind, NetworkEventOutcome, NetworkObserver}
import oros.time.Clock
import oros.tls.TlsConnectRetirement
import std.collection.ArrayList
import std.sync.Monitor

/**
 * 处理器调用期间借用的一次 HTTP/2 交换，不能据此接管物理连接。
 */
public class Http2ServerExchange {
    private let connection: Http2Connection
    /**
     * 提供发送 DATA 和半关闭的接口。
     *
     * @return 仅在处理器返回前借用的逻辑流。
     */
    public let stream: Http2Stream

    init(connection: Http2Connection, stream: Http2Stream) {
        this.connection = connection
        this.stream = stream
    }

    /**
     * 在当前流发送响应头，可同时结束响应方向。
     *
     * @param status 响应状态码。
     * @param headers 普通响应字段，默认空数组。
     * @param endStream 是否在首部设置 END_STREAM，默认 false。
     * @param options 本次操作的截止时间和取消选项，默认使用 IOOptions()。
     * @throws IOException 传输失败、操作取消或超过期限。
     */
    public func sendHead(status: Int64, headers!: Array<(String, String)> = [], endStream!: Bool = false,
        options!: IOOptions = IOOptions()): Unit {
        connection.sendResponseHead(stream, status, regular: headers, endStreamOnHeaders: endStream, options: options)
    }
}

/**
 * 选择 HTTP/1 应用回调异常的处理方式，不改变 HTTP/2 行为。
 */
public enum Http1HandlerFailure {
    /**
     * 向上传播应用处理器异常。
     */
    | Propagate
    /**
     * 将普通应用异常转换为固定空 500 响应并关闭连接，不暴露异常文本。
     */
    | Respond500
}

/**
 * 注册两种协议的处理器。收到停止信号时须依照传入选项退出并归还借用的交换视图。
 */
public struct HttpServerHandlers {
    let http1: (Http1ServerRequest, IOOptions) -> Http1ServerResponse
    let http2: (Http2ServerExchange, IOOptions) -> Unit

    private let failure: Http1HandlerFailure

    /**
     * 以默认的异常传播策略配置处理器。
     *
     * @param http1 借用 HTTP/1 请求与操作选项并返回响应的回调。
     * @param http2 借用 HTTP/2 交换与操作选项并发送响应的回调。
     */
    public init(http1: (Http1ServerRequest, IOOptions) -> Http1ServerResponse,
        http2: (Http2ServerExchange, IOOptions) -> Unit) {
        this(http1, http2, http1Failure: Http1HandlerFailure.Propagate)
    }

    /**
     * 仅为 HTTP/1 普通应用异常选择策略，传输、解析、分帧、装配、取消和 Error 不转换。
     *
     * @param http1 借用 HTTP/1 请求与操作选项并返回响应的回调。
     * @param http2 借用 HTTP/2 交换与操作选项并发送响应的回调。
     * @param http1Failure HTTP/1 处理器异常传播或固定 500 响应策略。
     */
    public init(http1: (Http1ServerRequest, IOOptions) -> Http1ServerResponse,
        http2: (Http2ServerExchange, IOOptions) -> Unit, http1Failure!: Http1HandlerFailure) {
        this.http1 = http1
        this.http2 = http2
        failure = http1Failure
    }

    // Decorate callbacks once per wire, before any handler can run. In particular
    // the HTTP/1 failure policy remains outside the observed application call.
    func observed(sink: NetworkObserver, clock: Clock): HttpServerHandlers {
        let connection = sink.nextProtocolId()
        let one = http1
        let two = http2
        HttpServerHandlers({ request, options =>
            observeHandler(sink, connection, None, clock, { => one(request, options) })
        }, { exchange, options =>
            observeHandler(sink, connection, Some(Int64(exchange.stream.id.value)), clock,
                { => two(exchange, options) })
        }, http1Failure: failure)
    }

    func handleHttp1(connection: Http1ServerConnection, request: Http1ServerRequest,
        options: IOOptions): Http1ServerResponse {
        if (let Http1HandlerFailure.Propagate <- failure) { return http1(request, options) }
        try { http1(request, options) }
        catch (error: Exception) {
            if (error is IOException || error is Http1ParseException || error is Http1FramingException ||
                error is Http1ChunkException || error is HttpAssemblyException) {
                throw error
            }
            options.checkActive(request.body.clock)
            connection.sealRequests()
            Http1ServerResponse(500, reason: "Internal Server Error")
        }
    }
}

private func observeHandler<T>(sink: NetworkObserver, connection: Int64, stream: ?Int64,
    clock: Clock, action: () -> T): T {
    let id = sink.nextProtocolId()
    sink.reportHandler(NetworkEventKind.RequestStarted, NetworkEventOutcome.Started, id, connection, clock,
        stream: stream)
    var outcome = NetworkEventOutcome.Failed
    try {
        let value = action()
        outcome = NetworkEventOutcome.Succeeded
        value
    } finally {
        sink.reportHandler(NetworkEventKind.RequestCompleted, outcome, id, connection, clock, stream: stream)
    }
}

class HttpServerHandlerTask {
    var owner: ?Int64 = None
    var task: ?ScopeTask<Unit> = None
}

enum HttpServerWireTask {
    Unattached | Running(ScopeTask<Unit>) | Joined
}

/* Lifetimes are recorded against the admitted raw wire, even when TLS or HTTP
 * creation fails. The parent keeps this object until its task is joined. */
class HttpServerWire {
    let generation: ServerCredentialEpoch
    let raw: DirectStream
    let receipt: TlsConnectRetirement
    let stop = CancellationSource()
    var task = HttpServerWireTask.Unattached
    var owner: ?Thread = None
    var finished = false
    private let gate = Monitor()
    private var protocol: ?HttpTlsServerConnection = None
    private var revocationClaimed = false

    private var handlers: HttpServerHandlers

    init(raw: DirectStream, generation: ServerCredentialEpoch, handlers: HttpServerHandlers) {
        this.handlers = handlers
        this.raw = raw
        this.generation = generation
        receipt = TlsConnectRetirement({ => requireServerGeneration(generation.permit) })
    }

    private func promote(connection: HttpTlsServerConnection): Unit {
        synchronized(gate) { protocol = Some(connection) }
    }

    func applyFence(): Unit {
        let (action, connection, notify) = synchronized(gate) {
            let state = generation.permit.state()
            let notify = state == HttpServerGenerationState.Revoked && !revocationClaimed
            if (notify) { revocationClaimed = true }
            (state, protocol, notify)
        }
        if (action == HttpServerGenerationState.Revoked) {
            // A stopped signer or handler is not a retired scope. Abort only
            // the raw wire here; its original worker joins native and handler work.
            let wire = captureServeFailure({ => if (!raw.endpointRetirementConfirmed()) { raw.abort() } })
            let signal = captureServeFailure({ => if (notify) { stop.cancel() } })
            if (let Some(raise) <- wire) { raise() }
            if (let Some(raise) <- signal) { raise() }
        } else if (action == HttpServerGenerationState.Draining && let Some(active) <- connection) {
            match (active) {
                case HttpTlsServerConnection.Http11(h1) => h1.sealRequests()
                case HttpTlsServerConnection.Http2(h2) => h2.shutdown()
            }
        }
    }

    func run(server: HttpServer, handshake: IOOptions): Unit {
        requireServerGeneration(generation.permit)
        let options = IOOptions(token: stop.token)
        if (let Some(sink) <- server.observer) { handlers = handlers.observed(sink, raw.clock) }
        let connection = open(server, handshake)
        promote(connection)
        match (connection) {
            case HttpTlsServerConnection.Http11(h1) => serveHttp1(server, h1, options)
            case HttpTlsServerConnection.Http2(h2) => serveHttp2(server, h2, options)
        }
    }

    private func open(server: HttpServer, options: IOOptions): HttpTlsServerConnection {
        let wire = HttpDuplex.of(raw)
        if (let Some((provider, context)) <- generation.tls) {
            requireServerGeneration(generation.permit)
            return options.withAdditionalCancellation(stop.token, { child =>
                acceptManagedHttpTls(provider, context, wire, child, server.http2Configuration,
                    HttpServerTlsAttempt(generation.permit, receipt))
            })
        }
        HttpTlsServerConnection.Http11(Http1ServerConnection(wire, ownership: Http1ConnectionOwnership.Owned,
            generation: Some(generation.permit)))
    }

    private func serveHttp1(server: HttpServer, h1: Http1ServerConnection, options: IOOptions): Unit {
        try {
            while (let Some(request) <- h1.nextRequest(options: options)) {
                let response = server.withHandler(generation.permit, { =>
                    handlers.handleHttp1(h1, request, options)
                })
                if (let Http1Release.Discarded <- h1.sendResponse(response, options: options)) { return }
            }
        } finally { h1.close() }
    }

    private func serveHttp2(server: HttpServer, h2: Http2Connection, options: IOOptions): Unit {
        let tasks = ArrayList<HttpServerHandlerTask>()
        try {
            h2.start(options: options)
            while (true) {
                reapHttp2Handlers(server, tasks)
                if (tasks.size == 64) { joinHttp2Handler(server, tasks.remove(at: 0)) }
                let request = try { h2.acceptRequest(options: options) }
                    catch (failure: IOException) {
                        if (failure.kind == IOErrorKind.Closed) { break }
                        throw failure
                    }
                startHttp2Handler(server, tasks, h2, request, options)
            }
        } finally {
            try { joinHttp2Handlers(server, tasks) } finally { h2.finish() }
        }
    }

    private func startHttp2Handler(server: HttpServer, tasks: ArrayList<HttpServerHandlerTask>, connection: Http2Connection,
        stream: Http2Stream, options: IOOptions): Unit {
        let entry = HttpServerHandlerTask()
        server.registerHandler(entry)
        try {
            tasks.add(entry)
            entry.task = Some(spawnScoped {
                server.enterHandler(entry)
                serveStream(server, connection, stream, options)
            })
        } catch (failure: Error) {
            server.retireHandler(entry)
            stream.close()
            throw failure
        }
    }

    private func serveStream(server: HttpServer, h2: Http2Connection, stream: Http2Stream, options: IOOptions): Unit {
        try {
            server.withHandler(generation.permit, { => handlers.http2(Http2ServerExchange(h2, stream), options) })
        } catch (failure: IOException) {
            if (failure.kind != IOErrorKind.Closed && failure.kind != IOErrorKind.Cancelled) { throw failure }
        } finally { stream.close() }
    }

    func confirmed(): Bool {
        if (!raw.endpointRetirementConfirmed() || !receipt.combinedRetirementConfirmed()) { return false }
        if (let Some(HttpTlsServerConnection.Http2(connection)) <- synchronized(gate) { protocol }) {
            return connection.retirementConfirmed()
        }
        true
    }

    func checkProtocolJoin(): Unit {
        if (let Some(HttpTlsServerConnection.Http2(connection)) <- synchronized(gate) { protocol }) {
            connection.checkRetirementWaitAllowed()
        }
    }

    func retryRaw(): Unit {
        if (!receipt.combinedRetirementConfirmed()) { let _ = receipt.retryCombinedRetirement() }
        if (!raw.endpointRetirementConfirmed()) { raw.abort() }
        receipt.requireCombinedRetirement()
        if (let Some(HttpTlsServerConnection.Http2(connection)) <- synchronized(gate) { protocol }) {
            if (!connection.retirementConfirmed()) { connection.finish() }
        }
    }
}

private func reapHttp2Handlers(server: HttpServer, tasks: ArrayList<HttpServerHandlerTask>): Unit {
    var index = tasks.size
    while (index > 0) {
        index--
        if (let Some(task) <- tasks[index].task && task.tryAwait().isSome()) {
            server.retireHandler(tasks.remove(at: index))
        }
    }
}

private func joinHttp2Handler(server: HttpServer, entry: HttpServerHandlerTask): Unit {
    try { if (let Some(task) <- entry.task) { task.await() } }
    finally { server.retireHandler(entry) }
}

private func joinHttp2Handlers(server: HttpServer, tasks: ArrayList<HttpServerHandlerTask>): Unit {
    var failure: ?() -> Nothing = None
    for (entry in tasks) {
        let outcome = captureServeFailure({ => joinHttp2Handler(server, entry) })
        if (failure.isNone()) { failure = outcome }
    }
    if (let Some(raise) <- failure) { raise() }
}

func captureServeFailure(action: () -> Unit): ?() -> Nothing {
    try { action(); None }
    catch (error: Exception) { Some({ => throw error }) }
    catch (error: Error) { Some({ => throw error }) }
}
