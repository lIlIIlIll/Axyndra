/*
 * Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea,
 * src/internal/http2/client_connection.cj, src/internal/http2/server_connection.cj
 * and the graceful-close state from src/internal/http2/health_close.cj, under
 * Apache-2.0. Modified for Oros: final package `oros.http`; the reader and the
 * writer run as managed tasks in the caller's explicit `TaskScope`, the
 * transport is the public `DirectReader`/`DirectWriter`/`DirectResource` triple,
 * and connection pooling, ALPN negotiation and push delivery are absent.
 *
 * A client writes the connection preface and its initial SETTINGS
 * before any other byte; a server consumes the 24-byte magic, then requires the
 * peer's first frame to be a non-ACK SETTINGS. Nothing here upgrades an
 * HTTP/1.1 connection or negotiates a protocol.
 */
package oros.http

import std.collection.ArrayList
import std.sync.{AtomicBool, Monitor}
import oros.bytes.ByteView
import oros.concurrent.{CancellationToken, ScopeTask, spawnScoped}
import oros.http.h2.{
    HpackDecoder,
    HpackEncodingDraft,
    HpackEncoder,
    HpackFieldEncoding,
    HpackHeaderField,
    Http2ConnectionCompletion,
    Http2ConnectionPhase,
    Http2ConnectionReceiveResult,
    Http2ConnectionRole,
    Http2DataClaim,
    Http2ConnectionStateMachine,
    Http2ErrorCode,
    Http2ErrorScope,
    Http2ProtocolException,
    Http2Frame,
    Http2FlowController,
    Http2GoAway,
    Http2HeaderBlock,
    Http2Limits,
    Http2ReceiveAdmission,
    Http2SettingsSnapshot,
    Http2StreamId,
    Http2StreamRegistry,
    Http2StreamLimitException,
    Http2StreamStateMachine,
    Http2StreamTerminationRegistry,
    decodeHttp2RstStream,
    encodeHttp2RstStream,
    http2FrameTypeCode,
    initialHttp2Settings
}
import oros.io.{IOErrorKind, IOException, IOOptions}
import oros.time.Clock


/**
 * 在先验 TCP 或已认证 h2 通道上运行单个 HTTP/2 连接。启动时在调用方 TaskScope 中各创建一个读写任务，最终须收尾并等待两者。流控信用、逻辑流、待写字节分别计量，不借用 TCP 主机额度。
 */
public class Http2Connection {
    /**
     * 记录本端担任的客户端或服务端角色。
     * @return 本端担任的客户端或服务端角色。
     */
    public let role: Http2ConnectionRole
    private let duplex: HttpDuplex
    private let limits: Http2Limits
    private let connectionLimits: Http2ConnectionLimits
    private let machine: Http2ConnectionStateMachine
    private let registry: Http2StreamRegistry
    private let flow: Http2FlowController
    private let encoder: HpackEncoder
    private let decoder: HpackDecoder
    private let writer: Http2WriteScheduler
    private let terminations: Http2StreamTerminationRegistry
    private let gate = Monitor()
    private let poolWake: ?() -> Unit
    private let serverGeneration: ?HttpServerGeneration
    private let clientOutboundOwner: ?Http2OutboundOwner
    // Assigned by the pool before publication, stable across stream reuse.
    var observationId: ?Int64 = None
    // Stable owner key for pooled stream charges; standalone connections leave it unset.
    var resourceKey: ?HttpResourceKey = None
    var openingCharge: ?Http2StreamActivation = None
    private let bufferLedger: ?Http2OutboundLedger
    private let health: ?Http2HealthWatch
    private let allowExtendedConnect: Bool
    private let wireSlots: Int64
    private let outgoingPushes: ?Http2LocalPushes
    private let incomingPushes: ?Http2PeerPushes
    private let streams = ArrayList<Http2Stream>()
    private var readerTask: ?ScopeTask<Http2ConnectionCompletion> = None
    private var readerOwner: ?Thread = None
    private var writerTask: ?ScopeTask<Http2WriteSchedulerState> = None
    private var startClaimed = false
    private var startupOwner: ?Thread = None
    private var started = false
    private var finishRequested = false
    private let resetAbortPending = AtomicBool(false)
    private var localDrain = Http2LocalDrain.Accepting
    // One-way pool generation seal: no stream starts after it, while every
    // already admitted stream keeps running against the same connection.
    private var generationSealed = false
    private var joinedRetirement = false
    private var goAwaySeen: ?Http2GoAway = None<Http2GoAway>
    private var peerTerminated = false
    private var preReadyReadFailure: ?IOException = None
    private var peerReady = false
    private var peerExtendedConnect = false
    // Only published parents reset before the disabling SETTINGS ACK qualify
    // for an in-flight promise. Skipped local IDs never qualify.
    private let preAckParentResets = ArrayList<UInt32>()
    // Only IDs actually published (not merely allocated). Together with the
    // active list and initiator parity these classify closed vs idle in O(1).
    private var publishedLocal = 0u32
    private var publishedPeer = 0u32

    /**
     * 读取本端设置的当前快照。
     * @return 本端设置的当前快照。
     */
    public prop localSettings: Http2SettingsSnapshot { get() { machine.localSettings } }
    /**
     * 读取已获知的对端设置快照。
     * @return 已获知的对端设置快照。
     */
    public prop peerSettings: Http2SettingsSnapshot { get() { machine.peerSettings } }
    /**
     * 读取连接协议状态机的当前阶段。
     * @return 连接协议状态机的当前阶段。
     */
    public prop phase: Http2ConnectionPhase { get() { machine.phase } }
    /**
     * 读取连接处理任务是否在运行。
     * @return 连接处理任务是否在运行。
     */
    public prop isRunning: Bool { get() { synchronized(gate) { readerTask.isSome() } } }
    /**
     * 读取用于检查连接操作期限的时钟。
     * @return 用于检查连接操作期限的时钟。
     */
    public prop clock: Clock { get() { writer.clock } }

    internal init(
        role: Http2ConnectionRole,
        duplex: HttpDuplex,
        limits: Http2Limits,
        connectionLimits: Http2ConnectionLimits, poolWake!: ?() -> Unit = None,
        features!: Http2ConnectionFeatures = Http2ConnectionFeatures.Client(None, None, None)
    ) {
        this.poolWake = poolWake
        let (healthPolicy, extended, allowsPush, receivePush, generation, outbound, clientOwner) = match (features) {
            case Http2ConnectionFeatures.Client(health, reception, shared) =>
                let (ledger, owner) = match (shared) {
                    case Some((bound, key)) => (Some(bound), Some(key))
                    case None => (None<Http2OutboundLedger>, None<Http2OutboundOwner>)
                }
                (health, false, false, reception, None<HttpServerGeneration>, ledger, owner)
            case Http2ConnectionFeatures.Server(config, generation) =>
                (config.healthPolicy, config.allowExtendedConnect, config.allowPush, None<Http2PushReception>, generation,
                    generation.map { permit => permit.outboundLedger() }, None<Http2OutboundOwner>)
        }
        serverGeneration = generation
        clientOutboundOwner = clientOwner
        bufferLedger = outbound
        allowExtendedConnect = extended
        if (let Some(reception) <- receivePush && (connectionLimits.maxPushesPerRequest == 0u32 ||
            reception.maxPendingPerRequest > connectionLimits.maxConcurrentPushes)) {
            throw IllegalArgumentException("HTTP/2 Push receive limits exceed configured capacity")
        }
        let pushLimit = if (allowsPush || receivePush.isSome()) { connectionLimits.maxConcurrentPushes } else { 0u32 }
        if (pushLimit > UInt32.Max - limits.maxConcurrentStreams) {
            throw IllegalArgumentException("HTTP/2 flow stream capacity overflow")
        }
        wireSlots = Int64(min(limits.maxConcurrentStreams, connectionLimits.maxConcurrentStreams)) + Int64(pushLimit)
        outgoingPushes = if (allowsPush) { Some(Http2LocalPushes(pushLimit)) } else { None<Http2LocalPushes> }
        incomingPushes = if (let Some(reception) <- receivePush) { Some(Http2PeerPushes(reception)) }
            else { None<Http2PeerPushes> }
        this.role = role
        this.duplex = duplex
        this.limits = limits
        this.connectionLimits = connectionLimits
        machine = Http2ConnectionStateMachine(role, limits: limits)
        registry = Http2StreamRegistry(role, limits: limits)
        flow = Http2FlowController(limits: limits, maximumStreams: limits.maxConcurrentStreams + pushLimit)
        encoder = HpackEncoder(limits: limits)
        decoder = HpackDecoder(limits: limits)
        terminations = Http2StreamTerminationRegistry(limits.maxConcurrentStreams)
        health = if (let Some(policy) <- healthPolicy) { Some(Http2HealthWatch(duplex.clock, policy)) }
            else { None<Http2HealthWatch> }
        writer = Http2WriteScheduler(duplex.writer, limits, connectionLimits, Some(duplex.resource), duplex.clock, outbound)
    }

