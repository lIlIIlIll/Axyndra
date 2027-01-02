package oros.http

import oros.text.asciiCaseEquals
import oros.bytes.ByteView
import oros.io.{DirectReader, IOErrorKind, IOException, IOOptions}
import oros.time.Clock
import std.collection.ArrayList
import std.sync.Monitor

/* ---- server connection ---- */

/**
 * 服务端当前请求及其流式正文。
 */
public class Http1ServerRequest {
    /**
     * 记录本次解析出的请求头。
     * @return 本次解析出的请求头。
     */
    public let head: Http1RequestHead
    /**
     * 记录回复前应完整消费以便复用连接的正文。
     * @return 回复前应完整消费以便复用连接的正文。
     */
    public let body: Http1BodyReader

    init(head: Http1RequestHead, body: Http1BodyReader) {
        this.head = head
        this.body = body
    }
}

/**
 * 待发送的服务端响应，分帧字段由正文推导。
 */
public class Http1ServerResponse {
    /**
     * 记录响应状态码。
     * @return 响应状态码。
     */
    public let status: UInt16
    /**
     * 记录状态行中的原因短语。
     * @return 状态行中的原因短语。
     */
    public let reason: String
    /**
     * 记录应用提供的响应字段。
     * @return 应用提供的响应字段。
     */
    public let headers: HttpHeaders
    /**
     * 记录可选的响应正文来源。
     * @return 可选的响应正文来源。
     */
    public let body: Option<Http1MessageBody>

    /**
     * 组合响应，实际发送时检查状态、字段和正文是否匹配。
     * @param status 响应状态码。
     * @param reason 原因短语，默认空串。
     * @param headers 响应字段，默认为空。
     * @param body 待发送正文，默认无正文。
     */
    public init(status: UInt16, reason!: String = "", headers!: HttpHeaders = HttpHeaders(),
        body!: Option<Http1MessageBody> = None) {
        this.status = status
        this.reason = reason
        this.headers = headers
        this.body = body
    }
}

private enum Http1ResponseWriter {
    | Idle
    | Reserved
    | PreparingFinal(Thread)
}

private enum Http1ContinueState { | Absent | Armed | Sent }

/*
 * What one handshake decided, always before any response byte. The switched
 * protocol travels as an explicit token: the writer names exactly the protocol
 * the handshake selected, never the client's offered spelling or an offer list.
 * A refusal may advertise the protocol the server would accept in a `426`
 * response; that field is written by the handshake, not by the caller.
 */
enum Http1HandshakeDecision {
    /* Switch to `protocol` with these additional 101 fields. */
    | Switch(String, String)
    /* Refuse with an ordinary final response; `Some(protocol)` adds the
       `Upgrade`/`Connection` pair a `426` response is required to carry. */
    | Refuse(UInt16, String, HttpHeaders, ?String)
}

/*
 * The outcome of one handshake transaction. Internal because it is produced by
 * the package-internal `negotiateUpgrade` and consumed by `acceptWebSocket`,
 * which republishes a session through `Http1WebSocketResult`: no implementation
 * type reaches the release API surface.
 */
internal enum Http1HandshakeResult {
    | Switched(HttpUpgradedDuplex)
    | Refused
}

/* The decision after the handshake has resolved it, still before any byte. */
private enum HandshakeOutcome {
    | Switched(HttpUpgradedDuplex)
    | Refused
}

private class ContinuedRequestReader <: DirectReader {
    private let source: DirectReader
    private let approve: (IOOptions) -> Unit
    private var approved = false

    init(source: DirectReader, approve: (IOOptions) -> Unit) {
        this.source = source
        this.approve = approve
    }

    public prop clock: Clock { get() { source.clock } }

    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        if (!approved && destination.size > 0) {
            approve(options)
            approved = true
        }
        source.read(destination, options: options)
    }
}

/**
 * 在已接受的传输上串行处理 HTTP/1.1 请求；未读完请求正文就发送最终响应时声明关闭且不再复用。
 */
public class Http1ServerConnection {
    private let duplex: HttpDuplex
    private let ownership: Http1ConnectionOwnership
    private let channel: Http1MessageChannel
    private let limits: HttpLimits
    private let readSize: Int64
    private let generation: ?HttpServerGeneration

    private var reusable = true
    private var requestsSealed = false
    private var closed = false
    private var terminalOwner: ?Thread = None
    private var terminalEpoch: Int64 = 0
    private var current: Option<(Http1RequestHead, Http1BodyReader)> = None
    private let gate = Monitor()
    private let exchangeLease = HttpMessageLease()
    private var writer = Http1ResponseWriter.Idle
    private var continueState = Http1ContinueState.Absent
    private prop answering: Bool {
        get() { if (let Http1ResponseWriter.Idle <- writer) { false } else { true } }
    }
    private var receiving = false
    /*
     * Set once and never cleared: the duplex now belongs to another protocol.
     * Every HTTP entry point refuses afterwards and the terminal action is the
     * new owner's alone.
     */
    private var detached = false

