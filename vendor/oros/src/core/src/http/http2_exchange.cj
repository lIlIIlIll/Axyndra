/*
 * Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea,
 * src/internal/http2/duplex_stream.cj plus the stream-ownership halves of
 * src/internal/http2/client_connection.cj and server_connection.cj, under
 * Apache-2.0. Modified for Oros: final package `oros.http`; the duplex
 * transport SPI disappears and a stream exposes the same public capability
 * shapes HTTP/1.1 already uses (`DirectReader`, `DirectWriter`,
 * `DirectResource`), so a caller can treat both protocol versions alike
 * without a second transport abstraction.
 *
 * One stream owns:
 *   - an inbound byte queue fed by the connection reader (DATA sections only,
 *     padding and framing already removed);
 *   - a write path that reserves flow credit, then enqueues a DATA frame with
 *     that permit, so credit is consumed by the writer and never by the caller;
 *   - a terminal state reached by local END_STREAM, peer END_STREAM, RST_STREAM
 *     or connection termination, exactly once.
 */
package oros.http

import std.sync.Monitor
import std.collection.ArrayList
import oros.bytes.ByteView
import oros.concurrent.CancellationToken
import oros.http.h2.{
    Http2BodyCredit,
    Http2DataClaim,
    Http2ErrorCode,
    Http2ErrorScope,
    Http2Frame,
    Http2FlowController,
    Http2GoAway,
    Http2GoAwayRequestDisposition,
    Http2GoAwayRetryEvidence,
    Http2StreamId,
    Http2StreamRegistry,
    Http2StreamState,
    Http2StreamStateMachine
}
import oros.io.{DirectReader, DirectResource, DirectWriter, IOErrorKind, IOException, IOOptions}
import oros.time.{Clock, MonotonicInstant}

enum Http2ReceivedDisposition { | Retained | Discarded | Refused }

enum Http2FinalHead {
    Received(Http2ResponseHead) | Ended(IOException) | Excluded(IOException)
}

// A single stream may not indefinitely defer its final head with 1xx responses.
private const MaxInformationalResponses: Int64 = 16

/**
 * 单条 HTTP/2 逻辑流。读取端等候连接队列，写入端预留信用并交给连接写入器，两者都不直接操作传输或另开连接。
 */
public class Http2Stream <: DirectResource {
    /**
     * 记录本连接内的流标识。
     * @return 本连接内的流标识。
     */
    public let id: Http2StreamId
    let flow: Http2FlowController
    let writer: Http2WriteScheduler
    private let machine: Http2StreamStateMachine
    private let connection: ?Http2Connection
    prop observationId: ?Int64 { get() { connection.flatMap { parent => parent.observationId } } }
    private var bodyCredit: ?Http2BodyCredit = None
    let limits: Http2ConnectionLimits
    let clockSource: Clock
    // Set by connection admission before publishing the stream to any writer.
    var outboundOwner: ?Http2OutboundOwner = None
    let gate = Monitor()
    let inbound = Http2ReceivedBody()
    var peerEnded = false
    var localEnded = false
    var localEndTicket: ?Http2WriteTicket = None
    var ending: ?Http2StreamEnding = None<Http2StreamEnding>
    var readActive = false
    var writeActive = false
    var closed = false
    // Only the owning connection's gate publishes and claims a validated request.
    var awaitingAccept = false
    private var method = ""
    private var viewOwner = Http2ViewOwner.OpenStream
    private var receiveRemaining: ?Int64 = None
    private var canReceiveData = false
    private var responseHeadWritten: ?Http2WriteTicket = None
    var initialHeadWrites: Array<Http2WriteTicket> = []
    var initialWriteCutoff: ?MonotonicInstant = None
    private var sendRemaining: ?Int64 = None
    private var orderlyPeerReset: ?Http2PeerUploadClosed = None
    var sentFinalStatus: ?Int64 = None
    var pushInbox: ?Http2PushSource = None
    // The connection gate owns the parent's cumulative push count.
    var promisedChildren: UInt32 = 0u32
    var promiseWritten: ?Http2WriteTicket = None
    var lastChildPromise: ?Http2WriteTicket = None
    var lastPushHeadWritten: ?Http2WriteTicket = None
    private var trailingFields: ?Http2HeaderList = None
    /**
     * 读取已通过结束校验的尾部字段，尚不可见时为 None。
     * @return 已通过结束校验的尾部字段，尚不可见时为 None。
     */
    public prop trailers: ?Http2HeaderList { get() { synchronized(gate) { trailingFields } } }

    internal func acceptTrailers(fields: Http2HeaderList): Unit {
        synchronized(gate) {
            if (isTunnelLocked()) { invalidPeerBody("HEADERS are not tunnel bytes") }
            validatePeerEndLocked()
            if (peerEnded) { invalidPeerBody("trailing HEADERS after END_STREAM") }
            trailingFields = Some(fields)
            peerEnded = true
            gate.notifyAll()
        }
    }
    private var responseHead: ?Http2ResponseHead = None<Http2ResponseHead>
    private var requestHead: ?Http2RequestHead = None<Http2RequestHead>
    private var informationalCount: Int64 = 0
    private var retainedInterim: ?ArrayList<Http2ResponseHead> = None