    /**
     * 创建待启动的 HTTP/2 客户端连接。
     * @param duplex 交由连接终止的双向传输。
     * @param limits 帧格式限制，默认 Http2Limits()。
     * @param connectionLimits 每连接限制，默认 Http2ConnectionLimits()。
     * @param healthPolicy 健康检查策略，默认关闭。
     * @param pushReception 客户端推送接收策略，默认不接收。
     * @return 调用 start 后使用的客户端连接。
     */
    public static func client(
        duplex: HttpDuplex,
        limits!: Http2Limits = Http2Limits(),
        connectionLimits!: Http2ConnectionLimits = Http2ConnectionLimits(),
        healthPolicy!: ?Http2HealthPolicy = None, pushReception!: ?Http2PushReception = None
    ): Http2Connection {
        Http2Connection(Http2ConnectionRole.Client, duplex, limits, connectionLimits,
            features: Http2ConnectionFeatures.Client(healthPolicy, pushReception, None))
    }

    /**
     * 创建待启动的 HTTP/2 服务端连接。
     * @param duplex 接管的双向传输。
     * @param limits 帧格式限制，默认 Http2Limits()。
     * @param configuration 接收和能力配置，默认 Http2ServerConfiguration()。
     * @param generation 接纳代际，默认不绑定。
     * @return 服务端连接，尚未启动读取任务。
     */
    public static func server(
        duplex: HttpDuplex,
        limits!: Http2Limits = Http2Limits(),
        configuration!: Http2ServerConfiguration = Http2ServerConfiguration(),
        generation!: ?HttpServerGeneration = None
    ): Http2Connection {
        Http2Connection(Http2ConnectionRole.Server, duplex, limits, configuration.connectionLimits,
            features: Http2ConnectionFeatures.Server(configuration, generation))
    }

    private func admissionState(): HttpServerGenerationState {
        if (let Some(permit) <- serverGeneration) { permit.state() } else { HttpServerGenerationState.Accepting }
    }

    func serverGenerationRevoked(): Bool { admissionState() == HttpServerGenerationState.Revoked }

    /**
     * 在启动预算内写前言及 SETTINGS 并发布作用域读写任务；启动期限与取消不延续到连接整个生命期。成功后须 finish 或 abort 并等待收尾。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @throws IllegalStateException 当前状态不允许该操作。
     * @throws IllegalArgumentException 期限与时钟域不符。
     * @throws IOException 操作被停止、超时或传输失败。
     */
    public func start(options!: IOOptions = IOOptions()): Unit {
        startOwned(options, None)
    }

    /* A pooled opening carries the original combined configuration authority.
     * A refusal before the first preface byte writes nothing at all; one that
     * loses to an already accepted prefix keeps exactly that progress. */
    internal func startPooled(options: IOOptions, authority: HttpConfigurationFence): Unit {
        startOwned(options, Some(authority))
    }

    private func startOwned(options: IOOptions, authority: ?HttpConfigurationFence): Unit {
        options.checkClock(clock)
        synchronized(gate) {
            if (startClaimed) { throw IllegalStateException("HTTP/2 connection was already started") }
            if (finishRequested || serverGenerationRevoked()) { throw IOException(IOErrorKind.Closed, 0) }
            startClaimed = true
            startupOwner = Some(Thread.currentThread)
        }
        try {
            options.checkActive(clock)
            if (admissionState() == HttpServerGenerationState.Revoked) { throw IOException(IOErrorKind.Closed, 0) }
            // Before the first preface byte: nothing has been written or
            // published, so the original stops deny the opening outright.
            if (let Some(fence) <- authority) { fence.requireOpen() }
            let peerLimit = if (incomingPushes.isSome()) { connectionLimits.maxConcurrentPushes }
                else { connectionLimits.maxConcurrentStreams }
            let initial = initialHttp2Settings(role, limits, enableConnectProtocol: allowExtendedConnect,
                enablePush: incomingPushes.isSome(), maximumConcurrentStreams: peerLimit)
            let preface = machine.start(settings: initial)
            registry.updateLocalMaxConcurrentStreams(min(limits.maxConcurrentStreams, peerLimit))
            writePreface(preface, options, authority)
            let onWritten = if (let Some(watch) <- health) { watch.outbound(); Some(watch.outbound) }
                else { None<() -> Unit> }
            synchronized(gate) {
                try { options.checkActive(clock) }
                catch (error: IOException) { throw error.rebasedTransfer(preface.size) }
                // A stop published while the preface was on the wire denies
                // protocol-task publication and keeps the accepted prefix.
                if (let Some(fence) <- authority && fence.revoked()) {
                    throw IOException(IOErrorKind.Closed, preface.size)
                }
                let admission = admissionState()
                if (finishRequested || admission == HttpServerGenerationState.Revoked) {
                    throw IOException(IOErrorKind.Closed, preface.size)
                }
                if (admission == HttpServerGenerationState.Draining || localDrain.sealed()) {
                    queueDrainLocked(reserved: true)
                }
                writerTask = Some(spawnScoped {
                    try { writer.runOwned(onWritten: onWritten, onResetClaimed: poolWake, generation: serverGeneration) }
                    finally { signalPool() }
                })
                readerTask = Some(spawnScoped { runReader(IOOptions()) })
                started = true
            }
        } catch (error: Exception) {
            retireFailedStart()
            throw error
        } catch (error: Error) {
            retireFailedStart()
            throw error
        }
        finally {
            synchronized(gate) { startupOwner = None; gate.notifyAll() }
        }
    }

    private func retireFailedStart(): Unit {
        // Preserve the originating exception/progress. An explicit finish
        // can still obtain the actual abort receipt if retirement was refused.
        let _ = machine.finish(code: Http2ErrorCode.InternalError, reason: "HTTP/2 startup failed")
        try {
            abort()
            if (let Some(task) <- synchronized(gate) { writerTask }) { let _ = task.await() }
        } catch (_: Exception) {} catch (_: Error) {}
    }

    /**
     * 等待连接达到可用状态或停止接纳。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @throws IllegalStateException 尚未启动。
     * @throws IllegalArgumentException 期限与时钟域不符。
     * @throws IOException 操作被停止、超时或传输失败。
     */
    public func awaitReady(options!: IOOptions = IOOptions()): Unit {
        options.withStopNotifications(clock, { => synchronized(gate) { gate.notifyAll() } }, { =>
            synchronized(gate) {
                while (true) {
                    options.checkActive(clock)
                    if (readyLocked()) { break }
                    gate.wait()
                }
            }
        })
    }

    private func readyLocked(): Bool {
        requireStartedLocked()
        let drained = goAwaySeen.isSome() || localDrain.sealed()
        if (drained || peerTerminated) {
            if (!drained && let Some(failure) <- preReadyReadFailure) { throw failure }
            throw IOException(IOErrorKind.Closed, "HTTP/2 peer stopped accepting streams")
        }
        peerReady
    }

    // The physical opening bounds this wait. SETTINGS and termination signal the pool.
    func awaitPooledReady(group: HttpAdmissionGroup, options: IOOptions, caller: CancellationToken): Unit {
        options.withStopNotifications(clock, group.signal, { =>
            while (true) {
                let observed = group.version()
                options.checkActive(clock)
                if (synchronized(gate) { readyLocked() }) { return }
                group.check(options, caller: caller)
                group.waitForChange(observed)
            }
        })
    }

    private func writePreface(bytes: Array<Byte>, options: IOOptions, authority: ?HttpConfigurationFence): Unit {
        var offset: Int64 = 0
        let view = ByteView(bytes)
        while (offset < bytes.size) {
            let count = try {
                if (let Some(fence) <- authority) {
                    options.checkActive(clock)
                    fence.requireOpen()
                }
                duplex.writer.write(view.slice(offset, bytes.size - offset), options: options)
            } catch (error: IOException) {
                if (error.transferred > bytes.size - offset) {
                    throw IOException(IOErrorKind.Faulted, offset, causes: [error])
                }
                if (offset == 0) { throw error }
                throw error.rebasedTransfer(offset + error.transferred)
            }
            if (count <= 0 || count > bytes.size - offset) {
                throw IOException(IOErrorKind.Faulted, "HTTP/2 transport returned invalid write progress", transferred: offset)
            }
            offset += count
        }
    }

    private func runReader(options: IOOptions): Http2ConnectionCompletion {
        synchronized(gate) { readerOwner = Some(Thread.currentThread) }
        try {
            let handler = InboundHandler(this)
            let admission: ?Http2ReceiveAdmission = if (bufferLedger.isSome()) { Some(handler) } else { None }
            Http2ConnectionReader(duplex.reader, machine, handler, terminations, limits: limits, admission: admission)
                .runOwned(options, { => writer.gracefulTransportCloseClaimed() }, receive: Some(receiveWireFrame),
                    onReadFailure: Some(handler.recordReadFailure))
        } finally { synchronized(gate) { readerOwner = None } }
    }

    // Previous frames have already been dispatched. Do not create budget rows
    // for idle, closed, reserved, or revoked streams. Dispatch still validates
    // the entire frame, including omitted DATA, against the wire state.
    internal func admitReceivedData(id: Http2StreamId, length: UInt64): ?Http2DataClaim {
        synchronized(gate) {
            if (let Some(ledger) <- bufferLedger && let Some(stream) <- findStreamLocked(id) &&
                !stream.isReservedPush() && stream.canRetainReceivedData() &&
                let Some(owner) <- stream.outboundOwner) {
                return ledger.tryReceive(owner, length)
            }
            None
        }
    }

