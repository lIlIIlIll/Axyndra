package oros.http

import oros.io.{DirectResource, IOException, IOOptions}
import oros.net.{NetworkStage, Resolver}
import oros.time.Clock
import std.collection.ArrayList

/**
 * 认证后选定协议的最终响应；只拥有本条消息或流，不拥有共享池。
 */
public enum HttpAdaptiveResponse {
    /**
     * 持有应当释放的 HTTP/1.1 响应。
     */
    | Http1(Http1Response)
    /**
     * 持有应当关闭的 HTTP/2 流。
     */
    | Http2(Http2Stream)

    /**
     * 不读取、不等待 I/O，观察最终头、信息头和已验证尾部。须与 HTTP/1 正文访问串行执行。
     * @return 最终头尚未发布或 HTTP/2 配置授权已撤销时为 None，否则为独立快照。
     */
    public func metadata(): ?HttpResponseMetadata {
        match (this) {
            case Http1(response) => Some(HttpResponseMetadata(response))
            case Http2(stream) => stream.receivedMetadata
        }
    }
}

/**
 * 显式启用认证后的 ALPN 选择。两协议共享物理连接额度，包括未决握手及尚未确认退役的连接。
 */
public class HttpAdaptiveClient <: DirectResource {
    private let pool: Http2Client

    /**
     * 从自适应路由建立共享连接池。
     * @param route 支持认证后协议选择的路由。
     * @param policy 连接池策略，默认 Http2PoolPolicy()。
     * @param connectionLimits 每连接限制，默认 Http2ConnectionLimits()。
     * @throws IllegalArgumentException 资源策略与路由不匹配。
     */
    public init(route: HttpRoute, policy!: Http2PoolPolicy = Http2PoolPolicy(),
        connectionLimits!: Http2ConnectionLimits = Http2ConnectionLimits()) {
        pool = Http2Client(route, policy: policy, connectionLimits: connectionLimits)
    }

    /**
     * 在共享池接纳离线准备的自适应绑定，后续 TLS 代际沿用同一池。
     * @param route 提供托管 TCP 的路由。
     * @param security 尚未使用的自适应绑定。
     * @param policy 连接池策略，默认 Http2PoolPolicy()。
     * @param connectionLimits 每连接限制，默认 Http2ConnectionLimits()。
     * @throws IllegalArgumentException 协议角色、资源策略或路径不匹配。
     * @throws IllegalStateException 绑定已使用。
     */
    public init(route: HttpRoute, security: HttpClientSecurityBinding,
        policy!: Http2PoolPolicy = Http2PoolPolicy(),
        connectionLimits!: Http2ConnectionLimits = Http2ConnectionLimits()) {
        pool = Http2Client(route, security, HttpClientSecurityRole.Adaptive, policy: policy,
            connectionLimits: connectionLimits)
    }

    /**
     * 读取协议选择及请求使用的时钟。
     * @return 协议选择及请求使用的时钟。
     */
    public prop clock: Clock { get() { pool.clock } }

    /**
     * 在认证选定协议后才打开正文。ALPN 和重试共用一次逻辑接纳，显式重试仅适用于已收尾的交换，不重试失败的 TLS 握手。
     * @param url 绝对 HTTPS 地址。
     * @param request 方法、字段和可选正文。
     * @param options 逻辑请求在排队及执行期间共用的选项，默认 IOOptions()。
     * @param retry 重试策略，默认不重试。
     * @return 须按分支释放或关闭的最终响应。
     * @throws HttpAssemblyException 消息或路由不满足装配条件。
     * @throws IllegalArgumentException 期限与时钟域不符。
     * @throws IOException 操作被停止、超时或传输失败。
     */
    public func request(url: String, request: Http1ClientRequest, options!: IOOptions = IOOptions(),
        retry!: ?HttpRetryPolicy = None): HttpAdaptiveResponse {
        let origin = HttpOrigin.parse(url)
        checkHttpRequestEntry(pool.requests, options, clock)
        checkCompleteRequest(request)
        let lease = pool.beginRequest(origin, options, HttpClientSecurityRole.Adaptive)
        var delivered = false
        try {
            let response = performRequest(origin, request, options, retry, lease)
            if (let Some(active) <- lease) { let _ = active.deliver(response) }
            delivered = true
            response
        } finally { if (!delivered && let Some(active) <- lease) { active.fail() } }
    }