    // Once a final head arrives, subsequent HEADERS can only be trailers.
    // No writer mutates the interim list after this publication point.
    prop receivedMetadata: ?HttpResponseMetadata {
        get() {
            let (head, prior, tail, tunnel) = synchronized(gate) {
                if (generationIsRevokedLocked()) { return None<HttpResponseMetadata> }
                match (responseHead) {
                    case Some(value) => (value, retainedInterim, trailingFields, isSuccessfulConnect(method, value.status))
                    case None => return None<HttpResponseMetadata>
                }
            }
            Some(HttpResponseMetadata(head, prior, tail, tunnel, limits.responsePolicy.retainInformational))
        }
    }
    private var receiver: ?Http2StreamReceiver = None<Http2StreamReceiver>
    private var peerGoAway: ?Http2GoAway = None
    private var excludedByGoAway = false
    private var onViewRetired: ?(IOOptions) -> Unit = None
    private var duringViewRetirement: ?(() -> Unit) -> Unit = None
    // Reads and writes consult the pool's original configuration authority
    // before observable progress. The local bit owns the one-time discard of
    // detached credit. The combined fence is immutable once installed, so a
    // body that outlives its wire entry still reads the same authority.
    private var configurationFence: ?HttpConfigurationFence = None
    // Sticky at the terminal fence drop. Releasing the fence object must not
    // resurrect a revoked head through the public snapshot, so the last
    // observed denial is latched and outlives the fence itself.
    private var configurationRevoked = false
    private var generationDiscarded = false
    // D-037: set once by the pool on the view the caller receives. The quota
    // returns at this view's own terminal, after the body outcome is known.
    private var requestLease: ?HttpRequestLease = None
    // The stream owns its optional group permit from local reservation through
    // the consumer view's terminal close, independently of wire END_STREAM.
    private var streamResourceCharge: ?HttpResourceCharge = None

    @When[test]
    internal func streamRegistryCountForTest(): Int64 { connection.getOrThrow().streamRegistryCountForTest() }

    /**
     * 读取本流操作使用的连接时钟。
     * @return 本流操作使用的连接时钟。
     */
    public prop clock: Clock { get() { clockSource } }
    /**
     * 读取记录的流结束原因，尚无时为 None。
     * @return 记录的流结束原因，尚无时为 None。
     */
    public prop endpoint: ?Http2StreamEnding { get() { synchronized(gate) { ending } } }

    /**
     * 检查对端 GOAWAY 的末流编号对本请求的含义，已收到响应优先于矛盾的边界。
     * @return 无 GOAWAY 证据时为 None，证据本身不授权重试。
     */
    public prop goAwayEvidence: ?Http2GoAwayRetryEvidence {
        get() {
            synchronized(gate) {
                if (let Some(observed) <- peerGoAway) {
                    let excluded = id.value > observed.lastStreamId.value && responseHead.isNone() && informationalCount == 0
                    return Some(Http2GoAwayRetryEvidence(id, observed.lastStreamId, observed.errorCode,
                        if (excluded) { Http2GoAwayRequestDisposition.DefinitelyNotProcessed }
                        else { Http2GoAwayRequestDisposition.MayHaveBeenProcessed }))
                }
                None<Http2GoAwayRetryEvidence>
            }
        }
    }

    internal func observePeerGoAway(value: Http2GoAway): Unit {
        synchronized(gate) { peerGoAway = Some(value) }
    }
    /**
     * 读取对端是否已经结束发送。
     * @return 对端是否已经结束发送。
     */
    public prop isPeerEnded: Bool { get() { synchronized(gate) { peerEnded } } }
    /**
     * 读取本端是否已完成发送方向。
     * @return 本端是否已完成发送方向。
     */
    public prop isLocallyEnded: Bool {
        get() { synchronized(gate) { locallyEndedLocked() } }
    }

    private func locallyEndedLocked(): Bool {
        if (let Some(ticket) <- localEndTicket) {
            return match (ticket.state) { case Http2WriteState.Written => true; case _ => false }
        }
        localEnded
    }
    /**
     * 读取已解析的最终响应头，未到达或客户端代际被撤销时为 None；该快照不代替交付操作。
     * @return 已解析的最终响应头，未到达或客户端代际被撤销时为 None；该快照不代替交付操作。
     */
    public prop response: ?Http2ResponseHead {
        get() {
            synchronized(gate) {
                if (generationIsRevokedLocked()) { return None<Http2ResponseHead> }
                responseHead
            }
        }
    }