    private func receiveWireFrame(frame: Http2Frame): Http2ConnectionReceiveResult {
        if (http2FrameTypeCode(frame.header.frameType) != 4u8) { return machine.receive(frame) }
        if (frame.header.flags.isAck()) {
            synchronized(gate) {
                let result = machine.receive(frame)
                flow.updateLocalInitialWindowSize(machine.localSettings.initialWindowSize)
                return result
            }
        }
        writer.withPeerAckSlot(Http2AckSlot.Settings, { =>
            synchronized(gate) {
                let result = if (outgoingPushes.isSome()) {
                    writer.arbitratePeerPushSettings({ => machine.receive(frame) })
                } else { machine.receive(frame) }
                if (let Some(update) <- result.appliedSettings) {
                    flow.applyPeerSettings(update)
                    registry.updatePeerMaxConcurrentStreams(update.peer.maxConcurrentStreams)
                    encoder.updatePeerTableCapacity(UInt64(update.peer.headerTableSize))
                    if (writer.enqueuePeerAck(update.ack, activation: openingCharge).isNone()) { return result }
                    openingCharge = None
                    peerReady = true
                    peerExtendedConnect = update.peer.enableConnectProtocol
                    gate.notifyAll()
                }
                result
            }
        })
    }

    // ---- outbound streams ------------------------------------------------

    /**
     * 打开本地流并写入请求头；须消费响应或关闭流，否则连接会继续为其缓冲。
     * @param method 非 CONNECT 请求方法。
     * @param scheme 目标方案。
     * @param authority 目标主机和端口。
     * @param path 请求路径及查询。
     * @param regular 普通字段名值对，默认空数组。
     * @param endStreamOnHeaders 是否随头结束本地发送，默认否。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @return 拥有本次读写方向的流。
     * @throws IllegalArgumentException 方法为 CONNECT 或请求字段无效。
     * @throws IllegalStateException 不是已启动的客户端连接。
     * @throws Http2StreamLimitException 并发流额度耗尽。
     * @throws Http2WriteQueueFullException 写入队列容量不足。
     * @throws IOException 打开、等待或写入失败。
     */
    public func openRequest(
        method: String,
        scheme: String,
        authority: String,
        path: String,
        regular!: Array<(String, String)> = [],
        endStreamOnHeaders!: Bool = false,
        options!: IOOptions = IOOptions()
    ): Http2Stream {
        options.checkActive(writer.clock)
        if (!isHttp2ClientRole(role)) { throw IllegalStateException("Only an HTTP/2 client opens requests") }
        if (method == "CONNECT") { throw IllegalArgumentException("use Http2Connection.connect for a logical tunnel") }
        let fields = encodeHttp2RequestFields(method, scheme, authority, path, regular)
        openPreparedRequest(Http2OutgoingRequest(method, fields, endStreamOnHeaders), options)
    }

    /**
     * 发送 CONNECT 并保留发送方向，等待隧道建立结果。
     * @param target 普通或扩展隧道目标。
     * @param regular 普通字段名值对，默认空数组。
     * @param options 仅适用于握手，默认 IOOptions()。
     * @return 隧道或拒绝响应，两者均须关闭流。
     * @throws IllegalStateException 角色不符或连接尚未就绪。
     * @throws IllegalArgumentException 目标或请求字段不合法。
     * @throws IllegalArgumentException 期限与时钟域不符。
     * @throws IOException 操作被停止、超时或传输失败。
     */
    public func connect(target: Http2ConnectTarget, regular!: Array<(String, String)> = [],
        options!: IOOptions = IOOptions()): Http2ConnectResult {
        options.checkActive(clock)
        if (!isHttp2ClientRole(role)) { throw IllegalStateException("Only an HTTP/2 client opens tunnels") }
        awaitHttp2Connect(openPreparedConnect(http2ConnectRequest(target, regular), options), options)
    }

    func openPreparedConnect(request: Http2OutgoingRequest, options: IOOptions): Http2Stream {
        if (!isHttp2ClientRole(role)) { throw IllegalStateException("Only an HTTP/2 client opens tunnels") }
        awaitReady(options: options)
        openPreparedRequest(request, options)
    }

    /**
     * 执行一次健康检查，不启动计时器，探测票据交由普通写入器处理。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @return 未配置策略时为 None，否则为本轮状态及可选探测票据。
     * @throws IllegalStateException 未启动连接。
     * @throws IllegalArgumentException 期限与时钟域不符。
     * @throws IOException 操作被停止、超时或传输失败。
     */
    public func pollHealth(options!: IOOptions = IOOptions()): ?Http2HealthPoll {
        options.checkActive(clock)
        if (let Some(watch) <- health) {
            let observed = synchronized(gate) {
                if (!started && !finishRequested) { throw IllegalStateException("HTTP/2 connection has not started") }
                if (peerTerminated || finishRequested || localDrain.sealed() || goAwaySeen.isSome()) { watch.close() }
                watch.poll(writer)
            }
            if (observed.state == Http2HealthState.Unhealthy) { signalPool() }
            return Some(observed)
        }
        None<Http2HealthPoll>
    }

    @When[test]
    internal func preparedHeaderSlotsForTest(): Int64 { writer.reservedSlotsForTest() }

    @When[test]
    internal func streamRegistryCountForTest(): Int64 { registry.activeCount }

    internal func poolStreamSlots(): ?Int64 {
        synchronized(gate) {
            if (!started || !peerReady || finishRequested || generationSealed || peerTerminated ||
                localDrain.sealed() || goAwaySeen.isSome()) { return None<Int64> }
            if (let Some(watch) <- health && !watch.usable()) { return None<Int64> }
            match (machine.phase) {
                case Http2ConnectionPhase.Open => ()
                case _ => return None<Int64>
            }
            match (writer.state) {
                case Http2WriteSchedulerState.Open =>
                    Some(max(0, min(Int64(registry.peerMaxConcurrentStreams) - registry.activeLocalCount, freeWireSlots())))
                case _ => None<Int64>
            }
        }
    }

    // Called under the pool gate before an idle connection can be reclaimed.
    // Stale registry entries and promised pushes are conservatively retained.
    func permitsIdleReclaim(): Bool {
        synchronized(gate) {
            // A drained or GOAWAY connection is a victim, not a reuse candidate.
            if (!started || !peerReady || !streams.isEmpty() || registry.activeCount != 0) { return false }
            if (let Some(pushes) <- outgoingPushes && pushes.hasOutstanding()) { return false }
            if (let Some(pushes) <- incomingPushes &&
                (pushes.hasOutstanding() || pushes.retiredParents.count() != 0)) { return false }
            // Pre-ACK reset IDs only classify late promises on a connection
            // without a push consumer. They do not own application resources.
            true
        }
    }

    /**
     * 查看是否已确认退役并完成等待。
     * @return 收尾确认完成时为真。
     */
    public func retirementConfirmed(): Bool { synchronized(gate) { joinedRetirement } }

    /**
     * 检查当前调用是否能安全等待该连接退役。
     * @throws IllegalStateException 启动、读写任务或终止回调试图等待自身。
     */
    public func checkRetirementWaitAllowed(): Unit {
        writer.checkTerminalReentry()
        synchronized(gate) {
            let thread = Thread.currentThread
            if (let Some(owner) <- startupOwner && owner.id == thread.id) {
                throw IllegalStateException("HTTP/2 startup cannot join itself")
            }
            if (let Some(owner) <- readerOwner && owner.id == thread.id) {
                throw IllegalStateException("HTTP/2 connection reader cannot join itself")
            }
        }
    }

    // Only a pool can install this notification; call outside the connection gate.
    private func signalPool(): Unit {
        if (let Some(wake) <- poolWake) { wake() }
    }

    internal func requirePeerConnectCapability(request: Http2OutgoingRequest): Unit {
        if (!request.usesExtendedConnect) { return }
        synchronized(gate) { requirePeerConnectLocked() }
    }

    private func requirePeerConnectLocked(): Unit {
        if (!peerExtendedConnect) {
            throw IllegalStateException("HTTP/2 peer did not enable extended CONNECT")
        }
    }

    private func openPreparedRequest(request: Http2OutgoingRequest, options: IOOptions): Http2Stream {
        options.checkActive(writer.clock)
        try {
            synchronized(gate) {
                requireStartedLocked()
                if (request.usesExtendedConnect) { requirePeerConnectLocked() }
                reapEndedLocked()
                if (freeWireSlots() == 0) { throw Http2StreamLimitException("HTTP/2 wire stream capacity is exhausted") }
                let state = machine.openLocalStream(registry, endStream: request.ends)
                publishRequestLocked(state, request, options)
            }
        } finally { retireFailedReset() }
    }

    internal func tryOpenPooledRequest(request: Http2OutgoingRequest, options: IOOptions,
        caller!: CancellationToken = CancellationToken.none,
        authority!: ?HttpConfigurationFence = None,
        group!: ?HttpAdmissionGroup = None): ?Http2Stream {
        if (let Some(timeout) <- request.writeTimeout) {
            let writing = options.withTimeout(timeout, clock)
            if (writing.deadline != options.deadline) {
                return tryOpenWithWriteCutoff(request, options,
                    Http2WriteCutoff(writing, caller: caller, authority: authority), authority, group)
            }
        }
        tryOpenBeforeWriteCutoff(request, options, caller, authority, group)
    }