    /**
     * 接收已完成协议选择的双向传输。
     * @param duplex 已连接的读写及关闭能力。
     * @param ownership 默认借用，底层终止由调用方负责。
     * @param limits 消息大小限制，默认 HttpLimits()。
     * @param readSize 读取缓冲区字节数，默认 8192。
     * @param generation TCP 接纳时固定的代际，默认不绑定。
     * @throws IllegalArgumentException 读取缓冲区大小非正。
     */
    public init(duplex: HttpDuplex,
        ownership!: Http1ConnectionOwnership = Http1ConnectionOwnership.Borrowed,
        limits!: HttpLimits = HttpLimits(), readSize!: Int64 = 8192, generation!: ?HttpServerGeneration = None) {
        this.duplex = duplex
        this.ownership = ownership
        this.limits = limits
        this.readSize = readSize
        this.generation = generation
        this.channel = Http1MessageChannel(duplex.reader, duplex.writer, limits, readSize)
    }

    /**
     * 读取连接是否仍可复用。
     * @return 连接是否仍可复用。
     */
    public prop isReusable: Bool {
        get() {
            synchronized(gate) {
                reusable && !requestsSealed && !closed && !channel.isFailed && !answering && !receiving &&
                    admissionState() == HttpServerGenerationState.Accepting &&
                    current.isNone()
            }
        }
    }

    private func admissionState(): HttpServerGenerationState {
        if (let Some(permit) <- generation) { permit.state() } else { HttpServerGenerationState.Accepting }
    }

    /**
     * 停止接收新请求并唤醒正在等待的头部读取，保留中断错误；已接纳请求可完成响应。此操作不等待 I/O，不收回已交接传输，空闲连接仍须关闭。
     */
    public func sealRequests(): Unit {
        let stopReceiver = synchronized(gate) {
            if (requestsSealed || closed || detached) { return }
            requestsSealed = true
            receiving && current.isNone()
        }
        if (stopReceiver) { exchangeLease.stopAdmission() }
    }

    /**
     * 接收下一份请求，头部截断或分帧非法时连接不再可用。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @return 请求及正文，在消息边界正常结束或停止接纳时为 None。
     * @throws IllegalStateException 上一请求尚未应答或正在读写。
     * @throws Http1ParseException 请求头无效。
     * @throws Http1FramingException 请求分帧错误。
     * @throws IllegalArgumentException 期限与时钟域不符。
     * @throws IOException 操作被停止、超时或传输失败。
     */
    public func nextRequest(options!: IOOptions = IOOptions()): Option<Http1ServerRequest> {
        synchronized(gate) {
            requireAttached()
            if (requestsSealed || closed || !reusable || channel.isFailed ||
                admissionState() != HttpServerGenerationState.Accepting) { return None<Http1ServerRequest> }
            if (current.isSome() || receiving || answering) {
                throw IllegalStateException("HTTP/1 request must be answered before the next one is read")
            }
            exchangeLease.enter()
            receiving = true
        }
        try { return exchangeLease.withOptions(options, { child => receiveAdmitted(child) }) }
        finally { synchronized(gate) { receiving = false; exchangeLease.leave() } }
    }

    private func receiveAdmitted(options: IOOptions): Option<Http1ServerRequest> {
        let head = channel.readRequestHead(options)
        if (let Some(value) <- head) {
            var prepared = false
            try {
                let continueExpected = requestsContinue(value.headers, value.framing)
                let source: DirectReader = if (continueExpected) {
                    ContinuedRequestReader(channel.reader, { child => sendContinue(value, child) })
                } else { channel.reader }
                let body = Http1BodyReader(value.framing, source, prefetched: channel.takePending(),
                    limits: limits, readSize: readSize)
                body.startLease(afterFailure: if (continueExpected) { Some(retireFailedContinue) } else { None },
                    serverGeneration: generation)
                let result = Http1ServerRequest(value, body)
                synchronized(gate) {
                    if (closed) { throw HttpAssemblyException(HttpAssemblyErrorCode.MessageFailed, "HTTP/1 server connection closed before request delivery") }
                    if (requestsSealed || admissionState() != HttpServerGenerationState.Accepting) {
                        return None<Http1ServerRequest>
                    }
                    current = Some((value, body))
                    continueState = if (continueExpected) { Http1ContinueState.Armed } else { Http1ContinueState.Absent }
                }
                prepared = true
                return Some(result)
            } finally { if (!prepared) { channel.markFailed() } }
        }
        synchronized(gate) { reusable = false }
        None<Http1ServerRequest>
    }