    /* Non-blocking observation for connection intake and push mailboxes, not delivery. */
    internal func retainedResponse(): ?Http2ResponseHead { synchronized(gate) { responseHead } }

    /**
     * 读取已解析的请求头，尚未收到时为 None。
     * @return 已解析的请求头，尚未收到时为 None。
     */
    public prop request: ?Http2RequestHead { get() { synchronized(gate) { requestHead } } }

    /**
     * 读取流中保留供读取的字节数。
     * @return 流中保留供读取的字节数。
     */
    public prop bufferedBytes: Int64 {
        get() { synchronized(gate) { inbound.length } }
    }

    internal init(
        id: Http2StreamId,
        flow: Http2FlowController,
        writer: Http2WriteScheduler,
        machine: Http2StreamStateMachine,
        limits: Http2ConnectionLimits,
        clock: Clock, connection!: ?Http2Connection = None
    ) {
        this.id = id
        this.flow = flow
        this.writer = writer
        this.machine = machine
        this.limits = limits
        clockSource = clock
        this.connection = connection
    }

    /**
     * 取得本流读取方向，不直接读传输。
     * @return 共享同一读取位置的借用读取端。
     */
    public func reader(): DirectReader {
        synchronized(gate) {
            match (receiver) {
                case Some(value) => value
                case None =>
                    let created = Http2StreamReceiver(this)
                    receiver = Some(created)
                    created
            }
        }
    }

    /**
     * 取得本流写入方向，不得同时发起两次写入。
     * @return 通过连接写入器发送的借用写入端。
     */
    public func output(): DirectWriter { Http2StreamWriter(this) }

    /**
     * 将本流作为可关闭资源使用。
     * @return 同一流的终止能力，不转交连接。
     */
    public func resource(): DirectResource { this }

    // ---- inbound (connection reader only) --------------------------------

    /** Validates DATA, retaining the payload only while its view owns delivery. */
    internal func acceptData(payload: ?ByteView, count: Int64, end: Bool, claim: ?Http2DataClaim):
        Http2ReceivedDisposition {
        synchronized(gate) {
            if (peerEnded) { throw IOException(IOErrorKind.Closed, "HTTP/2 DATA arrived after the stream ended") }
            validateReceivedDataLocked(count, end)
            let retain = !closed && !generationIsRevokedLocked()
            if (retain) {
                let bytes = match (payload) {
                    case Some(data) => data
                    case None => return Http2ReceivedDisposition.Refused
                }
                if (UInt64(count) > limits.maxRetainedDataBytes - UInt64(inbound.length)) {
                    throw IOException(IOErrorKind.LimitExceeded, "HTTP/2 stream buffered bytes exceed the limit")
                }
                inbound.append(bytes, claim)
            }
            if (let Some(left) <- receiveRemaining) { receiveRemaining = Some(left - count) }
            if (end) { peerEnded = true }
            gate.notifyAll()
            if (retain) { Http2ReceivedDisposition.Retained } else { Http2ReceivedDisposition.Discarded }
        }
    }

    private func validateReceivedDataLocked(count: Int64, end: Bool): Unit {
        if (!canReceiveData) { invalidPeerBody("DATA before a valid head or on a bodyless message") }
        if (let Some(left) <- receiveRemaining && (count > left || (end && count != left))) {
            invalidPeerBody("DATA does not match Content-Length")
        }
    }

    internal func canRetainReceivedData(): Bool {
        synchronized(gate) { !closed && !peerEnded && !generationIsRevokedLocked() }
    }

    /** Retains one decoded response head; 1xx heads do not replace the final one. */
    internal func acceptResponseHead(head: Http2ResponseHead, end!: Bool = false): Unit {
        synchronized(gate) {
            let status = head.status
            let values = if (!isSuccessfulConnect(method, status) && head.fields.first("content-length").isSome()) {
                head.fields.all("content-length")
            } else { Array<String>() }
            let length = try { http2ResponseRemaining(method, status, end, values, false) }
                catch (failure: IllegalArgumentException) { invalidPeerBody(failure.message) }
            if (head.status >= 100 && head.status <= 199) {
                if (informationalCount == MaxInformationalResponses) {
                    throw Http2HeadException(Http2HeadErrorCode.InvalidStatus, Http2ErrorScope.Stream(id),
                        "too many informational HTTP/2 responses")
                }
                if (limits.responsePolicy.retainInformational) {
                    if (retainedInterim.isNone()) { retainedInterim = Some(ArrayList<Http2ResponseHead>()) }
                    retainedInterim.getOrThrow().add(head)
                }
                informationalCount += 1
                gate.notifyAll()
                return
            }
            limits.responsePolicy.admit(id, length)
            setPeerBodyLocked(true, length, end)
            responseHead = Some(Http2ResponseHead(status, head.fields, informationalCount))
            gate.notifyAll()
        }
    }

