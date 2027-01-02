/* Protocol leases share the origin admission queue with HTTP/1. They
 * never own TCP I/O slots or clone the connection's stream registry. */
package oros.http

import std.collection.ArrayList
import std.sync.Monitor
import oros.concurrent.{CancellationSource, CancellationToken, TaskScope, spawnScoped,
    spawnScopedAfterDrain}
import std.sync.AtomicBool
import oros.http.h2.{Http2ConnectionRole, Http2Limits}
import oros.io.{DirectResource, IOErrorKind, IOException, IOOptions}
import oros.net.{NetworkStage, Resolver}
import oros.time.{Clock, MonotonicInstant}

/**
 * 严格 HTTP/2 客户端，管理先验 TCP 或安全传输。每个交付流占一个租约，关闭该视图释放租约，不转交共享连接所有权。
 */
public class Http2Client <: DirectResource {
    private let clockSource: Clock
    private let resolverEpochs: HttpResolverEpochs
    private let tlsEpochs: ?HttpClientTlsEpochs
    private let policy: Http2PoolPolicy
    private let limits: Http2Limits
    private let connectionLimits: Http2ConnectionLimits
    private let healthPolicy: ?Http2HealthPolicy
    private let outboundLedger: Http2OutboundLedger
    private let gate = Monitor()
    private let entries = ArrayList<PooledHttp2>()
    private let admission = HttpAdmissionQueue<Http2PoolWaiter, Http2PoolPlan>()
    private let roster: Http2PoolRoster
    private let lifetime = CancellationSource()
    private var retiring = false
    private var rosterVersion: UInt64 = 0
    private var admissionVersion: UInt64 = 0
    private var notifying: ?Thread = None
    private var closed = false
    // One-way generation latch. `generationRevoked` is the lock-free cell read
    // by every settled H2 view and by adaptive H1 body reads.
    private var generation = Http2Generation.Accepting
    private let generationRevoked = AtomicBool(false)
    private var generationReceipt: ?HttpPoolRetirement = None
    private var generationRetired = false
    private var generationNotifier: ?Thread = None
    private var generationWakeEpoch: UInt64 = 0
    private let pooledViews = ArrayList<Http2PooledView>()
    // Fixed by offline preparation; None for a route-only pool without TLS.
    private var generationRole: ?HttpClientSecurityRole = None
    /* D-037: one logical request ledger per pool, shared by both selected
     * protocols. Absent unless the policy opted in, so the default path adds
     * no per-request work. */
    let requests: ?HttpRequestLedger

    /**
     * 创建严格协议连接池。
     * @param route 提供 HTTP/2 传输的路由。
     * @param policy 连接池策略，默认 Http2PoolPolicy()。
     * @param connectionLimits 每连接限制，默认 Http2ConnectionLimits()。
     * @param healthPolicy 健康检查策略，默认关闭。
     * @throws IllegalArgumentException 资源策略缺少请求接纳或路由无法证明物理退役。
     */
    public init(route: HttpRoute, policy!: Http2PoolPolicy = Http2PoolPolicy(),
        connectionLimits!: Http2ConnectionLimits = Http2ConnectionLimits(),
        healthPolicy!: ?Http2HealthPolicy = None) {
        checkResourceRoute(route, policy.group, policy.requests)
        clockSource = route.clock
        resolverEpochs = HttpResolverEpochs(route, guardDial: true)
        tlsEpochs = None
        this.policy = policy
        roster = Http2PoolRoster(policy, entries, admission)
        this.connectionLimits = connectionLimits
        this.healthPolicy = healthPolicy
        limits = Http2Limits()
        outboundLedger = Http2OutboundLedger(policy.outboundLimits)
        requests = if (let Some(config) <- policy.requests) {
            Some(HttpRequestLedger(config, gate, clockSource, group: policy.group))
        } else { None<HttpRequestLedger> }
        if (let Some(group) <- policy.group && group.metered) {
            requests.getOrThrow().bindResources(route, claimIdleForRequest, policy.maximumConnections)
        }
    }

    /**
     * 采用离线准备的严格 h2 安全绑定，后续代际仍在同一池管理。
     * @param route 提供托管 TCP 而非另行 TLS 的路由。
     * @param security 未使用的 HTTP/2 绑定。
     * @param policy 连接池策略，默认 Http2PoolPolicy()。
     * @param connectionLimits 每连接限制，默认 Http2ConnectionLimits()。
     * @param healthPolicy 健康检查策略，默认关闭。
     * @throws IllegalArgumentException 协议角色、路由或资源策略不匹配。
     * @throws IllegalStateException 绑定已经使用。
     */
    public init(route: HttpRoute, security: HttpClientSecurityBinding,
        policy!: Http2PoolPolicy = Http2PoolPolicy(),
        connectionLimits!: Http2ConnectionLimits = Http2ConnectionLimits(),
        healthPolicy!: ?Http2HealthPolicy = None) {
        this(route, security, HttpClientSecurityRole.Http2, policy: policy, connectionLimits: connectionLimits,
            healthPolicy: healthPolicy)
    }

    /* Strict H2 or adaptive initial admission. The same pool, gate and
     * physical roster serve the prepared generations; only its TLS ledger and
     * accepted offline role differ. The route must expose managed TCP. */
    init(route: HttpRoute, security: HttpClientSecurityBinding, role: HttpClientSecurityRole,
        policy!: Http2PoolPolicy = Http2PoolPolicy(),
        connectionLimits!: Http2ConnectionLimits = Http2ConnectionLimits(),
        healthPolicy!: ?Http2HealthPolicy = None) {
        checkResourceRoute(route, policy.group, policy.requests)
        if (role == HttpClientSecurityRole.Http1) {
            throw IllegalArgumentException("A strict HTTP/2 pool requires HTTP/2 prepared security")
        }
        route.checkPreparedTlsTransport()
        clockSource = route.clock
        resolverEpochs = HttpResolverEpochs(route, guardDial: true)
        tlsEpochs = Some(HttpClientTlsEpochs.prepared(security, role: role))
        this.policy = policy
        roster = Http2PoolRoster(policy, entries, admission)
        this.connectionLimits = connectionLimits
        this.healthPolicy = healthPolicy
        limits = Http2Limits()
        outboundLedger = Http2OutboundLedger(policy.outboundLimits)
        requests = if (let Some(config) <- policy.requests) {
            Some(HttpRequestLedger(config, gate, clockSource, group: policy.group))
        } else { None<HttpRequestLedger> }
        generationRole = Some(role)
        if (let Some(group) <- policy.group && group.metered) {
            requests.getOrThrow().bindResources(route, claimIdleForRequest, policy.maximumConnections)
        }
    }

    @When[test]
    internal func awaitWaitersForTest(minimum: Int64): Unit {
        synchronized(gate) { while (admission.queuedCount() < minimum) { gate.wait() } }
    }

    @When[test]
    internal func awaitCloseClaimForTest(): Unit {
        synchronized(gate) { while (!closed) { gate.wait() } }
    }

    /**
     * 读取路由和连接池共用的时钟。
     * @return 路由和连接池共用的时钟。
     */
    public prop clock: Clock { get() { clockSource } }
    /**
     * 查询客户端关闭状态。
     * @return 已关闭时为真。
     */
    public func isClosed(): Bool { synchronized(gate) { closed && entries.isEmpty() } }

    /**
     * 打开请求流，调用方负责后续上传、读取和关闭。
     * @param url 目的 URL，须为绝对 HTTP 或 HTTPS 地址。
     * @param method 非 CONNECT 方法。
     * @param regular 普通字段名值对，默认空数组。
     * @param endStreamOnHeaders 是否随头结束本地发送，默认否。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @return 携带池租约的双向流。
     * @throws IllegalArgumentException 方法为 CONNECT 或字段无效。
     * @throws HttpAssemblyException 消息或路由不满足装配条件。
     * @throws IllegalArgumentException 期限与时钟域不符。
     * @throws IOException 操作被停止、超时或传输失败。
     */
    public func openRequest(url: String, method: String, regular!: Array<(String, String)> = [],
        endStreamOnHeaders!: Bool = false, options!: IOOptions = IOOptions()): Http2Stream {
        options.checkActive(clock)
        if (method == "CONNECT") { throw IllegalArgumentException("use Http2Client.connect for a logical tunnel") }
        let origin = HttpOrigin.parse(url)
        let scheme = if (origin.isSecure) { "https" } else { "http" }
        let fields = encodeHttp2RequestFields(method, scheme, origin.authority, origin.requestTarget,
            h2EndToEndFields(regular))
        openPrepared(origin, Http2OutgoingRequest(method, fields, endStreamOnHeaders), options)
    }

    /**
     * 托管上传并等待最终响应头后再交付流，已暴露的流不会重试。
     * @param url 目的 URL，须为绝对 HTTP 或 HTTPS 地址。
     * @param request 方法、字段及可选正文。
     * @param options 逻辑请求在排队及执行期间共用的选项，默认 IOOptions()。
     * @param retry 重试条件，默认不重试。
     * @return 已收到最终响应头的流，调用方负责关闭。
     * @throws HttpAssemblyException 消息或路由不满足装配条件。
     * @throws IllegalArgumentException 期限与时钟域不符。
     * @throws IOException 操作被停止、超时或传输失败。
     */
    public func request(url: String, request: Http1ClientRequest, options!: IOOptions = IOOptions(),
        retry!: ?HttpRetryPolicy = None): Http2Stream {
        let origin = HttpOrigin.parse(url)
        checkHttpRequestEntry(requests, options, clock)
        checkCompleteRequest(request)
        let prepared = adaptiveH2Request(origin, request)
        let attempts = if (let Some(policy) <- retry && policy.permits(request)) { policy.maximumAttempts } else { 1 }
        let lease = beginRequest(origin, options, HttpClientSecurityRole.Http2)
        var delivered = false
        try {
            let response = withResolverPlan(origin, { epoch =>
                requestOnResolver(epoch, request, options, lease, { opening =>
                    openOnResolver(origin, epoch, prepared, options, evidence: opening)
                }, attempts) })
            if (let Some(active) <- lease) { let _ = active.deliver(response) }
            delivered = true
            response
        } finally { if (!delivered && let Some(active) <- lease) { active.fail() } }
    }

    func beginRequest(origin: HttpOrigin, options: IOOptions, role: HttpClientSecurityRole): ?HttpRequestLease {
        if (let Some(ledger) <- requests) {
            if (tlsEpochs.isNone() || !origin.isSecure) {
                let route = synchronized(gate) { resolverEpochs.forOrigin(origin).openingRoute }
                if (role == HttpClientSecurityRole.Adaptive) { route.checkAdaptiveRoute(origin) }
                else { route.checkHttp2Route(origin) }
            }
            return Some(ledger.begin(origin, options))
        }
        None
    }

    private func requestOnResolver(epoch: HttpRequestEpoch, request: Http1ClientRequest,
        options: IOOptions, lease: ?HttpRequestLease, acquireStream: (?Http1AttemptEvidence) -> Http2Stream,
        attempts: Int64): Http2Stream {
        var original: ?Exception = None
        for (attempt in 1..=attempts) {
            let opening = if (attempt < attempts) { Some(Http1AttemptEvidence()) } else { None<Http1AttemptEvidence> }
            var succeeded = false
            if (let Some(active) <- lease) { active.beginAttempt() }
            try {
                let stream = try { acquireStream(opening) }
                    catch (failure: HttpResolverLegSealed) { throw original.getOrDefault({ => failure }) }
                    catch (failure: Exception) {
                        if (let Some(evidence) <- opening && retryableOpeningFailure(failure, evidence) &&
                            canRetryExchange(options, epoch)) {
                            original = Some(failure)
                            continue
                        }
                        throw failure
                    }
                match (completeH2Exchange(stream, request.body, options, { => authorizeCompleteDelivery(epoch, options) },
                    headersTimeout: request.timeouts.cap(NetworkStage.ResponseHeaders),
                    duringWriteWake: { action => duringUploadWake(epoch, action) })) {
                    case Http2CompleteAttempt.Response(response) =>
                        succeeded = true
                        return response
                    case Http2CompleteAttempt.Excluded(error) =>
                        if (attempt == attempts || !canRetryExchange(options, epoch)) { throw error }
                        original = Some(error)
                }
            } finally { if (let Some(active) <- lease) { active.endAttempt(succeeded) } }
        }
        throw IllegalStateException("unreachable HTTP/2 retry limit")
    }

    func canRetryExchange(options: IOOptions, epoch: HttpRequestEpoch): Bool {
        if (!synchronized(gate) {
            !closed && !retiring && generation == Http2Generation.Accepting && !epoch.sealed && !epoch.revoked
        }) { return false }
        retryBudgetActive(options, clock)
    }