    private func sendContinue(head: Http1RequestHead, options: IOOptions): Unit {
        let previous = synchronized(gate) {
            if (let Http1ContinueState.Sent <- continueState) { return }
            let (pendingHead, _) = current.getOrThrow()
            if (admissionState() == HttpServerGenerationState.Revoked) { throw IOException(IOErrorKind.Closed, 0) }
            if (closed || !refEq(head, pendingHead)) {
                throw IllegalStateException("The request cannot send 100 Continue")
            }
            let available = match (writer) {
                case Http1ResponseWriter.Idle => true
                case Http1ResponseWriter.PreparingFinal(owner) => owner.id == Thread.currentThread.id
                case _ => false
            }
            if (!available) { throw IllegalStateException("Another HTTP/1 response owns the writer") }
            let claimed = writer
            writer = Http1ResponseWriter.Reserved
            claimed
        }
        try {
            checkEntry(options, channel.clock)
            try {
                channel.writeAdmittedHead("HTTP/1.1 100 Continue\r\n\r\n", options)
                synchronized(gate) { continueState = Http1ContinueState.Sent }
            } catch (error: IOException) {
                channel.markFailed()
                throw httpPayloadFailure(error, 0)
            } catch (error: Exception) { channel.markFailed(); throw error }
              catch (error: Error) { channel.markFailed(); throw error }
        }
        finally { synchronized(gate) { writer = previous } }
    }

    private func retireFailedContinue(): Unit {
        if (!channel.isFailed) { return }
        failResponse(IOOptions(), true)
    }

    /**
     * 发送最终响应并结束当前请求；未读完正文时放弃复用。
     * @param response 本次最终响应，升级和成功 CONNECT 使用专用入口。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @return 响应结束后的连接复用决定。
     * @throws IllegalStateException 当前状态不允许该操作。
     * @throws HttpAssemblyException 消息或路由不满足装配条件。
     * @throws IllegalArgumentException 期限与时钟域不符。
     * @throws IOException 操作被停止、超时或传输失败。
     */
    public func sendResponse(response: Http1ServerResponse,
        options!: IOOptions = IOOptions()): Http1Release {
        withPending(options, { head, body, child => sendFinal(response, head, body, child) })
    }

    /*
     * One exchange that prepares a resource before answering: `prepare` runs
     * under the same exchange lease as the final write, so a file service can
     * acquire, stream and retire a reader without a second reservation window
     * or a response value escaping the handler.
     *
     * The pending request is reserved by identity before any preparation
     * effect, and the writer is left in `PreparingFinal(owner)` while
     * preparation runs: an upload reads its request body there, which needs
     * the same-thread `100 Continue` the final body opener is allowed to send.
     * `retire` runs before that lease leaves. A primary failure is
     * authoritative; a cleanup failure is reported only when nothing else
     * failed.
     *
     * Internal because only a server-side handler that took ownership of a
     * resource it cannot return through the public response type needs it.
     */
    func sendPrepared<T>(expected: Http1RequestHead,
        prepare: (IOOptions) -> T,
        respond: (T) -> Http1ServerResponse,
        retire: (T) -> Unit,
        options!: IOOptions): Http1Release {
        let pending = synchronized(gate) {
            requireAttached()
            if (admissionState() == HttpServerGenerationState.Revoked) { throw IOException(IOErrorKind.Closed, 0) }
            if (closed || channel.isFailed) {
                throw HttpAssemblyException(HttpAssemblyErrorCode.MessageFailed,
                    "HTTP/1 server connection is closed or failed")
            }
            if (current.isNone() || answering) {
                throw IllegalStateException("HTTP/1 response requires an unanswered request")
            }
            let (head, body) = current.getOrThrow()
            if (!refEq(head, expected)) {
                throw IllegalStateException("HTTP/1 response does not match the pending request")
            }
            exchangeLease.enter()
            writer = Http1ResponseWriter.PreparingFinal(Thread.currentThread)
            (head, body)
        }
        try {
            return exchangeLease.withOptions(options, { child =>
                var prepared: Option<T> = None<T>
                var failure: ?Exception = None<Exception>
                var failureError: ?Error = None<Error>
                var outcome = Http1Release.Discarded
                try {
                    let value = prepare(child)
                    prepared = Some(value)
                    outcome = sendFinal(respond(value), pending[0], pending[1], child)
                } catch (error: Exception) {
                    failure = Some(error)
                } catch (error: Error) {
                    failureError = Some(error)
                }
                var cleanup: ?Exception = None<Exception>
                var cleanupError: ?Error = None<Error>
                if (let Some(value) <- prepared) {
                    try {
                        retire(value)
                    } catch (error: Exception) {
                        cleanup = Some(error)
                    } catch (error: Error) {
                        cleanupError = Some(error)
                    }
                }
                if (let Some(error) <- failureError) { throw error }
                if (let Some(error) <- failure) { throw error }
                if (let Some(error) <- cleanupError) { throw error }
                if (let Some(error) <- cleanup) { throw error }
                outcome
            })
        } finally {
            synchronized(gate) {
                writer = Http1ResponseWriter.Idle
                exchangeLease.leave()
            }
        }
    }

