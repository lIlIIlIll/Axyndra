/*
 * Explicitly selected Linux system resolver (`oros_linux.net.resolver`).
 *
 * This subpackage is separate from `oros_linux.net` on purpose: a consumer
 * that only dials numeric endpoints, runs HTTP over them, or combines pure
 * packages never links the system resolver's `getaddrinfo` implementation. Only
 * a program that names this class selects it.
 *
 * The native lane (`linux/native/ol_resolver.{c,h}`) runs the platform
 * `getaddrinfo` on a bounded private worker pool. This layer owns admission,
 * clock-domain and deadline decisions, the caller's cancellation sources, the
 * completion hint lane and the ordered shutdown. No managed pointer, closure or
 * callback crosses the ABI: the host bytes are copied into the request before
 * submission and the returned addresses are copied back as raw octets.
 *
 * Acquisition rules (docs/oros/wirestack-interfaces.md §2):
 *   - `resolve` requires a registered task scope, like every other Oros
 *     operation that can wait; scope drain latches `Closed` so a blocked lookup
 *     returns instead of holding the scope open.
 *   - The caller's token and absolute deadline are installed before submission
 *     and released only after the original native record has been taken,
 *     acknowledged and freed.
 *   - `resolve` returns only after the native record is really retired, so no
 *     cancelled call leaves an unowned background lookup behind.
 *   - Addresses are never fabricated: a lookup with no usable answer fails.
 */
package oros_linux.net.resolver

import oros.concurrent.{CancellationRegistration, CancellationToken, RetirementRegistration, ScopeTask,
    TaskScope, spawnScoped}
import oros.io.{CapabilitySet, EngineLimits, IOException, IOErrorKind, IOOptions, StreamViews}
import oros.net.{DnsAddressFamily, NetworkErrorCode, NetworkIOException, NetworkPhase, Resolver,
    ResolverObservation, ResolverResourceSnapshot}
import oros.time.{Clock, MonotonicInstant, SystemClock, WakeToken}
import oros_linux.LinuxStreamEngine
import std.collection.HashMap
import std.net.{IPAddress, IPSocketAddress, IPv4Address, IPv6Address}
import std.sync.Monitor

foreign {
    func ol_resolver_new(requestCapacity: Int64, workerCount: Int64, addressLimit: Int32,
        error: CPointer<Int32>): CPointer<Unit>
    func ol_resolver_take_wake_fd(engine: CPointer<Unit>): Int32
    func ol_resolver_work_snapshot(engine: CPointer<Unit>): UInt64
    func ol_resolver_prepare_query(engine: CPointer<Unit>, key: Int64, maxAddresses: Int32, family: Int32,
        error: CPointer<Int32>): CPointer<Unit>
    func ol_resolver_request_host(request: CPointer<Unit>, bytes: CPointer<UInt8>, size: Int32): Int32
    func ol_resolver_request_port(request: CPointer<Unit>, port: Int32): Int32
    func ol_resolver_submit(engine: CPointer<Unit>, request: CPointer<Unit>): Int32
    func ol_resolver_request_stop(request: CPointer<Unit>, stopCode: Int32): Int32
    func ol_resolver_take(engine: CPointer<Unit>): CPointer<Unit>
    func ol_resolver_take_fault(engine: CPointer<Unit>): Int32
    func ol_resolver_result_status(request: CPointer<Unit>): Int32
    func ol_resolver_result_native(request: CPointer<Unit>): Int32
    func ol_resolver_result_error_class(request: CPointer<Unit>): Int32
    func ol_resolver_result_system_errno(request: CPointer<Unit>): Int32
    func ol_resolver_result_count(request: CPointer<Unit>): Int64
    func ol_resolver_result_duplicates(request: CPointer<Unit>): Int64
    func ol_resolver_result_address(request: CPointer<Unit>, index: Int32, octets: CPointer<UInt8>,
        capacity: Int32, family: CPointer<Int32>, port: CPointer<Int32>,
        scopeId: CPointer<Int32>): Int32
    func ol_resolver_ack(engine: CPointer<Unit>, request: CPointer<Unit>): Int32
    func ol_resolver_free(request: CPointer<Unit>): Int32
    func ol_resolver_stop(engine: CPointer<Unit>): Unit
    func ol_resolver_request_shutdown(engine: CPointer<Unit>): CPointer<Unit>
    func ol_resolver_exit_outcome(exitControl: CPointer<Unit>): Int32
    func ol_resolver_ack_exit(engine: CPointer<Unit>): Int32
    func ol_resolver_destroyable(engine: CPointer<Unit>): Int32
    func ol_resolver_destroy(engine: CPointer<Unit>): Int32
    /* POSIX close, declared per package; used only to reclaim an owned fd. */
    func close(fd: Int32): Int32
}