    /* Captures both authorities together before proxy authorization. A plain
     * request has no TLS epoch; strict h2c therefore carries None. */
    internal func withResolverPlan<T>(origin: HttpOrigin, body: (HttpRequestEpoch) -> T): T {
        let thread = Thread.currentThread.id
        let epoch = synchronized(gate) {
            requireResolverPublicationLocked()
            let dns = resolverEpochs.forOrigin(origin)
            // HTTPS over a proxy still authenticates the target through the
            // tunnel; the proxy leg never carries its own TLS generation.
            let security = if (let Some(ledger) <- tlsEpochs && origin.isSecure) {
                ledger.current
            } else { None<HttpClientTlsEpoch> }
            let pair = HttpRequestEpoch(dns, security)
            beginPlanningLocked(pair, thread)
            pair
        }
        try { return body(epoch) }
        finally {
            synchronized(gate) { endPlanningLocked(epoch, thread); notifyPoolWaitersLocked() }
            if (epoch.tls.isSome()) { releaseReadyTls() }
        }
    }

    private func beginPlanningLocked(epoch: HttpRequestEpoch, thread: Int64): Unit {
        epoch.dns.beginPlanning(thread)
        try {
            if (let Some(security) <- epoch.tls) { security.beginPlanning(thread) }
        } catch (failure: Error) { resolverEpochs.endPlanning(epoch.dns, thread); throw failure }
    }

    private func endPlanningLocked(epoch: HttpRequestEpoch, thread: Int64): Unit {
        resolverEpochs.endPlanning(epoch.dns, thread)
        if (let Some(security) <- epoch.tls) { security.endPlanning(thread) }
    }

    /* A sealed generation keeps its physical charge until the real terminal.
     * Only an already sealed and unpinned TLS ledger entry can be retired. */
    func releaseReadyTls(): Unit {
        let ledger = match (tlsEpochs) {
            case Some(value) => value
            case None => return
        }
        let thread = Thread.currentThread.id
        while (true) {
            let next = synchronized(gate) {
                if (generation == Http2Generation.Draining) { ledger.sealUnpinnedCurrent() }
                ledger.claimReady(thread)
            }
            if (let Some(epoch) <- next) {
                let failure = captureHttpRetirementFailure(epoch.binding.retire)
                synchronized(gate) { ledger.settle(epoch, failure); notifyPoolWaitersLocked() }
            } else { return }
        }
    }

    /**
     * 通过所选连接建立独立的 CONNECT 流。
     * @param url 连接所在源站的 URL。
     * @param target 隧道目的地及可选扩展协议。
     * @param regular 普通字段名值对，默认空数组。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @return 已连接的隧道或拒绝响应，均须关闭。
     * @throws HttpAssemblyException 消息或路由不满足装配条件。
     * @throws IllegalArgumentException 期限与时钟域不符。
     * @throws IOException 操作被停止、超时或传输失败。
     */
    public func connect(url: String, target: Http2ConnectTarget, regular!: Array<(String, String)> = [],
        options!: IOOptions = IOOptions()): Http2ConnectResult {
        options.checkActive(clock)
        let origin = HttpOrigin.parse(url)
        let toProxy = if (let Http2ConnectTarget.Authority(_) <- target) { true } else { false }
        let request = http2ConnectRequest(target, h2EndToEndFields(regular, logicalProxy: toProxy), route: Some(origin))
        awaitHttp2Connect(openPrepared(origin, request, options), options)
    }

    func openPrepared(origin: HttpOrigin, request: Http2OutgoingRequest, options: IOOptions): Http2Stream {
        withResolverPlan(origin, { epoch => openOnResolver(origin, epoch, request, options) })
    }

    private func openOnResolver(origin: HttpOrigin, epoch: HttpRequestEpoch, request: Http2OutgoingRequest,
        options: IOOptions, evidence!: ?Http1AttemptEvidence = None): Http2Stream {
        let fence = epochFence(epoch, pool: generationRevoked)
        let proxy = planHttp2Proxy(epoch, origin, fence)
        // Admission is decided on the captured pair, after proxy authorization
        // and before any queue wait: a TLS seal must deny a new start even when
        // the shared DNS stop is still open.
        synchronized(gate) { requireGenerationStartLocked(); requireEpochAdmission(epoch) }
        options.checkActive(clock)
        let fresh = if (let Some(selected) <- proxy) { !selected.allowReuse } else { false }
        while (true) {
            match (acquire(origin, epoch, fresh, options)) {
                case Http2PoolPlan.Dial(entry) =>
                    gateGrantedStart(Http2PoolPlan.Dial(entry), epoch)
                    return openFirst(entry, request, proxy, options, evidence, fence)
                case Http2PoolPlan.Open(entry) =>
                    if (let Some(view) <- openExisting(entry, request, options, fence)) { return view }
                case Http2PoolPlan.Reclaim(old, replacement) =>
                    gateGrantedStart(Http2PoolPlan.Reclaim(old, replacement), epoch)
                    dispose(old, graceful: true, replacement: Some(replacement), options: options)
                    return openFirst(replacement, request, proxy, options, evidence, fence)
                case Http2PoolPlan.ResourceReclaim(batch) =>
                    gateGrantedStart(Http2PoolPlan.ResourceReclaim(batch), epoch)
                    reclaimResources(batch, options)
                    return openFirst(batch.replacement, request, proxy, options, evidence, fence)
            }
        }
        throw IllegalStateException("unreachable HTTP/2 pool acquisition")
    }

    /* A prepared TLS generation owns the tunnel decision: the route carries no
     * preconfigured security assembly, so the plain proxy plan applies and the
     * binding decides the wire. A legacy h2 route keeps its own planner. */
    private func planHttp2Proxy(epoch: HttpRequestEpoch, origin: HttpOrigin, fence: HttpConfigurationFence):
        ?Http1ProxyRequest {
        let route = epoch.openingRoute
        if (epoch.tls.isSome()) {
            // The supplied-wire bridge attaches its own fence to the CONNECT.
            return route.planProxy(origin)
        }
        route.planHttp2Proxy(origin, openingFence: Some(fence))
    }

    private func planAdaptiveProxy(epoch: HttpRequestEpoch, origin: HttpOrigin, options: IOOptions):
        ?Http1ProxyRequest {
        if (epoch.tls.isSome()) { return epoch.openingRoute.planProxy(origin) }
        epoch.openingRoute.planAdaptiveProtocol(origin, options)
    }

    /* A granted plan that lost the generation seal never starts: its owner
     * returns the untouched charge and no dial or HEADERS follows. Both the
     * pool latch and the captured pair are read at the grant itself. */
    private func gateGrantedStart(plan: Http2PoolPlan, epoch: HttpRequestEpoch): Unit {
        try {
            // The observation point is the grant itself: a seal that wins
            // here must deny the start, not merely the later publication.
            observeGrantedStart()
            synchronized(gate) {
                requireGenerationStartLocked()
                requireEpochAdmission(epoch)
                epoch.requireUnrevoked()
            }
        }
        catch (failure: Exception) { returnUnobserved(Some(plan)); throw failure }
        catch (failure: Error) { returnUnobserved(Some(plan)); throw failure }
    }

    func requestAuthenticated(origin: HttpOrigin, epoch: HttpRequestEpoch, request: Http1ClientRequest,
        options: IOOptions, evidence!: ?HttpAdaptiveRetryEvidence = None): HttpAdaptiveResponse {
        let fence = epochFence(epoch, pool: generationRevoked)
        requireResolverStart(epoch.dns, options)
        let proxy = planAdaptiveProxy(epoch, origin, options)
        synchronized(gate) { requireGenerationStartLocked(); requireEpochAdmission(epoch) }
        let fresh = if (let Some(selected) <- proxy) { !selected.allowReuse } else { false }
        while (true) {
            match (acquire(origin, epoch, fresh, options)) {
                case Http2PoolPlan.Dial(entry) =>
                    gateGrantedStart(Http2PoolPlan.Dial(entry), epoch)
                    return openAdaptive(entry, request, proxy, options, evidence, fence)
                case Http2PoolPlan.Reclaim(old, entry) =>
                    gateGrantedStart(Http2PoolPlan.Reclaim(old, entry), epoch)
                    dispose(old, graceful: true, replacement: Some(entry), options: options)
                    return openAdaptive(entry, request, proxy, options, evidence, fence)
                case Http2PoolPlan.ResourceReclaim(batch) =>
                    gateGrantedStart(Http2PoolPlan.ResourceReclaim(batch), epoch)
                    reclaimResources(batch, options)
                    return openAdaptive(batch.replacement, request, proxy, options, evidence, fence)
                case Http2PoolPlan.Open(entry) =>
                    if (let PooledHttpTransport.Http1(connection) <- entry.transport) {
                        gateGrantedStart(Http2PoolPlan.Open(entry), epoch)
                        return exchangeHttp1(entry, connection, origin, request, options, evidence, fence)
                    }
                    let prepared = try { adaptiveH2Request(origin, request) }
                        catch (failure: Exception) { returnUnobserved(Some(Http2PoolPlan.Open(entry))); throw failure }
                        catch (failure: Error) { returnUnobserved(Some(Http2PoolPlan.Open(entry))); throw failure }
                    if (let Some(view) <- openExisting(entry, prepared, options, fence)) {
                        return completeAdaptiveStream(view, epoch, request, options, evidence)
                    }
            }
        }
        throw IllegalStateException("unreachable adaptive pool acquisition")
    }

    private func acquireAdaptiveWire(entry: PooledHttp2, proxy: ?Http1ProxyRequest, options: IOOptions,
        evidence: ?HttpAdaptiveRetryEvidence, fence: HttpConfigurationFence): HttpAuthenticatedSelection {
        options.withAdditionalCancellation(lifetime.token, { outer => fence.withWake(outer, { active =>
            active.checkActive(clock)
            // A prepared opening keeps its TCP race witness so an unconfirmed
            // losing dial cannot be refunded as if nothing had been charged.
            let receipt = HttpAssemblyRetirement(trackOpeningAbort: true, trackTcp: true)
            synchronized(gate) {
                if (closed || generation == Http2Generation.Revoking) { throw IOException(IOErrorKind.Closed, 0) }
                entry.intermediate = Some(receipt)
            }
            let route = entry.epoch.openingRoute
            let selection = if (let Some(security) <- entry.epoch.tls) {
                let opening = HttpPreparedTlsOpening(security, receipt, fence)
                route.selectPreparedTls(entry.origin, active, proxy, opening, HttpLimits(), 8192)
            } else {
                route.selectPreparedProtocol(entry.origin, proxy, receipt, active,
                    evidence: evidence.map { it => it.http1 })
            }
            receipt.finishOpening()
            selection
        }) })
    }

    private func openAdaptive(entry: PooledHttp2, request: Http1ClientRequest, proxy: ?Http1ProxyRequest,
        options: IOOptions, evidence: ?HttpAdaptiveRetryEvidence, fence: HttpConfigurationFence): HttpAdaptiveResponse {
        let selection = try { acquireAdaptiveWire(entry, proxy, options, evidence, fence) }
            catch (failure: Exception) {
                let retired = abandonOpening(entry)
                if (retired && let Some(attempt) <- evidence) { attempt.settledOpening() }
                throw failure
            }
            catch (failure: Error) { let _ = abandonOpening(entry); throw failure }
        match (selection) {
            case HttpAuthenticatedSelection.Http1(duplex) =>
                let connection = try { HttpClientConnection(entry.origin, duplex) }
                    catch (failure: Exception) { let _ = abandonOpening(entry); throw failure }
                    catch (failure: Error) { let _ = abandonOpening(entry); throw failure }
                synchronized(gate) {
                    entry.transport = PooledHttpTransport.Http1(connection)
                    if (let Some(charge) <- entry.resourceCharge) { charge.activate() }
                    rosterVersion++
                }
                exchangeHttp1(entry, connection, entry.origin, request, options, evidence, fence)
            case HttpAuthenticatedSelection.Http2(duplex) =>
                let stream = try {
                    let prepared = adaptiveH2Request(entry.origin, request)
                    let opened = options.withAdditionalCancellation(lifetime.token,
                        { outer => fence.withWake(outer, { active =>
                            startFirst(entry, duplex, prepared, active, proxy, options.token, fence) }) })
                    settle(entry, opened, options)
                    opened
                } catch (failure: Exception) { let _ = abandonOpening(entry); throw failure }
                  catch (failure: Error) { let _ = abandonOpening(entry); throw failure }
                completeAdaptiveStream(stream, entry.epoch, request, options, evidence)
        }
    }

    private func completeAdaptiveStream(stream: Http2Stream, epoch: HttpRequestEpoch, request: Http1ClientRequest,
        options: IOOptions, evidence: ?HttpAdaptiveRetryEvidence): HttpAdaptiveResponse {
        finishAdaptiveH2Exchange(stream, request.body, options, { => authorizeCompleteDelivery(epoch, options) },
            evidence: evidence, headersTimeout: request.timeouts.cap(NetworkStage.ResponseHeaders),
            duringWriteWake: { action => duringUploadWake(epoch, action) })
    }

