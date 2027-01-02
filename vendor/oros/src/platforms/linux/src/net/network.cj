/*
 * Linux managed network facade (`oros_linux.net`).
 *
 * This package is separate from the root `oros_linux` package on purpose: an
 * application that selects process or file I/O never links the network lane,
 * and this lane imports only the public `oros_linux.LinuxStreamEngine`.
 *
 * One owner per handle, one reactor thread per engine, and no descriptor or
 * poll set above this package. The `ol_network` ABI performs the system calls;
 * this layer owns admission, deadline and cancellation decisions, the live
 * request and endpoint registries, the completion hint lane, fault fencing and
 * the ordered shutdown.
 *
 * Acquisition rules (docs/oros/wirestack-interfaces.md §2, §WS-03):
 *   - A grant owns its stop sources. The scope registration, caller token and
 *     absolute deadline are installed before submission and released only after
 *     the original native record has been acknowledged and the managed outcome
 *     (adoption, publication or close) has finished.
 *   - A stop and a submission are serialized on one monitor, so a stop that
 *     wins first performs no system call, and a stop that wins after submission
 *     is published as its own class with the amount really transferred.
 *   - The native handle is detached from every callback before it is freed.
 *   - Exactly one side closes a transferred descriptor.
 *   - Endpoints are addressed by a monotonic managed identity, never by a raw
 *     pointer, so a closed handle can never be reached again through a reused
 *     address.
 *   - The caller's stream engine is the only place the clock is chosen. A
 *     deadline that starts on that clock is the same absolute instant in the
 *     acquisition lane, on its endpoints and on every adopted connection.
 */
package oros_linux.net

import oros.bytes.ByteView
import oros.concurrent.{ScopeTask, TaskScope, spawnScoped}
import oros.io.*
import oros.net.{Datagram, DatagramSocket, NetworkErrorCode, NetworkIOException, NetworkPhase, SocketEndpoint,
    SocketEndpointEvidence, SocketFailureStage, SocketOperation, TcpConnection, TcpDialer,
    TcpListenOptions, TcpListener, TcpListenerOptionName, TcpSocketOptions, UdpBindOptions, UnixConnection, UnixDatagram,
    UnixEndpoint}
import oros.time.{Clock, MonotonicInstant}
import oros_linux.{LinuxCombined, LinuxStreamEngine}
import std.collection.{ArrayList, HashMap}
import std.net.IPSocketAddress
import std.sync.{AtomicBool, Monitor}

private enum NetworkBindMode {
    | Listen(Int32, ?TcpListenOptions)
    | Datagram
    | Udp(UdpBindOptions)
}

/* A registered endpoint: monotonic identity plus the native handle. */
class NetworkEndpoint {
    var slot: Int64
    var handle: CPointer<Unit> = unsafe { CPointer<Unit>() }
    /* Requests that reference this endpoint and have not retired yet. */
    var live: Int64 = 0
    var listenerQuery = false
    var closeRequested = false
    var bound: ?IPSocketAddress = None
    var closeFailure: ?NetworkIOException = None
    var closeFatal: ?Error = None

    func recordReleaseFailure(errno: Int32): Unit {
        try {
            if (ObserveNetworkFences) { checkNetworkStorageForQualification("release-report") }
            let evidence = bound.map { address =>
                SocketEndpointEvidence(observedLocal: Some(SocketEndpoint.Internet(address)))
            }
            let cause = netCallFailure(-errno, "Socket release failed")
            closeFailure = Some(socketError(NetworkPhase.TransportClose, SocketFailureStage.Closing,
                SocketOperation.Close, cause, endpoints: evidence))
        } catch (error: Error) {
            closeFatal = Some(error)
        }
    }

    init(slot: Int64) { this.slot = slot }
}

/**
 * 在 Linux 上建立 TCP、UDP 和 Unix 套接字。监听器与报文端点由网络引擎管理，已交付的流归借入的流宿主管理。
 */
public class LinuxNetworkEngine <: TcpDialer {
    private static let ControlPayload: Int64 = 1
    private static let ControlReservation: Int64 = 65536
    private static let UnixCapabilities = CapabilitySet(CapabilitySet.StreamDuplexOperations, 4096, 16384)
    private let tcpCapabilities: CapabilitySet
    private static let DrainBatch: Int64 = 32
    /* Bounded backoff when the completion hint channel is gone. */
    private static let DispatcherFaultBackoff: Duration = Duration.millisecond * 5

    private let gate = Monitor()
    private let hint = Array<Byte>(1, repeat: 0)
    private var jobs = HashMap<UIntNative, NetworkGrant>()
    private var endpoints = HashMap<Int64, NetworkEndpoint>()
    // The single pathname worker still owns this endpoint until its ready hint.
    private var openingUnix: ?NetworkEndpoint = None
    private let capacity: Int64
    private let payloadLimit: Int64
    private let dataClock: Clock
    private let adoptDataStream: (Int32, CapabilitySet, Bool) -> StreamViews
    private let native: CPointer<Unit>
    private let control: LinuxStreamEngine
    private var wakeViews: ?StreamViews = None
    private var dispatcher: ?ScopeTask<Unit> = None
    // Dense endpoint IDs are reserved at open, never allocated after fencing.
    private var endpointIds: ?ArrayList<Int64> = Some(ArrayList<Int64>())
    /* Identity 0 is reserved for "no endpoint" (CONNECT). */
    private var nextEndpointId: Int64 = 1
    /* Staged or submitted acquisitions, including grants not yet delivered. */
    private var preparing: Int64 = 0
    private let clockCalls = NetworkClockCalls()
    private let engineFence = AtomicBool(false)
    private prop stopping: Bool { get() { engineFence.load() } }
    private var shutdownStarted = false
    private var shutdownDone = false
    private var shutdownFailure: ?Exception = None
    private var shutdownFatal: ?Error = None
    // An explicit closer can retire a handle before the shutdown walk reaches it.
    private var endpointFailure: ?NetworkEndpoint = None
    /* The first terminal channel failure, kept without translating read errors. */
    private var channelFailure: ?Exception = None
    private var channelFatal: ?Error = None
    private var channelErrno: Int32 = 0
    /* An Error raised while delivering one record; reported at shutdown. */
    private var dispatcherFatal: ?Error = None
    /* Set once hints cannot be relied on; drain records without reading again. */
    private var hintBroken = false

    /**
     * 启动网络获取引擎，使用独立流引擎的时钟和绑定预算。
     *
     * @param streams 借用的流引擎，须在网络引擎关闭后再关闭。
     * @param requestCapacity 端点与在途请求共享的槽位上限，范围为 1 至 1048576，默认 64。
     * @param payloadCapacity 在途报文共享的有效载荷字节预算，须为正数，默认 262144。
     * @param tcpMaxPayloadBytes 每方向单次 TCP 载荷上限，1 至 65536 字节；默认 `None` 使用 8192 字节预留扣除请求头后的大小。增大上限须同步增加宿主预算。
     * @throws IllegalArgumentException 容量非正或 TCP 载荷上限越界。
     * @throws IOException 网络驱动或完成通知通道启动失败；原生层拒绝超过 1048576 的槽位数时为 `Other`，`nativeStatus` 为 22。
     */
    public init(streams!: LinuxStreamEngine, requestCapacity!: Int64 = 64,
        payloadCapacity!: Int64 = 262144, tcpMaxPayloadBytes!: ?Int64 = None) {
        this(streams.clock, { fd, capabilities, internet =>
            if (internet) { streams.adoptTcp(fd, capabilities) } else { streams.adopt(fd, capabilities) }
        }, requestCapacity, payloadCapacity, tcpMaxPayloadBytes)
    }

    /**
     * 启动网络获取引擎，使连接与文件共用宿主资源。
     *
     * @param combined 借用的组合引擎，须在网络引擎关闭后再关闭。
     * @param requestCapacity 端点与在途请求共享的槽位上限，范围为 1 至 1048576，默认 64。
     * @param payloadCapacity 在途报文共享的有效载荷字节预算，须为正数，默认 262144。
     * @param tcpMaxPayloadBytes 每方向单次 TCP 载荷上限，1 至 65536 字节；默认 `None` 使用 8192 字节预留扣除请求头后的大小。增大上限须同步增加宿主预算。
     * @throws IllegalArgumentException 容量非正或 TCP 载荷上限越界。
     * @throws IOException 网络驱动或完成通知通道启动失败；原生层拒绝超过 1048576 的槽位数时为 `Other`，`nativeStatus` 为 22。
     */
    public init(combined!: LinuxCombined, requestCapacity!: Int64 = 64,
        payloadCapacity!: Int64 = 262144, tcpMaxPayloadBytes!: ?Int64 = None) {
        this(combined.clock, { fd, capabilities, internet =>
            if (internet) { combined.adoptTcp(fd, capabilities) } else { combined.adoptStream(fd, capabilities) }
        }, requestCapacity, payloadCapacity, tcpMaxPayloadBytes)
    }

    private static func tcpProfile(requested: ?Int64): CapabilitySet {
        // sizeof the native request, with no allocation or descriptor access.
        let header = unsafe { ol_stream_request_overhead() }
        let base = 8192i64
        let limit = requested ?? (base - header)
        if (limit < 1 || limit > 65536) {
            throw IllegalArgumentException("TCP payload cap must be in 1..65536 bytes")
        }
        let direction = if (limit + header > base) { limit + header } else { base }
        CapabilitySet(CapabilitySet.StreamDuplexOperations, limit, direction * 2)
    }