    /*
     * One upgrade/handshake transaction: the pending request is claimed by
     * identity, `decide` runs after that claim and before a single response
     * byte, and the caller cannot observe or name `current` on its own. A
     * switch writes its fields and detaches; a refusal is an ordinary final
     * response, so a rejected handshake leaves the connection in HTTP.
     *
     * Nothing in `decide` may run for a foreign or stale head: a digest,
     * entropy draw or session plan performed for a request this connection
     * does not hold would be an observable side effect aimed at nothing.
     *
     * Internal because the fields of a `101` are the handshake grammar: only
     * the in-package protocol owners may write them.
     */
    func negotiateUpgrade(expected: Http1RequestHead,
        decide: () -> Http1HandshakeDecision,
        options!: IOOptions): Http1HandshakeResult {
        let pending = synchronized(gate) {
            requireAttached()
            if (admissionState() == HttpServerGenerationState.Revoked) { throw IOException(IOErrorKind.Closed, 0) }
            if (closed || channel.isFailed) {
                throw HttpAssemblyException(HttpAssemblyErrorCode.MessageFailed,
                    "HTTP/1 server connection is closed or failed")
            }
            if (current.isNone() || answering) {
                throw IllegalStateException("HTTP/1 response requires an unanswered request")
            }
            let (head, body) = current.getOrThrow()
            if (!refEq(head, expected)) {
                throw IllegalStateException("HTTP/1 response does not match the pending request")
            }
            exchangeLease.enter()
            writer = Http1ResponseWriter.PreparingFinal(Thread.currentThread)
            (head, body)
        }
        try {
            let decision = exchangeLease.withOptions(options, { child =>
                /*
                 * Everything that can fail locally happens here, before the
                 * head is written: a refused offer stays answerable, and a
                 * failed switch never leaves a half-answer behind. This is
                 * also the first point at which the claim is proven, so the
                 * caller's decision may only be taken here.
                 */
                let decision = decideUnderClaim(child, channel.clock,
                    if (isOwned(ownership)) { Some(duplex.resource.clock) } else { None<Clock> },
                    decide)
                match (decision) {
                    case Http1HandshakeDecision.Refuse(status, reason, headers, protocol) =>
                        if (let Some(name) <- protocol) {
                            sendHandshakeRefusal(status, reason, headers, name,
                                pending[0], pending[1], child)
                        } else {
                            let _ = sendFinal(Http1ServerResponse(status, reason: reason,
                                headers: headers), pending[0], pending[1], child)
                        }
                        HandshakeOutcome.Refused
                    case Http1HandshakeDecision.Switch(protocol, fields) =>
                        if (protocol.isEmpty() || !isUpgradeProtocol(protocol)) {
                            throw HttpAssemblyException(HttpAssemblyErrorCode.UnsupportedUpgrade,
                                "A protocol switch must name the selected protocol token")
                        }
                        if (pending[0].method.value == "CONNECT" ||
                            !pending[0].headers.hasListToken("connection", "upgrade") ||
                            !pending[1].isComplete || !pending[1].isReusable) {
                            throw HttpAssemblyException(HttpAssemblyErrorCode.UnsupportedUpgrade,
                                "A bodyless upgrade request is required")
                        }
                        let upgraded = detachAfterSuccess("101 Switching Protocols",
                            "Upgrade: ${protocol}\r\nConnection: Upgrade\r\n${fields}",
                            pending[1], child)
                        HandshakeOutcome.Switched(upgraded)
                }
            })
            match (decision) {
                case HandshakeOutcome.Refused => Http1HandshakeResult.Refused
                case HandshakeOutcome.Switched(upgraded) => Http1HandshakeResult.Switched(upgraded)
            }
        } finally {
            synchronized(gate) {
                writer = Http1ResponseWriter.Idle
                exchangeLease.leave()
            }
        }
    }