/* Native status/stop constants, mirroring ol_resolver.h. */
class ResolverStatus {
    static let Cancelled: Int32 = -1
    static let TimedOut: Int32 = -2
    static let Closed: Int32 = -3
    static let NotDecided: Int32 = -4
    static let Unresolved: Int32 = -5
}

class ResolverFailureClass {
    static let Temporary: Int32 = 1
    static let NameNotFound: Int32 = 2
    static let NoData: Int32 = 3
    static let Family: Int32 = 4
    static let System: Int32 = 5
}

class ResolverFamily {
    static let Any: Int32 = 0
    static let IPv4: Int32 = 4
    static let IPv6: Int32 = 6
}

type SystemResolverAnswer = (Array<IPSocketAddress>, Int64)

/**
 * 保存一次系统查询的主机名和按首次出现顺序去重的地址结果。
 */
public struct SystemResolverResult {
    /**
     * 标识本次实际提交的查询名称。
     *
     * @return 调用方传入的原始主机字符串。
     */
    public let queriedHost: String
    /**
     * 统计形成返回前缀时跳过的重复项，按地址族、地址、端口和 IPv6 作用域去重。
     *
     * @return 达到结果上限前观察到的重复次数。
     */
    public let duplicatesRemoved: Int64
    private let endpoints: Array<IPSocketAddress>

    init(host: String, answer: SystemResolverAnswer) {
        let (values, duplicates) = answer
        queriedHost = host
        endpoints = values
        duplicatesRemoved = duplicates
    }

    /**
     * 按系统首次返回的顺序复制端点。
     *
     * @return 包含查询端口的独立数组，修改它不影响后续读取。
     */
    public prop addresses: Array<IPSocketAddress> { get() { endpoints.clone() } }

    /**
     * 说明系统查询结果没有可用的 DNS 过期时间。
     *
     * @return 始终为 `None`，不能据此推断地址永久有效。
     */
    public prop expiresAt: ?MonotonicInstant { get() { None } }
}

/*
 * One blocking resolve's settlement. Stop and submission share this monitor in
 * the same way the network acquisition lane does: a stop that latched before
 * submission is observed here, and the native stop call runs under the monitor
 * that recorded it.
 */
class ResolveObservation {
    private let gate = Monitor()
    private var handle: ?CPointer<Unit> = None
    private var answer: ?SystemResolverAnswer = None
    private var failure: ?IOException = None
    private var fatal: ?Error = None
    private var stopCode: Int32 = 0
    let addressLimit: Int32
    let detailed: Bool

    init(addressLimit: Int32, detailed: Bool) {
        this.addressLimit = addressLimit
        this.detailed = detailed
    }

    func attach(request: CPointer<Unit>): Unit {
        synchronized(gate) { handle = Some(request) }
    }

    /* Withdraws the handle so no later callback can reach a freed pointer. */
    func detach(): Unit {
        synchronized(gate) { handle = None }
    }

    func succeed(result: SystemResolverAnswer): Unit {
        synchronized(gate) {
            if (!decidedLocked()) { answer = Some(result) }
            gate.notifyAll()
        }
    }

    func fail(error: IOException): Unit {
        synchronized(gate) {
            if (!decidedLocked()) { failure = Some(error) }
            gate.notifyAll()
        }
    }

    func failFatal(error: Error): Unit {
        synchronized(gate) {
            if (!decidedLocked()) { fatal = Some(error) }
            gate.notifyAll()
        }
    }

    /* Latches the first stop class, then stops the original native request. */
    func latchStop(code: Int32): Unit {
        synchronized(gate) {
            if (decidedLocked() || stopCode != 0) { return }
            stopCode = code
            gate.notifyAll()
            if (let Some(request) <- handle) {
                /* A bounded native state call: it never runs managed code. */
                unsafe { ol_resolver_request_stop(request, code); () }
            }
        }
    }

    func latchedKind(): Int32 { synchronized(gate) { stopCode } }

    private func decidedLocked(): Bool { answer.isSome() || failure.isSome() || fatal.isSome() }

    /*
     * Waits for the decided record. A stop must still wait for the original
     * record to be retired: returning earlier would leave a lookup nobody owns.
     */
    func awaitDecided(): SystemResolverAnswer {
        synchronized(gate) {
            while (!decidedLocked()) { gate.wait() }
            if (let Some(error) <- failure) { throw error }
            if (let Some(error) <- fatal) { throw error }
            match (answer) {
                case Some(result) => result
                case None => throw IllegalStateException("Resolution settled without a result")
            }
        }
    }
}

/* Installed stop sources for one resolve; released exactly once. */
class ResolveStopSources {
    private var subscription: ?CancellationRegistration = None
    private var wake: ?WakeToken = None
    private var released = false