    private init(clock: Clock, adopt: (Int32, CapabilitySet, Bool) -> StreamViews,
        requestCapacity: Int64, payloadCapacity: Int64, tcpMaxPayloadBytes: ?Int64) {
        if (requestCapacity <= 0 || payloadCapacity <= 0) {
            throw IllegalArgumentException("Network capacity must be positive")
        }
        this.tcpCapabilities = tcpProfile(tcpMaxPayloadBytes)
        /* Everything is built in locals first, so a failure retires the lanes it
         * already started without touching a half-initialized engine. */
        /* The caller's stream engine is the only place the clock is chosen, so
         * the private control lane reads deadlines in that same domain. */
        let controlLane = LinuxStreamEngine(limits: EngineLimits(2 * ControlReservation, 4, 4),
            clock: clock)
        var reactor: ?CPointer<Unit> = None
        try {
            reactor = Some(newNetworkDriver(requestCapacity, payloadCapacity))
        } catch (failure: Exception) {
            shutdownQuietly(controlLane)
            throw failure
        } catch (failure: Error) {
            shutdownQuietly(controlLane)
            throw failure
        }
        let nativeHandle = reactor.getOrThrow()
        var views: ?StreamViews = None
        try {
            views = Some(adoptControlWake(controlLane, nativeHandle))
        } catch (failure: Exception) {
            retireNetworkDriverQuietly(nativeHandle)
            shutdownQuietly(controlLane)
            throw failure
        } catch (failure: Error) {
            retireNetworkDriverQuietly(nativeHandle)
            shutdownQuietly(controlLane)
            throw failure
        }
        this.dataClock = clock
        this.adoptDataStream = adopt
        this.capacity = requestCapacity
        this.payloadLimit = payloadCapacity
        this.control = controlLane
        this.native = nativeHandle
        this.wakeViews = views
        try {
            this.dispatcher = Some(spawnScoped { dispatchLoop() })
        } catch (failure: Exception) {
            abortHintLaneInScope(views.getOrThrow())
            retireNetworkDriverQuietly(nativeHandle)
            shutdownQuietly(controlLane)
            throw failure
        } catch (failure: Error) {
            abortHintLaneInScope(views.getOrThrow())
            retireNetworkDriverQuietly(nativeHandle)
            shutdownQuietly(controlLane)
            throw failure
        }
    }

    /* Static teardown helpers, usable before every member is initialized. */
    private static func shutdownQuietly(lane: LinuxStreamEngine): Unit {
        try {
            lane.shutdown()
        } catch (_: Exception) {
        } catch (_: Error) {
        }
    }

    private static func retireNetworkDriverQuietly(engine: CPointer<Unit>): Unit {
        try {
            retireNetworkDriver(engine)
        } catch (_: Exception) {
        } catch (_: Error) {
        }
    }

    /*
     * Ends a hint lane from an engine-owned task. `abort` is an ordinary
     * operation, so it needs a registered scope; a destructor caller is not
     * required to be inside one.
     */
    private static func abortHintLaneInScope(views: StreamViews): Unit {
        try {
            spawnScoped { views.direct.abort() }.await()
        } catch (_: Exception) {
        } catch (_: Error) {
        }
    }

    /*
     * Takes the completion read end once and adopts it into the control lane.
     * If adoption fails, the descriptor this call took is closed, so the
     * transfer never leaves an unmanaged descriptor behind.
     */
    private static func adoptControlWake(lane: LinuxStreamEngine, engine: CPointer<Unit>): StreamViews {
        let fd = takeNetworkWakeFD(engine)
        var committed = false
        try {
            let views = lane.adopt(fd, CapabilitySet(
                CapabilitySet.StreamReadOperations, ControlPayload, ControlReservation))
            committed = true
            views
        } finally {
            if (!committed) { closeOwnedFD(fd) }
        }
    }

    /**
     * 确定操作截止时间所属的时钟域。
     *
     * @return 创建引擎时选定的时钟。
     */
    public prop clock: Clock { get() { dataClock } }

    /* ---- client acquisition ---- */

    /**
     * 连接已解析的 TCP 地址，不额外设置套接字选项。
     *
     * @param peer 目标 IP 地址和端口。
     * @param options 调用方的取消与截止时间，期限须与引擎时钟同域。
     * @return 由流宿主接管的双工连接，调用方负责关闭；失败时不交付描述符。
     * @throws IllegalArgumentException 截止时间与引擎时钟域不匹配。
     * @throws IllegalStateException 当前没有已注册的 Oros 任务作用域。
     * @throws IOException 获取被取消、超时、容量不足、端点关闭或系统调用失败。
     */
    public func connect(peer: IPSocketAddress, options!: IOOptions): TcpConnection {
        connectConfigured(peer, options, None)
    }

    /**
     * 在发起 TCP 连接前应用选项，配置失败不交付连接。
     *
     * @param peer 目标 IP 地址和端口。
     * @param sockets 用于新套接字的选项，缓冲区字节数为请求值而非内核保证值。
     * @param options 调用方的取消与截止时间，期限须与引擎时钟同域。
     * @return 由流宿主接管的双工连接，调用方负责关闭；失败时不交付描述符。
     * @throws IllegalArgumentException 截止时间与引擎时钟域不匹配。
     * @throws IllegalStateException 当前没有已注册的 Oros 任务作用域。
     * @throws IOException 获取被取消、超时、容量不足、端点关闭或系统调用失败。
     */
    public func connect(peer: IPSocketAddress, sockets: TcpSocketOptions, options!: IOOptions): TcpConnection {
        connectConfigured(peer, options, Some(sockets))
    }

    private func connectConfigured(peer: IPSocketAddress, options: IOOptions, sockets: ?TcpSocketOptions): TcpConnection {
        let grant = acquire(NetOp.Connect, 0, 0, options, stage: Some({ request =>
            setNetworkRequestPeer(request, peer)
            if (let Some(configured) <- sockets) { setNetworkTcpOptions(request, configured) }
        }))
        finishIpConnection(grant)
    }

    /**
     * 连接已命名的 Unix 流端点，不解析主机名。
     *
     * @param peer 对端的路径或抽象地址。
     * @param options 调用方的取消与截止时间，期限须与引擎时钟同域。
     * @return 调用方负责关闭的双工连接，包含内核报告的本地及远端地址。
     * @throws IllegalArgumentException 地址未命名或期限时钟域不匹配。
     * @throws IllegalStateException 当前没有已注册的 Oros 任务作用域。
     * @throws IOException 操作停止、路径工作槽被占用、引擎关闭或系统调用失败。
     */
    public func connectUnix(peer: UnixEndpoint, options!: IOOptions): UnixConnection {
        let kind = namedUnixKind(peer)
        let grant = acquire(NetOp.UnixConnect, 0, 0, options,
            stage: Some({ request => setNetworkUnixPeer(request, kind, peer.name) }))
        finishUnixConnection(grant)
    }

    private func finishIpConnection(grant: NetworkGrant): TcpConnection {
        let prepared = completeConnection(grant, { outcome =>
            (requireConnectionAddress(outcome.local, "local"), requireConnectionAddress(outcome.peer, "peer"))
        })
        TcpConnection(prepared.local, prepared.remote, prepared.views)
    }

    private func finishUnixConnection(grant: NetworkGrant): UnixConnection {
        let prepared = completeConnection(grant, { outcome => outcome.unixConnectionAddresses() })
        UnixConnection(prepared.local, prepared.remote, prepared.views)
    }

    private static func requireConnectionAddress<T>(value: ?T, label: String): T {
        match (value) {
            case Some(address) => address
            case None => throw IOException(IOErrorKind.Other, 0,
                causes: [IllegalStateException("Decided acquisition recorded no ${label} address")])
        }
    }

    /*
     * Retires the lease, then publishes the prepared connection.
     *
     * A cleanup fault is the caller's own failure on a path where nothing else
     * failed, so the adopted-but-unpublished binding is aborted and the fault
     * is rethrown: no connection escapes, no descriptor is lost, and the scope
     * registration was already retired by the same call.
     */
    private func completeConnection<T>(grant: NetworkGrant,
        addresses: (NetworkOutcome) -> (T, T)): PreparedConnection<T> {
        let prepared = try { prepareConnection(grant, addresses) }
        catch (failure: Exception) { finishQuietly(grant); throw failure }
        catch (failure: Error) { finishQuietly(grant); throw failure }
        try {
            finishGrant(grant)
        } catch (failure: Exception) {
            discardPrepared(prepared.views)
            throw failure
        } catch (failure: Error) {
            discardPrepared(prepared.views)
            throw failure
        }
        prepared
    }

    private static func discardPrepared(views: StreamViews): Unit {
        try { discardViews(views) } catch (_: Exception) {} catch (_: Error) {}
    }

    /* ---- server and datagram endpoints ---- */