    /* The staged branch needs the fence twice: once inside the cutoff for the
     * last commit read, and once to install on the stream it publishes, so a
     * timed pending registration is not left unfenced. */
    private func tryOpenWithWriteCutoff(request: Http2OutgoingRequest, options: IOOptions,
        cutoff: Http2WriteCutoff, authority: ?HttpConfigurationFence, group: ?HttpAdmissionGroup): ?Http2Stream {
        let wake = clock.scheduleWake(cutoff.deadline, cutoff.expire)
        let view = try { stagePooledRequest(request, options, cutoff, authority, group) }
            catch (failure: Exception) { retireHttpStageWake(Some(wake), false); throw failure }
            catch (failure: Error) { retireHttpStageWake(Some(wake), false); throw failure }
        try { wake.cancelWake() }
        catch (failure: Exception) { discardUnpublishedRequest(view); throw failure }
        catch (failure: Error) { discardUnpublishedRequest(view); throw failure }
        view
    }

    private func discardUnpublishedRequest(view: ?Http2Stream): Unit {
        if (let Some(stream) <- view) { let _ = captureHttpRetirementFailure(stream.abort) }
    }

    private func tryOpenBeforeWriteCutoff(request: Http2OutgoingRequest, options: IOOptions,
        caller: CancellationToken, authority: ?HttpConfigurationFence, group: ?HttpAdmissionGroup): ?Http2Stream {
        options.checkActive(clock)
        try {
            synchronized(gate) {
                if (!canAdmitPooledHeadLocked(request, group, options, caller)) { return None }
                if (group.isSome() && registry.nextLocalStreamCandidate().isNone()) { return None }
                let opening = Http2StreamOpening.reserve(group, resourceKey, options, caller, authority)
                if (let Some(state) <- opening.open(machine, registry, request.ends)) {
                    Some(publishRequestLocked(state, request, options, opening: opening))
                } else { None<Http2Stream> }
            }
        } finally { retireFailedReset() }
    }

    private func canAdmitPooledHeadLocked(request: Http2OutgoingRequest, group: ?HttpAdmissionGroup,
        options: IOOptions, caller: CancellationToken): Bool {
        if (finishRequested || peerTerminated || !peerReady || generationSealed || localDrain.sealed()) { return false }
        match (writer.state) { case Http2WriteSchedulerState.Open => (); case _ => return false }
        if (let Some(watch) <- health && !watch.usable()) { return false }
        if (request.usesExtendedConnect) { requirePeerConnectLocked() }
        reapEndedLocked()
        if (let Some(bound) <- group) { bound.check(options, caller: caller) }
        freeWireSlots() != 0
    }

    private func stagePooledRequest(request: Http2OutgoingRequest, options: IOOptions,
        cutoff: Http2WriteCutoff, authority: ?HttpConfigurationFence, group: ?HttpAdmissionGroup): ?Http2Stream {
        try {
            while (true) {
                let (candidate, draft, frames) = synchronized(gate) {
                    if (group.isSome()) { cutoff.checkActive() }
                    if (!canAdmitPooledHeadLocked(request, group, options, cutoff.caller)) { return None }
                    match (registry.nextLocalStreamCandidate()) {
                        case None => return None
                        case Some(id) =>
                            let encoded = encoder.prepare(request.fields)
                            (id, encoded, http2HeaderFrames(limits, machine, id, encoded.bytes(), request.ends))
                    }
                }
                let batch = writer.prepareHeaderBatch(frames)
                try {
                    cutoff.sample(clock)
                    synchronized(gate) {
                        if (group.isSome()) { cutoff.checkActive() }
                        if (!canAdmitPooledHeadLocked(request, group, options, cutoff.caller)) { return None }
                        let id = registry.nextLocalStreamCandidate()
                        if (id.isNone()) { return None }
                        if (id.getOrThrow().value != candidate.value || !encoder.isCurrent(draft)) { continue }
                        let opening = Http2StreamOpening.reserve(group, resourceKey, options, cutoff.caller, authority)
                        if (let Some(state) <- opening.open(machine, registry, request.ends)) {
                            return Some(publishRequestLocked(state, request, options, opening: opening,
                                prepared: Some((draft, batch, cutoff))))
                        }
                        return None
                    }
                } finally { writer.discardHeaderBatch(batch) }
            }
            throw IllegalStateException("unreachable HTTP/2 header preparation")
        } finally { retireFailedReset() }
    }

    private func publishRequestLocked(state: Http2StreamStateMachine, request: Http2OutgoingRequest,
        options: IOOptions, opening!: Http2StreamOpening = Http2StreamOpening(CancellationToken.none, None, None),
        prepared!: ?(HpackEncodingDraft, Http2PreparedHeaderBatch, Http2WriteCutoff) = None): Http2Stream {
        let authority = opening.authority
        var published = false
        try {
            flow.openStream(state.id)
            let created = Http2Stream(state.id, flow, writer, state, connectionLimits, writer.clock, connection: Some(this))
            if (let Some(charge) <- opening.resourceCharge) { created.ownResourceCharge(charge) }
            created.outboundOwner = clientOutboundOwner
            if (let Some(fence) <- authority) { created.installConfigurationFence(fence) }
            if (let Some((_, _, writing)) <- prepared) { created.initialWriteCutoff = Some(writing.deadline) }
            created.setMethod(request.method)
            if (let Some(pushes) <- incomingPushes && request.method != "CONNECT") {
                if (let Some(origin) <- http2ParentPushOrigin(request)) {
                    created.pushInbox = Some(Http2PushSource(this, gate, state.id, origin, options, pushes.config))
                }
            }
            if (request.ends) { created.markLocalEnd() }
            streams.add(created)
            let activation = if (let Some(held) <- opening.resourceCharge) { Some<Http2StreamActivation>(held) }
                else { None<Http2StreamActivation> }
            let receipts = match (prepared) {
                case Some((draft, batch, writing)) =>
                    let result = writer.publishHeaderBatch(batch, cutoff: Some(writing),
                        activation: activation)
                    encoder.commit(draft)
                    result
                case None => encoder.encodeAndPublish(request.fields, { block =>
                    writer.enqueueTransactionalHeaderBatch(http2HeaderFrames(limits, machine, state.id, ByteView(block), request.ends),
                        cancellation: Some(Http2HeadCancellation(options.token, opening.caller, authority: authority)),
                        activation: activation)
                })
            }
            if (request.confirmHead) { created.initialHeadWrites = receipts }
            publishedLocal = state.id.value
            published = true
            created
        } finally {
            if (!published) {
                retractOpenLocked(state.id)
                opening.release()
            }
        }
    }

    // Still under the connection gate: no reader may claim the staged view.
    // The unused local ID stays consumed. Never send a reset for an idle wire ID.
    private func retractOpenLocked(id: Http2StreamId): Unit {
        try {
            for (index in 0..streams.size) {
                if (streams[index].id.value == id.value) { let _ = streams.remove(at: index); break }
            }
            let _ = registry.reset(id, Http2ErrorCode.Cancel, "local HEADERS not published")
            // Closing this empty account can flush pending connection credit from siblings.
            for (update in flow.closeStream(id)) { let _ = writer.enqueueStreamControl(update) }
        } catch (_: Exception) { failResetLocked() }
          catch (_: Error) { failResetLocked() }
    }

    /**
     * 服务端等待并领取一条请求流。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @return 须处理并关闭的已领取流。
     * @throws IllegalStateException 角色非服务端或尚未启动。
     * @throws IOException 已停止接纳、等待到期或被取消。
     */
    public func acceptRequest(options!: IOOptions = IOOptions()): Http2Stream {
        if (isHttp2ClientRole(role)) { throw IllegalStateException("Only an HTTP/2 server accepts requests") }
        options.withStopNotifications(clock, { => synchronized(gate) { gate.notifyAll() } }, { =>
            synchronized(gate) {
                while (true) {
                    options.checkActive(clock)
                    if (!started) { throw IllegalStateException("HTTP/2 server has not started") }
                    let admission = admissionState()
                    if (peerTerminated || finishRequested || admission == HttpServerGenerationState.Revoked) {
                        throw IOException(IOErrorKind.Closed, 0)
                    }
                    for (stream in streams) {
                        if (stream.awaitingAccept) {
                            stream.awaitingAccept = false
                            return stream
                        }
                    }
                    if (admission == HttpServerGenerationState.Draining || goAwaySeen.isSome() || localDrain.sealed()) {
                        throw IOException(IOErrorKind.Closed, 0)
                    }
                    gate.wait()
                }
                throw IllegalStateException("unreachable HTTP/2 request wait")
            }
        })
    }