    func install(token: CancellationToken, at: ?MonotonicInstant, clock: Clock,
        onStop: (Int32) -> Unit): Unit {
        subscription = Some(token.subscribe({ => onStop(IOErrorKind.Cancelled.statusCode) }))
        match (at) {
            case Some(due) => wake = Some(clock.scheduleWake(due, { => onStop(IOErrorKind.TimedOut.statusCode) }))
            case None => ()
        }
    }

    func release(): Unit {
        if (released) { return }
        released = true
        if (let Some(active) <- subscription) {
            subscription = None
            active.unsubscribe()
        }
        if (let Some(active) <- wake) {
            wake = None
            active.cancelWake()
        }
    }
}

/* Maps a decided stop class or refusal onto the public I/O taxonomy. */
func resolverFailure(status: Int32, native: Int32): IOException {
    let kind = if (status == ResolverStatus.Cancelled) {
        IOErrorKind.Cancelled
    } else if (status == ResolverStatus.TimedOut) {
        IOErrorKind.TimedOut
    } else if (status == ResolverStatus.Closed) {
        IOErrorKind.Closed
    } else {
        IOErrorKind.Other
    }
    let code: Int32 = if (native != 0) { native } else if (status > 0) { status } else { 0 }
    var causes: Array<Exception> = []
    if (status == ResolverStatus.Unresolved) {
        causes = [IllegalStateException("System resolver returned no usable address")]
    }
    IOException(kind, 0, nativeStatus: code, causes: causes)
}

private func decidedResolverFailure(record: CPointer<Unit>, status: Int32, native: Int32): IOException {
    let category = unsafe { ol_resolver_result_error_class(record) }
    let code = match (category) {
        case n where n == ResolverFailureClass.Temporary => NetworkErrorCode.TemporaryFailure
        case n where n == ResolverFailureClass.NameNotFound => NetworkErrorCode.NameNotFound
        case n where n == ResolverFailureClass.NoData => NetworkErrorCode.NoData
        case n where n == ResolverFailureClass.Family => NetworkErrorCode.UnsupportedFamily
        case n where n == ResolverFailureClass.System => NetworkErrorCode.SystemFailure
        case _ => return resolverFailure(status, native)
    }
    let errno: Int32 = if (category == ResolverFailureClass.System) { unsafe { ol_resolver_result_system_errno(record) } }
        else { 0 }
    let causes: Array<Exception> = if (errno == 0) { [] }
        else { [IOException(IOErrorKind.Other, 0, nativeStatus: errno)] }
    NetworkIOException(NetworkPhase.Dns, code, IOErrorKind.Other, 0, nativeStatus: native, causes: causes)
}

/* A refused FFI call, never a lookup result. */
func checkResolverCall(status: Int32): Unit {
    if (status >= 0) { return }
    throw resolverStagingFailure(status)
}

/* Maps a staging refusal onto its exact class. */
func resolverStagingFailure(status: Int32): IOException {
    let errno = -status
    let kind = if (errno == 16) {
        IOErrorKind.Busy
    } else if (errno == 7) {
        IOErrorKind.LimitExceeded
    } else if (errno == 125 || errno == 9) {
        IOErrorKind.Closed
    } else {
        IOErrorKind.Other
    }
    IOException(kind, 0, nativeStatus: errno)
}

func newResolverDriver(requestCapacity: Int64, workerCount: Int64, addressLimit: Int32): CPointer<Unit> {
    let error = Array<Int32>(1, repeat: 0)
    let handle = unsafe {
        let pin = acquireArrayRawData(error)
        try { ol_resolver_new(requestCapacity, workerCount, addressLimit, CPointer<Int32>(pin.pointer)) }
        finally { releaseArrayRawData(pin) }
    }
    if (unsafe { handle.isNull() }) {
        let status = error[0]
        if (status == -22) { throw IllegalArgumentException("The system resolver refused its configuration") }
        throw resolverStagingFailure(status)
    }
    handle
}

/* Copies the caller's UTF-8 host bytes into the native request. */
func setResolverHost(request: CPointer<Unit>, host: String): Unit {
    let status = unsafe {
        let pin = acquireArrayRawData(host.rawData())
        try { ol_resolver_request_host(request, CPointer<UInt8>(pin.pointer), Int32(host.size)) }
        finally { releaseArrayRawData(pin) }
    }
    checkResolverCall(status)
}

func setResolverPort(request: CPointer<Unit>, port: UInt16): Unit {
    checkResolverCall(unsafe { ol_resolver_request_port(request, Int32(port)) })
}