    /**
     * 绑定并监听 TCP 地址，不额外应用监听或已接受套接字选项。
     *
     * @param address 本地 IP 地址和端口，端口零表示由系统分配。
     * @param backlog 待接受连接队列长度，1 至 65535，默认 128。
     * @param options 取消与截止时间；默认不指定，期限须与引擎时钟同域。
     * @return 调用方负责关闭的监听器，通过 `localAddress` 查看实际绑定地址。
     * @throws IllegalArgumentException 队列长度越界或期限时钟域不匹配。
     * @throws NetworkIOException 绑定失败时阶段为 `ServerAccept`，保留尝试绑定的本地地址。
     * @throws IOException 取消、超时、资源不足或创建、配置、监听失败。
     */
    public func listen(address: IPSocketAddress, backlog!: Int32 = 128, options!: IOOptions = IOOptions()): LinuxTcpListener {
        listenConfigured(address, backlog, options, None)
    }

    /**
     * 绑定前配置 TCP 监听套接字；若指定接入选项，每次接受连接都在交付前应用。
     *
     * @param address 本地 IP 地址和端口，端口零表示由系统分配。
     * @param sockets 监听选项和可选的接入连接选项；仅 IPv6 监听器可设置 IPv6-only。
     * @param backlog 待接受连接队列长度，1 至 65535，默认 128。
     * @param options 取消与截止时间；默认不指定，期限须与引擎时钟同域。
     * @return 调用方负责关闭的监听器，通过 `localAddress` 查看实际绑定地址。
     * @throws IllegalArgumentException 队列长度越界或期限时钟域不匹配。
     * @throws NetworkIOException 绑定失败时阶段为 `ServerAccept`，保留尝试绑定的本地地址。
     * @throws IOException 取消、超时、资源不足或创建、配置、监听失败。
     */
    public func listen(address: IPSocketAddress, sockets: TcpListenOptions, backlog!: Int32 = 128,
        options!: IOOptions = IOOptions()): LinuxTcpListener {
        listenConfigured(address, backlog, options, Some(sockets))
    }

    private func listenConfigured(address: IPSocketAddress, backlog: Int32, options: IOOptions,
        configuration: ?TcpListenOptions): LinuxTcpListener {
        if (backlog < 1 || backlog > 65535) { throw IllegalArgumentException("TCP backlog must be in 1..65535") }
        options.checkActive(clock)
        let (id, local) = createEndpoint(address, NetworkBindMode.Listen(backlog, configuration))
        try {
            // A stop observed after bind must retire the descriptor, not publish a listener.
            options.checkActive(clock)
            LinuxTcpListener(this, id, local)
        } catch (failure: Exception) {
            discardEndpoint(id)
            throw failure
        } catch (failure: Error) {
            discardEndpoint(id)
            throw failure
        }
    }

    /**
     * 在当前作用域绑定并监听 Unix 流地址。停止不会删除内核已创建的节点。
     *
     * @param address 已命名的 Unix 路径或抽象地址；调用方负责清理文件系统节点。
     * @param backlog 待接受连接队列长度，1 至 65535，默认 128。
     * @param options 取消与截止时间；默认不指定，期限须与引擎时钟同域。
     * @return 需由调用方关闭的 Unix 监听器。
     * @throws IllegalArgumentException 队列长度越界、地址未命名或期限时钟域不匹配。
     * @throws IllegalStateException 当前没有已注册的 Oros 任务作用域。
     * @throws IOException 操作停止、路径工作槽被占用、引擎关闭或系统调用失败。
     */
    public func listenUnix(address: UnixEndpoint, backlog!: Int32 = 128,
        options!: IOOptions = IOOptions()): LinuxUnixListener {
        let kind = namedUnixKind(address)
        if (backlog < 1 || backlog > 65535) { throw IllegalArgumentException("Unix backlog must be in 1..65535") }
        openUnixEndpoint(address, kind, Some(backlog), options, { id => LinuxUnixListener(this, id, address) })
    }

    /**
     * 在当前作用域绑定 Unix 报文套接字，即使绑定后停止也不自动删除路径节点。
     *
     * @param address 已命名的 Unix 路径或抽象地址；调用方负责清理文件系统节点。
     * @param options 取消与截止时间；默认不指定，期限须与引擎时钟同域。
     * @return 需由调用方关闭的独立报文端点。
     * @throws IllegalArgumentException 地址未命名或期限时钟域不匹配。
     * @throws IllegalStateException 当前没有已注册的 Oros 任务作用域。
     * @throws IOException 操作停止、路径工作槽被占用、引擎关闭或系统调用失败。
     */
    public func bindUnixDatagram(address: UnixEndpoint, options!: IOOptions = IOOptions()): LinuxUnixDatagramSocket {
        openUnixEndpoint(address, namedUnixKind(address), None, options,
            { id => LinuxUnixDatagramSocket(this, id, address) })
    }

    private func openUnixEndpoint<T>(address: UnixEndpoint, kind: Int32, backlog: ?Int32, options: IOOptions,
        make: (Int64) -> T): T {
        options.checkActive(clock)
        let scope = requireAcquisitionScope()
        let observation = NetworkObservation(true)
        let sources = NetworkStopSources()
        let name = address.name.toArray()
        var id = 0i64
        var pinned = false
        var delivered = false
        try {
            sources.installScope(scope, options, observation)
            sources.install(options.token, options.deadline, clock, { code => observation.latchStop(code) })
            let launched = observation.submitEndpoint({ =>
                let (registered, endpoint) = registerEndpoint(
                    { => createNetworkUnixEndpoint(native, kind, name, backlog) }, pathname: kind == NetUnixKind.Pathname)
                (registered, endpoint.handle)
            }, observation.sampleActive(options, clock))
            let openId = match (launched) {
                case Some(registered) => registered
                case None => throw IOException(IOErrorKind.fromStatusCode(observation.latchedKind()), 0)
            }
            id = openId
            pinned = true
            awaitUnixOpen(openId)
            observation.detach()
            unpinEndpoint(openId)
            pinned = false
            let result = make(openId)
            let stopped = observation.commitDelivery(through: Some({ seal => commitEndpointDelivery(openId, seal) }),
                sampled: observation.sampleActive(options, clock))
            if (stopped != 0) { throw IOException(IOErrorKind.fromStatusCode(stopped), 0) }
            sources.release()
            delivered = true
            result
        } finally {
            if (pinned) {
                observation.detach()
                unpinEndpoint(id)
            }
            if (!delivered) {
                if (id != 0) { discardEndpoint(id) }
                sources.release(preserve: true)
            }
        }
    }

    private func awaitUnixOpen(id: Int64): Unit {
        synchronized(gate) {
            let endpoint = endpoints.get(id).getOrThrow()
            while (networkUnixEndpointIsOpening(endpoint.handle)) { gate.wait() }
            requireNetworkUnixEndpointReady(endpoint.handle)
        }
    }

    /**
     * 绑定基本 UDP 端点，按单条报文收发。
     *
     * @param address 本地 IP 地址和端口，端口零表示由系统分配。
     * @return 调用方负责关闭的已绑定套接字。
     * @throws NetworkIOException 绑定本地地址失败。
     * @throws IOException 端点容量不足、引擎关闭或套接字创建失败。
     */
    public func bindDatagram(address: IPSocketAddress): LinuxDatagramSocket {
        let (id, local) = createEndpoint(address, NetworkBindMode.Datagram)
        try {
            LinuxDatagramSocket(this, id, local)
        } catch (failure: Exception) {
            discardEndpoint(id)
            throw failure
        } catch (failure: Error) {
            discardEndpoint(id)
            throw failure
        }
    }

    /**
     * 按指定配置绑定 UDP 端点，之后可设置默认对端和接收过滤。
     *
     * @param address 本地 IP 地址和端口，端口零表示由系统分配。
     * @param configuration 绑定前应用的选项，默认 `UdpBindOptions()`。
     * @param options 取消与截止时间；默认不指定，期限须与引擎时钟同域。
     * @return 由调用方关闭的套接字；成功断开对端后仍保留本地绑定。
     * @throws IllegalArgumentException 截止时间与引擎时钟域不匹配。
     * @throws NetworkIOException 绑定本地地址失败。
     * @throws IOException 操作停止、端点容量不足、引擎关闭或套接字创建失败。
     */
    public func bindUdp(address: IPSocketAddress, configuration!: UdpBindOptions = UdpBindOptions(),
        options!: IOOptions = IOOptions()): LinuxUdpSocket {
        options.checkActive(clock)
        let (id, local) = createEndpoint(address, NetworkBindMode.Udp(configuration))
        try {
            options.checkActive(clock)
            LinuxUdpSocket(this, id, local)
        } catch (failure: Exception) { discardEndpoint(id); throw failure }
          catch (failure: Error) { discardEndpoint(id); throw failure }
    }

    func withUdpEndpoint<T>(id: Int64, options: IOOptions, operation: (CPointer<Unit>) -> T): T {
        options.checkActive(clock)
        let handle = pinEndpoint(id)
        try {
            operation(handle)
        } finally { unpinEndpoint(id) }
    }

    func commitDatagramPeer(id: Int64, publish: () -> Unit): Unit {
        synchronized(gate) {
            if (!stopping && let Some(endpoint) <- endpoints.get(id) && !endpoint.closeRequested) {
                publish()
                return
            }
            throw IOException(IOErrorKind.Closed, 0)
        }
    }

    func datagramEndpointLive(id: Int64): Bool {
        synchronized(gate) {
            if (!stopping && let Some(entry) <- endpoints.get(id)) { !entry.closeRequested } else { false }
        }
    }

