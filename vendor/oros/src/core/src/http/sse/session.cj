/* One-shot request policy adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea,
 * src/sse/session.cj and session_policy.cj (Apache-2.0). Oros owns the HTTP
 * message through the existing single pull/close owner, not a separate transport. */
package oros.http.sse

import oros.http.{Http1ClientRequest, Http1ExchangeRetirementFailure, Http1RequestAttempt, Http1Response, HttpClient,
    HttpBufferBudget, HttpHeaders, HttpMethod, HttpOrigin}
import oros.io.{DirectReader, DirectResource, IOErrorKind, IOException, IOOptions}
import oros.time.Clock

/**
 * 约束整个事件会话的期限与重连，空闲上限仅在实际读取正文时生效。
 */
public struct SseSessionPolicy {
    /**
     * 限定会话总寿命。
     *
     * @return 覆盖重连等待的总时长上限。
     */
    public let maximumDuration: Duration
    /**
     * 限定活动的正文读取等待。
     *
     * @return 可选空闲时长，None 表示不另设限制。
     */
    public let bodyReadIdle: ?Duration
    /**
     * 限制 EventSource 重新提交 GET 的次数。
     *
     * @return 不计首次请求的次数上限，零即禁用。
     */
    public let maximumReconnects: Int64
    /**
     * 指定尚无服务端提示时的重试基准。
     *
     * @return 默认重试间隔。
     */
    public let initialRetryDelay: Duration
    /**
     * 限制重试过快。
     *
     * @return 允许的最短等待时长。
     */
    public let minimumRetryDelay: Duration
    /**
     * 限制重试等待过长。
     *
     * @return 允许的最长等待时长。
     */
    public let maximumRetryDelay: Duration
    /**
     * 限定随机抖动幅度。
     *
     * @return 相对基准时长的千分数。
     */
    public let jitterPermille: Int64
    let buffers: ?HttpBufferBudget

    /**
     * 沿用已有策略并借用共享预算。首次拉取预留解码和读取缓冲，跨重连持有，不预占请求槽位。
     *
     * @param buffers 跨重连借用的共享缓冲预算。
     * @param base 待复制的策略，默认 SseSessionPolicy()。
     */
    public init(buffers: HttpBufferBudget, base!: SseSessionPolicy = SseSessionPolicy()) {
        this.buffers = Some(buffers)
        maximumDuration = base.maximumDuration
        bodyReadIdle = base.bodyReadIdle
        maximumReconnects = base.maximumReconnects
        initialRetryDelay = base.initialRetryDelay
        minimumRetryDelay = base.minimumRetryDelay
        maximumRetryDelay = base.maximumRetryDelay
        jitterPermille = base.jitterPermille
    }

    /**
     * 设置会话期限和有界重试，默认不重连。
     *
     * @param maximumDuration 正时长，默认五分钟，最多一天。
     * @param bodyReadIdle 可选的正文读取空闲上限，须为正，默认不限制。
     * @param maximumReconnects 额外重连次数，0 至 1000，默认零。
     * @param initialRetryDelay 最短和最长间隔之间的初值，默认一秒。
     * @param minimumRetryDelay 最短重试间隔，须为正，默认 50 毫秒。
     * @param maximumRetryDelay 最长重试间隔，最多一小时，默认 30 秒。
     * @param jitterPermille 抖动千分数，0 至 1000，默认 200。
     * @throws IllegalArgumentException 限额或时长不满足上述约束。
     */
    public init(maximumDuration!: Duration = 5 * Duration.minute, bodyReadIdle!: ?Duration = None,
        maximumReconnects!: Int64 = 0, initialRetryDelay!: Duration = Duration.second,
        minimumRetryDelay!: Duration = 50 * Duration.millisecond, maximumRetryDelay!: Duration = 30 * Duration.second,
        jitterPermille!: Int64 = 200) {
        if (maximumDuration <= Duration.Zero || maximumDuration > 24 * Duration.hour) {
            throw IllegalArgumentException("SSE lifetime must be positive and at most 24 hours")
        }
        if (let Some(idle) <- bodyReadIdle && idle <= Duration.Zero) {
            throw IllegalArgumentException("SSE body read idle cap must be positive")
        }
        if (maximumReconnects < 0 || maximumReconnects > 1000 || minimumRetryDelay <= Duration.Zero ||
            maximumRetryDelay < minimumRetryDelay || maximumRetryDelay > Duration.hour ||
            initialRetryDelay < minimumRetryDelay || initialRetryDelay > maximumRetryDelay ||
            jitterPermille < 0 || jitterPermille > 1000) {
            throw IllegalArgumentException("SSE reconnect policy exceeds its bounds")
        }
        this.maximumDuration = maximumDuration
        this.bodyReadIdle = bodyReadIdle
        this.maximumReconnects = maximumReconnects
        this.initialRetryDelay = initialRetryDelay
        this.minimumRetryDelay = minimumRetryDelay
        this.maximumRetryDelay = maximumRetryDelay
        this.jitterPermille = jitterPermille
        buffers = None
    }
}