    /** Retains the decoded request head on the server side. */
    internal func acceptRequestHead(head: Http2RequestHead, end!: Bool = false): Unit {
        synchronized(gate) {
            method = head.method
            let length = http2ContentLength(head.fields, id)
            if (method == "CONNECT" && length.isSome()) { invalidPeerBody("CONNECT request carries Content-Length") }
            setPeerBodyLocked(true, length, end)
            requestHead = Some(head)
            gate.notifyAll()
        }
    }

    // Called before registration. A pending CONNECT is not a public stream owner.
    internal func setMethod(value: String): Unit {
        method = value
        if (value == "CONNECT") { viewOwner = Http2ViewOwner.PendingConnect }
    }

    internal func isPublished(): Bool {
        synchronized(gate) { if (let Http2ViewOwner.OpenStream <- viewOwner) { true } else { false } }
    }

    func checkProtocolHandoffLocked(): Unit {
        checkViewLocked(false)
        requireGenerationViewLocked()
        if (let Some(reason) <- ending) { throw endingFailure(reason) }
        if (closed || (peerEnded && inbound.isEmpty) || localEnded || localEndTicket.isSome()) {
            throw IOException(IOErrorKind.Closed, "HTTP/2 tunnel was closed during handoff")
        }
        if (readActive || writeActive) { throw IOException(IOErrorKind.Busy, "HTTP/2 tunnel is active during handoff") }
    }

    func checkBodyReplyLocked(): Unit {
        if (method == "CONNECT" || !peerEnded || !inbound.isEmpty) {
            throw IllegalStateException("HTTP/2 streaming response requires a completed non-tunnel request body")
        }
        if (readActive || writeActive) { throw IOException(IOErrorKind.Busy, "HTTP/2 stream is still borrowed") }
    }

    func transferProtocolLocked(): Unit {
        viewOwner = Http2ViewOwner.ProtocolSession
    }

    func checkViewLocked(adopted: Bool): Unit {
        let protocolOwned = if (let Http2ViewOwner.ProtocolSession <- viewOwner) { true } else { false }
        if (protocolOwned != adopted) {
            throw IOException(IOErrorKind.Closed, "HTTP/2 stream ownership transferred")
        }
    }

    func adoptedReader(): DirectReader { Http2StreamReceiver(this, adopted: true) }
    func adoptedWriter(): DirectWriter { Http2StreamWriter(this, adopted: true) }

    func claimProtocol(options: IOOptions): Unit {
        synchronized(gate) {
            options.checkActive(clockSource)
            checkProtocolHandoffLocked()
            transferProtocolLocked()
        }
    }

    func checkAdoptedHandoff(options: IOOptions): Unit {
        synchronized(gate) {
            options.checkActive(clockSource)
            requireGenerationViewLocked()
            if (let Some(reason) <- ending) { throw endingFailure(reason) }
            if (closed || (peerEnded && inbound.isEmpty)) { throw IOException(IOErrorKind.Closed, 0) }
        }
    }

    internal func transferConnect(): Unit {
        synchronized(gate) {
            requireGenerationViewLocked()
            viewOwner = Http2ViewOwner.OpenStream
        }
    }

    internal func methodForHeadLocked(): String { method }

    func stageLocalPush(): Unit {
        viewOwner = Http2ViewOwner.PushSend
        method = "GET"
        peerEnded = true
    }

    func stagePeerPush(): Unit {
        viewOwner = Http2ViewOwner.PushReceive
        method = "GET"
        localEnded = true
    }

    /**
     * 读取接收已验证服务端推送的可选邮箱，须与原正文分开关闭以拒绝未领取项。
     * @return 接收已验证服务端推送的可选邮箱，须与原正文分开关闭以拒绝未领取项。
     */
    public prop pushes: ?Http2PushSource { get() { pushInbox } }

    func isLocalPushLocked(): Bool { if (let Http2ViewOwner.PushSend <- viewOwner) { true } else { false } }

    func isReservedPush(): Bool {
        match (machine.state) {
            case Http2StreamState.ReservedLocal | Http2StreamState.ReservedRemote => true
            case _ => false
        }
    }

    func canReleaseLocalPush(): Bool {
        synchronized(gate) {
            if (writeActive || (!closed && ending.isNone() && !locallyEndedLocked())) { return false }
            pushWriteRetired(promiseWritten) && pushWriteRetired(lastPushHeadWritten) && pushWriteRetired(localEndTicket)
        }
    }

    private func isTunnelLocked(): Bool {
        if (let Some(head) <- responseHead) { return isSuccessfulConnect(method, head.status) }
        if (let Some(status) <- sentFinalStatus) { isSuccessfulConnect(method, status) } else { false }
    }

    private func setPeerBodyLocked(body: Bool, length: ?Int64, end: Bool): Unit {
        canReceiveData = body
        receiveRemaining = if (body) { length } else { None<Int64> }
        if (end) { validatePeerEndLocked(); peerEnded = true }
    }