    /**
     * 在已领取请求流上发送最终响应头。
     * @param stream 本连接的请求流。
     * @param status 最终响应状态码。
     * @param regular 普通字段名值对，默认空数组。
     * @param endStreamOnHeaders 默认不随头结束发送。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @throws IllegalArgumentException 流归属、状态或字段不合法。
     * @throws IllegalStateException 当前状态不允许该操作。
     * @throws Http2WriteQueueFullException 写入队列容量不足。
     * @throws IOException 操作停止或连接失败。
     */
    public func sendResponseHead(
        stream: Http2Stream,
        status: Int64,
        regular!: Array<(String, String)> = [],
        endStreamOnHeaders!: Bool = false,
        options!: IOOptions = IOOptions()
    ): Unit {
        writeResponseHead(stream, status, regular, endStreamOnHeaders, options, ownership: Http2ResponseOwnership.Keep)
    }

    func commitProtocolHead(stream: Http2Stream, regular: Array<(String, String)>, options: IOOptions): Unit {
        writeResponseHead(stream, 200, regular, false, options, ownership: Http2ResponseOwnership.TakeTunnel)
    }

    func commitStreamingHead(stream: Http2Stream, status: Int64, fields: Array<(String, String)>,
        headOnly: Bool, options: IOOptions): Unit {
        writeResponseHead(stream, status, fields, headOnly, options, ownership: Http2ResponseOwnership.SendBody)
    }

    func beginServerPush(parent: Http2Stream, origin: HttpOrigin, fields: Array<HpackFieldEncoding>,
        options: IOOptions): Http2OutgoingPush {
        try { reserveServerPush(parent, origin, fields, options) } finally { retireFailedReset() }
    }

    private func reserveServerPush(parent: Http2Stream, origin: HttpOrigin, fields: Array<HpackFieldEncoding>,
        options: IOOptions): Http2OutgoingPush {
        let ledger = outgoingPushes.getOrThrow({ => IllegalStateException("HTTP/2 server push is disabled") })
        synchronized(gate) {
            options.checkActive(clock)
            requireStartedLocked()
            if (!peerReady || !machine.peerSettings.enablePush) {
                throw IllegalStateException("peer did not permit HTTP/2 server push")
            }
            reapEndedLocked()
            if (parent.awaitingAccept || !refEq(parent.writer, writer) || locallyInitiated(parent.id) ||
                findStreamLocked(parent.id).isNone()) {
                throw IllegalArgumentException("HTTP/2 push requires a claimed request on this connection")
            }
            synchronized(parent.gate) {
                parent.checkViewLocked(false)
                if (parent.methodForHeadLocked() == "CONNECT") {
                    throw IllegalArgumentException("HTTP/2 Push requires a non-tunnel parent")
                }
                if (parent.closed || parent.localEnded || parent.localEndTicket.isSome() || parent.ending.isSome()) {
                    throw IOException(IOErrorKind.Closed, "HTTP/2 push parent is no longer sending")
                }
                if (parent.promisedChildren >= connectionLimits.maxPushesPerRequest) {
                    throw Http2StreamLimitException("HTTP/2 parent push capacity is exhausted")
                }
                requireServerPushOrigin(origin, parent.request.getOrThrow())
                let (pushed, written) = publishServerPromiseLocked(parent, fields, ledger, options)
                parent.lastChildPromise = Some(written)
                parent.promisedChildren++
                pushed
            }
        }
    }

    private func publishServerPromiseLocked(parent: Http2Stream, fields: Array<HpackFieldEncoding>,
        ledger: Http2LocalPushes, options: IOOptions): (Http2OutgoingPush, Http2WriteTicket) {
        if (freeWireSlots() == 0) { throw Http2StreamLimitException("HTTP/2 wire stream capacity is exhausted") }
        let state = machine.reserveLocalStream(registry, connectionLimits.maxConcurrentPushes)
        try {
            let stream = Http2Stream(state.id, flow, writer, state, connectionLimits, clock, connection: Some(this))
            stream.outboundOwner = parent.outboundOwner
            stream.stageLocalPush()
            ledger.stage(stream)
            flow.openStream(state.id)
            streams.add(stream)
            let owned = Http2OutgoingPush(this, stream)
            let written = encoder.encodeAndPublish(fields, { block =>
                options.checkActive(clock)
                let frames = http2HeaderFrames(limits, machine, parent.id, ByteView(block), false, promised: Some(state.id))
                let entries = writer.enqueueTransactionalHeaderBatch(frames)
                entries[entries.size - 1]
            })
            stream.promiseWritten = Some(written)
            publishedLocal = state.id.value
            (owned, written)
        } catch (failure: Exception) { ledger.retract(state.id); retractOpenLocked(state.id); throw failure }
          catch (failure: Error) { ledger.retract(state.id); retractOpenLocked(state.id); throw failure }
    }

    private func writeResponseHead(stream: Http2Stream, status: Int64, regular: Array<(String, String)>,
        endStreamOnHeaders: Bool, options: IOOptions, ownership!: Http2ResponseOwnership): Unit {
        options.checkActive(writer.clock)
        if (isHttp2ClientRole(role)) { throw IllegalStateException("Only an HTTP/2 server sends response heads") }
        if (status == 101 || (status < 200 && endStreamOnHeaders)) {
            throw IllegalArgumentException("HTTP/2 forbids 101 and informational END_STREAM")
        }
        let fields = encodeHttp2ResponseFields(status, regular)
        let finalTicket = synchronized(gate) {
            if (!refEq(stream.writer, writer)) {
                throw IllegalArgumentException("Stream is not owned by this HTTP/2 connection")
            }
            if (stream.awaitingAccept) { throw IllegalStateException("Server request has not been claimed") }
            if (stream.isLocalPushLocked()) { reapEndedLocked() }
            let head = synchronized(stream.gate) {
                options.checkActive(writer.clock)
                stream.checkViewLocked(false)
                stream.requireGenerationViewLocked()
                let take = match (ownership) {
                    case Http2ResponseOwnership.Keep => false
                    case Http2ResponseOwnership.TakeTunnel => stream.checkProtocolHandoffLocked(); true
                    case Http2ResponseOwnership.SendBody => stream.checkBodyReplyLocked(); true
                }
                if (stream.closed || stream.localEnded || stream.localEndTicket.isSome() ||
                    stream.ending.isSome() || stream.sentFinalStatus.isSome()) {
                    throw IOException(IOErrorKind.Closed, 0)
                }
                if (endStreamOnHeaders && stream.writeActive) {
                    throw IOException(IOErrorKind.Busy, "HTTP/2 stream has an active writer")
                }
                let method = stream.methodForHeadLocked()
                let length = http2ResponseRemaining(method, status, endStreamOnHeaders, http2OutgoingLengths(fields), true)
                let reserved = stream.isLocalPushLocked() && stream.isReservedPush()
                if (reserved) { registry.checkReservedLocalOpening(stream.id) }
                let ticket = encoder.encodeAndPublish(fields, { block =>
                    let frames = http2HeaderFrames(limits, machine, stream.id, ByteView(block), endStreamOnHeaders)
                    let tickets = writer.enqueueTransactionalHeaderBatch(frames)
                    tickets[tickets.size - 1]
                })
                if (reserved) { registry.openReservedLocal(stream.id) }
                if (stream.isLocalPushLocked()) { stream.lastPushHeadWritten = Some(ticket) }
                if (status >= 200) { stream.publishResponseLocked(status, length, ticket) }
                if (take) { stream.transferProtocolLocked() }
                if (endStreamOnHeaders) {
                    if (take || stream.isLocalPushLocked()) { stream.localEndTicket = Some(ticket) }
                    else { stream.localEnded = true }
                }
                ticket
            }
            if (endStreamOnHeaders) { retireLocked(stream) }
            head
        }
        if (status >= 200) { finalTicket.whenTerminal({ _ => stream.wake() }) }
    }

    /**
     * 发送非最终信息头，保持当前流可继续发送最终响应。
     * @param stream 本连接的请求流。
     * @param status 1xx 信息状态码，HTTP/2 不使用 101。
     * @param regular 普通字段名值对，默认空数组。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @throws IllegalArgumentException 状态码或字段无效。
     * @throws IllegalStateException 当前状态不允许该操作。
     * @throws Http2WriteQueueFullException 写入队列容量不足。
     * @throws IOException 操作停止或连接失败。
     */
    public func sendInformational(
        stream: Http2Stream,
        status: Int64,
        regular!: Array<(String, String)> = [],
        options!: IOOptions = IOOptions()
    ): Unit {
        if (status < 100 || status > 199) {
            throw IllegalArgumentException("Informational status must be in [100, 199]")
        }
        sendResponseHead(
            stream, status, regular: regular, endStreamOnHeaders: false, options: options
        )
    }

    /**
     * 以指定错误码重置本连接的一条流。
     * @param stream 待重置流。
     * @param code 重置原因，默认 Cancel。
     * @throws IllegalArgumentException 流不属于本连接。
     * @throws IllegalStateException 当前状态不允许该操作。
     * @throws IOException 协议会话接管流后，通过旧视图重置时报 `Closed`。
     */
    public func resetStream(
        stream: Http2Stream,
        code!: Http2ErrorCode = Http2ErrorCode.Cancel
    ): Unit {
        if (!refEq(stream.writer, writer)) { throw IllegalArgumentException("Stream belongs to another HTTP/2 connection") }
        try {
            synchronized(gate) {
                synchronized(stream.gate) { stream.checkViewLocked(false) }
                resetLocked(stream.id, code)
            }
        } finally { retireFailedReset() }
        signalPool()
    }