    private func duringUploadWake(epoch: HttpRequestEpoch, action: () -> Unit): Unit {
        // The uploading request retains its plan until this synchronous callback returns.
        let thread = Thread.currentThread.id
        synchronized(gate) { beginPlanningLocked(epoch, thread) }
        try { action() }
        finally { synchronized(gate) { endPlanningLocked(epoch, thread) } }
    }

    private func authorizeCompleteDelivery(epoch: HttpRequestEpoch, options: IOOptions): Unit {
        options.checkActive(clock)
        synchronized(gate) {
            if (options.token.isCancellationRequested) { throw IOException(IOErrorKind.Cancelled, 0) }
            if (closed || generation == Http2Generation.Revoking) { throw IOException(IOErrorKind.Closed, 0) }
            requireEpochDelivery(epoch)
        }
    }

    private func exchangeHttp1(entry: PooledHttp2, connection: HttpClientConnection, target: HttpOrigin,
        request: Http1ClientRequest, options: IOOptions, evidence: ?HttpAdaptiveRetryEvidence,
        fence: HttpConfigurationFence): HttpAdaptiveResponse {
        let checkoutPair = entry.epoch
        let checkout = try {
            HttpAdaptiveH1Checkout(connection, { caller => authorizeHttp1(entry, caller) },
                HttpAdaptiveH1Retirement({ released => returnHttp1(entry, connection, released) },
                    Http2EpochRelease(gate, resolverEpochs, checkoutPair, { => releaseReadyTls() })),
                { => leaveHttp1(entry) }, { => drainHttp1(entry) }, fence)
        } catch (failure: Error) { let _ = abandonOpening(entry); throw failure }
        try {
            let result = options.withAdditionalCancellation(lifetime.token, { outer => fence.withWake(outer, { active =>
                active.checkActive(clock)
                let response = connection.exchange(target, request, active, poolLease: Some(checkout),
                    evidence: evidence.map { it => it.http1 })
                checkout.unpublished = Some(response)
                HttpAdaptiveResponse.Http1(response)
            }) })
            authorizeCompleteDelivery(checkoutPair, options)
            checkout.unpublished = None
            result
        } catch (failure: Exception) {
            if (rollbackHttp1(checkout, checkout.unpublished, options) && let Some(attempt) <- evidence) {
                attempt.settledHttp1()
            }
            throw failure
        } catch (failure: Error) { let _ = rollbackHttp1(checkout, checkout.unpublished, options); throw failure }
        finally { checkout.leaveCheckout() }
    }

    private func rollbackHttp1(checkout: Http1PoolLease, response: ?Http1Response, options: IOOptions): Bool {
        if (let Some(message) <- response) {
            let _ = captureHttpRetirementFailure(message.abort)
            return false
        }
        captureHttpRetirementFailure({ => let _ = checkout.returnToPool(options) }).isNone()
    }

    private func authorizeHttp1(entry: PooledHttp2, options: IOOptions): Unit {
        options.checkActive(clock)
        synchronized(gate) {
            if (options.token.isCancellationRequested) { throw IOException(IOErrorKind.Cancelled, 0) }
            if (closed) { throw IOException(IOErrorKind.Closed, 0) }
            if (generation == Http2Generation.Revoking) { throw IOException(IOErrorKind.Closed, 0) }
            // `exchange` detaches its revocation wake before this callback, so
            // the original pair must be read here, not inferred.
            requireEpochDelivery(entry.epoch)
            entry.streamSlots = Some(0)
            entry.phase = Http2PoolPhase.Serving
            notifyPoolWaitersLocked()
        }
    }

    private func leaveHttp1(entry: PooledHttp2): Unit {
        let released = synchronized(gate) {
            if (let Some(owner) <- entry.claimant && owner.id == Thread.currentThread.id) {
                entry.claimant = None
                notifyPoolWaitersLocked()
                true
            } else { false }
        }
        if (released) { settleReturnedClaim(entry) }
    }

    private func drainHttp1(entry: PooledHttp2): Unit {
        synchronized(gate) {
            entry.streamSlots = None
            notifyPoolWaitersLocked()
        }
    }

    private func returnHttp1(entry: PooledHttp2, connection: HttpClientConnection, options: IOOptions): Bool {
        let (reusable, fate) = connection.poolReturnEvidence()
        var revoking = false
        let (closeHere, keep) = synchronized(gate) {
            returnLeaseLocked(entry)
            revoking = generation == Http2Generation.Revoking
            if (closed) { notifyPoolWaitersLocked(); (false, false) }
            else if (let Http1TransportEnd.Unconfirmed(_) <- fate) {
                entry.phase = Http2PoolPhase.Quarantined
                notifyPoolWaitersLocked()
                (false, false)
            }
            else if (reusable && entry.reusable && !retiring && generation == Http2Generation.Accepting &&
                !entry.epoch.sealed) {
                entry.streamSlots = Some(1)
                entry.phase = Http2PoolPhase.Serving
                notifyPoolWaitersLocked()
                (false, true)
            } else {
                let _ = claimDisposal(entry)
                (true, false)
            }
        }
        // Security replacement discards the active transport; graceful
        // retirement may still close what the caller already started.
        if (closeHere) { disposeIdle(entry, reusable && !revoking, options) }
        keep
    }

    /**
     * 平滑替换一侧 DNS，已授权的交换继续使用原传输。
     * @param resolver 新解析器。
     * @param side 源站或代理方向。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @return 发布凭据，旧代涵盖原等待者、物理连接及应用租约。
     * @throws IllegalStateException 当前状态不允许该操作。
     * @throws IllegalArgumentException 期限与时钟域不符。
     * @throws IOException 操作被停止、超时或传输失败。
     */
    public func rotateResolver(resolver: Resolver, side!: HttpDnsRoute,
        options!: IOOptions = IOOptions()): HttpResolverPublication {
        rotateResolver(resolver, side: side, mode: HttpPoolRetirementMode.Graceful, options: options)
    }

    /**
     * 替换一侧 DNS，安全替换还停止该方向仍保留的旧代工作。
     * @param resolver 新解析器。
     * @param side 源站或代理方向。
     * @param mode 平滑退役或安全替换。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @return 新代号和原解析配置退役凭据。
     * @throws IllegalStateException 当前状态不允许该操作。
     * @throws IllegalArgumentException 期限与时钟域不符。
     * @throws IOException 操作被停止、超时或传输失败。
     */
    public func rotateResolver(resolver: Resolver, side!: HttpDnsRoute, mode!: HttpPoolRetirementMode,
        options!: IOOptions = IOOptions()): HttpResolverPublication {
        options.checkActive(clock)
        if (TaskScope.current().isNone()) {
            return spawnScoped { rotateResolverOwned(resolver, side, mode, options) }.await()
        }
        rotateResolverOwned(resolver, side, mode, options)
    }

    private func rotateResolverOwned(resolver: Resolver, side: HttpDnsRoute, mode: HttpPoolRetirementMode,
        options: IOOptions): HttpResolverPublication {
        let reservation = synchronized(gate) {
            requireResolverPublicationLocked()
            resolverEpochs.reserve(side)
        }
        try { publishResolver(reservation, resolver, mode, options) }
        finally { synchronized(gate) { resolverEpochs.cancelReservation(reservation); notifyPoolWaitersLocked() } }
    }

    private func publishResolver(reservation: HttpResolverReservation, resolver: Resolver,
        mode: HttpPoolRetirementMode, options: IOOptions): HttpResolverPublication {
        let previous = reservation.current
        let route = previous.route.withResolver(resolver, side: reservation.side).resolverLeg(reservation.side)
        let security = mode == HttpPoolRetirementMode.SecurityReplacement
        let candidate = resolverEpochs.candidate(reservation, route, security: security)
        let affected = { epoch: HttpResolverEpoch =>
            if (security) { epoch.predates(candidate) } else { refEq(epoch, previous) }
        }
        let pairSelected = { epoch: HttpRequestEpoch => affected(epoch.dns) }
        // A retained generation object counts as retired only once it is
        // sealed and unpinned; a stale list row alone is not a live owner.
        let live = { epoch: HttpResolverEpoch => affected(epoch) && !epoch.retired() }
        let done = { => !resolverEpochs.anyRetired(live) }
        let own = { => resolverEpochs.anyRetired({ epoch =>
            live(epoch) && epoch.hasParticipant(Thread.currentThread.id) }) }
        let receipt = HttpPoolRetirement({ => synchronized(gate) { done() } },
            { wait => awaitConfigurationRetirement(pairSelected, own, done, wait) })
        let publication = HttpResolverPublication(candidate.generation, receipt)
        let thread = Thread.currentThread.id
        let revocation = if (security) {
            Some(Http2ConfigurationRevocation(previous.cohort, "resolver-revoke",
                finishLocked: { => resolverEpochs.endPlanning(previous, thread) }))
        } else { None<Http2ConfigurationRevocation> }
        let install = { =>
            if (security) { previous.beginPlanning(thread) }
            resolverEpochs.publish(reservation, candidate)
            resolverEpochs.cancelReservation(reservation)
        }
        let cutover = Http2ConfigurationCutover(pairSelected, { waiter => affected(waiter.resolverEpoch) },
            install, revocation, security)
        commitConfiguration(cutover, options)
        publication.recordCleanup(finishConfiguration(cutover, options))
        publication
    }

    /**
     * 在原池发布准备好的 TLS 代际，提交前先预留并固定候选；拒绝发布不替换现有配置或推进代号。
     * @param binding 匹配池角色的未使用绑定。
     * @param mode 默认平滑退役。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @return 新上下文及旧代退役凭据。
     * @throws IllegalArgumentException 绑定角色不匹配。
     * @throws IllegalStateException 当前状态不允许该操作。
     * @throws IOException 发布被停止或超时。
     */
    public func rotateTls(binding: HttpClientSecurityBinding, mode!: HttpPoolRetirementMode =
        HttpPoolRetirementMode.Graceful, options!: IOOptions = IOOptions()): HttpTlsPublication {
        options.checkActive(clock)
        if (TaskScope.current().isNone()) {
            return spawnScoped { rotateTlsOwned(binding, mode, options) }.await()
        }
        rotateTlsOwned(binding, mode, options)
    }

    private func rotateTlsOwned(binding: HttpClientSecurityBinding, mode: HttpPoolRetirementMode,
        options: IOOptions): HttpTlsPublication {
        binding.claim()
        var reserved = false
        var committed = false
        try {
            HttpClientTlsEpochs.requireRole(binding, expectedTlsRole())
            let ledger = tlsEpochs.getOrThrow({ => IllegalStateException("The client has no prepared TLS binding") })
            let previous = synchronized(gate) { requireResolverPublicationLocked(); ledger.reserve() }
            reserved = true
            let (cutover, publication, failure) = planTlsConfiguration(ledger, previous, binding, mode)
            commitConfiguration(cutover, options)
            committed = true
            let diagnostic = try { finishConfiguration(cutover, options) }
                finally { releaseReadyTls() }
            publication.recordCleanup(if (diagnostic.isSome()) { diagnostic } else { synchronized(gate) { failure() } })
            publication
        } finally {
            if (!committed) {
                if (reserved && let Some(ledger) <- tlsEpochs) {
                    synchronized(gate) { ledger.cancelReservation(); notifyPoolWaitersLocked() }
                }
                let _ = captureHttpRetirementFailure(binding.retire)
            }
        }
    }

    private func planTlsConfiguration(ledger: HttpClientTlsEpochs, previous: HttpClientTlsEpoch,
        binding: HttpClientSecurityBinding, mode: HttpPoolRetirementMode):
        (Http2ConfigurationCutover, HttpTlsPublication, () -> ?() -> Nothing) {
        if (binding.contextVersion <= previous.binding.contextVersion) {
            throw IllegalArgumentException("Prepare a newer TLS context before replacing the client binding")
        }
        let security = mode == HttpPoolRetirementMode.SecurityReplacement
        let source = if (security) { HttpConfigurationCohort() } else { previous.cohort }
        let candidate = HttpClientTlsEpoch(previous.generation + 1, binding, source)
        let affected = { epoch: HttpClientTlsEpoch =>
            if (security) { epoch.generation < candidate.generation } else { refEq(epoch, previous) }
        }
        let pairSelected = { epoch: HttpRequestEpoch =>
            if (let Some(securityEpoch) <- epoch.tls) { affected(securityEpoch) } else { false }
        }
        let done = { => !ledger.any(affected) }
        let own = { => ledger.any({ epoch =>
            affected(epoch) && epoch.hasParticipant(Thread.currentThread.id) }) }
        let failure = { => ledger.firstFailure(affected) }
        let settled = { =>
            if (let Some(raise) <- failure()) { raise() }
            done()
        }
        let receipt = HttpPoolRetirement({ => synchronized(gate) { done() } },
            { wait => awaitConfigurationRetirement(pairSelected, own, settled, wait) })
        let publication = HttpTlsPublication(candidate.generation, binding.contextVersion, receipt)
        let revocation = if (security) { Some(Http2ConfigurationRevocation(previous.cohort, "tls-revoke")) }
            else { None<Http2ConfigurationRevocation> }
        (Http2ConfigurationCutover(pairSelected, { waiter =>
            if (let Some(epoch) <- waiter.epoch.tls) { epoch.generation < candidate.generation } else { false }
        }, { => ledger.publish(candidate) }, revocation, security), publication, failure)
    }