    private func validatePeerEndLocked(): Unit {
        if (let Some(count) <- receiveRemaining && count != 0) {
            invalidPeerBody("incomplete HTTP/2 Content-Length")
        }
    }

    private func invalidPeerBody(reason: String): Nothing {
        throw Http2HeadException(Http2HeadErrorCode.InvalidValue, Http2ErrorScope.Stream(id), reason)
    }

    // RFC 9113: a NO_ERROR reset after a complete final response may end
    // the request upload, but it does not invalidate the response.
    internal func acceptNoErrorAfterResponse(): Bool {
        synchronized(gate) {
            if (!peerEnded || responseHead.isNone() || isTunnelLocked()) { return false }
            let closure = orderlyPeerReset.getOrDefault({ => Http2PeerUploadClosed() })
            orderlyPeerReset = Some(closure)
            writer.stopUpload(id, closure)
            localEndTicket = None
            localEnded = true
            gate.notifyAll()
            true
        }
    }

    internal func finishRejectedConnect(options: IOOptions): Unit {
        try { endLocalStream(options: options) }
        catch (failure: IOException) {
            options.checkActive(clock)
            if (!synchronized(gate) { orderlyPeerReset.isSome() }) { throw failure }
        }
    }

    internal func publishResponseLocked(status: Int64, length: ?Int64, head: Http2WriteTicket): Unit {
        sentFinalStatus = Some(status)
        sendRemaining = length
        responseHeadWritten = Some(head)
    }

    internal func awaitFinalHead(options: IOOptions): ?Int64 {
        let (head, remaining) = synchronized(gate) {
            if ((requestHead.isNone() && !isLocalPushLocked()) || localEnded) { return None<Int64> }
            let written = responseHeadWritten.getOrThrow(
                { => IllegalStateException("send final HTTP/2 response HEADERS before DATA") })
            (written, sendRemaining)
        }
        if (let Http2WriteState.Written <- head.state) { return remaining }
        awaitQueuedFinalHead(head, options)
        remaining
    }

    private func awaitQueuedFinalHead(head: Http2WriteTicket, options: IOOptions): Unit {
        options.withStopNotifications(clockSource, { => wake() }, { =>
            synchronized(gate) {
                while (true) {
                    options.checkActive(clockSource)
                    if (closed) { throw IOException(IOErrorKind.Closed, 0) }
                    if (let Some(reason) <- ending) { throw endingFailure(reason) }
                    match (head.state) {
                        case Http2WriteState.Written => return
                        case Http2WriteState.Queued | Http2WriteState.Writing => gate.wait()
                        case _ => throw IOException(IOErrorKind.BrokenPipe, "HTTP/2 response HEADERS did not commit")
                    }
                }
            }
        })
    }

    internal func accountSent(bytes: Int64, previous: Int64): Unit {
        if (bytes == 0) { return }
        synchronized(gate) { sendRemaining = Some(previous - bytes) }
    }

    /** Marks the local direction ended after HEADERS carried END_STREAM. */
    internal func markLocalEnd(): Unit {
        synchronized(gate) { localEnded = true }
    }

    internal func acceptReset(code: Http2ErrorCode, fromGoAway!: Bool = false): Unit {
        synchronized(gate) {
            if (ending.isSome()) { return }
            excludedByGoAway = fromGoAway && responseHead.isNone() && informationalCount == 0
            ending = Some(Http2StreamEnding.Reset(code))
            inbound.clear()
            peerEnded = true
            gate.notifyAll()
        }
    }

    func withholdGoAwayReplay(): Unit { synchronized(gate) { excludedByGoAway = false } }
    func permitsGoAwayReplay(): Bool { synchronized(gate) { excludedByGoAway } }

    // Claim the producer only after committed HEADERS and before invoking
    // arbitrary application code. A later exclusion belongs to active upload.
    func exclusionBeforeUpload(): ?IOException {
        synchronized(gate) {
            if (excludedByGoAway && let Some(reason) <- ending) { Some(endingFailure(reason)) }
            else { None<IOException> }
        }
    }

    internal func acceptConnectionClose(code: Http2ErrorCode): Unit {
        synchronized(gate) {
            if (ending.isSome()) { return }
            ending = Some(Http2StreamEnding.ConnectionClosed(code))
            inbound.clear()
            gate.notifyAll()
        }
    }

    /** Fails a blocked reader immediately, e.g. on RST_STREAM. */
    internal func wake(): Unit { synchronized(gate) { gate.notifyAll() } }

    // A streamed response may be blocked on its borrowed body, not on a
    // stream wait. The scoped observer leaves this monitor before notifying it.
    func awaitOutputInterruption(finished: CancellationToken): Bool {
        let wakeup = finished.subscribe({ => wake() })
        try {
            synchronized(gate) {
                while (ending.isNone() && orderlyPeerReset.isNone() && !finished.isCancellationRequested) { gate.wait() }
                !finished.isCancellationRequested
            }
        } finally { wakeup.unsubscribe() }
    }

