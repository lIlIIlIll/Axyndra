/* The caller-driven Push source follows Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea,
 * src/internal/http2/client_push.cj (Apache-2.0), using Oros's existing stream and stop owners. */
package oros.http

import oros.http.h2.{Http2StreamId, encodeHttp2Ping}
import oros.io.{DirectReader, DirectResource, IOException, IOOptions}
import oros.time.Clock
import std.collection.ArrayList
import std.sync.Monitor

/**
 * 显式启用客户端推送。在同源 GET 校验后由接收任务在协议锁外执行策略。
 */
public struct Http2PushReception {
    /**
     * 记录根据承诺的请求头和操作预算决定是否接收的回调。
     * @return 根据承诺的请求头和操作预算决定是否接收的回调。
     */
    public let allow: (Http2RequestHead, IOOptions) -> Bool
    /**
     * 记录每个父请求允许的待领取推送数。
     * @return 每个父请求允许的待领取推送数。
     */
    public let maxPendingPerRequest: UInt32
    /**
     * 记录等待推送响应头的时长上限。
     * @return 等待推送响应头的时长上限。
     */
    public let responseHeadTimeout: Duration

    /**
     * 配置接收推送时的筛选与等待上限。
     * @param allow 返回真表示接受该推送。
     * @param maxPendingPerRequest 每请求待领取上限，默认 8。
     * @param responseHeadTimeout 响应头等待时长，默认 30 秒。
     * @throws IllegalArgumentException 数量为零或等待时间非正。
     */
    public init(allow: (Http2RequestHead, IOOptions) -> Bool, maxPendingPerRequest!: UInt32 = 8u32,
        responseHeadTimeout!: Duration = 30 * Duration.second) {
        if (maxPendingPerRequest == 0u32 || responseHeadTimeout <= Duration.Zero) {
            throw IllegalArgumentException("HTTP/2 Push requires positive pending and header wait limits")
        }
        this.allow = allow
        this.maxPendingPerRequest = maxPendingPerRequest
        this.responseHeadTimeout = responseHeadTimeout
    }
}

/**
 * 已领取的推送响应，读取仍受原请求绝对期限和取消约束，即使父请求已完成。
 */
public class Http2ReceivedPush <: DirectResource & DirectReader {
    /**
     * 记录推送承诺中的请求头。
     * @return 推送承诺中的请求头。
     */
    public let request: Http2RequestHead
    let stream: Http2Stream
    private let budget: IOOptions

    init(request: Http2RequestHead, stream: Http2Stream, budget: IOOptions) {
        this.request = request
        this.stream = stream
        this.budget = budget
    }

    /**
     * 读取推送响应所在的流标识。
     * @return 推送响应所在的流标识。
     */
    public prop id: Http2StreamId { get() { stream.id } }
    /**
     * 读取推送读取使用的时钟。
     * @return 推送读取使用的时钟。
     */
    public prop clock: Clock { get() { stream.clock } }
    /**
     * 读取已验证的推送尾部字段，无可见尾部时为 None。
     * @return 已验证的推送尾部字段，无可见尾部时为 None。
     */
    public prop trailers: ?Http2HeaderList { get() { stream.trailers } }
    /**
     * 读取领取时已收到的推送响应头。
     * @return 领取时已收到的推送响应头。
     */
    public prop response: Http2ResponseHead { get() { stream.response.getOrThrow() } }
    /**
     * 读取推送正文，不延长父请求的期限。
     * @param destination 接收正文前缀的缓冲区。
     * @param options 本次读取额外施加的停止和期限选项。
     * @return 交付的正文字节数，空目标或正文结束时为零。
     * @throws IllegalArgumentException 期限与时钟域不符。
     * @throws IOException 操作被停止、超时或传输失败。
     */
    public func read(destination: Array<Byte>, options!: IOOptions): Int64 {
        options.withAdditionalBudget(budget, clock, { effective => stream.reader().read(destination, options: effective) })
    }
    /**
     * 关闭此推送并释放关联资源。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @throws IllegalArgumentException 期限与时钟域不符。
     * @throws IOException 操作被停止、超时或传输失败。
     */
    public func close(options!: IOOptions = IOOptions()): Unit { stream.close(options: options) }
    /**
     * 立即中止此推送。
     */
    public func abort(): Unit { stream.abort() }
    /**
     * 查看已领取推送的关闭状态。
     * @return 所持流已关闭时为真。
     */
    public func isClosed(): Bool { stream.isClosed() }
}

/**
 * 由调用方持有的待领取推送邮箱；原响应结束只停止接纳，已入队的仍可领取，关闭仅拒绝未领取项。
 */