    private func expectedTlsRole(): HttpClientSecurityRole {
        let thread = synchronized(gate) { generationRole }
        match (thread) {
            case Some(role) => role
            case None => HttpClientSecurityRole.Http2
        }
    }

    /* Acceptance, install, original-stop publication and waiter sealing happen
     * under the original pool gate. Delivery, view revocation and physical
     * retirement run outside it; a losing ticket is never delivered. */
    private func commitConfiguration(change: Http2ConfigurationCutover, options: IOOptions): Unit {
        while (true) {
            options.checkActive(clock)
            synchronized(gate) {
                requireResolverPublicationLocked()
                if (options.token.isCancellationRequested ||
                    (TaskScope.current().map { scope => scope.isCancellationRequested } ?? false)) {
                    throw IOException(IOErrorKind.Cancelled, 0)
                }
                // Staging the roster can allocate. Do it before installing
                // the candidate, but do not let a failed activation select
                // any incumbent for security disposal.
                for (entry in entries) {
                    if (!change.selects(entry.epoch)) { continue }
                    change.targets.add(entry)
                }
                change.install()
                if (change.security) {
                    for (index in 0..change.targets.size) { change.targets[index].securitySelected = true }
                }
                if (let Some(wave) <- change.revocation) {
                    wave.cohort.notificationOwner = Some(Thread.currentThread.id)
                    let _ = wave.ticket.publish()
                }
                admission.sealMatching(change.seals)
                roster.withdraw(change.selects)
                roster.clearYield(change.seals)
                notifyPoolWaitersLocked()
            }
            return
        }
        throw IllegalStateException("unreachable HTTP/2 configuration commit")
    }

    /* One owner for the post-commit work: the original stop is delivered before
     * any physical retirement, selected views lose their unread body exactly
     * once, and selected slots retire through their ordinary disposer. */
    private func finishConfiguration(change: Http2ConfigurationCutover, options: IOOptions): ?() -> Nothing {
        var failure: ?() -> Nothing = None
        try {
            if (let Some(wave) <- change.revocation) {
                failure = captureHttpRetirementFailure(wave.ticket.deliver)
            }
            // Security replacement revokes unread application bodies first; a
            // graceful publication leaves an already received body readable.
            if (change.security) {
                let views = synchronized(gate) {
                    let selected = ArrayList<Http2PooledView>()
                    for (view in pooledViews) { if (change.selects(view.epoch)) { selected.add(view) } }
                    selected
                }
                for (view in views) {
                    view.stream.wake()
                    let diagnostic = captureHttpRetirementFailure(view.stream.revokeGenerationView)
                    if (failure.isNone()) { failure = diagnostic }
                }
            }
            for (entry in change.targets) {
                let diagnostic = captureHttpRetirementFailure({ => settleSelection(entry, change, options) })
                if (failure.isNone()) { failure = diagnostic }
            }
            failure
        } finally {
            if (let Some(wave) <- change.revocation) {
                synchronized(gate) {
                    wave.cohort.notificationOwner = None
                    wave.finishLocked()
                    notifyPoolWaitersLocked()
                }
            }
        }
    }

    /* One selected slot, classified under the pool gate.
     *
     * Serving and idle slots are claimed here and retired by this caller: a
     * security selection aborts, a graceful one schedules the ordinary bounded
     * drain. A slot another owner already claimed is left to that owner; if it
     * was selected for security, its marker makes the deferred worker take the
     * escalation path at its own mode sample instead of finishing gracefully.
     * An opening slot is not this publication's start to stop. */
    private func settleSelection(entry: PooledHttp2, change: Http2ConfigurationCutover, options: IOOptions): Unit {
        let action = synchronized(gate) {
            match (entry.phase) {
                case Http2PoolPhase.Serving =>
                    if (entry.claimant.isSome()) {
                        if (change.security) { Http2SelectionAction.Escalate } else { Http2SelectionAction.Skip }
                    } else if (!change.security && entry.leases != 0) {
                        // A live response keeps its connection. Only the
                        // generation seal and the bounded drain are published;
                        // physical finish waits for the last lease.
                        let _ = queueSelectedDrain(entry)
                        Http2SelectionAction.Skip
                    } else {
                        let _ = claimDisposal(entry)
                        Http2SelectionAction.Claim
                    }
                case Http2PoolPhase.Opening =>
                    if (entry.claimant.isNone()) { Http2SelectionAction.Skip }
                    else if (change.security) { Http2SelectionAction.Escalate }
                    else { Http2SelectionAction.Skip }
                case Http2PoolPhase.Disposing =>
                    if (change.security && !entry.abortDispatched) { Http2SelectionAction.Escalate }
                    else { Http2SelectionAction.Skip }
                case Http2PoolPhase.Quarantined => Http2SelectionAction.Skip
            }
        }
        match (action) {
            case Http2SelectionAction.Claim =>
                if (change.security) { dispose(entry, graceful: false, options: options) }
                else { disposeIdle(entry, true, options) }
            case Http2SelectionAction.Escalate =>
                // Interrupt exactly this selected connection once. The worker
                // keeps its own receipt; no second disposer is created.
                let connection = synchronized(gate) {
                    if (entry.abortDispatched) { None<Http2Connection> } else {
                        entry.abortDispatched = true
                        match (entry.transport) {
                            case PooledHttpTransport.Http2(owned) => Some(owned)
                            case _ => None<Http2Connection>
                        }
                    }
                }
                if (let Some(selected) <- connection) {
                    let diagnostic = captureHttpRetirementFailure(selected.abort)
                    if (let Some(raise) <- diagnostic) { raise() }
                }
            case Http2SelectionAction.Skip => ()
        }
    }

    /* A receipt is proof only once the affected generation objects, their
     * originating attempts, physical slots and application views all settle. */
    private func awaitConfigurationRetirement(selected: (HttpRequestEpoch) -> Bool, own: () -> Bool,
        done: () -> Bool, options: IOOptions): Unit {
        if (synchronized(gate) { own() }) {
            throw IllegalStateException("HTTP/2 configuration participant cannot wait for its own retirement")
        }
        options.checkClock(clock)
        // The fast path comes first: an already settled receipt is a normal
        // observation, not a self-join, even from this callback's own thread.
        if (synchronized(gate) { done() }) { return }
        if (synchronized(gate) { notificationOwnedByCallerLocked() }) {
            throw IllegalStateException("HTTP/2 pool stop callback cannot wait for configuration retirement")
        }
        checkConfigurationReentry(selected)
        waitForPoolRetirement(options, { => done() }, afterSnapshot: observeGenerationWait)
    }

    /* A mode notifier or configuration cohort this thread still owns means the
     * wait would join its own unfinished publication, not its result. */
    private func notificationOwnedByCallerLocked(): Bool {
        let thread = Thread.currentThread
        if (let Some(sender) <- notifying && sender.id == thread.id) { return true }
        if (let Some(sender) <- generationNotifier && sender.id == thread.id) { return true }
        if (resolverEpochs.anyRetired({ epoch => epoch.cohort.notificationOwner == Some(thread.id) })) { return true }
        if (let Some(ledger) <- tlsEpochs && ledger.any({ epoch =>
            epoch.cohort.notificationOwner == Some(thread.id) || epoch.cleanupOwner == Some(thread.id)
        })) { return true }
        false
    }

    /* Self-wait is checked on the initiating thread before any join. A selected
     * slot, a reserved plan or a transferred view whose owner is this thread
     * means this publication would wait for itself. */
    private func checkConfigurationReentry(selected: (HttpRequestEpoch) -> Bool): Unit {
        synchronized(gate) {
            let thread = Thread.currentThread.id
            if (let Some(sender) <- notifying && sender.id == thread) {
                throw IllegalStateException("HTTP/2 pool stop callback cannot wait for its own notification")
            }
            if (let Some(sender) <- generationNotifier && sender.id == thread) {
                throw IllegalStateException("HTTP/2 pool retirement callback cannot wait for itself")
            }
            if (resolverEpochs.hasParticipant(thread)) {
                throw IllegalStateException("HTTP/2 route participant cannot wait for its own retirement")
            }
            if (let Some(ledger) <- tlsEpochs && ledger.any({ epoch => epoch.hasParticipant(thread) })) {
                throw IllegalStateException("HTTP/2 TLS participant cannot wait for its own retirement")
            }
            if (admission.currentThreadWaits(Thread.currentThread)) {
                throw IllegalStateException("HTTP/2 pool waiter cannot join its own notification scope")
            }
            for (entry in entries) {
                if (selected(entry.epoch)) {
                    if (let Some(owner) <- entry.claimant && owner.id == thread) {
                        throw IllegalStateException("HTTP/2 pool claimant cannot wait for its own retirement")
                    }
                }
            }
        }
    }

    private func requireResolverPublicationLocked(): Unit {
        requireGenerationStartLocked()
        if (retiring) { throw IOException(IOErrorKind.Closed, 0) }
    }

    /**
     * 停止新申请，不重置流也不拒绝已获预留的打开操作；物理退役另用 close。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @throws IllegalArgumentException 期限与时钟域不符。
     * @throws IOException 操作被停止、超时或传输失败。
     */
    public func retire(options!: IOOptions = IOOptions()): Unit {
        options.checkClock(clock)
        synchronized(gate) {
            retiring = true
            roster.seal()
            if (let Some(ledger) <- requests) { ledger.sealLocked() }
            sealTlsLocked()
            notifyPoolWaitersLocked()
        }
        retireIdle(options)
        releaseReadyTls()
    }

    /**
     * 封闭本代，重复调用共享同一凭据。平滑模式在已授权 HEADERS 后发送 NO_ERROR GOAWAY，安全替换另撤销本代视图并拆除连接；两者均等待计费项及视图实际归还。
     * @param mode 平滑退役或安全替换。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @return 本池物理退役凭据。
     * @throws IllegalArgumentException 期限与时钟域不符。
     * @throws IOException 操作被停止、超时或传输失败。
     */
    public func retireGeneration(mode: HttpPoolRetirementMode,
        options!: IOOptions = IOOptions()): HttpPoolRetirement {
        options.checkClock(clock)
        checkGenerationReentry()
        var action = Http2GenerationAction.NoAction
        var receipt: ?HttpPoolRetirement = None
        synchronized(gate) {
            match (mode) {
                case HttpPoolRetirementMode.Graceful =>
                    if (generation == Http2Generation.Accepting) {
                        generation = Http2Generation.Draining
                        retiring = true
                        roster.seal()
                        if (let Some(ledger) <- requests) { ledger.sealLocked() }
                        action = Http2GenerationAction.Drain
                        notifyPoolWaitersLocked()
                    }
                case HttpPoolRetirementMode.SecurityReplacement =>
                    if (generation != Http2Generation.Revoking) {
                        generation = Http2Generation.Revoking
                        generationRevoked.store(true)
                        retiring = true
                        roster.seal()
                        if (let Some(ledger) <- requests) { ledger.sealLocked() }
                        sealTlsLocked()
                        generationNotifier = Some(Thread.currentThread)
                        action = Http2GenerationAction.Revoke
                        notifyPoolWaitersLocked()
                    }
            }
            receipt = match (generationReceipt) {
                case Some(current) => current
                case None =>
                    let created = HttpPoolRetirement({ => synchronized(gate) { generationRetiredLocked() } },
                        { wait => awaitGeneration(wait) })
                    generationReceipt = Some(created)
                    created
            }
        }
        match (action) {
            case Http2GenerationAction.Drain => drainGeneration(options)
            case Http2GenerationAction.Revoke => revokeGeneration(options)
            case Http2GenerationAction.NoAction => ()
        }
        match (receipt) {
            case Some(value) => value
            case None => throw IllegalStateException("HTTP/2 generation receipt was not created")
        }
    }

    /* A claimant or admitted waiter cannot drive a retirement that must join
     * their own work; the callback would wait for itself. */
    private func checkGenerationReentry(): Unit { let _ = walkPoolOwners(beginClosing: false) }