    /*
     * Runs the caller's decision with the request already claimed. The clocks
     * are checked before the decision so a stopped or expired call performs no
     * crypto and no state change.
     */
    private func decideUnderClaim(options: IOOptions, clock: Clock,
        resourceClock: ?Clock, decide: () -> Http1HandshakeDecision): Http1HandshakeDecision {
        checkEntry(options, clock)
        if (let Some(domain) <- resourceClock) { checkDomain(options, domain) }
        decide()
    }

    /*
     * A `426` refusal is the one non-`101` answer that must advertise the
     * switch it wants: RFC 9110 §15.5.22 requires `Upgrade` (and, when a
     * `Connection` field is present, the `upgrade` option). The ordinary final
     * response path reserves `Upgrade`, so the handshake writes this head
     * itself while keeping the same reuse accounting as a final response.
     */
    private func sendHandshakeRefusal(status: UInt16, reason: String, headers: HttpHeaders,
        protocol: ?String, requestHead: Http1RequestHead, requestBody: Http1BodyReader,
        options: IOOptions): Unit {
        checkEntry(options, channel.clock)
        if (isOwned(ownership)) { checkDomain(options, duplex.resource.clock) }
        validateStatusAndReason(status, reason)
        if (status < 200 || status == 101) {
            throw IllegalArgumentException("A handshake refusal must be a final status other than 101")
        }
        let entries = headers.entries
        validateReservedHeaders(entries, false)
        for (entry in entries) {
            if (asciiCaseEquals(entry.name, "upgrade") || asciiCaseEquals(entry.name, "connection")) {
                throw HttpAssemblyException(HttpAssemblyErrorCode.ReservedHeader,
                    "The handshake writes the ${entry.name} field on a refusal")
            }
        }
        let advertised = protocol.getOrThrow()
        /* The whole head is decided here: a malformed advertisement still
         * leaves the pending request answerable. */
        let callerClose = connectionHasClose(entries)
        let requestUsable = requestBody.isComplete && requestBody.isReusable &&
            !connectionHasClose(requestHead.headers.entries)
        requestBody.endLease()
        if (channel.isFailed) {
            throw HttpAssemblyException(HttpAssemblyErrorCode.MessageFailed,
                "HTTP/1 request body admission failed")
        }
        let canReuse = synchronized(gate) {
            let state = admissionState()
            if (state == HttpServerGenerationState.Revoked) { throw IOException(IOErrorKind.Closed, 0) }
            let allowed = reusable && !requestsSealed && requestUsable && !callerClose && !channel.isFailed &&
                state == HttpServerGenerationState.Accepting
            current = None
            allowed
        }
        let addClose = !canReuse && !callerClose
        /* Ordinary framing is kept (`Content-Length: 0` for an empty answer), so
         * the refusal cannot be read as a message delimited by connection close. */
        let wire = responseWire(status, requestHead.method, None<Http1MessageBody>)
        let fields = handshakeRefusalFields(entries, advertised, addClose)
        /*
         * The same handoff `sendFinal` performs: a reusable answer returns the
         * bytes the parser read past this request to the channel. Without it a
         * pipelined request behind a rejected upgrade would be lost even though
         * the connection was reported reusable.
         */
        let remainder = if (canReuse) { requestBody.messageRemainder } else { ByteView.empty }
        try {
            channel.writeHead(buildResponseHead(status, reason, fields, wire, false), options)
            if (canReuse) { channel.appendPending(remainder) }
        } catch (error: Exception) {
            failResponse(options, true)
            throw error
        } catch (error: Error) {
            failResponse(options, true)
            throw error
        }
        let reusableNow = canReuse && synchronized(gate) {
            !requestsSealed && admissionState() == HttpServerGenerationState.Accepting
        }
        if (!reusableNow && claimTerminal()) { terminate(options, false) }
    }

    /**
     * 发送不含正文和 Connection 字段的非 101 信息响应，不结束请求；已发送的 100 不重复发送。
     * @param response 本次信息响应。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @throws IllegalArgumentException 状态不属于信息响应。
     * @throws HttpAssemblyException 消息或路由不满足装配条件。
     * @throws IllegalStateException 当前状态不允许该操作。
     * @throws IOException 写入或等待失败。
     */
    public func sendInformational(response: Http1ServerResponse, options!: IOOptions = IOOptions()): Unit {
        withPending(options, { _, _, child =>
            checkEntry(child, channel.clock)
            validateStatusAndReason(response.status, response.reason)
            if (response.status == 101) { throw HttpAssemblyException(HttpAssemblyErrorCode.UnsupportedUpgrade, "HTTP/1 protocol upgrade is not supported") }
            if (response.status >= 200) { throw IllegalArgumentException("sendInformational requires a 1xx status") }
            if (response.body.isSome()) { throw HttpAssemblyException(HttpAssemblyErrorCode.BodyNotAllowed, "An informational response has no body") }
            let entries = response.headers.entries
            validateReservedHeaders(entries, false)
            if (response.headers.contains("connection")) { throw HttpAssemblyException(HttpAssemblyErrorCode.ReservedHeader, "An interim response does not decide connection reuse") }
            if (response.status == 100 && synchronized(gate) {
                if (let Http1ContinueState.Sent <- continueState) { true } else { false }
            }) { return }
            let wire = ResponseWire(Http1BodyFraming.Empty, None, false, false)
            let text = buildResponseHead(response.status, response.reason, entries, wire, false)
            try {
                channel.writeHead(text, child)
                if (response.status == 100) {
                    synchronized(gate) {
                        if (let Http1ContinueState.Armed <- continueState) { continueState = Http1ContinueState.Sent }
                    }
                }
            }
            catch (error: Exception) { failResponse(child, true); throw error }
            catch (error: Error) { failResponse(child, true); throw error }
        })
    }