    func checkDatagramReceiveCapacity(size: Int64): Unit {
        if (TaskScope.current().isNone()) {
            throw IllegalStateException("Datagram receive needs a registered task scope")
        }
        if (size > payloadLimit) {
            throw IOException(IOErrorKind.LimitExceeded, "Datagram exceeds the network payload budget")
        }
    }

    /*
     * Retires an endpoint this call registered but never published. The public
     * facade construction is the only step between registration and delivery,
     * so a refusal there must not leave a bound TCP or UDP owner behind.
     */
    private func discardEndpoint(id: Int64): Unit {
        try {
            closeEndpoint(id, discard: true)
        } catch (failure: Exception) {
            recordHardFault(-5)
        } catch (failure: Error) {
            recordHardFault(-5)
        }
    }

    /* Monotonic endpoint identity, or -1 when the counter is exhausted. */
    private func allocateEndpointId(): Int64 {
        if (nextEndpointId == Int64.Max) { return -1 }
        let id = nextEndpointId
        nextEndpointId++
        id
    }

    /*
     * Creates and registers one endpoint under the gate.
     *
     * Endpoints and live requests share the engine's one native request
     * capacity (`ol_net_prepare` admits an endpoint handle against the same
     * count), so the managed budget must charge both or admission here would
     * pass and be refused later by the native side. The identity and the
     * registry record are prepared before the native socket exists, and the
     * descriptor is retired on every failure; nothing is left bound.
     */
    private func registerEndpoint(open: () -> CPointer<Unit>, pathname!: Bool = false): (Int64, NetworkEndpoint) {
        synchronized(gate) {
            if (stopping) { throw IOException(IOErrorKind.Closed, 0) }
            if (endpoints.size >= capacity - preparing) {
                throw IOException(IOErrorKind.Busy, 0,
                    causes: [IOException(IOErrorKind.Busy, "Network endpoint capacity is exhausted")])
            }
            if (pathname) {
                observeUnixOpenLocked()
                if (openingUnix.isSome()) { throw IOException(IOErrorKind.Busy, 0) }
            }
            let id = allocateEndpointId()
            if (id < 0) {
                throw IOException(IOErrorKind.Busy, 0,
                    causes: [IllegalStateException("Endpoint identity exhausted")])
            }
            let ids = endpointIds.getOrThrow()
            let slot = ids.size
            if (ObserveNetworkFences) { checkNetworkStorageForQualification("endpoint") }
            let endpoint = NetworkEndpoint(slot)
            ids.add(id)
            var registered = false
            try {
                endpoints[id] = endpoint
                // Until the factory returns, no native handle exists in this record.
                endpoint.handle = open()
                endpoint.live = 1
                if (pathname) { openingUnix = Some(endpoint) }
                registered = true
                (id, endpoint)
            } finally {
                if (!registered) {
                    endpoints.remove(id)
                    ids.remove(at: slot)
                    gate.notifyAll()
                }
            }
        }
    }

    private func createEndpoint(address: IPSocketAddress, mode: NetworkBindMode): (Int64, IPSocketAddress) {
        let (id, endpoint) = registerEndpoint({ =>
            match (mode) {
                case NetworkBindMode.Listen(backlog, configuration) =>
                    createNetworkListener(native, address, backlog, configuration)
                case NetworkBindMode.Datagram => createNetworkDatagram(native, address)
                case NetworkBindMode.Udp(settings) => createNetworkDatagram(native, address, udp: Some(settings))
            }
        })
        var ready = false
        try {
            let bound = readNetworkAddress(endpoint.handle, NetAddressSelector.Local)
            if (bound.isNone()) { throw IllegalStateException("Endpoint has no local address") }
            endpoint.bound = bound
            ready = true
            (id, bound.getOrThrow())
        } finally {
            unpinEndpoint(id)
            if (!ready) { discardEndpoint(id) }
        }
    }

    // Only the registry gate may change the pending pointer. A completed worker
    // may emit the hint before registerEndpoint releases the gate.
    private func observeUnixOpenLocked(): Unit {
        if (let Some(endpoint) <- openingUnix && !networkUnixEndpointIsOpening(endpoint.handle)) {
            openingUnix = None
            gate.notifyAll()
        }
    }

    /* The live handle for one endpoint identity, pinned for a request. */
    private func pinEndpoint(id: Int64, listenerOption!: Bool = false): CPointer<Unit> {
        synchronized(gate) {
            match (endpoints.get(id)) {
                case Some(endpoint) =>
                    if (endpoint.closeRequested || stopping) { throw IOException(IOErrorKind.Closed, 0) }
                    if (endpoint.listenerQuery || (listenerOption && endpoint.live != 0)) {
                        throw IOException(IOErrorKind.Busy, 0)
                    }
                    endpoint.listenerQuery = listenerOption
                    endpoint.live++
                    endpoint.handle
                case None => throw IOException(IOErrorKind.Closed, 0,
                    causes: [IOException(IOErrorKind.Closed, "Endpoint is closed")])
            }
        }
    }

    private func unpinEndpoint(id: Int64, listenerOption!: Bool = false): Unit {
        synchronized(gate) {
            if (let Some(endpoint) <- endpoints.get(id)) {
                endpoint.live--
                if (listenerOption) { endpoint.listenerQuery = false }
            }
            gate.notifyAll()
        }
    }

    func queryTcpListenerOption(id: Int64, name: TcpListenerOptionName, options: IOOptions, bound: IPSocketAddress): Int64 {
        options.checkActive(clock)
        let scope = requireAcquisitionScope()
        let observation = NetworkObservation(false)
        let sources = NetworkStopSources()
        try {
            sources.installScope(scope, options, observation)
            sources.install(options.token, options.deadline, clock, { code => observation.latchStop(code) })
            let result = observation.submit({ =>
                let endpoint = pinEndpoint(id, listenerOption: true)
                try { readTcpListenerOption(endpoint, name, bound) }
                finally { unpinEndpoint(id, listenerOption: true) }
            }, observation.sampleActive(options, clock))
            if (let Some(value) <- result) {
                sources.release()
                return value
            }
            throw IOException(IOErrorKind.fromStatusCode(observation.latchedKind()), 0)
        } finally { sources.release(preserve: true) }
    }

    /* ---- acquisition machinery ---- */

    /*
     * Stages one request, installs its stop sources, and returns the grant that
     * owns them. Every failure before the grant exists frees the reservation.
     */
    private static func requireAcquisitionScope(): TaskScope {
        match (TaskScope.current()) {
            case Some(active) => active
            case None => throw IllegalStateException("Network acquisition needs a registered task scope")
        }
    }

    private func acquire(opcode: Int32, endpointId: Int64, size: Int64, options: IOOptions,
        destination!: ?Array<Byte> = None, stage!: ?(CPointer<Unit>) -> Unit = None): NetworkGrant {
        options.checkClock(clock)
        let scope = requireAcquisitionScope()
        options.checkActive(clock)
        let observation = NetworkObservation(NetOp.needsDescriptor(opcode), engineFence: Some(engineFence))
        let grant = NetworkGrant(opcode, endpointId, destination, observation, options)
        let endpointHandle = admitNetworkScope(grant, scope, options)
        var staged: ?CPointer<Unit> = None
        try {
            if (ObserveNetworkFences) { checkNetworkStorageForQualification("stage") }
            let request = reserveNetworkRequest(opcode, endpointHandle, size)
            staged = Some(request)
            observation.attach(request)
            if (let Some(prepareData) <- stage) { prepareData(request) }
            let halted = prepareNetworkSubmission(grant, options)
            let ran = observation.submit({ => submitNetworkRequest(grant, request) }, halted)
            if (ran.isNone()) { throw observation.stoppedFailure(observation.latchedKind()) }
            if (ObserveNetworkFences) { noteNetworkRequestSubmitted() }
            /*
             * Qualification window: the submission really reached the reactor
             * and this caller has not returned yet. It is outside the engine gate
             * and outside the observation monitor on purpose, so nothing that
             * needs either lock can be blocked by the witness.
             */
            if (ObserveNetworkFences) { holdSubmittedBeforeReturn() }
            grant
        } catch (failure: Exception) {
            if (!grant.submitted) { withdrawQuietly(grant, staged) }
            throw failure
        } catch (failure: Error) {
            if (!grant.submitted) { withdrawQuietly(grant, staged) }
            throw failure
        }
    }

    private func prepareNetworkSubmission(grant: NetworkGrant, options: IOOptions): ?IOException {
        let tracksClock = options.deadline.isSome()
        if (tracksClock) { synchronized(gate) { clockCalls.enter(grant, NetworkClockPhase.Staging) } }
        try {
            grant.installSources(clock)
            // Qualification parks an already pinned, prepared and charged request before submission.
            if (ObserveNetworkFences) { holdStagedShutdown() }
            if (stopping) { return None }
            grant.observation.sampleActive(options, clock)
        } finally {
            if (tracksClock) { synchronized(gate) { clockCalls.leave(grant) } }
        }
    }

    private func admitNetworkScope(grant: NetworkGrant, scope: TaskScope, options: IOOptions): ?CPointer<Unit> {
        // A scope must accept ownership before we can touch an endpoint or reserve native storage.
        var admitted = false
        try {
            grant.installScope(scope, options)
            let stopped = grant.observation.latchedKind()
            if (stopped != 0) { throw IOException(IOErrorKind.fromStatusCode(stopped), 0) }
            options.checkActive(clock)
            let endpoint = if (grant.endpointId == 0) { None<CPointer<Unit>> } else { Some(pinEndpoint(grant.endpointId)) }
            admitted = true
            endpoint
        } finally { if (!admitted) { grant.release(preserve: true) } }
    }