    func interruptedOutput(transferred: Int64): IOException {
        let failure = synchronized(gate) {
            if (let Some(value) <- ending) { endingFailure(value) } else { outboundClosureLocked() }
        }
        if (transferred == 0) { failure } else { failure.rebasedTransfer(transferred) }
    }

    func confirmInitialHead(options: IOOptions): Unit {
        let batch = initialHeadWrites
        initialHeadWrites = []
        for (ticket in batch) {
            match (ticket.wait(options: options)) {
                case Http2WriteState.Written => ()
                case Http2WriteState.Cancelled => throw IOException(IOErrorKind.Cancelled, 0)
                case _ => ticket.failWithoutData("request HEADERS")
            }
        }
        options.checkActive(clockSource)
    }

    func outboundClosureLocked(): IOException {
        if (let Some(closure) <- orderlyPeerReset) { return closure }
        IOException(IOErrorKind.Closed, "HTTP/2 stream write side already ended")
    }

    func ownsOrderlyUploadClosure(failure: IOException): Bool {
        let closure = synchronized(gate) { orderlyPeerReset }
        if (let Some(original) <- closure) { return containsOrderlyUploadClosure(failure, original) }
        false
    }

    private func containsOrderlyUploadClosure(failure: IOException, original: Http2PeerUploadClosed): Bool {
        if (refEq(failure, original)) { return true }
        for (cause in failure.causes) {
            if (let Some(io) <- (cause as IOException) && containsOrderlyUploadClosure(io, original)) { return true }
        }
        false
    }
    // ---- public terminal -------------------------------------------------

    /**
     * 等待最终响应头，信息响应不会提前结束等待。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @return 本次交换的最终响应头。
     * @throws IOException 流提前终止、被撤销、超时或取消。
     */
    public func awaitResponse(options!: IOOptions = IOOptions()): Http2ResponseHead {
        match (observeFinalHead(options)) {
            case Http2FinalHead.Received(head) => head
            case Http2FinalHead.Ended(error) => throw error
            case Http2FinalHead.Excluded(error) => throw error
        }
    }

    func observeFinalHead(options: IOOptions): Http2FinalHead {
        options.withStopNotifications(clockSource, { => wake() }, { =>
            synchronized(gate) {
                // A retained head is not delivery: the original configuration
                // authority is sampled again here, and revocation breaks the
                // wait instead of leaving a stopped reader parked.
                while (responseHead.isNone() && ending.isNone() && !peerEnded && !generationIsRevokedLocked()) {
                    options.checkActive(clockSource)
                    gate.wait()
                }
                options.checkActive(clockSource)
                requireGenerationViewLocked()
                if (let Some(head) <- responseHead) { Http2FinalHead.Received(head) }
                else {
                    let failure = endingFailure(ending.getOrDefault({ => Http2StreamEnding.PeerEndStream }))
                    if (excludedByGoAway) { Http2FinalHead.Excluded(failure) } else { Http2FinalHead.Ended(failure) }
                }
            }
        })
    }

    /**
     * 等待请求头可用。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @return 本流已解析的请求头。
     * @throws IOException 流提前终止、等待超时或被取消。
     */
    public func awaitRequest(options!: IOOptions = IOOptions()): Http2RequestHead {
        options.withStopNotifications(clockSource, { => wake() }, { =>
            synchronized(gate) {
                while (requestHead.isNone() && ending.isNone() && !peerEnded) {
                    options.checkActive(clockSource)
                    gate.wait()
                }
                options.checkActive(clockSource)
                if (let Some(head) <- requestHead) { head }
                else { throw endingFailure(ending.getOrDefault({ => Http2StreamEnding.PeerEndStream })) }
            }
        })
    }

    // WebSocket has consumed its Close frame. Wait for the transport's own
    // END_STREAM, not another message, and keep reset distinct from EOF.
    func awaitPeerEndWithoutData(options: IOOptions): Bool {
        options.withStopNotifications(clockSource, { => wake() }, { =>
            synchronized(gate) {
                while (true) {
                    options.checkActive(clockSource)
                    if (let Some(reason) <- ending) { throw endingFailure(reason) }
                    if (closed) { throw IOException(IOErrorKind.Closed, 0) }
                    if (!inbound.isEmpty) { return false }
                    if (peerEnded) { return true }
                    gate.wait()
                }
                throw IllegalStateException("unreachable peer END_STREAM wait")
            }
        })
    }

    /**
     * 确认空 END_STREAM 帧已写入；停止等待不会撤销已提交的帧，后续调用等待原票据。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @throws IllegalStateException 正文未达到声明长度。
     * @throws IOException 旧视图已移交协议会话或流已关闭时报 `Closed`，存在活动写入时报 `Busy`，等待停止也会失败。
     */
    public func endLocalStream(options!: IOOptions = IOOptions()): Unit {
        endOutput(options, adopted: false)
    }