    private func performRequest(origin: HttpOrigin, request: Http1ClientRequest, options: IOOptions,
        retry: ?HttpRetryPolicy, lease: ?HttpRequestLease): HttpAdaptiveResponse {
        pool.withResolverPlan(origin, { epoch =>
            if (let Some(policy) <- retry && policy.permits(request) && policy.maximumAttempts > 1) {
                requestWithRetries(origin, epoch, request, options, policy.maximumAttempts, lease)
            } else { attemptAdaptive(origin, epoch, request, options, lease, None<HttpAdaptiveRetryEvidence>) }
        })
    }

    /* One call of `requestAuthenticated` selects a protocol and completes the
     * response head under one lease; it is exactly one attempt, whichever
     * protocol ALPN chose. */
    private func attemptAdaptive(origin: HttpOrigin, epoch: HttpRequestEpoch, request: Http1ClientRequest,
        options: IOOptions, lease: ?HttpRequestLease,
        evidence: ?HttpAdaptiveRetryEvidence): HttpAdaptiveResponse {
        if (let Some(active) <- lease) {
            return active.attempt({ => pool.requestAuthenticated(origin, epoch, request, options, evidence: evidence) })
        }
        pool.requestAuthenticated(origin, epoch, request, options, evidence: evidence)
    }

    private func requestWithRetries(origin: HttpOrigin, epoch: HttpRequestEpoch, request: Http1ClientRequest,
        options: IOOptions, maximumAttempts: Int64, lease: ?HttpRequestLease): HttpAdaptiveResponse {
        var original: ?Exception = None
        for (_ in 1..maximumAttempts) {
            let evidence = HttpAdaptiveRetryEvidence()
            try {
                return attemptAdaptive(origin, epoch, request, options, lease, Some(evidence))
            }
            catch (failure: HttpResolverLegSealed) { throw original.getOrDefault({ => failure }) }
            catch (failure: Exception) {
                if (!evidence.authorizes(failure) || !pool.canRetryExchange(options, epoch)) { throw failure }
                original = Some(failure)
            }
        }
        try { attemptAdaptive(origin, epoch, request, options, lease, None<HttpAdaptiveRetryEvidence>) }
        catch (failure: HttpResolverLegSealed) { throw original.getOrDefault({ => failure }) }
    }