    internal func releaseView(stream: Http2Stream, adopted!: Bool): ?() -> Nothing {
        let failure = try {
            synchronized(gate) {
                synchronized(stream.gate) { stream.checkViewLocked(adopted) }
                captureHttpRetirementFailure({ =>
                    if (!retireLocked(stream)) {
                        resetLocked(stream.id, Http2ErrorCode.Cancel,
                            origin: Http2ResetOrigin.Release(!peerTerminated && !finishRequested))
                    }
                })
            }
        } finally { retireFailedReset() }
        signalPool()
        failure
    }

    internal func retireIfEnded(stream: Http2Stream): Unit {
        synchronized(gate) { let _ = retireLocked(stream) }
        signalPool()
    }

    private func retireLocked(stream: Http2Stream): Bool {
        for (i in 0..streams.size) {
            if (refEq(streams[i], stream)) { return retireAtLocked(i) }
        }
        true // already reset or detached
    }

    private func retireAtLocked(index: Int64): Bool {
        if (!streams[index].detachIfEnded(registry)) { return false }
        writer.discardStreamCredit(streams[index].id)
        let _ = streams.remove(at: index)
        return true
    }

    private func freeWireSlots(): Int64 {
        let resets = writer.pendingStreamResets()
        let fenced = if (let Some(ledger) <- incomingPushes) { ledger.retiredParents.count() } else { 0 }
        // Fenced parents remain charged through PING ACK, not just until RST claim.
        max(0, wireSlots - streams.size - resets - fenced)
    }

    // A caller may have stopped observing an empty END while the scheduler
    // still owned it. Recheck its actual ticket before applying stream limits.
    private func reapEndedLocked(): Unit {
        var index = streams.size
        while (index > 0) { index--; let _ = retireAtLocked(index) }
    }

    private func locallyInitiated(id: Http2StreamId): Bool {
        ((id.value & 1u32) != 0u32) == isHttp2ClientRole(role)
    }

    private func previouslyOpenedLocked(id: Http2StreamId): Bool {
        id.isStream() && id.value <= (if (locallyInitiated(id)) { publishedLocal } else { publishedPeer })
    }

    private func idleFrame(): Http2ProtocolException {
        Http2ProtocolException(Http2ErrorCode.ProtocolError, Http2ErrorScope.Connection, "HTTP/2 frame on an idle stream")
    }

    // ---- inbound dispatch ------------------------------------------------

    internal func dispatch(frame: Http2Frame, result: Http2ConnectionReceiveResult): Unit {
        try { dispatchFrame(frame, result) } finally { retireFailedReset() }
    }

    private func dispatchFrame(frame: Http2Frame, result: Http2ConnectionReceiveResult): Unit {
        if (result.appliedSettings.isNone()) {
            for (reply in result.outbound) {
                if (reply.header.streamId.isConnection()) {
                    writer.withPeerAckSlot(Http2AckSlot.Ping, { => let _ = writer.enqueuePeerAck(reply) })
                } else { sendStreamError(reply) }
            }
        }
        if (let Some(goAway) <- result.peerGoAway) { onGoAway(goAway) }
        if (let Some(block) <- result.headerBlock) { onHeaderBlock(block) }
        var fenceReturned = false
        let kind = http2FrameTypeCode(frame.header.frameType)
        if (kind == 0u8) {
            onData(frame)
            // onData owns the END transition under the same gate as reset.
        } else if (kind == 3u8) {
            onReset(frame)
        } else if (kind == 4u8 && frame.header.flags.isAck()) {
            if (incomingPushes.isNone()) { synchronized(gate) { preAckParentResets.clear() } }
        } else if (kind == 6u8 && frame.header.flags.isAck()) {
            if (let Some(ledger) <- incomingPushes) {
                fenceReturned = synchronized(gate) {
                    !finishRequested && ledger.retiredParents.acknowledge(frame.payload, writer)
                }
            }
        } else if (kind == 8u8) {
            onWindowUpdate(frame)
        }
        let failedHealth = if (let Some(watch) <- health) { watch.inbound(frame) } else { false }
        if (failedHealth || fenceReturned || result.appliedSettings.isSome() || result.peerGoAway.isSome() ||
            result.headerBlock.isSome() ||
            kind == 3u8 || (kind == 0u8 && frame.header.flags.isEndStream())) { signalPool() }
    }

    private func sendStreamError(reset: Http2Frame): Unit {
        let id = reset.header.streamId
        let tracked = synchronized(gate) {
            if (findStreamLocked(id).isSome()) {
                resetLocked(id, decodeHttp2RstStream(reset))
                true
            } else { false }
        }
        // PRIORITY can refer to an idle stream. Do not open it or advance the peer boundary.
        if (!tracked) { writer.enqueuePeerRefusal(reset) }
        else { signalPool() }
    }

    private func onWindowUpdate(frame: Http2Frame): Unit {
        let id = frame.header.streamId
        synchronized(gate) {
            if (id.isConnection()) { flow.receiveWindowUpdate(frame); return }
            if (let Some(stream) <- findStreamLocked(id)) {
                if (isHttp2ClientRole(role) && stream.isReservedPush()) { throw idleFrame() }
                try { flow.receiveWindowUpdate(frame); return }
                catch (failure: Http2ProtocolException) {
                    match (failure.scope) {
                        case Http2ErrorScope.Stream(_) => resetLocked(id, failure.code)
                        case _ => throw failure
                    }
                }
            } else {
                if (!previouslyOpenedLocked(id) && !machine.excludesPeerStreamAfterLocalGoAway(id)) { throw idleFrame() }
                return
            }
        }
        signalPool()
    }

    private func onHeaderBlock(block: Http2HeaderBlock): Unit {
        // HPACK state belongs to the connection, including for a discarded stream.
        let fields = decodeHttp2Message(decoder, block.bytes)
        let refusal = synchronized(gate) {
            if (peerTerminated) { return }
            if (let Some(promised) <- block.promisedStreamId) {
                acceptPromiseLocked(block.streamId, promised, fields)
            } else {
                acceptOrdinaryHeadLocked(block, fields)
            }
        }
        // A rejected, unadmitted ID has no retirement reservation. Only
        // the connection reader may wait here, with no connection lock held.
        if (let Some(frame) <- refusal) { writer.enqueuePeerRefusal(frame) }
    }

    private func acceptOrdinaryHeadLocked(block: Http2HeaderBlock, fields: ?Array<HpackHeaderField>): ?Http2Frame {
        match (findStreamLocked(block.streamId)) {
            case Some(stream) =>
                try { acceptExistingHeadLocked(stream, fields, block.endStream) }
                catch (_: Http2HeadException) { resetLocked(stream.id, Http2ErrorCode.ProtocolError) }
                catch (failure: Http2ProtocolException) {
                    match (failure.scope) {
                        case Http2ErrorScope.Stream(_) => resetLocked(stream.id, failure.code)
                        case _ => throw failure
                    }
                }
                None<Http2Frame>
            case None =>
                if (previouslyOpenedLocked(block.streamId) || finishRequested ||
                    machine.excludesPeerStreamAfterLocalGoAway(block.streamId)) { return None<Http2Frame> }
                if (isHttp2ClientRole(role) || locallyInitiated(block.streamId)) { throw idleFrame() }
                acceptFirstRequestLocked(block, fields)
        }
    }

    private func acceptPromiseLocked(parent: Http2StreamId, id: Http2StreamId,
        fields: ?Array<HpackHeaderField>): ?Http2Frame {
        let owner = findStreamLocked(parent)
        let eligible = if (let Some(stream) <- owner) { !stream.isPeerEnded }
            else if (let Some(ledger) <- incomingPushes) { ledger.retiredParents.contains(parent.value) }
            else { preAckParentResets.contains(parent.value) }
        if (!locallyInitiated(parent) || !eligible) { throw idleFrame() }
        let request = if (let Some(list) <- fields) { promisedHttp2Head(list, id) } else { None<Http2RequestHead> }
        if (let Some(ledger) <- incomingPushes && let Some(stream) <- owner && let Some(source) <- stream.pushInbox &&
            let Some(head) <- request) {
            return offerPeerPromiseLocked(id, source, head, ledger, stream.outboundOwner)
        }
        refusePromiseLocked(id, if (request.isSome()) { Http2ErrorCode.RefusedStream } else { Http2ErrorCode.ProtocolError })
    }

    private func offerPeerPromiseLocked(id: Http2StreamId, source: Http2PushSource, head: Http2RequestHead,
        ledger: Http2PeerPushes, owner: ?Http2OutboundOwner): ?Http2Frame {
        if (!isAllowedPushOrigin(source.origin, head)) { return refusePromiseLocked(id, Http2ErrorCode.ProtocolError) }
        if (!source.hasCapacity(connectionLimits.maxPushesPerRequest) || finishRequested ||
            goAwaySeen.isSome() || localDrain.sealed() || freeWireSlots() == 0 ||
            !ledger.hasCapacity(connectionLimits.maxConcurrentPushes)) {
            return refusePromiseLocked(id, Http2ErrorCode.RefusedStream)
        }
        let state = machine.reservePeerStream(registry, id, connectionLimits.maxConcurrentPushes)
        try {
            flow.openStream(id)
            let child = Http2Stream(id, flow, writer, state, connectionLimits, clock, connection: Some(this))
            child.outboundOwner = owner
            child.stagePeerPush()
            streams.add(child)
            ledger.stage(source, Http2ReceivedPush(head, child, source.budget))
        } catch (failure: Exception) { retractOpenLocked(id); throw failure }
          catch (failure: Error) { retractOpenLocked(id); throw failure }
        publishedPeer = id.value
        machine.markPeerStreamProcessed(id)
        gate.notifyAll()
        None<Http2Frame>
    }