    // Test-only arbitration points; production builds compile them away.
    @When[test]
    internal var beforeGrantedStartForTest: ?() -> Unit = None
    @When[test]
    private func observeGrantedStart(): Unit {
        if (let Some(pause) <- beforeGrantedStartForTest) { pause() }
    }
    @When[!test]
    private func observeGrantedStart(): Unit { () }

    @When[test]
    internal var beforeReusedHeadersForTest: ?() -> Unit = None
    @When[test]
    private func observeReusedHeaders(): Unit {
        if (let Some(pause) <- beforeReusedHeadersForTest) { pause() }
    }
    @When[!test]
    private func observeReusedHeaders(): Unit { () }

    @When[test]
    internal var beforeGenerationWaitForTest: ?() -> Unit = None
    @When[test]
    private func observeGenerationWait(): Unit {
        if (let Some(pause) <- beforeGenerationWaitForTest) { pause() }
    }
    @When[!test]
    private func observeGenerationWait(): Unit { () }

    @When[test]
    internal var beforeRevokedWireSweepForTest: ?() -> Unit = None
    @When[test]
    private func observeRevokedViews(): Unit {
        if (let Some(pause) <- beforeRevokedWireSweepForTest) { pause() }
    }
    @When[!test]
    private func observeRevokedViews(): Unit { () }

    @When[test]
    internal var beforeFirstHeadersDetachForTest: ?(Http2Stream) -> Unit = None
    @When[test]
    private func observeFirstHeadersDetach(view: Http2Stream): Unit {
        if (let Some(pause) <- beforeFirstHeadersDetachForTest) { pause(view) }
    }
    @When[!test]
    private func observeFirstHeadersDetach(_: Http2Stream): Unit { () }

    /* The disposal worker's claim is already recorded when it runs, so a test
     * can publish `close` before the worker samples its mode, or hold the
     * worker after it commits to graceful finish. Both points run outside the
     * pool gate so the latch never nests under it. */
    @When[test]
    internal var beforeDisposalModeSampleForTest: ?() -> Unit = None
    @When[test]
    private func observeDisposalModeSample(): Unit {
        if (let Some(pause) <- beforeDisposalModeSampleForTest) { pause() }
    }
    @When[!test]
    private func observeDisposalModeSample(): Unit { () }

    @When[test]
    internal var afterDisposalModeSampleForTest: Option<(Bool) -> Unit> = None<(Bool) -> Unit>
    @When[test]
    private func observeDisposalModeChosen(graceful: Bool): Unit {
        if (let Some(observe) <- afterDisposalModeSampleForTest) { observe(graceful) }
    }
    @When[!test]
    private func observeDisposalModeChosen(_: Bool): Unit { () }

    /** Waiter grants observed by tests; production builds have no waiters here. */
    @When[test]
    internal func pooledViewCountForTest(): Int64 { synchronized(gate) { pooledViews.size } }

    /* The pool claimant spans acceptance through HEADERS admission or
     * unwind. Skipping claimed slots preserves first and reused starts that
     * already won; the releasing owner drives the deferred drain. */
    private func drainGeneration(options: IOOptions): Unit {
        let eligible = synchronized(gate) {
            let selected = ArrayList<PooledHttp2>()
            for (entry in entries) {
                if (claimGenerationDrainLocked(entry)) { selected.add(entry) }
            }
            selected
        }
        try {
            for (entry in eligible) { entry.http2().queueGenerationDrain() }
        } finally { releaseReadyTls() }
        retireIdle(options)
    }

    private func claimGenerationDrainLocked(entry: PooledHttp2): Bool {
        if (closed || generation == Http2Generation.Revoking || entry.drainDispatched ||
            (generation != Http2Generation.Draining && !entry.epoch.sealed)) { return false }
        if (let PooledHttpTransport.Http2(_) <- entry.transport) {
            let ordered = match (entry.phase) {
                case Http2PoolPhase.Serving => entry.claimant.isNone()
                case Http2PoolPhase.Opening => entry.firstHeadersCommitted
                case _ => false
            }
            if (ordered) { entry.drainDispatched = true; return true }
        }
        false
    }

    private func settleReturnedClaim(entry: PooledHttp2): Unit {
        let action = synchronized(gate) {
            if (closed || entry.claimant.isSome()) { Http2GenerationAction.NoAction }
            else if (generation == Http2Generation.Revoking && let Http2PoolPhase.Serving <- entry.phase) {
                let _ = claimDisposal(entry)
                Http2GenerationAction.Revoke
            } else if (claimGenerationDrainLocked(entry)) { Http2GenerationAction.Drain }
            else { Http2GenerationAction.NoAction }
        }
        // A failed cleanup continues to hold its physical entry and is
        // observable by close; never replace an admission's original cause.
        match (action) {
            case Http2GenerationAction.Revoke => let _ = captureHttpRetirementFailure({ => dispose(entry) })
            case Http2GenerationAction.Drain =>
                let _ = captureHttpRetirementFailure({ =>
                    entry.http2().queueGenerationDrain()
                    retireIdle(IOOptions())
                })
            case Http2GenerationAction.NoAction =>
                if (synchronized(gate) { (generation == Http2Generation.Draining || entry.epoch.sealed) &&
                    entry.leases == 0 }) {
                    let _ = captureHttpRetirementFailure({ => retireIdle(IOOptions()) })
                }
        }
    }

    /* Security replacement: the latch already denied new starts and delivery.
     * Revoke every registered application view first, so a fully received
     * unread body cannot survive the wire abort, then abort and join the owned
     * connections. Physical charges stay where they are until their owners
     * close; the receipt therefore completes only after those views return. */
    private func revokeGeneration(options: IOOptions): Unit {
        var primary: ?() -> Nothing = None
        try {
            let views = synchronized(gate) { pooledViews.toArray() }
            for (view in views) { view.stream.wake() }
            primary = captureHttpRetirementFailure(lifetime.cancel)
            for (view in views) {
                let failure = captureHttpRetirementFailure(view.stream.revokeGenerationView)
                if (primary.isNone()) { primary = failure }
            }
            observeRevokedViews()
            // Each still-eligible entry is claimed and aborted exactly once.
            // An entry another owner already claimed is left to that owner; an
            // unconfirmed/quarantined entry stays charged and is never retried,
            // so this loop terminates and the receipt stays withheld instead.
            let interrupting = captureHttpRetirementFailure(interruptGenerationDisposals)
            if (primary.isNone()) { primary = interrupting }
            while (true) {
                let next: ?PooledHttp2 = synchronized(gate) {
                    var selected: ?PooledHttp2 = None
                    for (entry in entries) {
                        match (entry.phase) {
                            case Http2PoolPhase.Serving | Http2PoolPhase.Opening =>
                                if (entry.claimant.isNone()) { selected = Some(claimDisposal(entry)); break }
                            case _ => ()
                        }
                    }
                    selected
                }
                if (let Some(entry) <- next) {
                    let result = captureHttpRetirementFailure({ => dispose(entry) })
                    if (primary.isNone()) { primary = result }
                } else { break }
            }
        } finally {
            synchronized(gate) { generationNotifier = None; notifyPoolWaitersLocked() }
            releaseReadyTls()
        }
        if (let Some(raise) <- primary) { raise() }
    }

    private func interruptGenerationDisposals(): Unit {
        let connections = synchronized(gate) {
            let pending = ArrayList<Http2Connection>()
            for (entry in entries) {
                if (let Http2PoolPhase.Disposing <- entry.phase &&
                    let PooledHttpTransport.Http2(connection) <- entry.transport && !entry.abortDispatched) {
                    pending.add(connection)
                    entry.abortDispatched = true
                }
            }
            pending
        }
        var primary: ?() -> Nothing = None
        for (connection in connections) {
            let failure = captureHttpRetirementFailure(connection.abort)
            if (primary.isNone()) { primary = failure }
        }
        if (let Some(raise) <- primary) { raise() }
    }
    /* A receipt is proof only after every charged physical entry, application
     * view, and claimed notification/join owner has really settled. An
     * outstanding admission watcher is an owner whose detach has not returned,
     * so it withholds the receipt too. */
    private func generationRetiredLocked(): Bool {
        if (generationRetired) { return true }
        if (generation == Http2Generation.Accepting || !entries.isEmpty() || !pooledViews.isEmpty() ||
            notifying.isSome() || generationNotifier.isSome() || admission.watchedCount() != 0 ||
            resolverEpochs.hasPins() || (tlsEpochs.map { ledger => ledger.current.isSome() ||
                ledger.any({ _ => true }) } ?? false)) {
            return false
        }
        generationRetired = true
        true
    }

    private func awaitGeneration(options: IOOptions): Unit {
        options.checkClock(clock)
        if (synchronized(gate) { generationRetiredLocked() }) { return }
        checkGenerationReentry()
        waitForPoolRetirement(options, { =>
            if (let Some(raise) <- tlsEpochs.flatMap { ledger => ledger.firstFailure({ _ => true }) }) { raise() }
            generationRetiredLocked()
        }, afterSnapshot: observeGenerationWait)
    }

    // `ready` only reads pool-owned state. Sample caller clock and stops
    // outside the pool gate, then revalidate before waiting.
    private func waitForPoolRetirement(options: IOOptions, ready: () -> Bool,
        afterSnapshot!: () -> Unit = { => () }): Unit {
        options.withStopNotifications<Unit>(clock, wakeRetirementObservers, { =>
            while (true) {
                let epoch = synchronized(gate) {
                    if (ready()) { return }
                    generationWakeEpoch
                }
                afterSnapshot()
                options.checkActive(clock)
                synchronized(gate) {
                    if (ready()) { return }
                    if (epoch == generationWakeEpoch) { gate.wait() }
                }
            }
        })
    }

    private func wakeRetirementObservers(): Unit {
        synchronized(gate) { generationWakeEpoch++; notifyPoolWaitersLocked() }
    }

    /* The start arbitration point. A grant that reaches here only after the
     * seal lost is rolled back by its owner and never starts a dial. */
    private func requireResolverStart(epoch: HttpResolverEpoch, options: IOOptions): Unit {
        options.checkActive(clock)
        synchronized(gate) { requireResolverStartLocked(epoch) }
    }

    private func requireResolverStartLocked(epoch: HttpResolverEpoch): Unit {
        if (epoch.sealed) { throw HttpResolverLegSealed() }
    }

    /**
     * 主动驱动空闲检查，不拨号或启动计时器，探测失败的连接不再复用。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @return 本次产生的健康检查结果数组。
     * @throws IllegalArgumentException 期限与时钟域不符。
     * @throws IOException 操作被停止、超时或传输失败。
     */
    public func pollHealth(options!: IOOptions = IOOptions()): Array<Http2HealthPoll> {
        options.checkActive(clock)
        if (healthPolicy.isNone()) { return [] }
        let serving = synchronized(gate) {
            let ready = ArrayList<Http2Connection>()
            for (entry in entries) {
                if (let Http2PoolPhase.Serving <- entry.phase && let PooledHttpTransport.Http2(conn) <- entry.transport) {
                    ready.add(conn)
                }
            }
            ready
        }
        Array<Http2HealthPoll>(serving.size, { index => serving[index].pollHealth(options: options).getOrThrow() })
    }

    /**
     * 读取逻辑请求计数，不含地址、目标或字段值。
     * @return 未配置请求策略时为 None，否则为当前快照。
     */
    public func requestSnapshot(): ?HttpRequestSnapshot {
        requests.map { ledger => ledger.snapshot() }
    }

    /**
     * 读取物理连接池和流租约统计。
     * @return 各连接阶段、流占用和等待数的快照。
     */
    public func observationSnapshot(): Http2PoolSnapshot {
        synchronized(gate) {
            let now = clock.now()
            var connecting: Int64 = 0
            var reusable: Int64 = 0
            var draining: Int64 = 0
            var quarantined: Int64 = 0
            var leases: Int64 = 0
            var slots: Int64 = 0
            for (entry in entries) {
                leases += entry.leases
                match (entry.phase) {
                    case Http2PoolPhase.Opening => connecting++
                    case Http2PoolPhase.Disposing => draining++
                    case Http2PoolPhase.Quarantined => quarantined++
                    case Http2PoolPhase.Serving =>
                        if (entry.reusable && !entry.epoch.sealed && !closed && !retiring &&
                            !entry.yielding && !entry.expired(now, policy) &&
                            let Some(room) <- entry.streamSlots) {
                            reusable++
                            if (entry.claimant.isNone()) { slots += room }
                        } else { draining++ }
                }
            }
            Http2PoolSnapshot(connecting, reusable, draining, quarantined, leases, slots, admission.queuedCount())
        }
    }