    /**
     * 观察两种协议共享的连接额度。
     * @return 物理连接与流占用快照。
     */
    public func observationSnapshot(): Http2PoolSnapshot { pool.observationSnapshot() }
    /**
     * 观察不区分协议的逻辑请求额度。
     * @return 未启用请求策略时为 None，否则为当前计数。
     */
    public func requestSnapshot(): ?HttpRequestSnapshot { pool.requestSnapshot() }
    /**
     * 平滑更新共享池的一侧 DNS 路径。
     * @param resolver 新解析器。
     * @param side 源站或代理方向。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @return 新代号与旧路径退役凭据。
     * @throws IllegalStateException 当前状态不允许该操作。
     * @throws IllegalArgumentException 期限与时钟域不符。
     * @throws IOException 操作被停止、超时或传输失败。
     */
    public func rotateResolver(resolver: Resolver, side!: HttpDnsRoute,
        options!: IOOptions = IOOptions()): HttpResolverPublication {
        pool.rotateResolver(resolver, side: side, options: options)
    }
    /**
     * 按指定方式替换一侧解析器，安全模式同时撤销相关旧代。
     * @param resolver 新解析器。
     * @param side 源站或代理方向。
     * @param mode 平滑退役或安全替换。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @return 新代号与旧路径退役凭据。
     * @throws IllegalStateException 当前状态不允许该操作。
     * @throws IllegalArgumentException 期限与时钟域不符。
     * @throws IOException 操作被停止、超时或传输失败。
     */
    public func rotateResolver(resolver: Resolver, side!: HttpDnsRoute, mode!: HttpPoolRetirementMode,
        options!: IOOptions = IOOptions()): HttpResolverPublication {
        pool.rotateResolver(resolver, side: side, mode: mode, options: options)
    }
    /**
     * 在原共享池中替换自适应 TLS 绑定。
     * @param binding 新准备的自适应绑定。
     * @param mode 默认平滑退役。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @return 新版本和旧代物理退役凭据。
     * @throws IllegalArgumentException 绑定角色不匹配。
     * @throws IllegalStateException 当前状态不允许该操作。
     * @throws IOException 发布等待被停止。
     */
    public func rotateTls(binding: HttpClientSecurityBinding, mode!: HttpPoolRetirementMode =
        HttpPoolRetirementMode.Graceful, options!: IOOptions = IOOptions()): HttpTlsPublication {
        pool.rotateTls(binding, mode: mode, options: options)
    }
    /**
     * 停止跨协议的新请求接纳，已授权工作继续。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @throws IllegalArgumentException 期限与时钟域不符。
     * @throws IOException 操作被停止、超时或传输失败。
     */
    public func retire(options!: IOOptions = IOOptions()): Unit { pool.retire(options: options) }
    /**
     * 同时封闭两种协议的本代接纳，使用共享池自己的物理退役凭据。
     * @param mode 平滑退役或安全替换。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @return 两协议共用的退役凭据。
     * @throws IllegalArgumentException 期限与时钟域不符。
     * @throws IOException 操作被停止、超时或传输失败。
     */
    public func retireGeneration(mode: HttpPoolRetirementMode,
        options!: IOOptions = IOOptions()): HttpPoolRetirement {
        pool.retireGeneration(mode, options: options)
    }
    /**
     * 关闭共用连接池并等待终止。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @throws IllegalArgumentException 期限与时钟域不符。
     * @throws IOException 操作被停止、超时或传输失败。
     */
    public func close(options!: IOOptions = IOOptions()): Unit { pool.close(options: options) }
    /**
     * 中止两种协议下的共享池工作。
     */
    public func abort(): Unit { pool.abort() }
    /**
     * 查看共享池是否已关闭。
     * @return 池已关闭时为真。
     */
    public func isClosed(): Bool { pool.isClosed() }
}

func checkCompleteRequest(request: Http1ClientRequest): Unit {
    if (request.method.value == "CONNECT") {
        throw HttpAssemblyException(HttpAssemblyErrorCode.TunnelNotSupported, "Use the explicit CONNECT capability")
    }
    if (request.headers.contains("content-length") || request.headers.contains("transfer-encoding")) {
        throw HttpAssemblyException(HttpAssemblyErrorCode.ReservedHeader, "The body descriptor owns request framing")
    }
    if (let Some(body) <- request.body && body.isSpent) {
        if (let HttpBodyOwnership.OneShot <- body.ownership) {
            throw HttpAssemblyException(HttpAssemblyErrorCode.OneShotBodyReused, "HTTP request body has already been sent")
        }
    }
}

func adaptiveH2Request(origin: HttpOrigin, request: Http1ClientRequest): Http2OutgoingRequest {
    let fields = ArrayList<(String, String)>()
    for (header in request.headers.entries) {
        if (!http1ProxyOwnedHeader(header.name)) { fields.add((header.name, header.value)) }
    }
    var end = true
    if (let Some(body) <- request.body) {
        end = false
        if (let Some(length) <- body.length) {
            fields.add(("content-length", "${length}"))
            end = length == 0
        }
    }
    let headers = encodeCompleteHttp2RequestFields(request.method.value, origin, fields.toArray())
    Http2OutgoingRequest(request.method.value, headers, end, confirmHead: true,
        writeTimeout: request.timeouts.cap(NetworkStage.RequestWrite))
}