    private func refusePromiseLocked(id: Http2StreamId, code: Http2ErrorCode): ?Http2Frame {
        registry.discardUnadmittedPeer(id)
        Some(refusePeerHeadLocked(id, code))
    }

    // Used with the connection gate held by the Push mailbox.
    func incomingPushesEnded(parent: Http2StreamId): Bool {
        if (peerTerminated || finishRequested) { return true }
        if (localDrain.sealed() || goAwaySeen.isSome()) { return true }
        if (let Some(stream) <- findStreamLocked(parent)) { stream.isPeerEnded } else { true }
    }


    private func acceptExistingHeadLocked(stream: Http2Stream, decoded: ?Array<HpackHeaderField>, end: Bool): Unit {
        if (stream.isLocalPushLocked()) {
            if (stream.isReservedPush()) { throw idleFrame() }
            throw Http2ProtocolException(Http2ErrorCode.StreamClosed, Http2ErrorScope.Stream(stream.id),
                "response-only HTTP/2 push received unexpected HEADERS")
        }
        // A peer cannot send HEADERS on a reserved local push, regardless of field count.
        let fields = requireHttp2Fields(decoded, stream.id)
        if (stream.retainedResponse().isSome() || stream.request.isSome()) {
            stream.acceptTrailers(http2Trailers(fields, stream.id, end))
        } else {
            let head = validateHttp2ResponseHead(fields, stream.id)
            if (head.status == 101 || (head.status < 200 && end)) {
                throw Http2HeadException(Http2HeadErrorCode.InvalidStatus, Http2ErrorScope.Stream(stream.id),
                    "invalid informational response on HTTP/2")
            }
            if (stream.isReservedPush()) { registry.openReservedPeer(stream.id) }
            stream.acceptResponseHead(head, end: end)
        }
        if (end) { let _ = retireLocked(stream); gate.notifyAll() }
    }

    private func acceptFirstRequestLocked(block: Http2HeaderBlock, fields: ?Array<HpackHeaderField>): ?Http2Frame {
        let id = block.streamId
        let head = try {
            validateHttp2RequestHead(requireHttp2Fields(fields, id), id, extendedConnectEnabled: allowExtendedConnect)
        } catch (_: Http2HeadException) {
            registry.discardUnadmittedPeer(id)
            return Some(refusePeerHeadLocked(id, Http2ErrorCode.ProtocolError))
        }
        let admission = admissionState()
        if (admission != HttpServerGenerationState.Accepting) {
            if (admission == HttpServerGenerationState.Draining) { queueDrainLocked(reserved: true) }
            return None<Http2Frame>
        }
        reapEndedLocked()
        if (freeWireSlots() == 0) {
            registry.discardUnadmittedPeer(id)
            return Some(refusePeerHeadLocked(id, Http2ErrorCode.RefusedStream))
        }
        let stream = try { admitPeerStreamLocked(id, head.admittedAuthority) }
            catch (failure: Http2ProtocolException) {
                match (failure.scope) {
                    case Http2ErrorScope.Stream(_) => return Some(refusePeerHeadLocked(id, failure.code))
                    case _ => throw failure
                }
            }
        try { stream.acceptRequestHead(head, end: block.endStream) }
        catch (_: Http2HeadException) { resetLocked(id, Http2ErrorCode.ProtocolError); return None<Http2Frame> }
        machine.markPeerStreamProcessed(id)
        stream.awaitingAccept = true
        gate.notifyAll()
        None<Http2Frame>
    }

    private func refusePeerHeadLocked(id: Http2StreamId, code: Http2ErrorCode): Http2Frame {
        publishedPeer = id.value
        encodeHttp2RstStream(id, code)
    }

    private func onData(frame: Http2Frame): Unit {
        let length = Int64(frame.header.length)
        let (start, bodyLength) = frame.dataRange()
        let end = frame.header.flags.isEndStream()
        synchronized(gate) {
            let id = frame.header.streamId
            match (findStreamLocked(id)) {
                case Some(stream) =>
                    if (stream.isReservedPush()) { throw idleFrame() }
                    if (stream.isPeerEnded) {
                        for (reply in flow.discardClosedData(length)) { let _ = writer.enqueueStreamControl(reply) }
                        resetLocked(id, Http2ErrorCode.StreamClosed)
                        return
                    }
                    if (length != 0 && !chargeHttp2Data(flow, id, length)) {
                        // The stream check failed before either debit. Even an
                        // invalid frame spends connection credit (RFC 9113 §6.9).
                        for (reply in flow.discardClosedData(length)) { let _ = writer.enqueueStreamControl(reply) }
                        resetLocked(id, Http2ErrorCode.FlowControlError)
                        return
                    }
                    if (end) { gate.notifyAll() }
                    let outcome = try { acceptReceivedBody(stream, frame, start, bodyLength, end) }
                    catch (_: Http2HeadException) { resetLocked(id, Http2ErrorCode.ProtocolError); return }
                    catch (failure: IOException) {
                        if (failure.kind != IOErrorKind.LimitExceeded) { throw failure }
                        // Flow was charged before enforcing the application
                        // buffer limit; reset returns that exact debit.
                        resetLocked(id, Http2ErrorCode.Cancel)
                        return
                    }
                    let discarded = match (outcome) {
                        case Http2ReceivedDisposition.Retained => length - bodyLength
                        case Http2ReceivedDisposition.Discarded => length
                        case Http2ReceivedDisposition.Refused =>
                            resetLocked(id, Http2ErrorCode.RefusedStream)
                            return
                    }
                    if (discarded != 0) {
                        for (reply in flow.consumeReceived(id, discarded)) { let _ = writer.enqueueStreamControl(reply) }
                    }
                    if (end) { let _ = retireLocked(stream) }
                case None =>
                    if (!previouslyOpenedLocked(id) && !machine.excludesPeerStreamAfterLocalGoAway(id)) { throw idleFrame() }
                    for (reply in flow.discardClosedData(length)) { let _ = writer.enqueueStreamControl(reply) }
            }
        }
    }

    private func onReset(frame: Http2Frame): Unit {
        let code = decodeHttp2RstStream(frame)
        synchronized(gate) {
            let id = frame.header.streamId
            if (machine.excludesPeerStreamAfterLocalGoAway(id)) { return }
            if (!previouslyOpenedLocked(id)) { throw idleFrame() }
            if (let Http2ErrorCode.NoError <- code && let Some(stream) <- findStreamLocked(id) &&
                stream.acceptNoErrorAfterResponse()) {
                let _ = retireLocked(stream)
                return
            }
            resetLocked(id, code, origin: Http2ResetOrigin.Peer)
        }
    }

    private func onGoAway(goAway: Http2GoAway): Unit {
        synchronized(gate) {
            goAwaySeen = Some(goAway)
            // Publish the same peer observation to each local owner before
            // waking any waiter whose stream the boundary excludes.
            for (stream in streams) {
                if (locallyInitiated(stream.id)) { stream.observePeerGoAway(goAway) }
            }
            gate.notifyAll()
            var index: Int64 = streams.size - 1
            while (index >= 0) {
                let id = streams[index].id
                if (locallyInitiated(id) && id.value > goAway.lastStreamId.value) {
                    resetLocked(id, Http2ErrorCode.RefusedStream, origin: Http2ResetOrigin.GoAway)
                }
                index -= 1
            }
        }
    }

    internal func onReaderTerminated(completion: Http2ConnectionCompletion, terminal: ?Http2Frame,
        readFailure: ?IOException): Unit {
        synchronized(gate) {
            // A framing error may still be reportable on the write half.
            // Do not wait for queue space on the read task or after teardown.
            if (!finishRequested && let Some(frame) <- terminal) {
                let _ = writer.enqueueLocalGoAway(frame, terminal: true)
            }
            // Publish the original transport failure with the startup terminal.
            // Once peer SETTINGS is accepted, streams own the terminal instead.
            if (!peerReady) { preReadyReadFailure = readFailure }
            peerTerminated = true
            gate.notifyAll()
            for (stream in streams) { stream.acceptConnectionClose(completion.code) }
            flow.stopSending()
        }
        signalPool()
    }

    // ---- lifecycle -------------------------------------------------------

    /**
     * 停止接纳并排入一次 GOAWAY，已接纳的流可继续。服务端可启动前封闭，此时 SETTINGS 在先，GOAWAY 边界为零；客户端须先启动，队满可重试。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @throws IllegalStateException 当前状态不允许该操作。
     * @throws Http2WriteQueueFullException 写入队列容量不足。
     * @throws IllegalArgumentException 期限与时钟域不符。
     * @throws IOException 操作被停止、超时或传输失败。
     */
    public func shutdown(options!: IOOptions = IOOptions()): Unit {
        options.checkActive(clock)
        queueLocalGoAway()
    }