    /**
     * 停止接纳并等待池拥有的连接完成物理退役。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @throws IllegalStateException 试图从自身回调等待退役。
     * @throws IllegalArgumentException 期限与时钟域不符。
     * @throws IOException 操作被停止、超时或传输失败。
     */
    public func close(options!: IOOptions = IOOptions()): Unit {
        options.checkClock(clock)
        let stopFailure = if (walkPoolOwners(beginClosing: true)) {
            try { captureHttpRetirementFailure(lifetime.cancel) }
            finally { synchronized(gate) { notifying = None; notifyPoolWaitersLocked() } }
        } else { None<() -> Nothing> }
        let terminalFailure = captureHttpRetirementFailure(
            { => options.withStopNotifications(clock, wakeRetirementObservers, { => closeEntries(options) }) })
        releaseReadyTls()
        let tlsFailure = synchronized(gate) { tlsEpochs.flatMap { ledger => ledger.firstFailure({ _ => true }) } }
        if (let Some(raise) <- terminalFailure) { raise() }
        if (let Some(raise) <- tlsFailure) { raise() }
        if (let Some(raise) <- stopFailure) { raise() }
    }

    // Check H1 exchange/terminal callback ownership without nesting monitors.
    // A new H1 connection or a physical-slot change invalidates the walk.
    private func walkPoolOwners(beginClosing!: Bool): Bool {
        let thread = Thread.currentThread
        var seen = UInt64.Max
        var index: Int64 = 0
        while (true) {
            let transport: PooledHttpTransport = synchronized(gate) {
                if (let Some(sender) <- notifying && sender.id == thread.id) {
                    throw IllegalStateException("HTTP pool stop callback cannot wait for its own notification")
                }
                if (let Some(sender) <- generationNotifier && sender.id == thread.id) {
                    throw IllegalStateException("HTTP pool retirement callback cannot wait for itself")
                }
                if (admission.currentThreadWaits(thread) || resolverEpochs.hasParticipant(thread.id)) {
                    throw IllegalStateException("HTTP pool participant cannot wait for its own retirement")
                }
                if (let Some(ledger) <- tlsEpochs) {
                    if (ledger.any({ epoch => epoch.hasParticipant(thread.id) })) {
                        throw IllegalStateException("HTTP pool TLS participant cannot wait for its own retirement")
                    }
                }
                if (seen != rosterVersion) { seen = rosterVersion; index = 0 }
                if (index == entries.size) {
                    if (!beginClosing) { return false }
                    if (closed) { return false }
                    notifying = Some(thread)
                    closed = true
                    retiring = true
                    roster.seal()
                    if (let Some(ledger) <- requests) { ledger.sealLocked() }
                    sealTlsLocked()
                    notifyPoolWaitersLocked()
                    return true
                }
                let entry = entries[index]
                index++
                if (let Some(owner) <- entry.claimant && owner.id == thread.id) {
                    throw IllegalStateException("HTTP pool claimant cannot close itself")
                }
                entry.transport
            }
            match (transport) {
                case PooledHttpTransport.Http1(connection) => connection.checkPoolCloseReentry()
                case PooledHttpTransport.Http2(connection) => connection.checkRetirementWaitAllowed()
                case _ => ()
            }
        }
        throw IllegalStateException("unreachable HTTP pool close")
    }

    /* Full close seals the current TLS ledger so its binding can retire once
     * the last real use returns. This is not the security cutover. */
    private func sealTlsLocked(): Unit {
        if (let Some(ledger) <- tlsEpochs) {
            ledger.closing.store(true)
            ledger.seal()
        }
    }

    private func closeEntries(options: IOOptions): Unit {
        var failed: ?ArrayList<PooledHttp2> = None
        var first: ?() -> Nothing = None
        while (let Some(entry) <- nextDisposal(options, failed)) {
            try { dispose(entry) }
            catch (failure: Exception) {
                if (failed.isNone()) { failed = Some(ArrayList<PooledHttp2>()) }
                failed.getOrThrow().add(entry)
                if (first.isNone()) { first = Some({ => throw failure }) }
            } catch (failure: Error) {
                if (failed.isNone()) { failed = Some(ArrayList<PooledHttp2>()) }
                failed.getOrThrow().add(entry)
                if (first.isNone()) { first = Some({ => throw failure }) }
            }
        }
        if (let Some(raise) <- first) { raise() }
    }

    private func nextDisposal(options: IOOptions, failed: ?ArrayList<PooledHttp2>): ?PooledHttp2 {
        while (true) {
            let mark = synchronized(gate) {
                let (pending, next) = claimNextDisposalLocked(failed)
                if (!pending || next.isSome()) { return next }
                generationWakeEpoch
            }
            observeGenerationWait()
            options.checkActive(clock)
            synchronized(gate) {
                let (pending, next) = claimNextDisposalLocked(failed)
                if (!pending || next.isSome()) { return next }
                if (generationWakeEpoch == mark) { gate.wait() }
            }
        }
        throw IllegalStateException("unreachable pool disposal")
    }

    private func claimNextDisposalLocked(failed: ?ArrayList<PooledHttp2>): (Bool, ?PooledHttp2) {
        var pending = false
        for (entry in entries) {
            if (let Some(skipped) <- failed && skipped.any({ candidate => refEq(entry, candidate) })) { continue }
            pending = true
            if (entry.claimant.isNone()) { return (true, Some(claimDisposal(entry))) }
        }
        (pending, None)
    }

    /**
     * 中止池内连接和进行中的交换。
     */
    public func abort(): Unit { close() }

    private func acquire(origin: HttpOrigin, epoch: HttpRequestEpoch, fresh: Bool, options: IOOptions): Http2PoolPlan {
        while (true) {
            let version = synchronized(gate) { admissionVersion }
            let now = clock.now()
            options.checkActive(clock)
            let waiter = synchronized(gate) {
                if (version != admissionVersion) { continue }
                requirePoolAdmission(epoch, options)
                if (admission.queuedCount() == 0 || policy.group.isSome()) {
                    roster.updateYield(now)
                    if (roster.ownsTurn(origin, None, now) && let Some(choice) <- roster.plan(origin, epoch, fresh, now)) {
                        return admit(choice, Http2PoolIntent(origin, epoch, fresh, now), options, None)
                    }
                }
                if (admission.watchedCount() >= policy.maximumWaiters) { throw IOException(IOErrorKind.Busy, 0) }
                let pending = Http2PoolWaiter(origin, epoch, fresh)
                admission.beginWatch(pending, policy.group, options)
                pending
            }
            try {
                return options.withStopNotifications(clock, { =>
                    synchronized(gate) { waiter.withdrawReclaimTicket(); notifyPoolWaitersLocked() }
                }, { => waitForPoolPlan(waiter, options) })
            } catch (error: Exception) { returnUnobserved(waiter.granted); throw error }
              catch (error: Error) { returnUnobserved(waiter.granted); throw error }
            finally { synchronized(gate) { admission.detach(waiter); notifyPoolWaitersLocked() } }
        }
        throw IllegalStateException("unreachable HTTP/2 acquisition")
    }

    private func requirePoolAdmission(epoch: HttpRequestEpoch, options: IOOptions): Unit {
        if (retiring) { throw IOException(IOErrorKind.Closed, 0) }
        requireEpochAdmission(epoch)
        checkPoolAdmission(policy.group, options)
    }

    private func waitForPoolPlan(waiter: Http2PoolWaiter, options: IOOptions): Http2PoolPlan {
        var queued = false
        try {
            while (true) {
                let version = synchronized(gate) { admissionVersion }
                let now = clock.now()
                options.checkActive(clock)
                let observed = synchronized(gate) {
                    if (version != admissionVersion) { continue }
                    requirePoolAdmission(waiter.epoch, options)
                    roster.updateYield(now)
                    let position = if (queued) { Some(waiter) } else { None<Http2PoolWaiter> }
                    if (roster.ownsTurn(waiter.origin, position, now) &&
                        let Some(choice) <- roster.plan(waiter.origin, waiter.epoch, waiter.fresh, now)) {
                        let intent = Http2PoolIntent(waiter.origin, waiter.epoch, waiter.fresh, now)
                        let claimed = admit(choice, intent, options, waiter.groupTicket)
                        if (let Http2PoolPlan.ResourceReclaim(_) <- claimed) { waiter.groupTicket = None }
                        admission.grant(waiter, claimed)
                        return claimed
                    }
                    if (!queued) {
                        admission.enqueue(waiter)
                        queued = true
                        roster.updateYield(now)
                        notifyPoolWaitersLocked()
                    }
                    if (let Some(group) <- policy.group) { group.version() } else { gate.wait(); continue }
                }
                if (let Some(group) <- policy.group) { group.waitForChange(observed) }
            }
            throw IllegalStateException("unreachable HTTP/2 pool wait")
        } finally {
            synchronized(gate) {
                admission.leaveQueue(waiter)
                roster.clearYield({ owner => refEq(owner, waiter) })
                notifyPoolWaitersLocked()
            }
        }
    }

    private func returnUnobserved(plan: ?Http2PoolPlan): Unit {
        if (let Some(claim) <- plan) {
            match (claim) {
                case Http2PoolPlan.Dial(entry) => let _ = abandonOpening(entry)
                case Http2PoolPlan.Open(entry) =>
                    synchronized(gate) { entry.claimant = None; returnLeaseLocked(entry); notifyPoolWaitersLocked() }
                    settleReturnedClaim(entry)
                case Http2PoolPlan.Reclaim(entry, _) =>
                    synchronized(gate) {
                        entry.claimant = None
                        entry.replacement = None
                        entry.phase = Http2PoolPhase.Serving
                        notifyPoolWaitersLocked()
                    }
                    settleReturnedClaim(entry)
                case Http2PoolPlan.ResourceReclaim(batch) =>
                    synchronized(gate) {
                        roster.endReclaim(batch)
                        for (entry in batch.victims) {
                            entry.claimant = None
                            entry.phase = Http2PoolPhase.Serving
                        }
                        notifyPoolWaitersLocked()
                    }
                    for (entry in batch.victims) { settleReturnedClaim(entry) }
            }
        }
    }

    private func admit(choice: Http2PoolChoice, intent: Http2PoolIntent, options: IOOptions,
        ticket: ?HttpAdmissionTicket): Http2PoolPlan {
        admissionVersion++
        if (let Http2PoolChoice.Open(entry) <- choice) {
            if (let Some(waiter) <- ticket) { waiter.claim(options) }
            entry.claimant = Some(Thread.currentThread)
            entry.leases++
            pinEpoch(intent.epoch)
            return Http2PoolPlan.Open(entry)
        }
        let next = intent.opening()
        if (let Some(group) <- policy.group && group.metered) {
            if (let Some(batch) <- roster.prepare(next, options, ticket)) {
                for (victim in batch.victims) { let _ = claimDisposal(victim) }
                return Http2PoolPlan.ResourceReclaim(batch)
            }
        } else {
            if (let Some(waiter) <- ticket) { waiter.claim(options) }
            if (let Http2PoolChoice.Reclaim(old) <- choice) {
                old.replacement = Some(next)
                let _ = claimDisposal(old)
                return Http2PoolPlan.Reclaim(old, next)
            }
        }
        installOpening(next)
        Http2PoolPlan.Dial(next)
    }

    private func installOpening(entry: PooledHttp2): Unit {
        let previous = entries.size
        try { entries.add(entry) }
        finally {
            if (previous == entries.size && let Some(charge) <- entry.resourceCharge) { charge.release() }
        }
        pinOpening(entry)
        rosterVersion++
    }

    private func claimIdleForRequest(origin: HttpOrigin, options: IOOptions,
        now: MonotonicInstant): ?HttpIdleBatch {
        requireGenerationStartLocked()
        let key = HttpResourceKey(origin, resolverEpochs.forOrigin(origin).openingRoute)
        if (let Some(victims) <- roster.requestVictims(origin, key, now, options)) {
            let batch = physicalBatch(victims, options)
            for (entry in victims) { let _ = claimDisposal(entry) }
            notifyPoolWaitersLocked()
            return Some(batch)
        }
        None<HttpIdleBatch>
    }

    private func physicalBatch(victims: Array<PooledHttp2>, options: IOOptions): HttpIdleBatch {
        HttpIdleBatch(Array<() -> Unit>(victims.size, { index =>
            let entry = victims[index]
            { =>
                disposeIdle(entry, true, options)
                synchronized(gate) {
                    if (entry.resourceCharge.isSome()) {
                        throw IllegalStateException("HTTP/2 idle connection did not retire")
                    }
                }
            }
        }))
    }

    private func reclaimResources(batch: Http2ResourceReclamation, options: IOOptions): Unit {
        try {
            batch.run(physicalBatch(batch.victims, options), clock, options)
            let next = batch.replacement
            options.checkActive(clock)
            synchronized(gate) {
                requirePoolAdmission(next.epoch, options)
                roster.chargeReplacement(next, options, batch.ticket)
                installOpening(next)
            }
        } finally {
            if (!batch.started) { returnUnobserved(Some(Http2PoolPlan.ResourceReclaim(batch))) }
            else { synchronized(gate) { roster.endReclaim(batch); notifyPoolWaitersLocked() } }
        }
    }