    private func reserveNetworkRequest(opcode: Int32, endpoint: ?CPointer<Unit>, size: Int64): CPointer<Unit> {
        synchronized(gate) {
            if (stopping) {
                throw IOException(IOErrorKind.Closed, 0,
                    causes: [IOException(IOErrorKind.Closed, "Network engine is stopping")])
            }
            if (size > payloadLimit) {
                throw IOException(IOErrorKind.LimitExceeded, "Datagram exceeds the network payload budget")
            }
            // The managed grant still owns credit after the native record is acknowledged.
            if (endpoints.size >= capacity - preparing) {
                throw IOException(IOErrorKind.Busy, "Network acquisition capacity is exhausted")
            }
            let request = prepareNetworkRequest(native, NetOp.nativeOpcode(opcode), endpoint, size)
            preparing++
            request
        }
    }

    private func submitNetworkRequest(grant: NetworkGrant, request: CPointer<Unit>): Unit {
        // A reactor decision can arrive immediately. Install the association
        // before submitting, and remove it under the same lock on refusal.
        synchronized(gate) {
            if (stopping) {
                throw IOException(IOErrorKind.Closed, 0,
                    causes: [IOException(IOErrorKind.Closed, "Network engine is stopping")])
            }
            let key = netHandleIdentity(request)
            jobs[key] = grant
            let status = unsafe { ol_net_submit(native, request) }
            if (status < 0) {
                jobs.remove(key)
                if (ObserveNetworkFences) { noteNetworkRefusalRollback(jobs.get(key).isSome(), jobs.size) }
                checkNetCall(status, "Network request submission was refused")
            }
            grant.submitted = true
            gate.notifyAll()
        }
    }

    /*
     * Withdraws a request whose caller already holds a failure, so a cleanup
     * fault can never replace that failure. The lease is still retired.
     */
    private func withdrawQuietly(grant: NetworkGrant, staged: ?CPointer<Unit>): Unit {
        try {
            withdraw(grant, staged, preserve: true)
        } catch (_: Exception) {
        } catch (_: Error) {
        }
    }

    /*
     * Withdraws a request that never reached the reactor: the registration is
     * removed, the handle detached, the reservation freed, and the grant's stop
     * sources released exactly once. A refused native free is a protocol fault,
     * never a quiet success.
     */
    private func withdraw(grant: NetworkGrant, staged: ?CPointer<Unit>,
        preserve!: Bool = false): Unit {
        if (let Some(request) <- staged) {
            synchronized(gate) { jobs.remove(netHandleIdentity(request)) }
            grant.observation.detach()
            if (unsafe { ol_net_free(request) } != 0) { recordHardFault(-5) }
        }
        finishGrant(grant, charged: staged.isSome(), preserve: preserve)
        /*
         * Releasing the admission debt is a managed fact, not a reactor record:
         * no native hint is produced for it. A dispatcher already parked on the
         * lane must therefore be woken here, or shutdown waits for a wake that
         * nothing will send. The wake is only a hint; every fact stays in the
         * counters and the ready queue.
         */
        synchronized(gate) { gate.notifyAll() }
    }

    /*
     * One lease spans staging, acknowledgement and publication/adoption, and it
     * retires in three deliberately ordered steps.
     *
     * The endpoint pin is not part of this lease: the native record no longer
     * references the endpoint once it was acknowledged and freed, so the pin is
     * returned first. Holding it across the caller's cleanup would deadlock a
     * `cancelWake` that synchronously closes its own socket and waits for that
     * endpoint, while this call waits for `cancelWake` to return.
     *
     * The admission credit and the scope registration are different: they stay
     * held until the caller-supplied `cancelWake`/`unsubscribe` callbacks have
     * really returned, so a second acquisition that would exceed the true
     * capacity is still refused during that window. They are returned in a
     * `finally`, so neither survives a cleanup `Exception` or `Error`; only an
     * earlier caller failure suppresses the cleanup failure itself.
     */
    private func finishGrant(grant: NetworkGrant, charged!: Bool = true,
        preserve!: Bool = false): Unit {
        if (!grant.claimRetirement()) { return }
        if (grant.endpointId != 0) { unpinEndpoint(grant.endpointId) }
        let tracksCleanup = charged && grant.hasClockWake()
        if (tracksCleanup) { synchronized(gate) { clockCalls.enter(grant, NetworkClockPhase.Retiring) } }
        try {
            grant.release()
        } catch (error: Exception) {
            if (!preserve) { throw error }
        } catch (error: Error) {
            if (!preserve) { throw error }
        } finally {
            if (charged) {
                synchronized(gate) {
                    if (tracksCleanup) { clockCalls.leave(grant) }
                    preparing--
                    gate.notifyAll()
                }
            }
        }
    }

    /*
     * Prepares the managed connection without publishing it.
     *
     * Publication is the caller's final step, after the lease is retired, so a
     * cleanup that faults can still abort an adopted-but-unpublished binding.
     * The arbitrations stay separate:
     *
     *   1. A stop that won after the native record was sealed but before any
     *      adoption wins here; the still-unowned descriptor is closed once.
     *   2. The stream lane adopts the descriptor; from then on only the binding
     *      owns it.
     *   3. `commitDelivery` seals the publication intent. A stop that latched
     *      during adoption still wins and the binding is aborted.
     *
     * A failure on any step releases exactly one owner and keeps precedence.
     */
    private func prepareConnection<T>(grant: NetworkGrant,
        addresses: (NetworkOutcome) -> (T, T)): PreparedConnection<T> {
        let opcode = grant.opcode
        let outcome = grant.observation.awaitDecided()
        var raw = outcome.fd
        var adopted: ?StreamViews = None
        try {
            if (raw < 0) {
                throw IOException(IOErrorKind.Other, 0,
                    causes: [IllegalStateException("Decided acquisition transferred no descriptor")])
            }
            /*
             * Qualification only: the decided descriptor is unadopted and this
             * call is its only owner. A stop latched while parked here must be
             * seen by the arbitration below, which closes the raw descriptor.
             */
            if (ObserveHandOffStages && !NetOp.isUnixStream(opcode)) { handOffPark(opcode, NetHandOffStage.BeforeAdopt) }
            let latched = grant.observation.deliveryStop()
            if (latched != 0) {
                /* Nothing adopted yet: this code is the descriptor's only owner. */
                let stop = grant.observation.stoppedFailure(latched)
                abandonHandOff(raw, None, preserve: true)
                raw = -1
                throw stop
            }
            let (local, remote) = addresses(outcome)
            adopted = Some(adoptConnection(raw, internet: !NetOp.isUnixStream(opcode)))
            raw = -1
            /*
             * Qualification only: the stream lane now owns the descriptor and
             * the publication intent is not sealed. A stop latched in this
             * window must abort the binding, never the raw descriptor.
             */
            if (ObserveHandOffStages && !NetOp.isUnixStream(opcode)) {
                handOffPark(opcode, NetHandOffStage.AdoptedBeforeCommit)
            }
            let late = if (NetOp.isAccept(opcode)) {
                grant.observation.commitDelivery(through: Some({ seal => commitEndpointDelivery(grant.endpointId, seal) }))
            } else { grant.observation.commitDelivery() }
            if (late != 0) {
                let stop = grant.observation.stoppedFailure(late)
                abandonHandOff(-1, adopted, preserve: true)
                adopted = None
                throw stop
            }
            /*
             * Qualification only: publication is sealed. A stop that arrives
             * from here on is not a hand-off loser, so the connection must still
             * be returned and stay duplex.
             */
            if (ObserveHandOffStages && !NetOp.isUnixStream(opcode)) { handOffPark(opcode, NetHandOffStage.Committed) }
            PreparedConnection<T>(local, remote, adopted.getOrThrow())
        } catch (failure: Exception) {
            abandonHandOff(raw, adopted, preserve: true)
            throw failure
        } catch (failure: Error) {
            abandonHandOff(raw, adopted, preserve: true)
            throw failure
        }
    }

    // The close and publication decisions use the same registry gate.
    // Pathname listener publication takes place after its opening pin is returned.
    private func commitEndpointDelivery(endpointId: Int64, seal: () -> Int32): Int32 {
        synchronized(gate) {
            if (!stopping && let Some(endpoint) <- endpoints.get(endpointId) && !endpoint.closeRequested) { return seal() }
            IOErrorKind.Closed.statusCode
        }
    }

    /*
     * Releases the single owner of a failed hand-off.
     *
     * `fd >= 0` means the descriptor is still unadopted, so it is closed
     * directly; otherwise the binding that adopted it is abandoned. A cleanup
     * fault is reported only when the caller has no earlier failure, because
     * that earlier failure is the fact the caller must see.
     */
    private static func abandonHandOff(fd: Int32, adopted: ?StreamViews,
        preserve!: Bool): Unit {
        try {
            /*
             * Qualification only: report which owner really released this
             * hand-off. `fd >= 0` is the unadopted descriptor closed directly;
             * an adopted binding is aborted instead. A call that owns neither
             * closes nothing and is not counted.
             */
            if (ObserveHandOffStages && (fd >= 0 || adopted.isSome())) { noteHandOffAbandon(adopted.isSome()) }
            match (adopted) {
                case Some(views) => discardViews(views)
                case None => closeOwnedFD(fd)
            }
        } catch (error: Exception) {
            if (!preserve) { throw error }
        } catch (error: Error) {
            if (!preserve) { throw error }
        }
    }