    // For the pool, the caller's budget check is a separate admission step:
    // a stopped request must be able to give back an untouched replacement.
    internal func queueLocalGoAway(): Unit {
        synchronized(gate) {
            if (finishRequested) { return }
            if (!started && !isHttp2ClientRole(role)) {
                localDrain = Http2LocalDrain.BeforeStart
                return
            }
            requireStartedLocked()
            queueDrainLocked(reserved: !isHttp2ClientRole(role) || clientOutboundOwner.isSome())
        }
    }

    // The pool relinquishes its last starting claimant before reaching this
    // gate. The writer reserves one GOAWAY outside its ordinary queue bound.
    internal func queueGenerationDrain(): Unit {
        synchronized(gate) {
            if (finishRequested) { return }
            requireStartedLocked()
            generationSealed = true
            gate.notifyAll()
            queueDrainLocked(reserved: true)
        }
    }

    private func queueDrainLocked(reserved!: Bool): Unit {
        let frame = match (localDrain) {
            case Http2LocalDrain.Queued => return
            case Http2LocalDrain.Pending(value) => value
            case Http2LocalDrain.Accepting | Http2LocalDrain.BeforeStart =>
                let value = match (machine.tryBeginDrain()) {
                    case Some(next) => next
                    case None => return
                }
                localDrain = Http2LocalDrain.Pending(value)
                gate.notifyAll()
                value
        }
        if (reserved) {
            if (writer.enqueueLocalGoAway(frame).isNone()) { return }
        } else { let _ = writer.enqueue(frame) }
        localDrain = Http2LocalDrain.Queued
    }

    /**
     * 停止接纳、排空已接纳写入、关闭资源并等待启动和读写任务。要先让活动流继续请先 shutdown；排空等待中断后须再次 finish 或明确 abort。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @throws IllegalStateException 试图等待自身。
     * @throws IllegalArgumentException 期限与时钟域不符。
     * @throws IOException 操作被停止、超时或传输失败。
     */
    public func finish(options!: IOOptions = IOOptions()): Unit {
        finishForPool(options, { => () })
    }

    // Pool disposal may transfer a stopped writer-drain wait, but not an
    // attempted and still unconfirmed physical terminal.
    func finishForPool(options: IOOptions, beforeTerminal: () -> Unit): Unit {
        checkRetirementWaitAllowed()
        options.checkClock(clock)
        let (reader, writerHandle) = synchronized(gate) {
            finishRequested = true
            gate.notifyAll()
            (readerTask, writerTask)
        }
        flow.stopSending()
        writer.close()
        let drained = if (writerHandle.isSome()) {
            if (let Http2WriteSchedulerState.Closed <- writer.waitUntilTerminal(options: options)) { true } else { false }
        } else { false }
        beforeTerminal()
        let termination = captureHttpRetirementFailure({ =>
            if (drained) { let _ = writer.finishTransport(options: options) }
            else { writer.abort() }
        })
        if (let Some(unconfirmed) <- termination && !writer.transportRetired()) { unconfirmed() }
        let taskFailure = captureHttpRetirementFailure({ => joinProtocolTasks(writerHandle, reader) })
        if (let Some(raise) <- termination) { raise() }
        if (let Some(raise) <- taskFailure) { raise() }
    }

    func hasTransportDisposalReceipt(): Bool { writer.transportRetired() }

    private func joinProtocolTasks(writerHandle: ?ScopeTask<Http2WriteSchedulerState>,
        reader: ?ScopeTask<Http2ConnectionCompletion>): Unit {
        try {
            if (let Some(task) <- writerHandle) { let _ = task.await() }
        } catch (failure: Exception) {
            try { reapReaderAndStartup(reader) } catch (_: Exception) {} catch (_: Error) {}
            throw failure
        } catch (failure: Error) {
            try { reapReaderAndStartup(reader) } catch (_: Exception) {} catch (_: Error) {}
            throw failure
        }
        reapReaderAndStartup(reader)
    }

    private func reapReaderAndStartup(reader: ?ScopeTask<Http2ConnectionCompletion>): Unit {
        try {
            if (let Some(task) <- reader) { let _ = task.await() }
        } finally {
            synchronized(gate) {
                while (startupOwner.isSome()) { gate.wait() }
                if (!joinedRetirement) {
                    let _ = machine.finish()
                    let completion = machine.completion.getOrThrow()
                    // Reader exit alone cannot retire streams still owned by the writer.
                    for (stream in streams) { stream.acceptConnectionClose(completion.code) }
                    let _ = registry.closeConnection(completion)
                    streams.clear()
                    flow.close()
                    joinedRetirement = true
                }
            }
        }
    }

    /**
     * 使排队写入失败并中止底层传输，打断活动流。
     */
    public func abort(): Unit {
        synchronized(gate) { finishRequested = true; gate.notifyAll() }
        flow.stopSending()
        try { writer.abort() }
        finally {
            synchronized(gate) {
                for (stream in streams) {
                    stream.acceptConnectionClose(Http2ErrorCode.InternalError)
                    stream.wake()
                }
            }
        }
    }

    // ---- helpers ---------------------------------------------------------

    private func findStreamLocked(streamId: Http2StreamId): ?Http2Stream {
        for (stream in streams) { if (stream.id.value == streamId.value) { return Some(stream) } }
        None<Http2Stream>
    }

    /** Admits one peer-initiated stream and returns its public duplex. */
    private func admitPeerStreamLocked(streamId: Http2StreamId, authority: HttpAuthority): Http2Stream {
        let state = machine.openPeerStream(registry, streamId)
        flow.openStream(streamId)
        let created = Http2Stream(
            streamId, flow, writer, state, connectionLimits, writer.clock, connection: Some(this)
        )
        if (let Some(permit) <- serverGeneration) {
            let secure = permit.outboundIsSecure()
            let port = if (authority.explicitPort) { authority.port } else if (secure) { 443 } else { 80 }
            created.outboundOwner = Some(Http2OutboundOwner(authority.host, port, secure))
        }
        streams.add(created)
        publishedPeer = streamId.value
        created
    }

    /**
     * 在连接锁下收集已发布流。
     * @return 当前可见流的独立数组，元素仍指向原流。
     */
    public func acceptedStreams(): Array<Http2Stream> {
        synchronized(gate) {
            let published = ArrayList<Http2Stream>()
            for (stream in streams) {
                if (stream.isPublished()) { published.add(stream) }
            }
            published.toArray()
        }
    }

    private func resetLocked(streamId: Http2StreamId, code: Http2ErrorCode,
        origin!: Http2ResetOrigin = Http2ResetOrigin.Local): Unit {
        for (index in 0..streams.size) {
            let stream = streams[index]
            if (stream.id.value != streamId.value) { continue }
            let mayHavePromise = origin.sendsReset() && isHttp2ClientRole(role) && locallyInitiated(streamId) &&
                !stream.isPeerEnded && machine.acknowledgedPush
            stream.awaitingAccept = false
            stream.acceptReset(code, fromGoAway: origin.isGoAway())
            try {
                if (let Some(pushes) <- incomingPushes) { pushes.reset(streamId) }
                let _ = streams.remove(at: index)
                let _ = registry.reset(streamId, code, "HTTP/2 stream reset")
                let _ = writer.cancelStream(streamId)
                let updates = flow.closeStream(streamId)
                if (origin.sendsReset()) {
                    let _ = writer.enqueueStreamControl(encodeHttp2RstStream(streamId, code),
                        fenced: mayHavePromise && incomingPushes.isSome())
                }
                if (mayHavePromise) { recordPushParentReset(streamId) }
                origin.returnCredit(writer, updates)
            } catch (error: Exception) { failStreamReset(stream); throw error }
              catch (error: Error) { failStreamReset(stream); throw error }
            gate.notifyAll()
            return
        }
    }

    private func recordPushParentReset(id: Http2StreamId): Unit {
        if (let Some(ledger) <- incomingPushes) {
            ledger.retiredParents.retire(id, writer)
        } else {
            if (preAckParentResets.size >= Int64(connectionLimits.maxPendingWrites)) {
                throw IOException(IOErrorKind.LimitExceeded, "peer did not acknowledge disabled HTTP/2 push")
            }
            preAckParentResets.add(id.value)
        }
    }

    private func failStreamReset(stream: Http2Stream): Unit {
        // Retain the peer's advertised boundary, but cannot vouch for local
        // settlement. releaseView joins this gate even if the stream is gone.
        stream.withholdGoAwayReplay()
        failResetLocked()
    }

    private func failResetLocked(): Unit {
        resetAbortPending.store(true)
        finishRequested = true
        gate.notifyAll()
    }

    private func retireFailedReset(): Unit {
        if (resetAbortPending.load() && resetAbortPending.swap(false)) {
            // The terminal callback can enter the pool or connection. No
            // connection or stream monitor can be held through this join.
            let _ = captureHttpRetirementFailure(writer.abort)
        }
    }

    private func requireStartedLocked(): Unit {
        if (!started) { throw IllegalStateException("HTTP/2 connection has not been started") }
        if (finishRequested) {
            throw IllegalStateException("HTTP/2 connection is draining")
        }
    }
}