    // The physical roster and the checkout each hold the pair independently.
    private func pinOpening(entry: PooledHttp2): Unit {
        pinEpoch(entry.epoch) // physical roster
        pinEpoch(entry.epoch) // checkout
    }

    private func pinEpoch(epoch: HttpRequestEpoch): Unit {
        epoch.dns.pin()
        if (let Some(security) <- epoch.tls) { security.pin() }
    }

    private func unpinEpoch(epoch: HttpRequestEpoch): Unit {
        resolverEpochs.unpin(epoch.dns)
        if (let Some(security) <- epoch.tls) { security.unpin() }
    }

    /* Both roster and checkout pins are gone on this slot, so a sealed binding
     * it held may retire now. Deferred disposal uses the same call. */
    private func releaseBindingsFor(entry: PooledHttp2): Unit {
        if (entry.epoch.tls.isSome()) { releaseReadyTls() }
    }

    private func openFirst(entry: PooledHttp2, request: Http2OutgoingRequest, proxyPlan: ?Http1ProxyRequest,
        options: IOOptions, evidence: ?Http1AttemptEvidence, fence: HttpConfigurationFence): Http2Stream {
        try {
            // Both captured cohort stops wake a dial, DNS wait or TLS handshake
            // already in flight. The original-token checks stay at the commit
            // points; this only ends the wait and keeps the charge until real
            // cleanup completes.
            let view = options.withAdditionalCancellation(lifetime.token, { outer => fence.withWake(outer, { active =>
                active.checkActive(clock)
                let metered = policy.group.map { group => group.metered } ?? false
                let needsReceipt = metered || entry.origin.isSecure || proxyPlan.isSome() || entry.epoch.tls.isSome()
                let intermediate = if (needsReceipt) {
                    Some(HttpAssemblyRetirement(trackOpeningAbort: metered || entry.epoch.tls.isSome(),
                        trackTcp: metered || entry.epoch.tls.isSome()))
                } else { None<HttpAssemblyRetirement> }
                synchronized(gate) { entry.intermediate = intermediate }
                let route = entry.epoch.openingRoute
                let duplex = if (let Some(security) <- entry.epoch.tls) {
                    let opening = HttpPreparedTlsOpening(security, intermediate.getOrThrow(), fence)
                    let selection = route.selectPreparedTls(entry.origin, active, proxyPlan, opening,
                        HttpLimits(), 8192)
                    intermediate.getOrThrow().finishOpening()
                    match (selection) {
                        case HttpAuthenticatedSelection.Http2(authenticated) => authenticated
                        case HttpAuthenticatedSelection.Http1(_) =>
                            throw HttpAssemblyException(HttpAssemblyErrorCode.SecureRouteUnavailable,
                                "The prepared HTTP/2 binding authenticated HTTP/1.1")
                    }
                } else {
                    route.assembleHttp2(entry.origin, proxyPlan, intermediate, active, evidence: evidence)
                }
                startFirst(entry, duplex, request, active, proxyPlan, options.token, fence)
            }) })
            settle(entry, view, options)
            return view
        } catch (error: Exception) {
            let retired = abandonOpening(entry)
            if (retired && let Some(attempt) <- evidence) { attempt.confirmAssemblyRetirement() }
            throw error
        } catch (error: Error) { let _ = abandonOpening(entry); throw error }
    }
    private func startFirst(entry: PooledHttp2, duplex: HttpDuplex, request: Http2OutgoingRequest,
        options: IOOptions, proxy: ?Http1ProxyRequest, caller: CancellationToken,
        fence: HttpConfigurationFence): Http2Stream {
        // Work that already started may finish a graceful drain, but a
        // security replacement never gets a fresh protocol task.
        synchronized(gate) { entry.wire = Some(duplex.resource) }
        requireGenerationCommitment()
        let origin = entry.origin
        let proxyIdentity = proxy.map { plan => plan.selectedProxy.getOrThrow().endpoint.identity }
        let owner = Http2OutboundOwner(origin.host.toAsciiLower(), origin.port, origin.isSecure, proxy: proxyIdentity)
        let connection = Http2Connection(Http2ConnectionRole.Client, duplex, limits, connectionLimits,
            poolWake: Some({ => refreshSlots(entry) }),
            features: Http2ConnectionFeatures.Client(healthPolicy, None, Some((outboundLedger, owner))))
        if (let Some(charge) <- entry.resourceCharge) {
            connection.resourceKey = Some(charge.key)
            connection.openingCharge = Some<Http2StreamActivation>(charge)
        }
        if (let Some(config) <- policy.requests && let Some(observer) <- config.observer) {
            let id = observer.nextProtocolId()
            if (id > 0) { connection.observationId = Some(id) }
        }
        synchronized(gate) {
            entry.transport = PooledHttpTransport.Http2(connection)
            rosterVersion++
        }
        connection.startPooled(options, fence)
        if (let Some(group) <- policy.group) { connection.awaitPooledReady(group, options, caller) }
        else { connection.awaitReady(options: options) }
        connection.requirePeerConnectCapability(request)
        awaitFirstStream(entry, connection, request, options, caller, fence)
    }

    private func awaitFirstStream(entry: PooledHttp2, connection: Http2Connection, request: Http2OutgoingRequest,
        options: IOOptions, caller: CancellationToken, fence: HttpConfigurationFence): Http2Stream {
        options.withStopNotifications(clock, wake, { =>
            while (true) {
                awaitFirstSlot(connection, options, caller)
                if (let Some(view) <- connection.tryOpenPooledRequest(request, options, caller: caller,
                    authority: Some(fence), group: policy.group)) {
                    return prepareFirstView(entry, connection, view)
                }
                // SETTINGS may have removed the slot. A new wait needs a new ticket.
                refreshSlots(entry)
            }
            throw IllegalStateException("unreachable first HTTP/2 stream wait")
        })
    }

    private func awaitFirstSlot(connection: Http2Connection, options: IOOptions, caller: CancellationToken): Unit {
        var ticket: ?HttpAdmissionTicket = None
        try {
            while (true) {
                let version = synchronized(gate) { admissionVersion }
                options.checkActive(clock)
                let observed = synchronized(gate) {
                    if (version != admissionVersion) { continue }
                    if (closed) { throw IOException(IOErrorKind.Closed, 0) }
                    let slots = connection.poolStreamSlots().getOrThrow({ => IOException(IOErrorKind.Closed, 0) })
                    if (let Some(group) <- policy.group) {
                        group.check(options, caller: caller)
                        if (slots > 0) { return }
                        if (ticket.isNone()) { ticket = Some(group.register(options, caller: caller)) }
                        group.version()
                    } else {
                        if (slots > 0) { return }
                        gate.wait()
                        continue
                    }
                }
                if (let Some(group) <- policy.group) { group.waitForChange(observed) }
            }
        } finally { if (let Some(active) <- ticket) { active.leave() } }
    }

    private func prepareFirstView(entry: PooledHttp2, connection: Http2Connection, view: Http2Stream): Http2Stream {
        let drains = synchronized(gate) {
            entry.openingView = Some(view)
            entry.firstHeadersCommitted = true
            claimGenerationDrainLocked(entry)
        }
        if (drains) { connection.queueGenerationDrain() }
        observeFirstHeadersDetach(view)
        view
    }

    private func openExisting(entry: PooledHttp2, request: Http2OutgoingRequest, options: IOOptions,
        fence: HttpConfigurationFence): ?Http2Stream {
        var view: ?Http2Stream = None
        var delivered = false
        try {
            // Last start authority for a reused connection. The pool latch and
            // the captured pair are read under the pool monitor, before any
            // HEADERS is committed; the connection re-reads the same fence at
            // its own queue commit.
            synchronized(gate) {
                requireGenerationStartLocked()
                requireEpochAdmission(entry.epoch)
            }
            observeReusedHeaders()
            let connection = entry.http2()
            let offered = connection.tryOpenPooledRequest(request, options, authority: Some(fence),
                group: policy.group)
            if (let Some(created) <- offered) {
                view = Some(created)
                settle(entry, created, options)
                delivered = true
            } else { refreshSlots(entry) }
            view
        } finally {
            if (!delivered) {
                // A cancelled observer keeps its original cause. If reset
                // also fails, the connection gate no longer admits streams.
                if (let Some(stream) <- view) {
                    try { stream.abort() } catch (_: Exception) {} catch (_: Error) {}
                }
                synchronized(gate) { entry.claimant = None; returnLeaseLocked(entry); notifyPoolWaitersLocked() }
                settleReturnedClaim(entry)
            }
        }
    }

    /* Last publication gate for a strict pooled stream and for the first
     * stream of the adaptive/opening path. Registers the actual application
     * view, not just a count; the record stays until that view's own close.
     * Security replacement denies publication here. The stream gate is never
     * nested under the pool gate: a waiter that wakes under the stream gate
     * may take the pool wake path. */
    private func settle(entry: PooledHttp2, stream: Http2Stream, options: IOOptions): Unit {
        refreshSlots(entry)
        let view = Http2PooledView(stream, entry.epoch)
        let retirement = Http2EpochRelease(gate, resolverEpochs, entry.epoch, { => releaseReadyTls() })
        stream.trackPooledView(epochFence(entry.epoch, pool: generationRevoked), { close => retirement.run(close) },
            { releaseOptions =>
                let sweep = synchronized(gate) {
                    if (!view.published) { return }
                    view.published = false
                    removePooledView(view)
                    returnLeaseLocked(entry)
                    notifyPoolWaitersLocked()
                    (retiring || !entry.reusable || entry.epoch.sealed) && !closed && entry.leases == 0
                }
                if (sweep) { retireIdle(releaseOptions) }
            })
        synchronized(gate) {
            if (closed) { throw IOException(IOErrorKind.Closed, 0) }
            if (generation == Http2Generation.Revoking) { throw IOException(IOErrorKind.Closed, 0) }
            // The captured pair is the delivery authority. A security stop
            // that won while this stream sat unregistered denies publication;
            // the caller retires the view and returns its lease.
            requireEpochDelivery(entry.epoch)
            options.checkActive(clock)
            pooledViews.add(view)
            view.published = true
            entry.openingView = None
            entry.phase = Http2PoolPhase.Serving
            entry.idleSince = None
            entry.claimant = None
            notifyPoolWaitersLocked()
        }
        settleReturnedClaim(entry)
    }

    private func removePooledView(view: Http2PooledView): Unit {
        for (index in 0..pooledViews.size) {
            if (refEq(pooledViews[index], view)) { pooledViews.remove(at: index); return }
        }
    }

    private func requireGenerationStartLocked(): Unit {
        if (closed) { throw IOException(IOErrorKind.Closed, 0) }
        if (generation != Http2Generation.Accepting) { throw IOException(IOErrorKind.Closed, 0) }
    }

    /* Already started work may finish a graceful drain; only a security
     * replacement refuses it new protocol tasks. */
    private func requireGenerationCommitment(): Unit {
        synchronized(gate) {
            if (closed || generation == Http2Generation.Revoking) {
                throw IOException(IOErrorKind.Closed, 0)
            }
        }
    }

    private func returnLeaseLocked(entry: PooledHttp2): Unit {
        entry.leases--
        unpinEpoch(entry.epoch)
        entry.pinsReturned = true
        if (entry.leases == 0) {
            // A lifetime crossed while leased is not a new idle period.
            // Seal reuse under the pool gate; physical retirement runs outside it.
            let now = clock.now()
            entry.idleSince = Some(now)
            if (entry.expired(now, policy)) { entry.reusable = false }
        }
    }

    private func abandonOpening(entry: PooledHttp2): Bool {
        let view = synchronized(gate) {
            let provisional = entry.openingView
            entry.openingView = None
            provisional
        }
        // A peer-ended view may already have left the wire registry. It must
        // return its detached DATA before the opening refunds its charge.
        if (let Some(stream) <- view) { let _ = captureHttpRetirementFailure(stream.abort) }
        synchronized(gate) {
            if (entry.leases != 0) { entry.leases = 0; unpinEpoch(entry.epoch); entry.pinsReturned = true }
            entry.phase = Http2PoolPhase.Disposing
        }
        let retired = captureHttpRetirementFailure({ => dispose(entry) }).isNone()
        releaseBindingsFor(entry)
        retired
    }

    private func claimDisposal(entry: PooledHttp2): PooledHttp2 {
        entry.claimant = Some(Thread.currentThread)
        entry.phase = Http2PoolPhase.Disposing
        entry
    }