    /* The transferred native descriptor still belongs to this call until bind commits. */
    private func adoptConnection(fd: Int32, internet!: Bool): StreamViews {
        adoptDataStream(fd, if (internet) { tcpCapabilities } else { UnixCapabilities }, internet)
    }

    /*
     * Aborts a binding this function made but never published to a caller.
     *
     * The abort is the only thing that returns the binding's slots and its
     * descriptor, so its failure is reported rather than swallowed; callers
     * that already hold an earlier failure keep that one (see `abandonHandOff`).
     */
    private static func discardViews(views: StreamViews): Unit {
        spawnScoped { views.direct.abort() }.await()
    }

    /* ---- dispatcher ---- */

    /*
     * Healthy dispatch takes ready records then parks for a hint. A terminal
     * channel fault fences admission but never abandons a submitted record.
     * Normal shutdown leaves the lane open through the reactor's final hint.
     */
    /*
     * True once the engine really owes nothing: no submitted record is
     * undecided, no staging still holds an admission debt, and admission is
     * fenced. Both counters are managed facts, so this is evaluated under the
     * managed monitor, never inferred from a wake.
     */
    private func retirementReachedLocked(): Bool {
        stopping && jobs.size == 0 && preparing == 0 && openingUnix.isNone()
    }

    private func dispatchLoop(): Unit {
        while (true) {
            latchChannelFailure()
            var drained: Int64 = 0
            while (true) {
                let record = unsafe { ol_net_take(native) }
                if (unsafe { record.isNull() }) { break }
                settle(record)
                drained++
                if (drained == DrainBatch) { break }
            }
            let (retired, managedOnly, broken) = synchronized(gate) {
                observeUnixOpenLocked()
                (retirementReachedLocked(),
                    stopping && jobs.size == 0 && preparing > 0 && openingUnix.isNone(), hintBroken)
            }
            if (retired) { return }
            if (drained == DrainBatch) { continue }
            if (managedOnly) {
                /* After the fence no further native record can arrive. The
                 * remaining grant returns its debt on this monitor, not the
                 * hint lane. Before the fence keep reading that lane so an
                 * independent native channel fault can still wake us. */
                synchronized(gate) {
                    while (jobs.size == 0 && preparing > 0) {
                        if (ObserveNetworkFences) { noteNetworkManagedWait(stopping, jobs.size, preparing) }
                        gate.wait()
                    }
                }
                continue
            }
            if (broken) {
                /* The lane cannot wake this loop again, so a bounded fault
                 * drain keeps taking real records without spinning. */
                sleep(DispatcherFaultBackoff)
                continue
            }
            waitForHint(hint)
        }
    }

    /* Protocol reports without an original throwable use a native status. */
    private func recordHardFault(code: Int32): Unit {
        latchChannelFailure(fallback: -code)
    }

    /*
     * Keeps a fatal delivery failure for the teardown report without fencing
     * admission: the affected caller already received it, and the records of
     * the other accepted acquisitions still belong to their owners.
     */
    private func recordDispatcherFatal(error: Error): Unit {
        synchronized(gate) { if (dispatcherFatal.isNone()) { dispatcherFatal = Some(error) } }
    }

    /*
     * One wait path for both idle and outstanding requests. Only an actual
     * zero-byte read is EOF; a thrown read failure retains its original object
     * and the dispatcher still drains all admitted generations.
     */
    private func waitForHint(hint: Array<Byte>): Unit {
        if (ObserveNetworkFences) { noteNetworkHintPark() }
        let count = try {
            let reader = wakeViews.getOrThrow().direct.reader.getOrThrow()
            if (ObserveNetworkFences) {
                readNetworkHintForQualification({ => reader.read(hint, options: IOOptions()) })
            } else {
                reader.read(hint, options: IOOptions())
            }
        } catch (failure: Exception) {
            latchChannelFailure(raised: Some(failure), broken: true)
            return
        } catch (failure: Error) {
            latchChannelFailure(fatal: Some(failure), broken: true)
            return
        }
        if (count == 0) {
            if (ObserveNetworkFences) { noteNetworkHintEof() }
            /* Ordinary shutdown ends with a hint byte, not EOF. If native
             * already latched a cause, that cause wins over this fallback. */
            latchChannelFailure(fallback: 32, broken: true)
        } else if (ObserveNetworkFences) {
            noteNetworkHintRead()
        }
    }

    /*
     * Sample and claim under one gate. The native fault latch shuts the writer
     * down before the read wakes, so an already-latched errno must be sampled
     * before interpreting either EOF or a raised read error. A later native
     * failure caused by stopping cannot replace an original read failure.
     */
    private func latchChannelFailure(raised!: ?Exception = None, fatal!: ?Error = None,
        fallback!: Int32 = 0, broken!: Bool = false): Unit {
        synchronized(gate) {
            if (broken) { hintBroken = true }
            if (channelFailure.isSome() || channelFatal.isSome() || channelErrno != 0) { return }
            let nativeFault = unsafe { ol_net_take_fault(native) }
            let errno = if (nativeFault < 0) { -nativeFault } else { fallback }
            if (nativeFault < 0 || (raised.isNone() && fatal.isNone() && errno != 0)) {
                channelErrno = errno
                if (nativeFault < 0) { hintBroken = true }
            } else if (raised.isSome() || fatal.isSome()) {
                channelFailure = raised
                channelFatal = fatal
            } else {
                return
            }
            engineFence.store(true)
            unsafe { ol_net_stop(native) }
            gate.notifyAll()
        }
    }

    private func networkChannelFault(errno: Int32): IOException {
        IOException(IOErrorKind.Faulted, 0, nativeStatus: errno,
            causes: [IOException(IOErrorKind.Faulted, "Network completion channel faulted")])
    }

    /*
     * One decided record.
     *
     * Every allocation this path needs is prepared before the irreversible
     * descriptor take: the outcome object and the failure object exist first,
     * then at most one descriptor leaves the record. Addresses and the receive
     * prefix are read and copied while the record still owns everything, so a
     * copy failure can never strand an already transferred descriptor. The
     * record is detached, acknowledged and freed exactly once; a refused
     * retirement is a protocol fault, not a quiet success.
     *
     * Nothing here throws: a fatal error is delivered to the affected caller
     * and recorded for shutdown, while the dispatcher keeps draining so the
     * other accepted acquisitions still receive their own decision.
     */
    private func settle(record: CPointer<Unit>): Unit {
        let identity = netHandleIdentity(record)
        let grant = synchronized(gate) { jobs.remove(identity) }
        /*
         * Qualification only: the report is taken from the registry lookup
         * itself, so it states what `jobs` held for this record rather than
         * whether any record was seen at all.
         */
        if (ObserveNetworkFences) { noteNetworkRecordObserved(grant.isSome()) }
        match (grant) {
            case None =>
                /* An unregistered record is a protocol fault, not a routine
                 * case: retire it, then fence and report. */
                if (ObserveNetworkFences) { noteNetworkRecordUnregistered() }
                unsafe {
                    ol_net_ack(native, record)
                    ol_net_free(record)
                    ()
                }
                recordHardFault(-5)
            case Some(found) =>
                let observation = found.observation
                let status = unsafe { ol_net_result_status(record) }
                let count = unsafe { ol_net_result_count(record) }
                let value = unsafe { ol_net_result_value(record) }
                let nativeStatus = unsafe { ol_net_result_native(record) }
                if (found.opcode == NetOp.UnixPeer && value == NetResult.UnixPeerChanged) { observation.notePeerChange() }
                if (ObserveHandOffStages && found.needsDescriptor() && !NetOp.isUnixStream(found.opcode)) {
                    handOffPark(found.opcode, NetHandOffStage.SealedBeforeDetach)
                }
                var failure: ?IOException = None
                let fdOutcome = try {
                    let planned = try { readNetworkOutcome(found, record, status, count, value) } catch (cause: Exception) {
                        failure = Some(IOException(IOErrorKind.Faulted, count, nativeStatus: nativeStatus, causes: [cause]))
                        None<NetworkOutcome>
                    }
                    if (ObserveNetworkFences) { checkNetworkStorageForQualification("settle") }
                    if (failure.isNone() && status != 0) {
                        let terminal = decidedNetworkFailure(found.opcode, record, status, nativeStatus, count)
                        failure = Some(observation.projectDecidedFailure(found.options, status, terminal))
                    }
                    if (failure.isNone() && found.needsDescriptor()) {
                        let fd = unsafe { ol_net_take_fd(record) }
                        if (fd < 0) {
                            failure = Some(IOException(IOErrorKind.Other, 0,
                                causes: [IllegalStateException("Decided acquisition transferred no descriptor")]))
                        } else { planned.getOrThrow().fd = fd }
                    }
                    planned
                } catch (error: Error) {
                    // No fallible preparation follows a successful descriptor take.
                    retireRecord(observation, record)
                    observation.failFatal(error)
                    recordDispatcherFatal(error)
                    return
                }
                retireRecord(observation, record)
                if (ObserveHandOffStages && found.needsDescriptor() && !NetOp.isUnixStream(found.opcode)) {
                    handOffPark(found.opcode, NetHandOffStage.DetachedBeforeDecision)
                }
                if (let Some(error) <- failure) {
                    observation.fail(error)
                } else {
                    observation.succeed(fdOutcome.getOrThrow())
                }
        }
    }