class HttpAdaptiveRetryEvidence {
    let http1 = Http1AttemptEvidence()
    private var returned = false
    private var exclusion: ?IOException = None

    func settledOpening(): Unit {
        http1.confirmAssemblyRetirement()
        returned = true
    }

    func settledHttp1(): Unit { returned = true }
    func excludedHttp2(error: IOException): Unit { exclusion = Some(error) }

    func authorizes(primary: Exception): Bool {
        if (let Some(error) <- exclusion && refEq(primary, error)) { return true }
        returned && retryableHttp1Failure(primary, http1)
    }
}

func finishAdaptiveH2Exchange(stream: Http2Stream, body: ?Http1MessageBody, options: IOOptions,
    authorizeDelivery: () -> Unit, evidence!: ?HttpAdaptiveRetryEvidence = None, headersTimeout!: ?Duration = None,
    duringWriteWake!: (() -> Unit) -> Unit = { action => action() }): HttpAdaptiveResponse {
    match (completeH2Exchange(stream, body, options, authorizeDelivery, headersTimeout: headersTimeout,
        duringWriteWake: duringWriteWake)) {
        case Http2CompleteAttempt.Response(response) => HttpAdaptiveResponse.Http2(response)
        case Http2CompleteAttempt.Excluded(error) =>
            if (let Some(attempt) <- evidence) { attempt.excludedHttp2(error) }
            throw error
    }
}

enum Http2CompleteAttempt {
    Response(Http2Stream) | Excluded(IOException)
}

func completeH2Exchange(stream: Http2Stream, body: ?Http1MessageBody, options: IOOptions,
    authorizeDelivery: () -> Unit, headersTimeout!: ?Duration = None,
    duringWriteWake!: (() -> Unit) -> Unit = { action => action() }): Http2CompleteAttempt {
    let writing = if (let Some(due) <- stream.initialWriteCutoff) {
        options.withEarlierDeadline(due).trackingDeadline()
    } else { options }
    let observed = try {
        stream.confirmInitialHead(writing)
        let upload = if (let Some(descriptor) <- body) {
            writeHttp2Upload(stream, descriptor, writing, options, duringWriteWake)
        } else { Http2UploadCompletion.Written(0) }
        match (upload) {
            case Http2UploadCompletion.Excluded(refusal) => Http2CompleteAttempt.Excluded(refusal)
            case Http2UploadCompletion.Written(count) =>
                try { writing.checkActive(stream.clock) }
                catch (failure: IOException) { throw failure.rebasedTransfer(count) }
                let reading = if (let Some(timeout) <- headersTimeout) { options.withTimeout(timeout, stream.clock) }
                    else { options }
                observeCompletedUpload(stream, count, reading, authorizeDelivery)
        }
    } catch (failure: Exception) { let _ = captureHttpRetirementFailure(stream.abort); throw failure }
      catch (failure: Error) { let _ = captureHttpRetirementFailure(stream.abort); throw failure }
    // The matching HEADERS batch and any upload have settled. Only after the
    // original stream view returns its logical lease may the caller replay.
    if (let Http2CompleteAttempt.Excluded(error) <- observed) {
        if (captureHttpRetirementFailure(stream.abort).isSome() || !stream.permitsGoAwayReplay()) { throw error }
    }
    observed
}

private func observeCompletedUpload(stream: Http2Stream, written: Int64, options: IOOptions,
    authorizeDelivery: () -> Unit): Http2CompleteAttempt {
    try {
        match (stream.observeFinalHead(options)) {
            case Http2FinalHead.Received(_) =>
                authorizeDelivery()
                Http2CompleteAttempt.Response(stream)
            case Http2FinalHead.Excluded(failure) =>
                Http2CompleteAttempt.Excluded(httpPayloadFailure(failure, written))
            case Http2FinalHead.Ended(failure) => throw failure
        }
    } catch (failure: IOException) { throw httpPayloadFailure(failure, written) }
}