    private func retireIdle(options: IOOptions): Unit {
        let terminalSweep = synchronized(gate) { generation == Http2Generation.Draining }
        let pending: ?ArrayList<Http2DnsDisposal> = if (terminalSweep) { Some(ArrayList<Http2DnsDisposal>()) } else { None }
        var reentry: ?() -> Nothing = None
        while (true) {
            let candidate = synchronized(gate) {
                if (closed) { return }
                var selected: ?PooledHttp2 = None
                for (entry in entries) {
                    if (entry.leases != 0 || entry.claimant.isSome() ||
                        (!retiring && entry.reusable && !entry.epoch.sealed)) { continue }
                    match (entry.phase) {
                        case Http2PoolPhase.Serving => selected = Some(claimDisposal(entry)); break
                        case _ => ()
                    }
                }
                selected
            }
            if (let Some(entry) <- candidate) {
                if (let Some(tasks) <- pending) {
                    let denied = disposalReentry(entry)
                    if (reentry.isNone()) { reentry = denied }
                    tasks.add(startDnsDisposal(entry))
                } else {
                    let graceful = synchronized(gate) { generation != Http2Generation.Revoking }
                    disposeIdle(entry, graceful, options)
                }
            } else { break }
        }
        if (let Some(raise) <- reentry) { raise() }
        if (let Some(tasks) <- pending) {
            for (task in tasks) { awaitDnsDisposal(task, options) }
        }
    }

    private func disposeIdle(entry: PooledHttp2, graceful: Bool, options: IOOptions): Unit {
        // Never finish a transport under an active application lease.
        if (graceful && synchronized(gate) { entry.leases != 0 }) {
            let _ = queueSelectedDrain(entry)
            return
        }
        if (!graceful || !synchronized(gate) { generation == Http2Generation.Draining || entry.epoch.sealed }) {
            dispose(entry, graceful: graceful, options: options)
            return
        }
        let reentry = disposalReentry(entry)
        let cleanup = startDnsDisposal(entry)
        if (let Some(raise) <- reentry) { raise() }
        awaitDnsDisposal(cleanup, options)
    }

    /* One local NO_ERROR GOAWAY behind already authorized HEADERS. The entry
     * keeps its claim ownership contract: no disposal is claimed here, so the
     * live lease still finishes its own response and returns normally. */
    private func queueSelectedDrain(entry: PooledHttp2): Bool {
        if (entry.drainDispatched) { return false }
        if (let PooledHttpTransport.Http2(connection) <- entry.transport) {
            let ordered = match (entry.phase) {
                case Http2PoolPhase.Serving => entry.claimant.isNone() || entry.firstHeadersCommitted
                case Http2PoolPhase.Opening => entry.firstHeadersCommitted
                case _ => false
            }
            if (ordered) { entry.drainDispatched = true; connection.queueGenerationDrain(); return true }
        }
        false
    }

    private func disposalReentry(entry: PooledHttp2): ?() -> Nothing {
        // Check on the initiating thread, never in the worker it could block.
        captureHttpRetirementFailure({ =>
            match (entry.transport) {
                case PooledHttpTransport.Http2(connection) => connection.checkRetirementWaitAllowed()
                case PooledHttpTransport.Http1(connection) => connection.checkPoolCloseReentry()
                case _ => ()
            }
        })
    }

    private func awaitDnsDisposal(cleanup: Http2DnsDisposal, options: IOOptions): Unit {
        waitForPoolRetirement(options, { => cleanup.finished }, afterSnapshot: observeGenerationWait)
        if (let Some(raise) <- cleanup.failure) { raise() }
    }

    private func startDnsDisposal(entry: PooledHttp2): Http2DnsDisposal {
        var started = false
        try {
            let cleanup = Http2DnsDisposal()
            let _ = spawnScopedAfterDrain<Unit>({ =>
                // The entry is already claimed by the initiating sweep, so this
                // point cannot be taken by an explicit close; the worker takes
                // the claim and samples the mode in one critical section.
                observeDisposalModeSample()
                let graceful = synchronized(gate) {
                    entry.claimant = Some(Thread.currentThread)
                    // A security selection that landed before this sample is
                    // sampled as such; nothing is inferred from a notification.
                    !closed && generation != Http2Generation.Revoking && !entry.securitySelected
                }
                observeDisposalModeChosen(graceful)
                cleanup.failure = captureHttpRetirementFailure({ =>
                    dispose(entry, graceful: graceful, options: IOOptions(token: lifetime.token), owned: Some(cleanup))
                })
            }, { =>
                synchronized(gate) {
                    settleDisposalLocked(entry, cleanup.retired, None, false)
                    cleanup.finished = true
                    notifyPoolWaitersLocked()
                }
                releaseBindingsFor(entry)
            })
            started = true
            cleanup
        } finally {
            if (!started) {
                synchronized(gate) { settleDisposalLocked(entry, false, None, true); notifyPoolWaitersLocked() }
            }
        }
    }

    // The caller exclusively owns this entry until the terminal receipt, even
    // when it is no longer a usable connection. Never evict an unretired fd.
    private func dispose(entry: PooledHttp2, graceful!: Bool = false, replacement!: ?PooledHttp2 = None,
        options!: IOOptions = IOOptions(), owned!: ?Http2DnsDisposal = None): Unit {
        var retired = false
        var completed = false
        let attempt = Http2DisposalAttempt()
        try {
            match (entry.transport) {
                case PooledHttpTransport.Http2(connection) =>
                    try { disposeHttp2(entry, connection, graceful, options, owned.isSome(), attempt) }
                    finally {
                        if (connection.retirementConfirmed()) {
                            confirmSelectedTerminal(entry)
                            retired = confirmedIntermediate(entry)
                        }
                    }
                case PooledHttpTransport.Http1(connection) =>
                    if (graceful && owned.isNone()) {
                        attempt.beforeTerminal = true
                        options.checkActive(connection.clock)
                        attempt.beforeTerminal = false
                    }
                    let failure = captureHttpRetirementFailure({ =>
                        if (graceful && !(owned.isSome() && lifetime.token.isCancellationRequested)) {
                            connection.close(options: options)
                        }
                        else { connection.discard(options: options) }
                    })
                    if (let Http1TransportEnd.Retired <- connection.awaitPoolTransportFate()) {
                        confirmSelectedTerminal(entry)
                        if (failure.isSome()) { retired = confirmedIntermediate(entry) }
                    }
                    if (let Some(raise) <- failure) { raise() }
                case _ =>
                    if (let Some(wire) <- entry.wire) {
                        let failure = captureHttpRetirementFailure({ =>
                            wire.abort()
                            requireHttpTransportRetired(wire)
                        })
                        if (let Some(raise) <- failure) {
                            if (confirmedHttpStreamRetirement(wire)) {
                                confirmSelectedTerminal(entry)
                                retired = confirmedIntermediate(entry)
                            }
                            raise()
                        }
                    }
            }
            if (let Some(opening) <- entry.intermediate) { opening.abandon() }
            retired = true
            completed = true
        } finally {
            if (let Some(opening) <- entry.intermediate) { opening.finishOpening() }
            try {
                if (let Some(cleanup) <- owned) {
                    cleanup.retired = retired
                } else {
                    settleDisposal(entry, retired, if (completed) { replacement } else { None },
                        attempt.beforeTerminal, options)
                }
            } finally { releaseBindingsFor(entry) }
        }
    }

    private func disposeHttp2(entry: PooledHttp2, connection: Http2Connection, graceful: Bool,
        options: IOOptions, owned: Bool, attempt: Http2DisposalAttempt): Unit {
        var earlyFailure: ?() -> Nothing = None
        let boundedDrain = synchronized(gate) {
            generation == Http2Generation.Draining || entry.epoch.sealed
        }
        if (graceful) {
            if (boundedDrain || connection.poolStreamSlots().isSome()) {
                if (!owned) {
                    attempt.beforeTerminal = true
                    options.checkActive(connection.clock)
                    attempt.beforeTerminal = false
                }
                if (boundedDrain) { connection.queueGenerationDrain() }
                else {
                    try { connection.queueLocalGoAway() }
                    catch (_: Http2WriteQueueFullException) { earlyFailure = captureHttpRetirementFailure(connection.abort) }
                }
            }
        } else { earlyFailure = captureHttpRetirementFailure(connection.abort) }
        if (let Some(raise) <- earlyFailure && !connection.hasTransportDisposalReceipt()) { raise() }
        let failure = captureHttpRetirementFailure({ =>
            if (owned) { finishDnsConnection(connection, options) }
            else {
                attempt.beforeTerminal = graceful
                connection.finishForPool(options, attempt.beginTerminal)
            }
        })
        if (let Some(raise) <- earlyFailure) { raise() }
        if (let Some(raise) <- failure) { raise() }
    }

    private func finishDnsConnection(connection: Http2Connection, options: IOOptions): Unit {
        let failure = captureHttpRetirementFailure({ => connection.finish(options: options) })
        let recovery = if (lifetime.token.isCancellationRequested && !connection.retirementConfirmed()) {
            captureHttpRetirementFailure({ => abortAndJoinDisposal(connection) })
        } else { None<() -> Nothing> }
        if (let Some(raise) <- failure) { raise() }
        if (let Some(raise) <- recovery) { raise() }
    }

    private func abortAndJoinDisposal(connection: Http2Connection): Unit {
        let abortFailure = captureHttpRetirementFailure(connection.abort)
        let joinFailure = if (abortFailure.isNone() || connection.hasTransportDisposalReceipt()) {
            captureHttpRetirementFailure({ => connection.finish() })
        } else { None<() -> Nothing> }
        if (let Some(raise) <- abortFailure) { raise() }
        if (let Some(raise) <- joinFailure) { raise() }
    }

    private func settleDisposal(entry: PooledHttp2, retired: Bool, replacement: ?PooledHttp2,
        beforeTerminal: Bool, options: IOOptions): Unit {
        if (retired && let Some(next) <- replacement && let Some(group) <- policy.group) {
            var authorized = false
            try {
                options.checkActive(clock)
                synchronized(gate) {
                    requireGenerationStartLocked()
                    requireEpochAdmission(next.epoch)
                    group.check(options)
                    authorized = true
                    settleDisposalLocked(entry, true, replacement, beforeTerminal)
                    notifyPoolWaitersLocked()
                }
            } finally {
                if (!authorized) {
                    synchronized(gate) {
                        settleDisposalLocked(entry, true, None, beforeTerminal)
                        notifyPoolWaitersLocked()
                    }
                }
            }
            return
        }
        let handoff = synchronized(gate) {
            if (!retired && beforeTerminal && (generation == Http2Generation.Draining || entry.epoch.sealed) &&
                !closed && generation != Http2Generation.Revoking) {
                entry.replacement = None
                true
            } else {
                settleDisposalLocked(entry, retired, replacement, beforeTerminal)
                notifyPoolWaitersLocked()
                false
            }
        }
        if (handoff) { let _ = startDnsDisposal(entry) }
        else if (!retired && beforeTerminal) { settleReturnedClaim(entry) }
    }

    private func settleDisposalLocked(entry: PooledHttp2, retired: Bool, replacement: ?PooledHttp2,
        beforeTerminal: Bool): Unit {
        if (!retired) {
            entry.replacement = None
            entry.phase = if (beforeTerminal) { Http2PoolPhase.Serving } else { Http2PoolPhase.Quarantined }
            entry.claimant = None
            return
        }
        if (let Some(charge) <- entry.resourceCharge) {
            charge.release()
            entry.resourceCharge = None
        }
        for (index in 0..entries.size) {
            if (!refEq(entry, entries[index])) { continue }
            if (let Some(next) <- replacement) { entries[index] = next; pinOpening(next) }
            else { entries.remove(at: index) }
            unpinEpoch(entry.epoch)
            entry.pinsReturned = true
            rosterVersion++
            return
        }
    }

    private func confirmSelectedTerminal(entry: PooledHttp2): Unit {
        if (let Some(opening) <- entry.intermediate) { opening.confirmSelectionRetired() }
    }

    private func confirmedIntermediate(entry: PooledHttp2): Bool {
        if (let Some(opening) <- entry.intermediate) {
            return captureHttpRetirementFailure(opening.abandon).isNone()
        }
        true
    }

    private func refreshSlots(entry: PooledHttp2): Unit {
        let (generation, transport) = synchronized(gate) {
            entry.refreshGeneration++
            (entry.refreshGeneration, entry.transport)
        }
        if (let PooledHttpTransport.Http2(connection) <- transport) {
            let slots = connection.poolStreamSlots()
            synchronized(gate) {
                if (generation == entry.refreshGeneration) { entry.streamSlots = slots }
                notifyPoolWaitersLocked()
            }
        }
    }

    private func notifyPoolWaitersLocked(): Unit {
        admissionVersion++
        gate.notifyAll()
        if (let Some(group) <- policy.group) { group.signal() }
    }

    private func wake(): Unit { synchronized(gate) { notifyPoolWaitersLocked() } }
}