/**
 * 惰性 HTTP/1 事件会话，仅显式启用的 EventSource 策略可重提 GET。
 */
public class SseSession {
    private let reader: SseEventReader
    private let lifetime: IOOptions

    private init(reader: SseEventReader, lifetime: IOOptions) {
        this.reader = reader
        this.lifetime = lifetime
    }

    /**
     * 首次 receive 才发送一次请求。将 Accept 设为 text/event-stream，保留方法、正文及包括 Last-Event-ID 在内的其余字段。
     *
     * @param client 借用的 HTTP/1 客户端。
     * @param url 请求的目标 URL。
     * @param request 包含方法、首部及正文的 HTTP/1 请求。
     * @param limits 编解码限额，默认使用 SseLimits()。
     * @param policy 会话寿命和读取策略，默认 SseSessionPolicy()。
     * @param readBufferBytes 读取缓冲字节数，范围 1 字节至 1 MiB，默认 16 KiB。
     * @param options 会话的父期限和取消选项，默认 IOOptions()。
     * @return 不自动重连的会话，由调用方关闭。
     * @throws IllegalArgumentException 读取缓冲大小越界。
     */
    public static func oneShot(client: HttpClient, url: String, request: Http1ClientRequest,
        limits!: SseLimits = SseLimits(), policy!: SseSessionPolicy = SseSessionPolicy(),
        readBufferBytes!: Int64 = 16 * 1024, options!: IOOptions = IOOptions()): SseSession {
        let lifetime = options.withTimeout(policy.maximumDuration, client.clock)
        let headers = HttpHeaders.builder(limits: client.limits)
        for (field in request.headers.entries) {
            if (field.name.toAsciiLower() != "accept") { headers.add(field.name, field.value) }
        }
        headers.add("Accept", "text/event-stream")
        let outgoing = Http1ClientRequest(request.method, request.timeouts, continueWait: request.continueWait,
            headers: headers.build(), body: request.body)
        withHttpResponse(client.clock, { child => client.request(url, outgoing, options: child) }, lifetime,
            policy, limits, readBufferBytes)
    }

    /**
     * 惰性发送无正文 GET，接管 Accept 和 Last-Event-ID；只在策略允许时按最近完整块的游标重连，空游标不发头。
     *
     * @param client 借用的 HTTP/1 客户端。
     * @param url 请求的目标 URL。
     * @param headers 附加 HTTP 首部，默认为空。
     * @param limits 编解码限额，默认使用 SseLimits()。
     * @param policy 会话寿命和读取策略，默认 SseSessionPolicy()。
     * @param readBufferBytes 读取缓冲字节数，范围 1 字节至 1 MiB，默认 16 KiB。
     * @param options 会话的父期限和取消选项，默认 IOOptions()。
     * @return 由调用方关闭的 EventSource 会话。
     * @throws IllegalArgumentException 读取缓冲大小越界。
     */
    public static func eventSource(client: HttpClient, url: String, headers!: HttpHeaders = HttpHeaders(),
        limits!: SseLimits = SseLimits(), policy!: SseSessionPolicy = SseSessionPolicy(),
        readBufferBytes!: Int64 = 16 * 1024, options!: IOOptions = IOOptions()): SseSession {
        let origin = HttpOrigin.parse(url)
        let lifetime = options.withTimeout(policy.maximumDuration, client.clock)
        let builder = HttpHeaders.builder(limits: client.limits)
        for (field in headers.entries) {
            let name = field.name.toAsciiLower()
            if (name != "accept" && name != "last-event-id") { builder.add(field.name, field.value) }
        }
        builder.add("Accept", "text/event-stream")
        let template = builder.build()
        let get = HttpMethod("GET")
        let withoutId = Http1ClientRequest(get, headers: template)
        let open: (String, IOOptions, (IOOptions) -> Unit) -> Http1RequestAttempt = { cursor, child, claim =>
            let outgoing = if (cursor.isEmpty()) { withoutId } else {
                let fields = HttpHeaders.builder(limits: client.limits)
                for (entry in template.entries) { fields.add(entry.name, entry.value) }
                try { fields.add("Last-Event-ID", cursor) }
                catch (error: Exception) {
                    throw SseException(SseErrorCode.InvalidMetadata, "SSE cursor cannot be sent as a header", cause: Some(error))
                }
                Http1ClientRequest(get, headers: fields.build())
            }
            claim(child)
            client.requestAttempt(origin, outgoing, options: child)
        }
        let body = SseHttpBody(client.clock, open, lifetime, policy.bodyReadIdle, singleUse: false)
        let driver = SseReconnect(body, policy)
        SseSession(SseEventReader(body, limits, "", readBufferBytes, SseSourceMode.Resumable(driver),
            policy.buffers), lifetime)
    }