public class Http2PushSource <: DirectResource {
    private let connection: Http2Connection
    private let gate: Monitor
    let parentId: Http2StreamId
    let origin: HttpOrigin
    let budget: IOOptions
    private let config: Http2PushReception
    // Owned by the connection gate, including while the consumer waits for HEADERS.
    let pending = ArrayList<Http2ReceivedPush>()
    var active = false
    var closed = false
    var admitted: UInt32 = 0u32

    init(connection: Http2Connection, gate: Monitor, parentId: Http2StreamId, origin: HttpOrigin, budget: IOOptions,
        config: Http2PushReception) {
        this.connection = connection
        this.gate = gate
        this.parentId = parentId
        this.origin = origin
        this.budget = budget
        this.config = config
    }

    /**
     * 读取邮箱等待使用的时钟。
     * @return 邮箱等待使用的时钟。
     */
    public prop clock: Clock { get() { connection.clock } }

    /**
     * 串行等待合格推送；无效或拒绝的推送不影响原响应。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @return 已领取且需要关闭的响应；不再有新推送且待处理项已结清时为 None。
     * @throws IllegalStateException 邮箱已关闭或存在另一接收者。
     * @throws IllegalArgumentException 期限与时钟域不符。
     * @throws IOException 操作被停止、超时或传输失败。
     */
    public func receive(options!: IOOptions = IOOptions()): ?Http2ReceivedPush {
        synchronized(gate) {
            options.checkActive(clock)
            if (closed || active) { throw IllegalStateException("HTTP/2 Push source unavailable") }
            active = true
        }
        try {
            while (let Some(selected) <- waitForOffer(options)) {
                let accepted = try {
                    options.withAdditionalBudget(budget, clock, { effective =>
                        effective.checkActive(clock)
                        config.allow(selected.request, effective)
                    })
                }
                    catch (failure: Exception) { discardPreservingFailure(selected); throw failure }
                    catch (failure: Error) { discardPreservingFailure(selected); throw failure }
                if (!accepted) { discard(selected, options); continue }
                if (awaitPushHead(selected, options) && claim(selected, options)) {
                    return Some(selected)
                }
            }
            None<Http2ReceivedPush>
        } finally { synchronized(gate) { active = false } }
    }

    private func awaitPushHead(selected: Http2ReceivedPush, options: IOOptions): Bool {
        try {
            let headers = options.withTimeout(config.responseHeadTimeout, clock)
            headers.withAdditionalBudget(budget, clock, { effective =>
                let _ = selected.stream.awaitResponse(options: effective)
            })
            true
        } catch (failure: IOException) {
            if (synchronized(gate) { !closed && !pending.any({ offer => refEq(selected, offer) }) }) { return false }
            discardPreservingFailure(selected)
            throw failure
        }
    }

    private func discardPreservingFailure(selected: Http2ReceivedPush): Unit {
        try { discard(selected, IOOptions()) }
        catch (_: Exception) {} catch (_: Error) {}
    }

    /**
     * 停止接纳并拒绝仍未领取的推送，已领取响应不受影响。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @throws IOException 拒绝或收尾失败。
     */
    public func close(options!: IOOptions = IOOptions()): Unit {
        options.checkClock(clock)
        let retiring = synchronized(gate) {
            if (closed) { return }
            let entries = pending.toArray()
            closed = true
            pending.clear()
            gate.notifyAll()
            entries
        }
        var first: ?() -> Nothing = None
        for (offer in retiring) {
            let fault = captureHttpRetirementFailure({ => offer.close(options: options) })
            if (first.isNone()) { first = fault }
        }
        if (let Some(raise) <- first) { raise() }
    }
    /**
     * 中止邮箱中尚未领取的推送。
     */
    public func abort(): Unit { close() }
    /**
     * 检查邮箱状态。
     * @return 邮箱已关闭时为真。
     */
    public func isClosed(): Bool { synchronized(gate) { closed } }

    private func waitForOffer(options: IOOptions): ?Http2ReceivedPush {
        options.withAdditionalBudget(budget, clock, { effective =>
            effective.withStopNotifications(clock, { => synchronized(gate) { gate.notifyAll() } }, { =>
                synchronized(gate) {
                    while (true) {
                        effective.checkActive(clock)
                        if (closed) { throw IllegalStateException("HTTP/2 Push source is closed") }
                        if (!pending.isEmpty()) { return Some(pending[0]) }
                        if (connection.incomingPushesEnded(parentId)) { return None<Http2ReceivedPush> }
                        gate.wait()
                    }
                    None<Http2ReceivedPush>
                }
            })
        })
    }