    /*
     * Detaches the handle from callbacks, then retires admission and the record.
     * A refused acknowledgement or free is a protocol fault, reported through
     * the engine rather than silently advertising retirement.
     */
    private func retireRecord(observation: NetworkObservation, record: CPointer<Unit>): Unit {
        observation.detach()
        let acked = unsafe { ol_net_ack(native, record) }
        let released = unsafe { ol_net_free(record) }
        if (acked != 0 || released != 0) { recordHardFault(-5) }
    }

    /* ---- endpoint helpers shared with the listener and datagram types ---- */

    func acceptFrom(endpointId: Int64, options: IOOptions): TcpConnection {
        let grant = acquire(NetOp.Accept, endpointId, 0, options)
        /*
         * The local and peer addresses come from the accepted record itself,
         * not from the listener handle. Only the endpoint's admission fence
         * also participates in the managed publication decision.
         */
        finishIpConnection(grant)
    }

    func acceptUnixFrom(endpointId: Int64, options: IOOptions): UnixConnection {
        finishUnixConnection(acquire(NetOp.UnixAccept, endpointId, 0, options))
    }

    /*
     * Releases a grant whose caller already holds a failure. The cleanup fault
     * is dropped on purpose: the caller's original error is the fact it must
     * observe, and the lease itself has still been retired.
     */
    private func finishQuietly(grant: NetworkGrant): Unit {
        try {
            finishGrant(grant, preserve: true)
        } catch (_: Exception) {
        } catch (_: Error) {
        }
    }

    func sendDatagram(endpointId: Int64, peer: ?IPSocketAddress, source: ByteView, options: IOOptions): Unit {
        let op = if (peer.isSome()) { NetOp.SendTo } else { NetOp.Send }
        sendOneDatagram(op, endpointId, source, options, { request =>
            if (let Some(destination) <- peer) { setNetworkRequestPeer(request, destination) }
        })
    }

    func sendUnixDatagram(endpointId: Int64, peer: ?(UnixEndpoint, Int32), source: ByteView, options: IOOptions): Int64 {
        let op = if (peer.isSome()) { NetOp.UnixSendTo } else { NetOp.UnixSend }
        sendOneDatagram(op, endpointId, source, options, { request =>
            if (let Some((destination, kind)) <- peer) { setNetworkUnixPeer(request, kind, destination.name) }
        })
        source.size
    }

    private func sendOneDatagram(op: Int32, endpointId: Int64, source: ByteView, options: IOOptions,
        stageAddress: (CPointer<Unit>) -> Unit): Unit {
        let grant = acquire(op, endpointId, source.size, options, stage: Some({ request =>
            stageAddress(request)
            writeNetworkPayload(request, source, source.size)
        }))
        // An earlier send failure is never replaced by a stop-source cleanup fault.
        try {
            let outcome = grant.observation.awaitDecided()
            /* One datagram is never split: a short send is a transport result. */
            if (outcome.count != source.size) {
                throw IOException(IOErrorKind.Other, outcome.count,
                    causes: [IOException(IOErrorKind.Other, "Datagram send was shortened",
                        transferred: outcome.count)])
            }
        } catch (failure: Exception) {
            finishQuietly(grant)
            throw failure
        } catch (failure: Error) {
            finishQuietly(grant)
            throw failure
        }
        finishGrant(grant)
    }

    func receiveDatagram(endpointId: Int64, destination: Array<Byte>,
        options: IOOptions): Datagram {
        let grant = acquire(NetOp.ReceiveFrom, endpointId, destination.size, options, destination: Some(destination))
        consumeDecided(grant, { outcome =>
            Datagram(requireConnectionAddress(outcome.peer, "datagram source"), outcome.count, outcome.value)
        })
    }

    func receiveUnixDatagram(endpointId: Int64, destination: Array<Byte>, options: IOOptions): UnixDatagram {
        let grant = acquire(NetOp.UnixReceiveFrom, endpointId, destination.size, options, destination: Some(destination))
        consumeDecided(grant, { outcome => UnixDatagram(outcome.unixPeerAddress(), outcome.count, outcome.value) })
    }

    func connectUnixDatagram(endpoint: DatagramEndpoint<UnixEndpoint>, peer: UnixEndpoint, kind: Int32,
        options: IOOptions): Unit {
        let grant = acquire(NetOp.UnixPeer, endpoint.id, 0, options,
            stage: Some({ request => setNetworkUnixPeer(request, kind, peer.name) }))
        var published = false
        try {
            let observed = consumeDecided(grant, { outcome => outcome.unixPeerAddress() })
            endpoint.publishPeer(Some(observed))
            published = true
        } finally {
            if (!published && grant.observation.peerChanged()) {
                try { endpoint.close() }
                catch (_: Exception) { recordHardFault(-5) }
                catch (_: Error) { recordHardFault(-5) }
            }
        }
    }

    private func consumeDecided<T>(grant: NetworkGrant, consume: (NetworkOutcome) -> T): T {
        try {
            let result = consume(grant.observation.awaitDecided())
            finishGrant(grant)
            result
        } catch (failure: Exception) {
            finishQuietly(grant)
            throw failure
        } catch (failure: Error) {
            finishQuietly(grant)
            throw failure
        }
    }

    /*
     * Closes one endpoint and returns only once its descriptor and its native
     * handle are really gone. The handle stays registered until then, so an
     * accept or receive that pinned it before this call keeps a valid native
     * reference, and a second closer joins this wait instead of returning on
     * a partially finished close.
     */
    func closeEndpoint(id: Int64, sealFacade!: ?() -> Unit = None, discard!: Bool = false): Unit {
        synchronized(gate) {
            clockCalls.rejectSelfWait(Some(id))
            if (let Some(seal) <- sealFacade) { seal() }
            let endpoint = match (endpoints.get(id)) {
                case Some(value) => value
                case None => return
            }
            var firstPass = ObserveNetworkFences
            while (endpoints.get(id).isSome()) {
                let joining = endpoint.closeRequested
                if (!joining) {
                    endpoint.closeRequested = true
                    requestEndpointClose(endpoint.handle)
                    if (ObserveNetworkFences) { noteNetworkEndpointFenced() }
                }
                if (endpoint.live != 0) {
                    if (firstPass && joining) { noteNetworkEndpointCloseFollower() }
                    firstPass = false
                    gate.wait()
                    continue
                }
                // The dispatcher may still hold the pending endpoint pointer.
                observeUnixOpenLocked()
                /* All pins are gone. A descriptor still open here was deferred
                 * for a request that has since retired, so drive the close. */
                if (!endpointClosed(endpoint.handle)) {
                    requestEndpointClose(endpoint.handle)
                }
                // The gate still owns the handle. No fd is used or closed again.
                let releaseError = unsafe { ol_net_endpoint_close_error(endpoint.handle) }
                if (!freeClosedEndpoint(endpoint.handle)) {
                    /* A request that pinned before our flag is still inside the
                     * native record; its hand-off notifies this monitor. */
                    gate.wait()
                    continue
                }
                removeRetiredEndpoint(id, endpoint)
                if (releaseError > 0) {
                    endpoint.recordReleaseFailure(releaseError)
                    if ((discard || stopping) && endpointFailure.isNone()) { endpointFailure = Some(endpoint) }
                }
                break
            }
            // Joiners hold the same record; later calls cannot find it in the map.
            // Rollback preserves its primary error and reports release at shutdown.
            if (discard) { return }
            if (let Some(fatal) <- endpoint.closeFatal) { throw fatal }
            if (let Some(failure) <- endpoint.closeFailure) { throw failure }
        }
    }

    private func removeRetiredEndpoint(id: Int64, endpoint: NetworkEndpoint): Unit {
        // Once fenced, the ID vector is immutable and belongs to the shutdown walk.
        if (!stopping) {
            let ids = endpointIds.getOrThrow()
            let last = ids.size - 1
            if (endpoint.slot != last) {
                let moved = ids[last]
                ids[endpoint.slot] = moved
                endpoints.get(moved).getOrThrow().slot = endpoint.slot
            }
            ids.remove(at: last)
        }
        endpoint.handle = unsafe { CPointer<Unit>() }
        endpoints.remove(id)
        gate.notifyAll()
    }

    /* ---- shutdown ---- */