    internal static func withHttpResponse(clock: Clock, open: (IOOptions) -> Http1Response, lifetime: IOOptions,
        policy: SseSessionPolicy, limits: SseLimits, readBufferBytes: Int64): SseSession {
        let body = SseHttpBody(clock, { _, options, _ => Http1RequestAttempt.Response(open(options)) },
            lifetime, policy.bodyReadIdle, singleUse: true)
        SseSession(SseEventReader(body, limits, "", readBufferBytes, SseSourceMode.Owned, policy.buffers), lifetime)
    }

    /**
     * 返回最近完整块提交的游标，包含纯 id 块，不代表应用已处理事件。
     *
     * @return 当前事件标识，空串表示没有续传位置。
     */
    public prop lastEventId: String { get() { reader.lastEventId } }
    /**
     * 记录纯数字 retry 行给出的重试提示。
     *
     * @return 经上限截断的毫秒数，未收到有效提示时为 None。
     */
    public prop retryMilliseconds: ?UInt64 { get() { reader.retryMilliseconds } }
    /**
     * 记录会话失败，重试耗尽时可追溯原始原因。
     *
     * @return 可用的失败异常，无则为 None。
     */
    public prop lastFailure: ?Exception { get() { reader.sessionFailure } }
    /**
     * 统计实际重提的请求。
     *
     * @return 不含首次请求的重连次数。
     */
    public prop reconnectCount: Int64 { get() { reader.reconnectCount } }
    /**
     * 等待下一事件。200 响应须有唯一的 text/event-stream 类型；符合策略时可等待并重新连接。
     *
     * @return 下一事件，204 或正常结束时为 None。
     * @throws SseException 并发拉取或事件解析超限。
     * @throws SseException HTTP 响应不符合事件流要求。
     * @throws SseException 重连耗尽或续传标识不能用于请求首部。
     * @throws IOException 底层操作失败、被取消或超过期限。
     */
    public func receive(): ?SseEvent { reader.nextBoundedEvent(lifetime) }
    /**
     * 判断会话读取器是否已关闭。
     *
     * @return 终止关闭后为 true。
     */
    public func isClosed(): Bool { reader.isClosed }
    /**
     * 停止拉取并释放会话持有的响应及缓冲预算。
     *
     * @throws IOException 底层操作失败、被取消或超过期限。
     */
    public func close(): Unit { reader.close() }
}

/* Called only by the active owner in SseEventReader, including release. A
 * response is owned as soon as request returns and never published to an
 * application. If the child stop already won, the same callback aborts it;
 * otherwise the reader's release path owns it. An HTTP request that throws
 * before returning still owns its unfinished exchange inside HttpClient. */
class SseHttpBody <: DirectReader & DirectResource {
    private let clockValue: Clock
    private var acquire: ?((String, IOOptions, (IOOptions) -> Unit) -> Http1RequestAttempt)
    private let singleUse: Bool
    private let lifetime: IOOptions
    private let bodyReadIdle: ?Duration
    private var response: ?Http1Response = None
    private var handoffFailure: ?(() -> Unit) = None
    private var closed = false
    private var noContent = false

    init(clock: Clock, open: (String, IOOptions, (IOOptions) -> Unit) -> Http1RequestAttempt,
        lifetime: IOOptions, bodyReadIdle: ?Duration, singleUse!: Bool) {
        this.clockValue = clock
        this.acquire = Some(open)
        this.lifetime = lifetime
        this.bodyReadIdle = bodyReadIdle
        this.singleUse = singleUse
    }

    public prop clock: Clock { get() { clockValue } }