    func endOutput(options: IOOptions, adopted!: Bool): Unit {
        options.checkActive(clockSource)
        synchronized(gate) { checkViewLocked(adopted); requireGenerationViewLocked() }
        let _ = awaitFinalHead(options)
        let ticket = synchronized(gate) {
            checkViewLocked(adopted)
            requireGenerationViewLocked()
            if (closed) { throw IOException(IOErrorKind.Closed, "HTTP/2 stream is closed") }
            if (orderlyPeerReset.isSome()) { return }
            if (let Some(reason) <- ending) { throw endingFailure(reason) }
            if (localEnded) { return }
            if (writeActive) { throw IOException(IOErrorKind.Busy, "HTTP/2 stream has an active writer") }
            match (localEndTicket) {
                case Some(pending) => pending
                case None =>
                    if (let Some(remaining) <- sendRemaining && remaining != 0) {
                        throw IllegalStateException("HTTP/2 response ended before the declared length")
                    }
                    let pending = writer.enqueueEndStream(id, options, after: lastChildPromise)
                    localEndTicket = Some(pending)
                    pending
            }
        }
        match (ticket.wait(options: options)) {
            case Http2WriteState.Written =>
                synchronized(gate) { localEnded = true; localEndTicket = None }
                if (let Some(parent) <- connection) { parent.retireIfEnded(this) }
            case Http2WriteState.Cancelled => throw IOException(IOErrorKind.Cancelled, 0)
            case _ => ticket.failWithoutData("END_STREAM")
        }
    }

    // Reader, close and detachment serialize on this stream, not on a sibling.
    // The public holder keeps exactly its own unread receive-window debit.
    internal func detachIfEnded(registry: Http2StreamRegistry): Bool {
        synchronized(gate) {
            if (bodyCredit.isSome() || ending.isSome() || !peerEnded || !locallyEndedLocked()) { return false }
            match (machine.state) {
                case Http2StreamState.Open => registry.localEnd(id); registry.peerEnd(id)
                case Http2StreamState.HalfClosedLocal => registry.peerEnd(id)
                case Http2StreamState.HalfClosedRemote => registry.localEnd(id)
                case _ => throw IllegalStateException("HTTP/2 active stream has inconsistent state")
            }
            let credit = flow.detachBody(id)
            bodyCredit = Some(credit)
            if (inbound.isEmpty) { publishReadCredit(credit.discard()) }
            true
        }
    }

    internal func consumeCredit(count: Int64): Unit {
        let updates = match (bodyCredit) {
            case Some(rest) => rest.consume(count)
            case None => flow.consumeReceived(id, count)
        }
        publishReadCredit(updates)
    }

    private func publishReadCredit(updates: Array<Http2Frame>, outsideGate!: Bool = false): Unit {
        for (frame in updates) {
            // A completed body can still be consumed after transport shutdown.
            try { if (writer.tryEnqueueStreamControl(frame).isNone()) { return } }
            catch (error: Exception) {
                failReadCredit(outsideGate)
                throw error
            } catch (error: Error) {
                failReadCredit(outsideGate)
                throw error
            }
        }
    }

    private func failReadCredit(outsideGate: Bool): Unit {
        if (outsideGate) { synchronized(gate) { discardFailedBodyLocked() } }
        else { discardFailedBodyLocked() }
        let _ = captureHttpRetirementFailure(writer.abort)
    }

    private func discardFailedBodyLocked(): Unit {
        closed = true
        inbound.clear()
        if (let Some(rest) <- bodyCredit) {
            bodyCredit = None
            // The writer is being aborted; settle the debit, but do not
            // publish fresh WINDOW_UPDATE frames on that terminal path.
            let _ = captureHttpRetirementFailure({ => let _ = rest.discard() })
        }
        gate.notifyAll()
    }

    /* Installed by connection admission before the stream is published to the
     * registry or any reader, so no observer can see it without authority. */
    internal func installConfigurationFence(authority: HttpConfigurationFence): Unit {
        synchronized(gate) {
            configurationFence = Some(authority)
            if (authority.revoked()) { configurationRevoked = true }
        }
    }

    /* Registered with the view's combined authority. The pool generation cell
     * is the fence's own pool member, so one read covers pool, DNS and TLS. */
    internal func trackPooledView(authority: HttpConfigurationFence, retire: (() -> Unit) -> Unit,
        onRelease: (IOOptions) -> Unit): Unit {
        synchronized(gate) {
            configurationFence = Some(authority)
            if (authority.revoked()) { configurationRevoked = true }
            duringViewRetirement = Some(retire)
            onViewRetired = Some(onRelease)
        }
    }

    func generationIsRevokedLocked(): Bool {
        if (configurationRevoked) { return true }
        if (let Some(combined) <- configurationFence) {
            if (combined.revoked()) { configurationRevoked = true; return true }
            return false
        }
        if (let Some(parent) <- connection) { return parent.serverGenerationRevoked() }
        false
    }