/* Rebuilds one retained address; never reads past the reported octet count. */
func readResolverAddress(request: CPointer<Unit>, index: Int32): IPSocketAddress {
    let octets = Array<Byte>(16, repeat: 0)
    let family = Array<Int32>(1, repeat: 0)
    let port = Array<Int32>(1, repeat: 0)
    let scope = Array<Int32>(1, repeat: 0)
    let size = unsafe {
        let octetsPin = acquireArrayRawData(octets)
        let familyPin = acquireArrayRawData(family)
        let portPin = acquireArrayRawData(port)
        let scopePin = acquireArrayRawData(scope)
        try {
            ol_resolver_result_address(request, index, CPointer<UInt8>(octetsPin.pointer), 16,
                CPointer<Int32>(familyPin.pointer), CPointer<Int32>(portPin.pointer),
                CPointer<Int32>(scopePin.pointer))
        } finally {
            releaseArrayRawData(scopePin)
            releaseArrayRawData(portPin)
            releaseArrayRawData(familyPin)
            releaseArrayRawData(octetsPin)
        }
    }
    if (size != 4 && size != 16) {
        throw IllegalStateException("Native resolver address has an unsupported octet count")
    }
    let used = Array<Byte>(Int64(size), repeat: 0)
    for (position in 0..Int64(size)) { used[position] = octets[position] }
    if (family[0] == ResolverFamily.IPv6 && size == 16) {
        let ipv6 = IPv6Address.readBigEndian(used)
        let address: IPAddress = if (scope[0] == 0) {
            ipv6
        } else {
            ipv6.scope(UInt32(scope[0]))
        }
        return IPSocketAddress(address, UInt16(port[0]))
    }
    if (family[0] == ResolverFamily.IPv4 && size == 4) {
        let address: IPAddress = IPv4Address.readBigEndian(used)
        return IPSocketAddress(address, UInt16(port[0]))
    }
    throw IllegalStateException("Native resolver address has an unsupported family")
}

func resolverHandleIdentity(handle: CPointer<Unit>): UIntNative {
    unsafe { handle.toUIntNative() }
}

/**
 * 显式选择 Linux 系统名称解析器。构造时启动有界工作线程池和完成分发任务，导入包不启动线程。
 */
public class LinuxSystemResolver <: Resolver {
    private static let ControlPayload: Int64 = 1
    private static let ControlReservation: Int64 = 65536
    private static let MaxRequests: Int64 = 65536
    private static let MaxWorkers: Int32 = 32
    private static let MaxAddresses: Int32 = 32
    private static let DrainBatch: Int64 = 32

    private let gate = Monitor()
    private let hint = Array<Byte>(1, repeat: 0)
    private var jobs = HashMap<UIntNative, ResolveObservation>()
    private let observations = ResolverObservation()
    private var historical: ?ResolverResourceSnapshot = None
    private let requestCapacity: Int64
    private let maxAddresses: Int32
    private let clockValue: Clock
    private let native: CPointer<Unit>
    private let control: LinuxStreamEngine
    private var wakeViews: ?StreamViews = None
    private var dispatcher: ?ScopeTask<Unit> = None
    private var nextKey: Int64 = 0
    private var preparing: Int64 = 0
    private var stopping = false
    private var shutdownStarted = false
    private var shutdownDone = false
    private var shutdownFailure: ?Exception = None
    private var lostHint = false
    private var shutdownFatal: ?Error = None
    private var dispatchFailure: ?Exception = None
    private var dispatchFatal: ?Error = None
    private var dispatchErrno: Int32 = 0