    private func claim(selected: Http2ReceivedPush, options: IOOptions): Bool {
        try {
            synchronized(gate) {
                options.checkActive(clock)
                budget.checkActive(clock)
                if (closed) { throw IllegalStateException("HTTP/2 Push source closed before transfer") }
                forget(selected)
            }
        } catch (failure: Exception) { discardPreservingFailure(selected); throw failure }
          catch (failure: Error) { discardPreservingFailure(selected); throw failure }
    }

    private func discard(selected: Http2ReceivedPush, options: IOOptions): Unit {
        if (synchronized(gate) { forget(selected) }) { selected.close(options: options) }
    }

    func hasCapacity(perRequest: UInt32): Bool {
        !closed && admitted < perRequest && pending.size < Int64(config.maxPendingPerRequest)
    }

    func forget(selected: Http2ReceivedPush): Bool {
        for (index in 0..pending.size) {
            if (refEq(pending[index], selected)) { let _ = pending.remove(at: index); return true }
        }
        false
    }
}

// The connection gate owns admissions. Detached or claimed bodies still own
// their slots: flushing a wire END is not permission to discard their bytes.
class Http2PeerPushes {
    let config: Http2PushReception
    private let pushes = ArrayList<(Http2PushSource, Http2ReceivedPush)>()
    let retiredParents = Http2PushParentFence()

    init(config: Http2PushReception) { this.config = config }

    func hasCapacity(maximum: UInt32): Bool {
        var index = pushes.size
        while (index > 0) {
            index--
            let (_, selected) = pushes[index]
            if (selected.isClosed()) { let _ = pushes.remove(at: index) }
        }
        pushes.size < Int64(maximum)
    }

    func stage(source: Http2PushSource, selected: Http2ReceivedPush): Unit {
        pushes.add((source, selected))
        try { source.pending.add(selected) }
        catch (failure: Error) { let _ = pushes.remove(at: pushes.size - 1); throw failure }
        source.admitted++
    }

    func reset(id: Http2StreamId): Unit {
        for (index in 0..pushes.size) {
            let (source, selected) = pushes[index]
            if (selected.id.value != id.value) { continue }
            if (source.forget(selected)) { let _ = pushes.remove(at: index) }
            return
        }
    }

    func hasOutstanding(): Bool {
        for ((_, selected) in pushes) {
            if (!selected.isClosed()) { return true }
        }
        false
    }
}

func http2ParentPushOrigin(request: Http2OutgoingRequest): ?HttpOrigin {
    var scheme = ""
    var authority = ""
    for (item in request.fields) {
        if (item.field.name == ":scheme") { scheme = item.field.value }
        else if (item.field.name == ":authority") { authority = item.field.value }
    }
    if (authority.isEmpty()) { return None<HttpOrigin> }
    try { Some(HttpOrigin.parse("${scheme}://${authority}/")) }
    catch (_: IllegalArgumentException) { None<HttpOrigin> }
}

func isAllowedPushOrigin(parent: HttpOrigin, request: Http2RequestHead): Bool {
    if (request.method != "GET") { return false }
    try { HttpOrigin.parse("${request.scheme}://${request.authority}${request.path}").sameOrigin(parent) }
    catch (_: IllegalArgumentException) { false }
}

// A matching PING ACK fences previous resets without keeping unbounded
// history or treating skipped local IDs as streams that were on the wire.
class Http2PushParentFence {
    private var pending = ArrayList<UInt32>()
    private var awaiting = ArrayList<UInt32>()
    private var fence: ?(Array<Byte>, Http2WriteTicket) = None
    private var generation: UInt64 = 0u64

    func contains(id: UInt32): Bool { pending.contains(id) || awaiting.contains(id) }
    func count(): Int64 { pending.size + awaiting.size }

    func retire(id: Http2StreamId, writer: Http2WriteScheduler): Unit {
        pending.add(id.value)
        flush(writer)
    }

    func acknowledge(bytes: Array<Byte>, writer: Http2WriteScheduler): Bool {
        if (let Some((expected, ticket)) <- fence && bytes == expected) {
            match (ticket.state) {
                case Http2WriteState.Writing | Http2WriteState.Written =>
                    awaiting.clear()
                    fence = None
                    flush(writer)
                    return true
                case _ => ()
            }
        }
        false
    }

    private func flush(writer: Http2WriteScheduler): Unit {
        if (pending.isEmpty() || fence.isSome()) { return }
        generation++
        let token = generation | 0x8000000000000000u64
        let bytes = Array<Byte>(8, { index => UInt8((token >> (56 - 8 * index)) & 0xffu64) })
        let write = writer.enqueuePushFence(encodeHttp2Ping(bytes))
        fence = Some((bytes, write))
        let spare = awaiting
        awaiting = pending
        pending = spare
    }
}