    func requireGenerationViewLocked(): Unit {
        if (generationIsRevokedLocked()) { throw IOException(IOErrorKind.Closed, 0) }
    }

    // Bound only to the final response before it becomes visible to the caller.
    func bindRequest(lease: HttpRequestLease): Unit { synchronized(gate) { requestLease = Some(lease) } }

    // Called before publication. Activation follows successful HEADERS submission.
    func ownResourceCharge(charge: HttpResourceCharge): Unit {
        synchronized(gate) { streamResourceCharge = Some(charge) }
    }

    /**
     * Security replacement of the owning generation. New reads fail before
     * copying; blocked readers wake; the unread suffix and its detached
     * receive-window debit are discarded exactly once. The stream is not
     * reinserted and no RST is sent for an ended stream.
     */
    internal func revokeGenerationView(): Unit {
        var updates: Array<Http2Frame> = []
        synchronized(gate) {
            if (generationDiscarded || closed) { return }
            generationDiscarded = true
            inbound.clear()
            if (let Some(rest) <- bodyCredit) {
                bodyCredit = None
                updates = rest.discard()
            }
            gate.notifyAll()
        }
        // Credit frames go to the shared scheduler outside this stream's gate,
        // so a concurrent close or the connection writer cannot interlock with
        // the revocation on two monitors.
        if (updates.size != 0) { publishReadCredit(updates, outsideGate: true) }
    }

    /**
     * 结束当前流并归还所持租约，不关闭共享连接。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @throws IllegalStateException 关闭需要等待自身退出。
     * @throws IllegalArgumentException 期限与时钟域不符。
     * @throws IOException 协议会话接管后通过旧视图关闭时报 `Closed`；操作被停止、超时或传输失败也会抛出。
     */
    public func close(options!: IOOptions = IOOptions()): Unit {
        closeView(options, adopted: false)
    }

    func closeView(options: IOOptions, adopted!: Bool): Unit {
        let owner = synchronized(gate) { duringViewRetirement }
        if (let Some(withOwner) <- owner) { withOwner({ => finishView(options, adopted) }) }
        else { finishView(options, adopted) }
    }

    private func finishView(options: IOOptions, adopted: Bool): Unit {
        options.checkClock(clockSource)
        let releaseFault = if (let Some(parent) <- connection) { parent.releaseView(this, adopted: adopted) }
            else { synchronized(gate) { checkViewLocked(adopted) }; None<() -> Nothing> }
        let (released, creditFault, receipt, consumed, streamCharge) = synchronized(gate) {
            let complete = requestLease.isSome() && peerEnded && inbound.isEmpty && ending.isNone() &&
                !generationIsRevokedLocked() && !generationDiscarded
            let credit = captureHttpRetirementFailure(retireLocalViewLocked)
            while (writeActive) { gate.wait() }
            let charge = streamResourceCharge
            streamResourceCharge = None<HttpResourceCharge>
            let completed = onViewRetired
            // Latch the denial before dropping the fence: releasing the object
            // must not make a previously revoked head visible again.
            if (let Some(combined) <- configurationFence) {
                if (combined.revoked()) { configurationRevoked = true }
                configurationFence = None
            }
            onViewRetired = None
            duringViewRetirement = None
            let logical = requestLease
            requestLease = None
            (completed, credit, logical, complete, charge)
        }
        var returned = false
        try {
            if (let Some(onRelease) <- released) { onRelease(options) }
            returned = true
        } finally {
            if (let Some(charge) <- streamCharge) { charge.release() }
            if (let Some(lease) <- receipt) {
                lease.finish(consumed && returned && creditFault.isNone() && releaseFault.isNone())
            }
            if (let Some(raise) <- releaseFault) { raise() }
            if (let Some(raise) <- creditFault) { raise() }
        }
    }

    private func retireLocalViewLocked(): Unit {
        if (closed) { return }
        closed = true
        inbound.clear()
        try {
            if (let Some(rest) <- bodyCredit) { publishReadCredit(rest.discard()) }
            else if (connection.isNone()) {
                let _ = writer.cancelStream(id)
                publishReadCredit(flow.closeStream(id))
            }
        } finally { gate.notifyAll() }
    }

    /**
     * 中止本流并归还租约，不接管共享连接。
     */
    public func abort(): Unit { close() }
    /**
     * 检查本流终止状态。
     * @return 当前流已关闭时为真。
     */
    public func isClosed(): Bool { synchronized(gate) { closed } }


}

private enum Http2ViewOwner { | OpenStream | PendingConnect | ProtocolSession | PushSend | PushReceive }

private func pushWriteRetired(ticket: ?Http2WriteTicket): Bool {
    if (let Some(written) <- ticket) {
        match (written.state) { case Http2WriteState.Queued | Http2WriteState.Writing => false; case _ => true }
    } else { true }
}