    private func withPending<T>(options: IOOptions, action: (Http1RequestHead, Http1BodyReader, IOOptions) -> T): T {
        let (requestHead, requestBody) = synchronized(gate) {
            requireAttached()
            if (admissionState() == HttpServerGenerationState.Revoked) { throw IOException(IOErrorKind.Closed, 0) }
            if (closed || channel.isFailed) {
                throw HttpAssemblyException(HttpAssemblyErrorCode.MessageFailed, "HTTP/1 server connection is closed or failed")
            }
            if (current.isNone() || answering) {
                throw IllegalStateException("HTTP/1 response requires an unanswered request")
            }
            exchangeLease.enter()
            writer = Http1ResponseWriter.Reserved
            current.getOrThrow()
        }
        try { return exchangeLease.withOptions(options, { child => action(requestHead, requestBody, child) }) }
        finally { synchronized(gate) { writer = Http1ResponseWriter.Idle; exchangeLease.leave() } }
    }

    private func sendFinal(response: Http1ServerResponse, requestHead: Http1RequestHead,
        requestBody: Http1BodyReader, options: IOOptions): Http1Release {
        /*
         * Every refusal that happens before the first response byte leaves the
         * request unanswered but still answerable: the request is only consumed
         * once the head is certain to be written. Otherwise a rejected response
         * would desynchronize the connection against the peer's request order.
         */
        checkEntry(options, channel.clock)
        if (isOwned(ownership)) { checkDomain(options, duplex.resource.clock) }
        validateStatusAndReason(response.status, response.reason)
        if (response.status == 101) { throw HttpAssemblyException(HttpAssemblyErrorCode.UnsupportedUpgrade, "HTTP/1 protocol upgrade is not supported") }
        if (response.status < 200) { throw IllegalArgumentException("sendResponse requires a final HTTP status") }
        let entries = response.headers.entries
        validateReservedHeaders(entries, false)
        let wire = responseWire(response.status, requestHead.method, response.body)
        let payload = if (wire.sendBody && let Some(descriptor) <- response.body) {
            synchronized(gate) { writer = Http1ResponseWriter.PreparingFinal(Thread.currentThread) }
            try { Some(descriptor.open()) }
            finally { synchronized(gate) { writer = Http1ResponseWriter.Reserved } }
        } else { None<DirectReader> }
        if (synchronized(gate) { closed }) { throw HttpAssemblyException(HttpAssemblyErrorCode.MessageFailed, "HTTP/1 server connection closed while opening body") }
        requestBody.endLease()
        if (channel.isFailed) {
            throw HttpAssemblyException(HttpAssemblyErrorCode.MessageFailed, "HTTP/1 request body admission failed")
        }
        let requestEntries = requestHead.headers.entries
        let requestUsable = requestBody.isComplete && requestBody.isReusable &&
            !connectionHasClose(requestEntries)
        let callerClose = connectionHasClose(entries)
        let canReuse = synchronized(gate) {
            let state = admissionState()
            if (state == HttpServerGenerationState.Revoked) { throw IOException(IOErrorKind.Closed, 0) }
            let allowed = reusable && !requestsSealed && requestUsable && !callerClose && !channel.isFailed &&
                state == HttpServerGenerationState.Accepting
            current = None
            allowed
        }
        let addClose = !canReuse && !callerClose
        try {
            channel.writeHead(buildResponseHead(response.status, response.reason, entries, wire, addClose),
                options)
            if (let Some(source) <- payload) { channel.writeBody(source, wire.framing, options) }
            if (canReuse) { channel.appendPending(requestBody.messageRemainder) }
        } catch (error: Exception) {
            failResponse(options, true)
            throw error
        } catch (error: Error) {
            failResponse(options, true)
            throw error
        }
        // A later seal cannot rewrite a head that already earned write
        // authority, but this response must still be the last one.
        let reusableNow = canReuse && synchronized(gate) {
            !requestsSealed && admissionState() == HttpServerGenerationState.Accepting
        }
        if (!reusableNow && claimTerminal()) { terminate(options, false) }
        if (reusableNow) { Http1Release.Reusable } else { Http1Release.Discarded }
    }