    /**
     * 创建独立的系统解析器并启动工作线程。
     *
     * @param requestCapacity 原生在途查询上限，1 至 65536，默认 64。
     * @param workerCount 工作线程数，1 至 32，默认 2。
     * @param maxAddresses 单次结果地址上限，1 至 32，默认 16。
     * @param clock 查询截止时间使用的时钟，默认 `SystemClock()`。
     * @throws IllegalArgumentException 配置超出支持范围。
     * @throws IOException 原生解析器或完成通知通道初始化失败。
     */
    public init(requestCapacity!: Int64 = 64, workerCount!: Int32 = 2,
        maxAddresses!: Int32 = 16, clock!: Clock = SystemClock()) {
        if (requestCapacity <= 0 || requestCapacity > MaxRequests || workerCount <= 0 ||
            workerCount > MaxWorkers || maxAddresses <= 0 || maxAddresses > MaxAddresses) {
            throw IllegalArgumentException("Invalid system resolver limits")
        }
        this.requestCapacity = requestCapacity
        this.maxAddresses = maxAddresses
        this.clockValue = clock
        /* Everything is built in locals first, so a failure retires the lanes
         * already started without touching a half-initialized engine. */
        let controlLane = LinuxStreamEngine(limits: EngineLimits(2 * ControlReservation, 4, 4),
            clock: clock)
        var reactor: ?CPointer<Unit> = None
        try {
            reactor = Some(newResolverDriver(requestCapacity, Int64(workerCount), maxAddresses))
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
            retireResolverDriverQuietly(nativeHandle)
            shutdownQuietly(controlLane)
            throw failure
        } catch (failure: Error) {
            retireResolverDriverQuietly(nativeHandle)
            shutdownQuietly(controlLane)
            throw failure
        }
        this.control = controlLane
        this.native = nativeHandle
        this.wakeViews = views
        try {
            this.dispatcher = Some(spawnScoped { dispatchLoop() })
        } catch (failure: Exception) {
            abortHintLaneInScope(views.getOrThrow())
            retireResolverDriverQuietly(nativeHandle)
            shutdownQuietly(controlLane)
            throw failure
        } catch (failure: Error) {
            abortHintLaneInScope(views.getOrThrow())
            retireResolverDriverQuietly(nativeHandle)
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

    private static func retireResolverDriverQuietly(engine: CPointer<Unit>): Unit {
        try {
            retireResolverDriver(engine)
        } catch (_: Exception) {
        } catch (_: Error) {
        }
    }

    /*
     * Ends the hint lane from an engine-owned task. `abort` is an ordinary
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
        let fd = unsafe { ol_resolver_take_wake_fd(engine) }
        if (fd < 0) { throw resolverStagingFailure(fd) }
        var committed = false
        try {
            let views = lane.adopt(fd, CapabilitySet(CapabilitySet.StreamReadOperations,
                ControlPayload, ControlReservation))
            committed = true
            views
        } finally {
            if (!committed) {
                unsafe { close(fd); () }
            }
        }
    }

    /**
     * 确定操作截止时间所属的时钟域。
     *
     * @return 创建引擎时选定的时钟。
     */
    public prop clock: Clock { get() { clockValue } }

    /**
     * 并发读取查询资源快照，不执行查询。活动数包含准备中和待确认的请求，取消不会提前释放名额。
     *
     * @return 当前一致快照；排空后重放历史快照，不能据此判断线程已退出。
     */
    public func resourceSnapshot(): ResolverResourceSnapshot {
        synchronized(gate) {
            if (let Some(last) <- historical) { return last }
            sampleLocked(true)
        }
    }

    private func sampleLocked(live: Bool): ResolverResourceSnapshot {
        // gate excludes the irreversible transition to historical sampling
        // before native destruction. The ABI loads one scalar; no address escapes.
        let work = unsafe { ol_resolver_work_snapshot(native) }
        let countMask = 0x1ffffu64
        observations.sample(Int64(work & countMask), Int64((work >> 17) & countMask),
            Int64(work >> 34), 0, live: live)
    }

    /**
     * 在当前作用域内通过系统解析任意地址族，最多保留构造时配置的地址数。
     *
     * @param host 交给系统解析的主机名或数字地址，非空、无 NUL，最多 255 字节。
     * @param port 附加到每个结果地址的端口。
     * @param options 调用方的取消与截止时间，期限须与引擎时钟同域。
     * @return 按系统首见顺序去重的独立端点数组。
     * @throws IllegalArgumentException 主机名为空、含 NUL 或期限时钟域不匹配。
     * @throws IllegalStateException 当前没有已注册的 Oros 任务作用域。
     * @throws NetworkIOException 系统解析失败，保留 DNS 阶段及原始 EAI 状态。
     * @throws IOException 主机名过长、资源不足、引擎关闭、已取消或超时。
     */
    public func resolve(host: String, port: UInt16, options!: IOOptions): Array<IPSocketAddress> {
        let (addresses, _) = resolveRequest(host, port, ResolverFamily.Any, maxAddresses, options, false)
        addresses
    }

    /**
     * 按地址族和结果上限执行系统查询，同时报告去重计数。
     *
     * @param host 交给系统解析的主机名或数字地址，非空、无 NUL，最多 255 字节。
     * @param port 附加到每个结果地址的端口。
     * @param family 所需地址族，默认 `Any`。
     * @param maxResults 单次地址上限，1 至 32，默认 `None` 沿用实例配置，不能放宽实例上限。
     * @param options 取消与截止时间；默认不指定，期限须与引擎时钟同域。
     * @return 原始主机名、端点及重复计数，不含 DNS 有效期。
     * @throws IllegalArgumentException 单次上限不在 1 至 32、主机名为空、含 NUL 或期限时钟域不匹配。
     * @throws IllegalStateException 当前没有已注册的 Oros 任务作用域。
     * @throws NetworkIOException 系统解析失败，保留 DNS 阶段及原始 EAI 状态。
     * @throws IOException 单次上限超过实例配置、主机名过长、资源不足、引擎关闭、已取消或超时。
     */
    public func resolveDetailed(host: String, port: UInt16, family!: DnsAddressFamily = DnsAddressFamily.Any,
        maxResults!: ?Int32 = None, options!: IOOptions = IOOptions()): SystemResolverResult {
        let limit = maxResults.getOrDefault { => maxAddresses }
        if (limit <= 0 || limit > MaxAddresses) { throw IllegalArgumentException("Invalid system lookup result limit") }
        let selector = match (family) {
            case DnsAddressFamily.Any => ResolverFamily.Any
            case DnsAddressFamily.Ipv4 => ResolverFamily.IPv4
            case DnsAddressFamily.Ipv6 => ResolverFamily.IPv6
        }
        SystemResolverResult(host, resolveRequest(host, port, selector, limit, options, true))
    }

    private func resolveRequest(host: String, port: UInt16, family: Int32, limit: Int32, options: IOOptions,
        detailed: Bool): SystemResolverAnswer {
        if (host.isEmpty() || host.contains("\u{0}")) {
            throw IllegalArgumentException("A resolver requires a nonempty host without NUL")
        }
        if (host.size > 255) { throw IOException(IOErrorKind.LimitExceeded, 0, nativeStatus: 7) }
        if (let Some(at) <- options.deadline) {
            if (!refEq(at.domain, clockValue.now().domain)) {
                throw IllegalArgumentException("Resolver deadline belongs to another clock domain")
            }
        }
        let scope = match (TaskScope.current()) {
            case Some(active) => active
            case None => throw IllegalStateException("Resolution needs a registered task scope")
        }
        if (options.token.isCancellationRequested) {
            throw IOException(IOErrorKind.Cancelled, 0)
        }
        if (let Some(at) <- options.deadline) {
            if (clockValue.now() - at >= Duration.Zero) {
                throw IOException(IOErrorKind.TimedOut, 0)
            }
        }
        let observation = ResolveObservation(limit, detailed)
        let sources = ResolveStopSources()
        var retirement: ?RetirementRegistration = None
        var staged: ?CPointer<Unit> = None
        var submitted = false
        var charged = false
        try {
            let (request, identity) = synchronized(gate) {
                if (stopping) {
                    throw IOException(IOErrorKind.Closed, 0,
                        causes: [IOException(IOErrorKind.Closed, "System resolver is stopping")])
                }
                if (nextKey == Int64.Max) {
                    throw IllegalStateException("Resolver key space exhausted")
                }
                let key = nextKey
                nextKey++
                let error = Array<Int32>(1, repeat: 0)
                let handle = unsafe {
                    let pin = acquireArrayRawData(error)
                    try {
                        ol_resolver_prepare_query(native, key, limit, family, CPointer<Int32>(pin.pointer))
                    } finally {
                        releaseArrayRawData(pin)
                    }
                }
                if (unsafe { handle.isNull() }) {
                    let refusal = resolverStagingFailure(error[0])
                    if (refusal.kind == IOErrorKind.Busy) { observations.recordRejection() }
                    throw refusal
                }
                preparing++
                charged = true
                (handle, resolverHandleIdentity(handle))
            }
            staged = Some(request)
            observation.attach(request)
            setResolverHost(request, host)
            setResolverPort(request, port)
            /* The caller's sources belong to this call and are released by its
             * single owner after the original record has been retired. */
            retirement = Some(scope.registerRetirement({ =>
                observation.latchStop(IOErrorKind.Closed.statusCode)
            }))
            sources.install(options.token, options.deadline, clockValue,
                { code => observation.latchStop(code) })
            // Sampling may reenter resourceSnapshot. The preparing reservation
            // protects the handle until submission or rollback.
            if (let Some(at) <- options.deadline && clockValue.now() >= at) {
                observation.latchStop(IOErrorKind.TimedOut.statusCode)
            }
            synchronized(gate) {
                if (stopping) {
                    throw IOException(IOErrorKind.Closed, 0,
                        causes: [IOException(IOErrorKind.Closed, "System resolver is stopping")])
                }
                jobs[identity] = observation
                let status = unsafe { ol_resolver_submit(native, request) }
                if (status < 0) {
                    jobs.remove(identity)
                    if (status != -125) { throw resolverStagingFailure(status) }
                    let latched = observation.latchedKind()
                    throw resolverFailure(if (latched != 0) { latched } else { ResolverStatus.Closed }, 0)
                }
                submitted = true
            }
            /* Waits for the real record, including after any stop. */
            let result = observation.awaitDecided()
            // A cleanup failure is observable if the lookup itself succeeded.
            sources.release()
            result
        } finally {
            if (!submitted) {
                if (let Some(request) <- staged) {
                    synchronized(gate) { jobs.remove(resolverHandleIdentity(request)) }
                    observation.detach()
                    unsafe { ol_resolver_free(request); () }
                }
            }
            // On failure preserve the original lookup/installation error.
            // A caller-supplied WakeToken cannot retain scope or engine credit.
            try { sources.release() } catch (_: Exception) { () } catch (_: Error) { () }
            if (let Some(active) <- retirement) {
                retirement = None
                active.retired()
            }
            if (charged) {
                synchronized(gate) {
                    preparing--
                    gate.notifyAll()
                }
            }
        }
    }

    /* ---- dispatcher ---- */

    /*
     * Drains decided records and parks on the hint lane. A hard channel fault
     * fences admission but keeps draining, so every original request still
     * receives its real decision; the fault is reported after the joins.
     */
    private func dispatchLoop(): Unit {
        var broken = false
        while (true) {
            let fault = unsafe { ol_resolver_take_fault(native) }
            if (fault < 0) {
                recordHardFault(fault)
                broken = true
            }
            var drained: Int64 = 0
            while (true) {
                let record = unsafe { ol_resolver_take(native) }
                if (unsafe { record.isNull() }) { break }
                settle(record)
                drained++
                if (drained == DrainBatch) { break }
            }
            if (synchronized(gate) { stopping && jobs.size == 0 }) { return }
            if (drained == DrainBatch) { continue }
            if (broken) {
                // Only the fault drain polls; cancellation is still delivered
                // by registration, and only actual records can decide a lookup.
                sleep(Duration.millisecond * 5)
                continue
            }
            try {
                let reader = wakeViews.getOrThrow().direct.reader.getOrThrow()
                if (reader.read(hint, options: IOOptions()) != 0) { continue }
                let status = unsafe { ol_resolver_take_fault(native) }
                if (status < 0) { recordHardFault(status) } else { fenceDispatcher(None, None) }
            } catch (error: Exception) {
                let status = unsafe { ol_resolver_take_fault(native) }
                if (status < 0) { recordHardFault(status) } else { fenceDispatcher(Some(error), None) }
            } catch (error: Error) {
                fenceDispatcher(None, Some(error))
            }
            broken = true
        }
    }

    /* Fences admission on the first hard fault; later faults add nothing. */
    private func recordHardFault(code: Int32) {
        fenceDispatcher(None, None, status: -code)
    }

    private func fenceDispatcher(error: ?Exception, fatal: ?Error, status!: Int32 = 0): Unit {
        synchronized(gate) {
            if (dispatchFailure.isNone() && dispatchFatal.isNone() && dispatchErrno == 0) {
                dispatchFailure = error
                dispatchFatal = fatal
                dispatchErrno = status
            }
            if (error.isNone() && fatal.isNone() && status == 0) { lostHint = true }
            stopping = true
            gate.notifyAll()
        }
        unsafe { ol_resolver_stop(native) }
    }

    /*
     * One decided record. Addresses are copied, the handle is detached from
     * every callback, and only then are the admission and the record released.
     */
    private func settle(record: CPointer<Unit>): Unit {
        let identity = resolverHandleIdentity(record)
        let job = synchronized(gate) { jobs.remove(identity) }
        match (job) {
            case None =>
                /* An unregistered record is a protocol fault, not a routine
                 * case: retire it, then fence and report. */
                unsafe {
                    ol_resolver_ack(native, record)
                    ol_resolver_free(record)
                    ()
                }
                recordHardFault(-5)
            case Some(observation) =>
                let status = unsafe { ol_resolver_result_status(record) }
                let nativeStatus = unsafe { ol_resolver_result_native(record) }
                let count = unsafe { ol_resolver_result_count(record) }
                var decided: ?IOException = None
                var returned: ?SystemResolverAnswer = None
                try {
                    try {
                        if (status == ResolverStatus.NotDecided) { recordHardFault(-5) }
                        if (count < 0 || count > Int64(observation.addressLimit)) {
                            throw IllegalStateException("Native resolver count is outside the admitted bound")
                        }
                        if (status == 0) {
                            let addresses = Array<IPSocketAddress>(count, { index =>
                                readResolverAddress(record, Int32(index))
                            })
                            let duplicates = if (observation.detailed) {
                                unsafe { ol_resolver_result_duplicates(record) }
                            } else { 0i64 }
                            returned = Some((addresses, duplicates))
                        } else {
                            if (ObserveResolverStorage) { checkResolverDecisionStorage() }
                            decided = Some(decidedResolverFailure(record, status, nativeStatus))
                        }
                    } catch (cause: Exception) {
                        decided = Some(IOException(IOErrorKind.Faulted, 0, causes: [cause]))
                    }
                } catch (error: Error) {
                    retireRecord(observation, record)
                    observation.failFatal(error)
                    fenceDispatcher(None, Some(error))
                    return
                }
                retireRecord(observation, record)
                if (let Some(error) <- decided) {
                    observation.fail(error)
                } else {
                    observation.succeed(returned.getOrThrow())
                }
        }
    }

    /* Detaches the handle, then retires the admission and the record exactly
     * once. A refusal is reported as an engine fault, never silently ignored. */
    private func retireRecord(observation: ResolveObservation, record: CPointer<Unit>): Unit {
        observation.detach()
        let acked = unsafe { ol_resolver_ack(native, record) }
        let released = unsafe { ol_resolver_free(record) }
        if (acked != 0 || released != 0) { recordHardFault(-5) }
    }

    /* ---- shutdown ---- */

    /**
     * 停止接纳，排空请求，等待工作线程退出后关闭通知通道；重复调用等待同一次关闭并观察相同的失败。
     *
     * @throws IOException 工作线程或通知通道退役失败。
     * @throws IllegalStateException 缺失原生退出确认。
     */
    public func shutdown(): Unit {
        let run = synchronized(gate) {
            if (shutdownStarted) {
                false
            } else {
                shutdownStarted = true
                stopping = true
                gate.notifyAll()
                true
            }
        }
        if (!run) {
            synchronized(gate) {
                while (!shutdownDone) { gate.wait() }
                if (let Some(error) <- shutdownFailure) { throw error }
                if (let Some(error) <- shutdownFatal) { throw error }
            }
            return
        }
        var failure: ?Exception = None
        var fatal: ?Error = None
        unsafe { ol_resolver_stop(native) }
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
        let late = unsafe { ol_resolver_take_fault(native) }
        if (late < 0) { recordHardFault(late) }
        if (failure.isNone() && fatal.isNone()) {
            synchronized(gate) {
                failure = dispatchFailure
                fatal = dispatchFatal
                if ((dispatchErrno != 0 || lostHint) && failure.isNone() && fatal.isNone()) {
                    try {
                        if (ObserveResolverStorage) { checkResolverDecisionStorage() }
                        failure = if (dispatchErrno != 0) {
                            Some(IOException(IOErrorKind.Faulted, 0, nativeStatus: dispatchErrno,
                                causes: [IOException(IOErrorKind.Faulted, "Resolver completion channel faulted")]))
                        } else { Some(IOException(IOErrorKind.Faulted, "Resolver completion channel closed")) }
                    } catch (error: Error) { fatal = Some(error) }
                }
            }
        }
        if (let Some(lane) <- wakeViews) {
            try {
                spawnScoped { lane.direct.abort() }.await()
            } catch (error: Exception) {
                if (failure.isNone() && fatal.isNone()) { failure = Some(error) }
            } catch (error: Error) {
                if (failure.isNone() && fatal.isNone()) { fatal = Some(error) }
            }
        }
        // No later snapshot may touch native, even if driver retirement fails.
        synchronized(gate) { historical = Some(sampleLocked(false)) }
        try {
            retireResolverDriver(native)
        } catch (error: Exception) {
            if (failure.isNone() && fatal.isNone()) { failure = Some(error) }
        } catch (error: Error) {
            if (failure.isNone() && fatal.isNone()) { fatal = Some(error) }
        }
        try {
            control.shutdown()
        } catch (error: Exception) {
            if (failure.isNone() && fatal.isNone()) { failure = Some(error) }
        } catch (error: Error) {
            if (failure.isNone() && fatal.isNone()) { fatal = Some(error) }
        }
        synchronized(gate) {
            shutdownFailure = failure
            shutdownFatal = fatal
            shutdownDone = true
            gate.notifyAll()
        }
        if (let Some(error) <- failure) { throw error }
        if (let Some(error) <- fatal) { throw error }
    }
}

/*
 * Confirms the workers are joined and their final control state retired.
 * Waiting is on the native join confirmation, never a periodic probe of
 * unrelated state.
 */
func retireResolverDriver(engine: CPointer<Unit>): Unit {
    unsafe { ol_resolver_stop(engine) }
    let confirmation = unsafe { ol_resolver_request_shutdown(engine) }
    if (unsafe { confirmation.isNull() }) {
        throw IllegalStateException("Missing resolver exit confirmation")
    }
    var outcome = unsafe { ol_resolver_exit_outcome(confirmation) }
    while (outcome == 0) {
        /* The workers publish this outcome in response to our own shutdown
         * request, so the wait is the join observation itself. */
        sleep(Duration.millisecond)
        outcome = unsafe { ol_resolver_exit_outcome(confirmation) }
    }
    if (outcome != 1) { throw resolverFailure(outcome, 0) }
    checkResolverCall(unsafe { ol_resolver_ack_exit(engine) })
    while (unsafe { ol_resolver_destroyable(engine) } == 0) {
        /* Only control references the caller already retired can remain. */
        sleep(Duration.millisecond)
    }
    checkResolverCall(unsafe { ol_resolver_destroy(engine) })
}