    prop needsResponse: Bool { get() { response.isNone() && !noContent } }
    prop isNoContent: Bool { get() { noContent } }

    public func read(destination: Array<Byte>, options!: IOOptions): Int64 {
        if (needsResponse) {
            match (open("", options, { _ => () })) {
                case Http1RequestAttempt.Response(opened) => install(opened, options)
                case Http1RequestAttempt.Failed(error, _) => throw error
            }
        }
        if (noContent) { return 0 }
        readBody(destination, options)
    }

    func readResumable(destination: Array<Byte>, options: IOOptions): SseReadResult {
        if (noContent) { return SseReadResult(0) }
        try { SseReadResult(readBody(destination, options)) }
        catch (error: IOException) {
            /* A stopped body read may own a verified prefix, but that stop
             * (including the per-read idle bound) ends event publication. */
            if (error.kind == IOErrorKind.Cancelled || error.kind == IOErrorKind.TimedOut || error.kind == IOErrorKind.Closed) {
                throw error
            }
            let admissible = sseRecoverableBody(error) && response.getOrThrow().body.failurePrefixAllowsReplay
            SseReadResult(error.transferred, failure: Some(SseReadFailure(error, admissible)))
        }
    }

    func openResumable(cursor: String, options: IOOptions, claim: (IOOptions) -> Unit): ?SseReadFailure {
        match (open(cursor, options, claim)) {
            case Http1RequestAttempt.Response(opened) => install(opened, options); None
            case Http1RequestAttempt.Failed(error, phase) =>
                if (let Some(io) <- (error as IOException)) { return Some(SseReadFailure(io, sseRecoverableOpen(phase, io))) }
                throw error
        }
    }

    private func open(cursor: String, options: IOOptions, claim: (IOOptions) -> Unit): Http1RequestAttempt {
        let invoke = acquire.getOrThrow()
        if (singleUse) { acquire = None }
        let result = try { invoke(cursor, options, claim) }
            catch (error: Http1ExchangeRetirementFailure) { rejectUnretired(error) }
        if (let Http1RequestAttempt.Failed(failure, _) <- result &&
            let Some(error) <- (failure as Http1ExchangeRetirementFailure)) { rejectUnretired(error) }
        result
    }

    private func rejectUnretired(error: Http1ExchangeRetirementFailure): Nothing {
        handoffFailure = Some({ => error.rethrowRetirement() })
        throw error.primary
    }

    private func install(opened: Http1Response, options: IOOptions): Unit {
        try {
            options.checkActive(clock)
            if (opened.head.status != 204 && (opened.head.status != 200 ||
                !opened.head.headers.hasMediaType("text", "event-stream"))) {
                throw SseException(SseErrorCode.InvalidResponse, "SSE requires status 200 and one text/event-stream Content-Type")
            }
        } catch (error: Exception) {
            try { retireOnHandoff(opened, aborting: true) } finally { throw error }
        } catch (error: Error) {
            try { retireOnHandoff(opened, aborting: true) } finally { throw error }
        }
        if (opened.head.status == 204) {
            retireOnHandoff(opened, aborting: false)
            noContent = true
        } else { response = Some(opened) }
    }

    private func readBody(destination: Array<Byte>, options: IOOptions): Int64 {
        let active = if (let Some(idle) <- bodyReadIdle) { options.withTimeout(idle, clock) } else { options }
        response.getOrThrow().read(destination, options: active)
    }

    func retireResponse(options: IOOptions, discard!: Bool): Unit {
        if (let Some(owned) <- response) {
            response = None
            if (discard) { owned.abort() } else { owned.close(options: options) }
        }
    }

    public func close(options!: IOOptions): Unit { release(false) }
    public func abort(): Unit { release(true) }
    public func isClosed(): Bool { closed }

    /* The adapter has not installed this response. Preserve the primary
     * receive result; its owner obtains retirement failure from close. */
    private func retireOnHandoff(opened: Http1Response, aborting!: Bool): Unit {
        try {
            if (aborting) { opened.abort() } else { opened.close(options: lifetime) }
        }
        catch (error: Exception) { handoffFailure = Some({ => throw error }); throw error }
        catch (error: Error) { handoffFailure = Some({ => throw error }); throw error }
    }

    private func release(discard: Bool): Unit {
        closed = true
        acquire = None
        retireResponse(lifetime, discard: discard)
        if (let Some(raise) <- handoffFailure) {
            handoffFailure = None
            raise()
        }
    }
}