    private func failResponse(options: IOOptions, aborting: Bool): Unit {
        /*
         * A failed response finishes the connection: the peer is owed one
         * answer and never got a complete one, so this object refuses further
         * messages and its owner-level close becomes a no-op instead of a
         * second termination of the same duplex.
         */
        if (claimTerminal()) { terminateBestEffort(options, aborting) }
    }

    private func claimTerminal(): Bool {
        while (true) {
            let body = synchronized(gate) {
                if (closed || detached) { return false }
                if (current.isNone()) {
                    closed = true
                    terminalOwner = Some(Thread.currentThread)
                    reusable = false
                    channel.markFailed()
                    return true
                }
                let (_, pendingBody) = current.getOrThrow()
                pendingBody
            }
            body.endLease()
            synchronized(gate) {
                if (let Some(pending) <- current) {
                    let (_, live) = pending
                    if (refEq(live, body)) { current = None }
                }
            }
        }
        throw IllegalStateException("Unreachable HTTP/1 close state")
    }

    private func retireExchange(): Unit {
        let pending = synchronized(gate) { current }
        if (let Some(message) <- pending) {
            let (_, body) = message
            body.endWithExchange(exchangeLease)
        } else { exchangeLease.end() }
    }

    /**
     * 关闭 HTTP 连接，借用传输交还原所有者。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @throws IOException 关闭或等待失败。
     */
    public func close(options!: IOOptions = IOOptions()): Unit {
        rejectTerminalReentry()
        checkDomain(options, channel.clock)
        if (isOwned(ownership)) { checkDomain(options, duplex.resource.clock) }
        retireExchange()
        if (claimTerminal()) { terminate(options, false) } else { awaitTerminal(options) }
    }

    /**
     * 中止 HTTP 处理，已转交传输不再受此连接控制。
     */
    public func abort(): Unit {
        rejectTerminalReentry()
        retireExchange()
        if (claimTerminal()) { terminate(IOOptions(), true) } else { awaitTerminal(IOOptions()) }
    }

    private func rejectTerminalReentry(): Unit {
        synchronized(gate) {
            if (let Some(owner) <- terminalOwner && owner.id == Thread.currentThread.id) {
                throw IllegalStateException("HTTP/1 terminal callback cannot join its own transport")
            }
        }
    }

    private func awaitTerminal(options: IOOptions): Unit {
        if (synchronized(gate) { terminalOwner.isNone() }) { return }
        options.withStopNotifications(channel.clock, { => synchronized(gate) { wakeTerminalWaiters() } }, { =>
            while (true) {
                let epoch = synchronized(gate) {
                    if (terminalOwner.isNone()) { return }
                    terminalEpoch
                }
                options.checkActive(channel.clock)
                synchronized(gate) { if (epoch == terminalEpoch) { gate.wait() } }
            }
        })
    }

    private func wakeTerminalWaiters(): Unit {
        terminalEpoch++
        gate.notifyAll()
    }

    /* ---- protocol takeover ---- */

    /**
     * 读取是否已通过 101 或 CONNECT 永久转交底层传输。
     * @return 是否已通过 101 或 CONNECT 永久转交底层传输。
     */
    public prop isDetached: Bool {
        get() { synchronized(gate) { detached } }
    }

    /* Locked read for terminal paths that run outside the gate. */
    private func hasDetached(): Bool { synchronized(gate) { detached } }

    private func requireAttached(): Unit {
        if (detached) {
            throw IllegalStateException("HTTP/1 connection was detached to another protocol")
        }
    }

    /**
     * 互斥地发送 101 并交接传输；写失败时退役连接，不返回部分交接结果。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @return 预读字节只交付一次的传输，默认无读取空闲限制，可用 readerWithStreamReadIdle 指定。
     * @throws HttpAssemblyException 请求不是可切换协议的请求或正文边界未完成。
     * @throws IllegalStateException 当前状态不允许该操作。
     * @throws IllegalArgumentException 期限与时钟域不符。
     * @throws IOException 操作被停止、超时或传输失败。
     */
    public func completeUpgrade(options!: IOOptions = IOOptions()): HttpUpgradedDuplex {
        withPending(options, { head, body, child =>
            if (!isUpgradeHead(head) || !body.isComplete || !body.isReusable) {
                throw HttpAssemblyException(HttpAssemblyErrorCode.UnsupportedUpgrade,
                    "A bodyless upgrade request is required")
            }
            let protocol = upgradeProtocolOf(head.headers).getOrThrow()
            detachAfterSuccess("101 Switching Protocols", "Upgrade: ${protocol}\r\nConnection: Upgrade\r\n",
                body, child)
        })
    }