    /**
     * 停止接纳，排空获取请求并关闭端点，再等待网络线程和通知通道退出。重复调用共享关闭结果，不关闭借入的流宿主或已交付的连接。
     *
     * @throws IllegalStateException 时钟回调试图等待自身操作。
     * @throws IOException 端点释放或网络驱动退出失败。
     */
    public func shutdown(): Unit {
        let run = synchronized(gate) {
            clockCalls.rejectSelfWait(None)
            if (shutdownStarted) {
                false
            } else {
                shutdownStarted = true
                engineFence.store(true)
                gate.notifyAll()
                true
            }
        }
        if (!run) {
            synchronized(gate) {
                if (!shutdownDone && ObserveNetworkFences) { noteNetworkShutdownFollower() }
                while (!shutdownDone) { gate.wait() }
                if (let Some(error) <- shutdownFailure) { throw error }
                if (let Some(error) <- shutdownFatal) { throw error }
            }
            return
        }
        var failure: ?Exception = None
        var fatal: ?Error = None
        /*
         * Queued requests are still decided once and drained below.
         *
         * The control lane is not aborted here: `ol_net_stop` fences the
         * reactor, which decides every outstanding request and then publishes
         * one final completion wake before leaving. The dispatcher returns from
         * that real wake after draining its queue empty, so the lane is retired
         * only once nothing depends on it any more.
         */
        unsafe { ol_net_stop(native) }
        if (ObserveNetworkFences) { noteNetworkShutdownFenced() }
        if (let Some(task) <- dispatcher) {
            try {
                task.await()
            } catch (error: Exception) {
                failure = Some(error)
            } catch (error: Error) {
                fatal = Some(error)
            }
        }
        synchronized(gate) { while (preparing > 0) { gate.wait() } }
        /* A fault latched after the last drain is still a real report. */
        latchChannelFailure()
        /* Every request has retired, so every endpoint can be closed now. */
        let ids = synchronized(gate) {
            let owned = endpointIds.getOrThrow()
            endpointIds = None
            owned
        }
        for (i in 0..ids.size) {
            try {
                closeEndpoint(ids[i])
            } catch (error: Exception) {
                if (failure.isNone() && fatal.isNone()) { failure = Some(error) }
            } catch (error: Error) {
                if (failure.isNone() && fatal.isNone()) { fatal = Some(error) }
            }
        }
        let finalNativeFault: Int32 = try {
            retireNetworkDriver(native)
        } catch (error: Exception) {
            if (failure.isNone() && fatal.isNone()) { failure = Some(error) }
            0
        } catch (error: Error) {
            if (failure.isNone() && fatal.isNone()) { fatal = Some(error) }
            0
        }
        try {
            control.shutdown()
        } catch (error: Exception) {
            if (failure.isNone() && fatal.isNone()) { failure = Some(error) }
        } catch (error: Error) {
            if (failure.isNone() && fatal.isNone()) { fatal = Some(error) }
        }
        /* Channel failures precede the cleanup they triggered. Publish the
         * chosen outcome only after all resource and thread retirement. */
        synchronized(gate) {
            if (let Some(error) <- channelFailure) {
                failure = Some(error)
                fatal = None
            } else if (let Some(error) <- channelFatal) {
                failure = None
                fatal = Some(error)
            } else if (channelErrno != 0 || finalNativeFault < 0) {
                let code = if (channelErrno != 0) { channelErrno } else { -finalNativeFault }
                try {
                    if (ObserveNetworkFences) { checkNetworkStorageForQualification("report") }
                    failure = Some(networkChannelFault(code))
                    fatal = None
                } catch (error: Error) {
                    failure = None
                    fatal = Some(error)
                }
            } else if (failure.isNone() && fatal.isNone()) {
                fatal = dispatcherFatal
                if (fatal.isNone() && let Some(retired) <- endpointFailure) {
                    fatal = retired.closeFatal
                    if (let Some(release) <- retired.closeFailure) { failure = Some(release) }
                }
            }
            shutdownFailure = failure
            shutdownFatal = fatal
            shutdownDone = true
            gate.notifyAll()
        }
        if (let Some(error) <- failure) { throw error }
        if (let Some(error) <- fatal) { throw error }
    }
}

/**
 * 持有一个 TCP 监听端点；选项查询与接受连接互斥。
 */
public class LinuxTcpListener <: TcpListener {
    private let engine: LinuxNetworkEngine
    private let id: Int64
    private let local: IPSocketAddress
    private let gate = Monitor()
    private var closed = false

    init(engine: LinuxNetworkEngine, id: Int64, local: IPSocketAddress) {
        this.engine = engine
        this.id = id
        this.local = local
    }

    /**
     * 确定操作截止时间所属的时钟域。
     *
     * @return 创建引擎时选定的时钟。
     */
    public prop clock: Clock { get() { engine.clock } }

    /**
     * 查看绑定时内核实际选定的本地端点。
     *
     * @return 包含实际端口号的 IP 套接字地址。
     */
    public prop localAddress: IPSocketAddress { get() { local } }

    /**
     * 在当前任务作用域等待并接管一条连接。
     *
     * @param options 调用方的取消与截止时间，期限须与引擎时钟同域。
     * @return 带有内核报告地址的双工连接；调用方独立关闭，关闭监听器不会撤回它。
     * @throws IllegalArgumentException 截止时间与引擎时钟域不匹配。
     * @throws IllegalStateException 当前没有已注册的 Oros 任务作用域。
     * @throws IOException 获取被取消、超时、容量不足、端点关闭或系统调用失败。
     */
    public func accept(options!: IOOptions): TcpConnection {
        synchronized(gate) {
            if (closed) { throw IOException(IOErrorKind.Closed, 0) }
        }
        engine.acceptFrom(id, options)
    }

    /**
     * 查询监听套接字实际生效的内核选项，不能与接受连接同时执行。
     *
     * @param name 要查询的选项，`Ipv6Only` 仅适用于 IPv6。
     * @param options 取消与截止时间；默认不指定，期限须与引擎时钟同域。
     * @return 布尔值编码为 0 或 1，缓冲区大小以字节为单位。
     * @throws NetworkIOException 选项与地址族不符或内核拒绝查询。
     * @throws IllegalArgumentException 截止时间与引擎时钟域不匹配。
     * @throws IllegalStateException 当前没有已注册的 Oros 任务作用域。
     * @throws IOException 获取被取消、超时、容量不足、端点关闭或系统调用失败。
     */
    public func getOption(name: TcpListenerOptionName, options!: IOOptions = IOOptions()): Int64 {
        if (let TcpListenerOptionName.Ipv6Only <- name && !local.isIPv6()) {
            throw NetworkIOException(NetworkPhase.ServerAccept, NetworkErrorCode.UnsupportedFamily, IOErrorKind.Other, 0)
        }
        engine.queryTcpListenerOption(id, name, options, local)
    }

    /**
     * 停止接纳新操作，等待该端点及在途请求退役，不关闭已交付连接；重复调用等待同一次退役。
     *
     * @throws IllegalStateException 时钟回调试图等待自身操作。
     * @throws IOException 原生端点释放失败。
     */
    public func close(): Unit {
        engine.closeEndpoint(id, sealFacade: Some({ => synchronized(gate) { closed = true } }))
    }
}

/**
 * 持有一个已绑定的 UDP 端点，每次调用处理一条报文。
 */
public class LinuxDatagramSocket <: DatagramSocket {
    private let engine: LinuxNetworkEngine
    private let id: Int64
    private let local: IPSocketAddress
    private let gate = Monitor()
    private var closed = false

    init(engine: LinuxNetworkEngine, id: Int64, local: IPSocketAddress) {
        this.engine = engine
        this.id = id
        this.local = local
    }

    /**
     * 确定操作截止时间所属的时钟域。
     *
     * @return 创建引擎时选定的时钟。
     */
    public prop clock: Clock { get() { engine.clock } }

    /**
     * 查看绑定时内核实际选定的本地端点。
     *
     * @return 包含实际端口号的 IP 套接字地址。
     */
    public prop localAddress: IPSocketAddress { get() { local } }

    /**
     * 向指定对端发送一条完整的 UDP 报文，不拆分短写。
     *
     * @param peer 本次发送的目标 IP 地址和端口。
     * @param source 调用期间借用的载荷，允许为空。
     * @param options 调用方的取消与截止时间，期限须与引擎时钟同域。
     * @throws IllegalArgumentException 截止时间与引擎时钟域不匹配。
     * @throws IllegalStateException 当前没有已注册的 Oros 任务作用域。
     * @throws IOException 端点关闭、载荷超出预算、操作停止或发送不完整。
     */
    public func sendTo(peer: IPSocketAddress, source: ByteView, options!: IOOptions): Unit {
        synchronized(gate) {
            if (closed) { throw IOException(IOErrorKind.Closed, 0) }
        }
        engine.sendDatagram(id, Some(peer), source, options)
    }

    /**
     * 消费一条报文，缓冲区不足时只复制前缀；空报文不是 EOF。
     *
     * @param destination 本次独占借用的目标数组，长度为零仍会消费报文。
     * @param options 调用方的取消与截止时间，期限须与引擎时钟同域。
     * @return 发送方地址、复制字节数及原报文长度，可据此判断截断。
     * @throws IllegalArgumentException 截止时间与引擎时钟域不匹配。
     * @throws IllegalStateException 当前没有已注册的 Oros 任务作用域。
     * @throws IOException 端点关闭、收取冲突、容量不足、操作停止或接收失败。若已有进度，`transferred` 对应已写入的前缀。
     */
    public func receiveFrom(destination: Array<Byte>, options!: IOOptions): Datagram {
        synchronized(gate) {
            if (closed) { throw IOException(IOErrorKind.Closed, 0) }
        }
        engine.receiveDatagram(id, destination, options)
    }

    /**
     * 停止接纳新操作，等待该端点及在途请求退役，不关闭引擎。
     *
     * @throws IllegalStateException 时钟回调试图等待自身操作。
     * @throws IOException 原生端点释放失败。
     */
    public func close(): Unit {
        engine.closeEndpoint(id, sealFacade: Some({ => synchronized(gate) { closed = true } }))
    }
}