    /**
     * 发送 200 Connection Established 并交接隧道；拒绝 CONNECT 应调用 sendResponse。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @return 由隧道调用方负责关闭的传输。
     * @throws HttpAssemblyException 请求不是 CONNECT 或正文未到可复用边界。
     * @throws IllegalStateException 当前状态不允许该操作。
     * @throws IllegalArgumentException 期限与时钟域不符。
     * @throws IOException 操作被停止、超时或传输失败。
     */
    public func completeConnect(options!: IOOptions = IOOptions()): HttpUpgradedDuplex {
        withPending(options, { head, body, child =>
            if (!isConnectHead(head) || !body.isComplete || !body.isReusable) {
                throw HttpAssemblyException(HttpAssemblyErrorCode.TunnelNotSupported,
                    "A bodyless CONNECT request is required")
            }
            detachAfterSuccess("200 Connection Established", "", body, child)
        })
    }

    /*
     * Writes the switch answer and detaches in one step. Any failure before the
     * detach is claimed terminates the connection with the original exception
     * as the authoritative one, and no duplex is returned.
     */
    private func detachAfterSuccess(status: String, fields: String, requestBody: Http1BodyReader,
        options: IOOptions): HttpUpgradedDuplex {
        checkEntry(options, channel.clock)
        if (isOwned(ownership)) { checkDomain(options, duplex.resource.clock) }
        requestBody.endLease()
        // Prepare the new owner including the parser's remainder before any
        // bytes commit. Termination cannot claim the duplex before this
        // exchange lease leaves. A full switch write wins the handoff.
        let upgraded = try {
            let resource = HttpUpgradedDuplex(duplex, requestBody.messageRemainder)
            channel.writeHead("HTTP/1.1 ${status}\r\n${fields}\r\n", options)
            resource
        } catch (error: Exception) {
            failResponse(options, true)
            throw error
        } catch (error: Error) {
            failResponse(options, true)
            throw error
        }
        synchronized(gate) {
            detached = true
            reusable = false
            current = None
        }
        upgraded
    }

    private func terminate(options: IOOptions, aborting: Bool): Unit {
        try {
            if (!isOwned(ownership) || hasDetached()) { return }
            if (aborting) { duplex.resource.abort() }
            else { duplex.resource.close(options: options) }
        } finally {
            synchronized(gate) {
                terminalOwner = None
                wakeTerminalWaiters()
            }
        }
    }

    private func terminateBestEffort(options: IOOptions, aborting: Bool): Unit {
        try {
            terminate(options, aborting)
        } catch (_: Exception) {
            ()
        } catch (_: Error) {
            ()
        }
    }
}

private func validateStatusAndReason(status: UInt16, reason: String): Unit {
    if (status < 100 || status > 999) {
        throw IllegalArgumentException("HTTP/1 response status must contain three digits")
    }
    for (index in 0..reason.size) {
        let value = reason[index]
        if ((value < 0x20 && value != 0x09) || value == 0x7F) {
            throw IllegalArgumentException("HTTP/1 reason phrase contains a control byte")
        }
    }
}

/*
 * The fields a handshake refusal adds to the ordinary final-response head:
 * `Upgrade` names exactly the protocol the server accepts and its single
 * `Connection` field lists the `upgrade` option (RFC 9110 §§7.8, 15.5.22),
 * with `close` when the refused request cannot keep the connection. This
 * builder owns that pair, so a caller field of either name is refused rather
 * than duplicated.
 */
private func handshakeRefusalFields(entries: Array<HttpHeader>, protocol: String,
    addClose: Bool): Array<HttpHeader> {
    if (!isUpgradeProtocol(protocol)) {
        throw IllegalArgumentException("A refusal must advertise a valid Upgrade protocol token")
    }
    var fields = ArrayList<HttpHeader>(entries.size)
    for (entry in entries) {
        if (asciiCaseEquals(entry.name, "upgrade") || asciiCaseEquals(entry.name, "connection")) {
            throw HttpAssemblyException(HttpAssemblyErrorCode.ReservedHeader,
                "The handshake writes the ${entry.name} field on a refusal")
        }
        fields.add(entry)
    }
    fields.add(HttpHeader("Upgrade", protocol))
    fields.add(HttpHeader("Connection", if (addClose) { "upgrade, close" } else { "upgrade" }))
    fields.toArray()
}
