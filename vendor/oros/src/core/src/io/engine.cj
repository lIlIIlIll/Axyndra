package oros.io

import oros.time.{Clock, ClockDomain, MonotonicInstant, WakeToken}
import oros.concurrent.*
import std.collection.ArrayList
import std.sync.Monitor

/*
 * What a binding is, decided by the assembly entry point and never inferred
 * from the operation bitset. Kind fixes the slot model, the completion shape
 * and the termination rules; the bitset only says which operations exist.
 */
enum ResourceKind {
    | File
    | StreamRead
    | StreamWrite
    | StreamDuplex
}

private enum BindingFacet { | Basic | TcpOptions | FileOpening }

private enum FileInvocation { | Request(OperationRequest) | Bootstrap | ShutdownRead }

// Classify once, before reservation, so both frontends use the same slot and payload bounds.
private struct OrdinaryRoute {
    let slot: Int64
    let direction: Direction
    let limit: Int64
    let halfClose: Bool

    init(s: FileState, invocation: FileInvocation) {
        let (index, side, bytes, closing) = match (invocation) {
            case FileInvocation.Request(ReadSeq(_, n)) => (0i64, Direction.Read, n, false)
            case FileInvocation.Request(ReadAt(_, _, n)) => (0i64, Direction.Read, n, false)
            case FileInvocation.Request(WriteSeq(source)) => (s.streamWriteSlot(), Direction.Write, source.size, false)
            case FileInvocation.Request(WriteAt(_, source)) => (0i64, Direction.Write, source.size, false)
            case FileInvocation.Request(ShutdownWrite) => (s.streamWriteSlot(), Direction.Write, 0i64, true)
            case FileInvocation.ShutdownRead => (0i64, Direction.Read, 0i64, true)
            case _ => (0i64, Direction.Control, 0i64, false)
        }
        slot = index
        direction = side
        limit = bytes
        halfClose = closing
    }

    prop writing: Bool {
        get() {
            match (direction) {
                case Direction.Write => true
                case _ => false
            }
        }
    }

    func admission(sequence: Int64, s: FileState, current: TaskScope, deliver: (Completion) -> Unit): Admission {
        let a = Admission(sequence, current.identity, s, deliver, payloadLimit: limit, isWrite: writing && !halfClose)
        a.shuttingRead = halfClose && !writing
        a
    }
}

private const TerminalOnlyFileOperations: UInt64 = 256

enum StreamWriteState {
    | Writable
    | FinishingWrite
    | FinishedWrite
}

/* The clock may keep its callback or throw from cancellation. Sever the
 * route to the caller and join delivery independently of the clock's token. */
class IoDeadlineWake <: WakeToken {
    private let gate = Monitor()
    private var action: ?() -> Unit
    private var running = false
    private var timer: ?WakeToken = None

    init(action: () -> Unit) { this.action = Some(action) }

    func install(clock: Clock, due: MonotonicInstant): Unit {
        timer = Some(clock.scheduleWake(due, { => fire() }))
    }

    private func fire(): Unit {
        let claimed = synchronized(gate) {
            let pending = action
            if (pending.isSome()) { action = None; running = true }
            pending
        }
        if (let Some(notify) <- claimed) {
            try { notify() } finally { synchronized(gate) { running = false; gate.notifyAll() } }
        }
    }

    public func cancelWake(): Unit {
        synchronized(gate) {
            action = None
            while (running) { gate.wait() }
        }
        if (let Some(installed) <- timer) { timer = None; installed.cancelWake() }
    }
}


class FileState <: CallbackWaitSet {
    let engine: ProviderEngine
    /* Host-owned identity of this resource: the slot key must not be the caller. */
    let identity: Int64
    let capabilities: CapabilitySet
    let kind: ResourceKind
    /*
     * One ordinary slot per independent direction. A file has one; a duplex
     * stream has a read and a write slot that never contend. `Close` uses the
     * reserved terminal slot instead, so it never waits on these.
     */
    let slots: Array<Option<Admission>>
    /*
     * The opt-in TCP control slot. It is neither a read nor a write slot and
     * not the terminal slot: it never consumes ordinary credit or native-byte
     * budget, is mutually exclusive with non-empty duplex data and with an
     * in-flight first half-close, and shares this binding's retirement.
     */
    var controlSlot: Option<Admission> = None
    /* Set only by the TCP option assembly entry point. */
    var tcpOptionsBound = false
    var readShutdownBound = false
    var finishedReading = false
    /* The binding this state was assembled from; one binding assembles once. */
    let binding: ProviderBinding
    var adapter: Option<AttachedProvider> = None
    var terminal: Option<Admission> = None
    var reservedTerminal: Option<Admission> = None
    var terminalCell: Option<Array<Option<Admission>>> = None
    var closeOp: Option<Operation<Unit>> = None
    var abortOp: Option<Operation<Unit>> = None
    /*
     * The one fallible piece of a terminal caller context: the admission's own
     * stop view. It is prepared with the other terminal reservations, before the
     * binding commits, because that allocation must not happen afterwards. The
     * call-site fields (owner identity and suspendability verdict) stay unset
     * here: they belong to whoever actually closes, not to the assembly.
     */
    var terminalStopView: Option<AdmissionStopContext> = None
    var closing = false
    var closed = false
    var aborting = false
    var streamWrite = StreamWriteState.Writable
    var detached = false
    var streamEndpointReleased = false
    var invoking: Int64 = 0
    /* 0=pending attach, 1=committed, 2=rolled back; guarded by engine.gate. */
    var bindingPhase: Int64 = 0
    var openingStarted = false
    var terminalReady = false
    var terminalWorker: Option<Future<Unit>> = None
    var terminalWorkerCounted = false
    var shutdownNext: Option<FileState> = None

    init(engine: ProviderEngine, identity: Int64, capabilities: CapabilitySet, binding: ProviderBinding,
        kind: ResourceKind) {
        this.engine = engine
        this.identity = identity
        this.capabilities = capabilities
        this.binding = binding
        this.kind = kind
        let duplex = match (kind) {
            case StreamDuplex => true
            case _ => false
        }
        this.slots = Array<Option<Admission>>(if (duplex) { 2 } else { 1 }, repeat: None)
        this.terminalCell = Some(Array<Option<Admission>>(1, repeat: None))
    }

    func streamWriteSlot(): Int64 {
        match (kind) {
            case StreamDuplex => 1
            case _ => 0
        }
    }

    /*
     * The native-byte reservation for one request in a slot. A duplex stream
     * splits the binding's budget so both directions can be in flight at once;
     * the write side takes the remainder so the two always sum to the total.
     */
    func reservedBytes(slot: Int64): Int64 {
        let total = capabilities.maxNativeBytes
        let duplex = match (kind) {
            case StreamDuplex => true
            case _ => false
        }
        if (!duplex) { return total }
        let readBytes = total / 2
        if (slot == 0) { readBytes } else { total - readBytes }
    }

    func liveSlot(slot: Int64): Option<Admission> { slots[slot] }

    func anySlotLive(): Bool {
        for (entry in slots) {
            if (entry.isSome()) { return true }
        }
        controlSlot.isSome()
    }

    public func blocks(key: Object): Bool { engine.awaitingTerminalStop(this, key) }
}

/*
 * Reference identity for a binding. `ProviderBinding` is an interface, so it is
 * projected to `Object` first: two distinct instances that are structurally
 * alike must still assemble two resources.
 */
func sameBinding(left: ProviderBinding, right: ProviderBinding): Bool {
    let a = left as Object
    let b = right as Object
    match ((a, b)) {
        case (Some(x), Some(y)) => refEq(x, y)
        case _ => false
    }
}

/*
 * Core-owned result-reservation policy. External providers cannot inject a
 * policy that rejects ordinary or terminal operations through the public API.
 * Core tests retain a test-only constructor for reservation-failure coverage.
 */
interface CompletionStorage {
    /* Reserves storage for one result. Throwing refuses that operation. */
    func prepare(): Unit
}

/**
 * 在同一时钟域管理提供方绑定、请求配额和退役。普通请求需在已注册的任务作用域内发起，关闭使用预留通道。
 */
public class ProviderEngine {
    private let gate = Monitor()
    private let limits: EngineLimits
    private let clock: Clock
    private let clockDomain: ClockDomain
    private let storage: CompletionStorage
    private let settledSuccess: Operation<Unit>
    private let bindings = ArrayList<FileState>()
    private var pendingBinds: Int64 = 0
    private var terminalWorkers: Int64 = 0
    private var shutdownStopHead: Option<Admission> = None
    private var shutdownStopTail: Option<Admission> = None
    private var shutdownBindingHead: Option<FileState> = None
    private var shutdownBindingTail: Option<FileState> = None
    private var ordinaryBytes: Int64 = 0
    private var ordinaryCount: Int64 = 0
    private var next: Int64 = 0
    private var terminalSequenceReservations: Int64 = 0
    private var stopping = false
    private var stopped = false
    private var admissionStopped = false
    private var faulted = false
    private var faultShutdownScheduled = false
    @When[test]
    private var nextScopeRegistrationError: Option<Error> = None
    @When[test]
    private var authorityReturnBarrierForTest: Option<() -> Unit> = None
    @When[test]
    private var beforeProviderInvokeForTest: Option<(CallContext) -> Unit> = None
    @When[test]
    private var viewFailureForTest: Option<Exception> = None
    /* Precharge context preparation is where the next allocation failure lands. */
    @When[test]
    private var prechargeFailureForTest: Option<Exception> = None

    /**
     * 创建引擎并固定其时钟域。
     *
     * @param limits 引擎共享的原生存储、完成记录和绑定配额。
     * @param clock 绑定后用于校验和调度截止时间的单调时钟。
     * @throws IllegalArgumentException 原生字节预算为负，或普通完成数、绑定数不是正数。
     */
    public init(limits: EngineLimits, clock: Clock) {
        if (limits.maxBindings <= 0 || limits.ordinaryCompletions <= 0 || limits.ordinaryNativeBytes < 0) {
            throw IllegalArgumentException("Invalid engine limits")
        }
        this.limits = limits
        this.clock = clock
        this.clockDomain = clock.now().domain
        let storage = OnDemandStorage()
        this.storage = storage
        let ready = Operation<Unit>.reserve({ _ => () }, None, Some({ => storage.prepare() }))
        ready.finish(Completion(0))
        this.settledSuccess = ready
        if (ObserveQualificationLedger) {
            installQualificationLedger({ => synchronized(gate) { (ordinaryCount, ordinaryBytes, stopped) } })
        }
    }

    @When[test]
    init(limits: EngineLimits, clock: Clock, storage!: CompletionStorage) {
        if (limits.maxBindings <= 0 || limits.ordinaryCompletions <= 0 || limits.ordinaryNativeBytes < 0) {
            throw IllegalArgumentException("Invalid engine limits")
        }
        this.limits = limits
        this.clock = clock
        this.clockDomain = clock.now().domain
        this.storage = storage
        let ready = Operation<Unit>.reserve({ _ => () }, None, Some({ => storage.prepare() }))
        ready.finish(Completion(0))
        this.settledSuccess = ready
    }

    /**
     * 装配具有完整文件能力的提供方。
     *
     * @param binding 本资源专用的提供方绑定实例，不可重复装配。
     * @param capabilities 至少包含全部 FileOperations；载荷上限为正，原生字节预算非负。
     * @return 共享同一游标和终结状态的两个文件视图。
     * @throws IOException 引擎停止准入时为 Closed，绑定名额耗尽时为 Busy。
     * @throws IllegalStateException 重复使用绑定实例或身份编号耗尽。
     * @throws IllegalArgumentException 操作位集或容量不合要求。
     */
    public func bindFile(binding: ProviderBinding, capabilities: CapabilitySet): FileViews {
        if ((capabilities.operations & CapabilitySet.FileOperations) != CapabilitySet.FileOperations ||
            capabilities.maxPayloadBytes <= 0 || capabilities.maxNativeBytes < 0) {
            throw IllegalArgumentException("Incomplete file capability set")
        }
        assemble(binding, capabilities, ResourceKind.File, BindingFacet.Basic, { state => FileViews(state) })
    }

    /**
     * 预先保留文件准入和终结通道，再由 AttachedOpeningFile 获取底层文件。
     *
     * @param binding 本资源专用的提供方绑定实例，不可重复装配。
     * @param capabilities 操作位集须恰为顺序读取和关闭；载荷上限为正，原生字节预算非负。
     * @return 已由宿主持有绑定的一次性打开凭据。
     * @throws IOException 引擎停止准入时为 Closed，绑定名额耗尽时为 Busy。
     * @throws IllegalStateException 重复使用绑定实例或身份编号耗尽。
     * @throws IllegalArgumentException 操作位集或容量不合要求，或适配器未实现要求的扩展能力。
     */
    public func bindOpeningFile(binding: ProviderBinding, capabilities: CapabilitySet): ProviderFileOpening {
        if (capabilities.operations != CapabilitySet.StreamReadOperations ||
            capabilities.maxPayloadBytes <= 0 || capabilities.maxNativeBytes < 0) {
            throw IllegalArgumentException("An opening file must declare sequential read and close")
        }
        assemble(binding, capabilities, ResourceKind.File, BindingFacet.FileOpening,
            { state => ProviderFileOpening(state) })
    }

    /**
     * 把无数据操作的文件型资源交给引擎管理。
     *
     * @param binding 本资源专用的提供方绑定实例，不可重复装配。
     * @return 只提供终结与依赖准入检查的控制对象。
     * @throws IOException 引擎停止准入时为 Closed，绑定名额耗尽时为 Busy。
     * @throws IllegalStateException 重复使用绑定实例或身份编号耗尽。
     */
    public func bindFileTerminal(binding: ProviderBinding): ProviderFileTerminal {
        assemble(binding, CapabilitySet(TerminalOnlyFileOperations, 0, 0),
            ResourceKind.File, BindingFacet.Basic, { state => ProviderFileTerminal(state) })
    }

    func clockSource(): Clock { clock }

    /*
     * Assembling a stream. The declared operations must match one stream
     * profile exactly: a missing direction, an extra bit such as `Seek`, or an
     * unknown bit is an argument error, raised before `attach`, so no handle is
     * taken and no control slot is reserved. The kind comes from this entry
     * point, never from the bitset.
     */
    /**
     * 按精确能力组合装配单向或双工流，双工读写各有独立槽。
     *
     * @param binding 本资源专用的提供方绑定实例，不可重复装配。
     * @param capabilities 须恰为只读、只写或双工流位集；载荷上限为正，原生字节预算非负。
     * @return 共享终结状态且仅暴露声明方向的流视图。
     * @throws IOException 引擎停止准入时为 Closed，绑定名额耗尽时为 Busy。
     * @throws IllegalStateException 重复使用绑定实例或身份编号耗尽。
     * @throws IllegalArgumentException 操作位集或容量不合要求。
     */
    public func bindStream(binding: ProviderBinding, capabilities: CapabilitySet): StreamViews {
        let operations = capabilities.operations
        if (capabilities.maxPayloadBytes <= 0 || capabilities.maxNativeBytes < 0) {
            throw IllegalArgumentException("Invalid stream capacity set")
        }
        let kind = if (operations == CapabilitySet.StreamReadOperations) {
            ResourceKind.StreamRead
        } else if (operations == CapabilitySet.StreamWriteOperations) {
            ResourceKind.StreamWrite
        } else if (operations == CapabilitySet.StreamDuplexOperations) {
            ResourceKind.StreamDuplex
        } else {
            /* Exact match only: neither a superset nor a subset is a stream. */
            throw IllegalArgumentException("A stream must declare one complete stream profile")
        }
        assemble(binding, capabilities, kind, BindingFacet.Basic, { state => StreamViews(state) })
    }

    /*
     * The opt-in TCP socket option assembly. It is the same duplex profile,
     * byte budget, slot model and retirement path as `bindStream`; the only
     * addition is the adapter's closed option facet and one separate control
     * admission that never charges ordinary credit or native bytes.
     *
     * A binding without that facet is refused before commit, so an ordinary
     * duplex adapter can never be advertised as configurable.
     */
    /**
     * 装配带套接字选项控制槽的双工 TCP 流。适配器须实现 AttachedTcpStreamOptions，控制请求与非空数据互斥。
     *
     * @param binding 本资源专用的提供方绑定实例，不可重复装配。
     * @param capabilities 须恰为 StreamDuplexOperations；载荷上限为正，原生字节预算非负。
     * @return 共享终结状态且可投影 TCP 选项能力的流视图。
     * @throws IOException 引擎停止准入时为 Closed，绑定名额耗尽时为 Busy。
     * @throws IllegalStateException 重复使用绑定实例或身份编号耗尽。
     * @throws IllegalArgumentException 操作位集或容量不合要求，或适配器未实现要求的扩展能力。
     */
    public func bindTcpStream(binding: ProviderBinding, capabilities: CapabilitySet): StreamViews {
        if (capabilities.operations != CapabilitySet.StreamDuplexOperations ||
            capabilities.maxPayloadBytes <= 0 || capabilities.maxNativeBytes < 0) {
            throw IllegalArgumentException("A TCP option binding must declare one complete duplex profile")
        }
        assemble(binding, capabilities, ResourceKind.StreamDuplex, BindingFacet.TcpOptions, { state => StreamViews(state) })
    }

    /* The binding transaction shared by file and stream entry points. */
    /*
     * Reserve both close results and the terminal admission before attach can
     * transfer the binding. A storage refusal therefore leaves caller ownership
     * unchanged and cannot strand a resource without its control path.
     */
    private func prepareTerminal(s: FileState): Unit {
        let cell = s.terminalCell.getOrThrow()
        let closeOp = Operation<Unit>.reserve({ _ => () }, Some({ =>
            if (let Some(a) <- synchronized(gate) { cell[0] }) { requestStop(a, IOErrorKind.Cancelled.statusCode) }
        }), Some({ => storage.prepare() }))
        let abortOp = Operation<Unit>.reserve({ _ => () }, None, Some({ => storage.prepare() }))
        // Called only by finishTerminal, under the engine gate.
        let admission = Admission(0, 0, s, { completion =>
            let reserved = cell[0].getOrThrow()
            if (let Some(setupFailure) <- reserved.decided) {
                closeOp.finish(setupFailure)
                abortOp.finish(setupFailure)
            } else {
                closeOp.finish(completion.forClose(reserved.stops))
                abortOp.finish(completion.forClose(0))
            }
            cell[0] = None
        }, terminal: true)
        closeOp.bindWaitKey(s)
        abortOp.bindWaitKey(s)
        cell[0] = Some(admission)
        s.reservedTerminal = Some(admission)
        s.closeOp = Some(closeOp)
        s.abortOp = Some(abortOp)
        /*
         * The terminal close is dispatched later by its worker, but its stop
         * view is prepared here with the other reservations. Nothing in the
         * terminal dispatch can then allocate after the binding committed, and a
         * failure here rolls the whole assembly back before any transfer.
         */
        s.terminalStopView = Some(prepareStopView(admission))
    }

    private func assemble<T>(binding: ProviderBinding, capabilities: CapabilitySet, kind: ResourceKind,
        facet: BindingFacet, makeViews: (FileState) -> T): T {
        let state = FileState(this, newResourceIdentity(), capabilities, binding, kind)
        state.tcpOptionsBound = match (facet) { case BindingFacet.TcpOptions => true; case _ => false }
        synchronized(gate) {
            if (stopping || admissionStopped || faulted) { throw IOException(IOErrorKind.Closed, 0) }
            /*
             * One binding assembles exactly one resource. Without this guard a
             * reused binding would receive a second host while its first adapter
             * stays reachable, so two files could share one receiver (§12).
             */
            for (existing in bindings) {
                if (sameBinding(existing.binding, binding)) {
                    throw IllegalStateException("A provider binding assembles only one resource")
                }
            }
            for (inFlight in attaching) {
                if (sameBinding(inFlight, binding)) {
                    throw IllegalStateException("A provider binding assembles only one resource")
                }
            }
            if (bindings.size + pendingBinds >= limits.maxBindings) { throw IOException(IOErrorKind.Busy, 0) }
            if (next >= Int64.Max - terminalSequenceReservations) {
                throw IllegalStateException("Admission identity exhausted")
            }
            attaching.add(binding)
            pendingBinds++
            reserveTerminalSequence()
        }
        var committed = false
        var worker: Option<Future<Unit>> = None
        try {
            prepareTerminal(state)
            /* Returning successfully is the caller's descriptor transfer point.
             * Do not allocate its public façade after committing the binding. */
            checkViewPreparation()
            let views = makeViews(state)
            let started = spawn { terminalWorkerMain(state) }
            worker = Some(started)
            synchronized(gate) {
                state.terminalWorker = Some(started)
                terminalWorkers++
                state.terminalWorkerCounted = true
            }
            if (ObserveQualificationLedger) { recordQualificationAttach() }
            let adapter = binding.attach(BindingHost(state))
            state.adapter = Some(adapter)
            /* Checked before commit so the rollback path still detaches it. */
            match (facet) {
                case BindingFacet.TcpOptions =>
                    if ((adapter as AttachedTcpStreamOptions).isNone()) {
                        throw IllegalArgumentException("A TCP option binding must attach an AttachedTcpStreamOptions adapter")
                    }
                    state.readShutdownBound = adapter is AttachedTcpReadShutdown
                case BindingFacet.FileOpening =>
                    if ((adapter as AttachedOpeningFile).isNone()) {
                        throw IllegalArgumentException("An opening file must attach an AttachedOpeningFile adapter")
                    }
                case BindingFacet.Basic => ()
            }
            synchronized(gate) {
                if (stopping || admissionStopped || faulted) { throw IOException(IOErrorKind.Closed, 0) }
                bindings.add(state)
                committed = true
                state.bindingPhase = 1
                gate.notifyAll()
            }
            views
        } catch (e: Exception) {
            if (!committed) {
                rollbackTerminalWorker(state, worker)
                if (let Some(adapter) <- state.adapter) {
                    try { adapter.shutdown() } catch (_: Exception) {} catch (_: Error) {}
                }
            }
            throw e
        } catch (e: Error) {
            if (!committed) {
                rollbackTerminalWorker(state, worker)
                if (let Some(adapter) <- state.adapter) {
                    try { adapter.shutdown() } catch (_: Exception) {} catch (_: Error) {}
                }
            }
            throw e
        } finally {
            synchronized(gate) {
                var index: Int64 = 0
                while (index < attaching.size) {
                    if (sameBinding(attaching[index], binding)) { attaching.remove(at: index); break }
                    index++
                }
                pendingBinds--
                if (!committed) { terminalSequenceReservations-- }
                gate.notifyAll()
            }
        }
    }

    @When[!test]
    private func checkViewPreparation(): Unit {}

    @When[test]
    private func checkViewPreparation(): Unit {
        let failure = synchronized(gate) {
            let error = viewFailureForTest
            viewFailureForTest = None
            error
        }
        if (let Some(error) <- failure) { throw error }
    }

    @When[test]
    internal func failNextViewForTest(error: Exception): Unit {
        synchronized(gate) { viewFailureForTest = Some(error) }
    }

    /*
     * Test instrumentation: makes the next request prepared for dispatch fail
     * exactly where the host allocates its admitted state, before any accounting
     * or binding commit. This is the only injected failure that can prove a
     * preparation exception leaves no slot, no native invocation and no charge.
     */
    @When[test]
    internal func failNextPreparedContextForTest(error: Exception): Unit {
        synchronized(gate) {
            if (prechargeFailureForTest.isSome()) {
                throw IllegalStateException("A context-preparation failure is already armed")
            }
            prechargeFailureForTest = Some(error)
        }
    }

    /*
     * Prepares the one fallible piece of a request's dispatch state: the
     * admission's own stop view. Both call sites run it before any accounting
     * decision and before any binding commit, so an allocation failure can
     * never strand an admitted slot or a committed resource. The stop view is
     * the admission's own notifier, so the identity the provider observes is
     * exactly the one the arbiter commits.
     */
    private func prepareStopView(a: Admission): AdmissionStopContext {
        checkPreparedContextForTest()
        AdmissionStopContext(a.stopNotifier)
    }

    /*
     * The caller context of an ordinary request. Its owner identity and
     * suspendability verdict are captured at the call site, before admission.
     */
    private func prepareCallContext(a: Admission, direction: Direction): CallContext {
        let stopView = prepareStopView(a)
        CallContext(a.owner, stopView, SlotKey(a.resource.identity, direction), direction, a.suspendable)
    }

    /*
     * The terminal context is assembled from the stop view reserved with the
     * binding, but from the *closing caller's* fields: a close dispatched on the
     * binding worker still reports the owner and verdict of whoever asked for
     * it, and an engine-driven close reports no caller and is not suspendable.
     * Building the struct here allocates nothing; only the reserved stop view
     * ever needed pre-commit storage.
     */
    private func terminalCallContext(a: Admission): CallContext {
        CallContext(a.owner, a.resource.terminalStopView.getOrThrow(),
            SlotKey(a.resource.identity, Direction.Control), Direction.Control, a.suspendable)
    }

    @When[!test]
    private func checkPreparedContextForTest(): Unit {}

    /*
     * The deterministic one-shot failure of the instrumented build. It fires
     * exactly at context preparation, which is the allocation a host performs
     * for an admitted request; no other place consumes it.
     */
    @When[test]
    private func checkPreparedContextForTest(): Unit {
        let armed = synchronized(gate) {
            let failure = prechargeFailureForTest
            prechargeFailureForTest = None
            failure
        }
        if (let Some(error) <- armed) { throw error }
    }

    private func rollbackTerminalWorker(s: FileState, worker: Option<Future<Unit>>): Unit {
        synchronized(gate) {
            s.bindingPhase = 2
            gate.notifyAll()
        }
        if (let Some(task) <- worker) {
            try { task.get() } catch (_: Exception) {} catch (_: Error) {}
        }
        synchronized(gate) {
            s.reservedTerminal = None
            s.terminalCell = None
            s.closeOp = None
            s.abortOp = None
            s.terminalStopView = None
            s.terminalWorker = None
            s.detached = true
        }
    }

    private func terminalWorkerMain(s: FileState): Unit {
        try {
            let (run, terminal, first, second) = synchronized(gate) {
                while (s.bindingPhase == 0) { gate.wait() }
                if (s.bindingPhase == 2) {
                    (false, s.terminal, s.slots[0], s.slots[0])
                } else {
                    while (!s.terminalReady) { gate.wait() }
                    (true, s.terminal, s.slots[0], if (s.slots.size > 1) { s.slots[1] } else { s.slots[0] })
                }
            }
            if (run) {
                let admission = terminal.getOrThrow()
                /*
                 * Built here from the caller fields the terminal path captured,
                 * which is why the reserved view is not a whole context: a close
                 * requested before shutdown must still report its requester.
                 */
                let prepared = terminalCallContext(admission)
                if (let Some(request) <- first) { requestStop(request, IOErrorKind.Closed.statusCode) }
                if (let Some(request) <- second) { requestStop(request, IOErrorKind.Closed.statusCode) }
                /* The control admission is not a data slot; stop it explicitly. */
                if (let Some(control) <- synchronized(gate) { s.controlSlot }) {
                    requestStop(control, IOErrorKind.Closed.statusCode)
                }
                synchronized(gate) { while (s.anySlotLive() || s.invoking != 0) { gate.wait() } }
                dispatch(admission, prepared, FileInvocation.Request(OperationRequest.Close), 0)
                let release = synchronized(gate) {
                    while (admission.sealed.isNone()) { gate.wait() }
                    admission.sealed.getOrThrow()
                }
                finishTerminal(admission, release)
            }
        } finally {
            synchronized(gate) {
                if (s.terminalWorkerCounted) {
                    terminalWorkers--
                    s.terminalWorkerCounted = false
                }
                s.terminalWorker = None
                gate.notifyAll()
            }
        }
    }

    private var resourceSequence: Int64 = 0
    /*
     * Bindings whose `attach` is running but has not committed. The guard below
     * must cover this window too, or two concurrent calls could attach the same
     * binding twice before either lands in `bindings`.
     */
    private let attaching = ArrayList<ProviderBinding>()

    /* Monotonic within one engine: two resources never share a slot key. */
    private func newResourceIdentity(): Int64 {
        synchronized(gate) {
            if (resourceSequence == Int64.Max) { throw IllegalStateException("Resource identity exhausted") }
            resourceSequence++
            resourceSequence
        }
    }

    private func reserveTerminalSequence(): Unit {
        if (next >= Int64.Max - terminalSequenceReservations) {
            throw IllegalStateException("Admission identity exhausted")
        }
        terminalSequenceReservations++
    }

    private func newSequence(): Int64 {
        if (next >= Int64.Max - terminalSequenceReservations) {
            throw IllegalStateException("Admission identity exhausted")
        }
        next++
        next
    }

    @When[test]
    internal func seedAdmissionSequenceForTest(value: Int64): Unit {
        synchronized(gate) {
            if (value < 0 || value >= Int64.Max || bindings.size != 0 || pendingBinds != 0 ||
                terminalWorkers != 0 || terminalSequenceReservations != 0 || ordinaryCount != 0 ||
                stopping || stopped || admissionStopped || faulted) {
                throw IllegalStateException("Admission sequence can only be seeded on a fresh engine")
            }
            next = value
        }
    }

    @When[test]
    internal func failNextScopeRegistrationForTest(error: Error): Unit {
        synchronized(gate) {
            if (nextScopeRegistrationError.isSome()) {
                throw IllegalStateException("A scope registration error is already armed")
            }
            nextScopeRegistrationError = Some(error)
        }
    }

    @When[test]
    internal func boundControlSlotsForTest(): Int64 { synchronized(gate) { bindings.size } }

    @When[test]
    internal func pauseBeforeProviderInvokeForTest(barrier: (CallContext) -> Unit): Unit {
        synchronized(gate) {
            if (beforeProviderInvokeForTest.isSome()) {
                throw IllegalStateException("A provider-invocation barrier is already armed")
            }
            beforeProviderInvokeForTest = Some(barrier)
        }
    }

    @When[test]
    internal func pauseAfterAuthorityReturnForTest(barrier: () -> Unit): Unit {
        synchronized(gate) {
            if (authorityReturnBarrierForTest.isSome()) {
                throw IllegalStateException("An authority-return barrier is already armed")
            }
            authorityReturnBarrierForTest = Some(barrier)
        }
    }

    @When[test]
    private func registerScopeRetirement(current: TaskScope, onStop: () -> Unit): RetirementRegistration {
        let injected = synchronized(gate) {
            let failure = nextScopeRegistrationError
            nextScopeRegistrationError = None
            failure
        }
        if (let Some(error) <- injected) { throw error }
        current.registerIORetirement(onStop)
    }

    @When[!test]
    private func registerScopeRetirement(current: TaskScope, onStop: () -> Unit): RetirementRegistration {
        current.registerIORetirement(onStop)
    }

    private func newTerminalSequence(): Int64 {
        if (terminalSequenceReservations <= 0 || next == Int64.Max) {
            throw IllegalStateException("Terminal admission identity was not reserved")
        }
        next++
        terminalSequenceReservations--
        next
    }

    private func requestStop(a: Admission, why: Int32, deadline!: ?DeadlineWitness = None): Unit {
        var targets: Option<StopDelivery> = None
        synchronized(gate) {
            if (a.settling || a.published || a.decided.isSome() || (a.terminal && a.resource.aborting)) { return }
            if (a.earlyStop) {
                a.earlyStop = false
            } else if (let Some(authority) <- a.authority) {
                if (!authority.offerStop(IOErrorKind.fromStatusCode(why))) { return }
            } else if (a.stops != 0 && !(a.admitting && why == IOErrorKind.Cancelled.statusCode)) {
                return
            }
            if (a.stops == 0) {
                a.stops = why
                a.winningDeadline = deadline
            }
            /*
             * Commit the public class and the provider snapshot under this one
             * lock: no observer can see a kind the arbiter did not choose. The
             * terminal guard above already excludes a canonical abort.
             */
            targets = Some(a.stopNotifier.commit(a.stops))
        }
        /* Delivery is outside the engine lock: callbacks may re-enter it. */
        if (let Some(entries) <- targets) { a.stopNotifier.deliver(entries) }
    }

    /* The parent's first stop must compete at tryClaim before the parent
     * publishes that stop. Keep callbacks outside this fast path. */
    private func offerInheritedStop(a: Admission, why: Int32, witness: ?DeadlineWitness): Unit {
        synchronized(gate) {
            if (a.settling || a.published || a.decided.isSome() || a.stops != 0) { return }
            if (let Some(authority) <- a.authority) {
                if (!authority.offerStop(IOErrorKind.fromStatusCode(why))) { return }
            }
            a.stops = why
            a.winningDeadline = witness
            a.earlyStop = true
        }
    }

    private func register(a: Admission, current: TaskScope, options: IOOptions, aborting!: Bool = false): Unit {
        a.scopeRegistration = Some(registerScopeRetirement(current, { => if (!aborting) { requestStop(a, IOErrorKind.Cancelled.statusCode) } }))
        if (aborting) { return }
        if (let Some(parent) <- options.inheritedStop()) {
            a.parentStop = Some(parent)
            if (!a.terminal) {
                if (let Some(owner) <- (parent as ManagedStopOffers)) {
                    let offer = InheritedStopOffer({ kind, deadline => offerInheritedStop(a, kind, deadline) })
                    a.parentOffer = Some((owner, offer))
                    owner.addOffer(offer)
                }
            }
            a.parentRegistration = Some(parent.register({ =>
                carryParentStop(a, parent)
            }))
            // A grandparent may have committed a stop whose delivery to the
            // immediate parent is still pending. Registration alone sees only
            // that parent's local notifier; sample the full chain after it.
            if (a.terminal) { carryParentStop(a, parent) }
        }
        a.tokenRegistration = Some(options.token.subscribe({ => requestStop(a, IOErrorKind.Cancelled.statusCode) }))
        if (!a.terminal) {
            if (let Some(due) <- options.deadline) { installDeadline(a, due, witness: options.deadlineWitness) }
        }
    }

    // Only this binding's live ordinary admissions can need the Closed signal
    // withheld until terminalReady. A published/decided operation, including a
    // sealed request awaiting its authority's independent return, does not.
    func awaitingTerminalStop(s: FileState, key: Object): Bool {
        synchronized(gate) {
            for (slot in s.slots) {
                if (let Some(active) <- slot) {
                    if (refEq(active, key) && !active.settling && !active.published &&
                        active.decided.isNone() && (active.stops == 0 || active.earlyStop)) { return true }
                }
            }
            if (let Some(active) <- s.controlSlot) {
                if (refEq(active, key) && !active.settling && !active.published &&
                    active.decided.isNone() && (active.stops == 0 || active.earlyStop)) { return true }
            }
            false
        }
    }

    private func enterClock(a: Admission, frame: CallbackWaitFrame): Unit {
        if (a.terminal && a.admitting) { frame.enter(a.resource, host: Some(this), pending: Some(a.resource)) }
        else if (a.terminal) { frame.enter(a.resource, host: Some(this)) }
        else if (a.admitting) { frame.enter(a) }
        else { frame.enter(a, related: Some(a.resource), host: Some(this)) }
    }

    private func installDeadline(a: Admission, due: MonotonicInstant, witness!: ?DeadlineWitness = None): Unit {
        let frame = CallbackWaitFrame()
        a.clockFrame = Some(frame)
        enterClock(a, frame)
        try {
            if (due - clock.now() <= Duration.Zero) {
                requestStop(a, IOErrorKind.TimedOut.statusCode, deadline: witness)
                return
            }
            let route = IoDeadlineWake({ => requestStop(a, IOErrorKind.TimedOut.statusCode, deadline: witness) })
            a.wake = Some(route)
            route.install(clock, due)
        } finally { frame.leave() }
    }

    private func carryParentStop(a: Admission, parent: StopContext): Unit {
        let inherited = stopDecision(parent)
        let state = inherited.state
        if (let Some(kind) <- state.kind) { requestStop(a, kind.statusCode, deadline: inherited.deadline); return }
        if (!state.forbidsDrain) { return }
        if (!a.terminal) { requestStop(a, IOErrorKind.Closed.statusCode); return }
        let delivery = synchronized(gate) {
            if (a.settling || a.published || a.resource.aborting) { return }
            a.stopNotifier.prohibitDrain()
        }
        if (let Some(entries) <- delivery) { a.stopNotifier.deliver(entries) }
    }

    private func refreshParentStop(a: Admission): Unit {
        if (let Some(parent) <- a.parentStop) { carryParentStop(a, parent) }
    }

    private func joinParentStop(a: Admission, options: IOOptions): Unit {
        if (let Some(parent) <- options.inheritedStop()) {
            let registration = parent.register({ => carryParentStop(a, parent) })
            var accepted = false
            try {
                synchronized(gate) {
                    if (!a.settling && !a.published && !a.resource.aborting) {
                        if (a.closingParents.isNone()) {
                            a.closingParents = Some(ArrayList<(StopContext, RegistrationToken)>())
                        }
                        a.closingParents.getOrThrow().add((parent, registration))
                        accepted = true
                    }
                }
            } finally {
                if (!accepted) { parent.unregister(registration) }
            }
        }
    }

    private func cancelSources(a: Admission, prior: Completion): Completion {
        if (let Some(parent) <- a.parentStop) {
            if (let Some(registration) <- a.parentRegistration) { parent.unregister(registration) }
            a.parentRegistration = None
        }
        if (let Some((owner, offer)) <- a.parentOffer) {
            owner.removeOffer(offer)
            a.parentOffer = None
        }
        if (let Some(parents) <- a.closingParents) {
            for ((parent, registration) in parents) { parent.unregister(registration) }
            a.closingParents = None
        }
        if (let Some(token) <- a.tokenRegistration) { token.unsubscribe(); a.tokenRegistration = None }
        if (let Some(wake) <- a.wake) {
            a.wake = None
            let frame = a.clockFrame.getOrThrow()
            enterClock(a, frame)
            try { wake.cancelWake() }
            catch (error: Exception) { return prior.withCleanupFailure(error, closing: a.terminal) }
            catch (error: Error) { return prior.withCleanupFailure(error) }
            finally { frame.leave() }
        }
        prior
    }

    private func retireScope(a: Admission): Unit {
        if (let Some(registration) <- a.scopeRegistration) { registration.retired(); a.scopeRegistration = None }
    }

    private func abandon(a: Admission, prior: Completion): Completion {
        synchronized(gate) { a.settling = true }
        try { cancelSources(a, prior) } finally { retireScope(a) }
    }

    func isClosed(s: FileState): Bool { synchronized(gate) { s.closed } }

    func admitsDependentAcquisitions(s: FileState): Bool {
        synchronized(gate) { !ordinaryFenced(s) }
    }

    // Called only with the host gate held. Closing is visible before deadline
    // registration and before the adapter is invoked for physical release.
    private func ordinaryFenced(s: FileState): Bool { s.closing || stopping || admissionStopped || faulted }

    func confirmStreamEndpointReleased(s: FileState): Unit {
        synchronized(gate) {
            if (let ResourceKind.File <- s.kind) {
                throw IllegalStateException("A file cannot report stream endpoint retirement")
            }
            if (s.terminal.isNone() || s.closed) {
                throw IllegalStateException("No live terminal stream request")
            }
            s.streamEndpointReleased = true
        }
    }

    func streamEndpointRetired(s: FileState): Bool {
        synchronized(gate) { s.closed && s.detached && s.streamEndpointReleased }
    }

    /*
     * Called under gate; empty operations still observe lifecycle, not capacity.
     *
     * A slot is per direction: in a duplex stream a read in flight does not
     * refuse a write, and the two directions draw on the same engine counters
     * but different reservations.
     */
    private func immediateStatus(s: FileState, route: OrdinaryRoute, empty: Bool): ?Int32 {
        let slot = route.slot
        if (ordinaryFenced(s)) { return Some(IOErrorKind.Closed.statusCode) }
        if (directionFinished(s, slot)) {
            return Some(if (route.halfClose) { 0i32 } else { IOErrorKind.Closed.statusCode })
        }
        if (empty) { return Some(0i32) }
        if (s.controlSlot.isSome()) { return Some(IOErrorKind.Busy.statusCode) }
        if (let Some(active) <- s.liveSlot(slot)) {
            if (ObserveQualificationLedger) {
                recordQualificationSlotRefusal(active.sequence, limits.ordinaryCompletions - ordinaryCount,
                    limits.ordinaryNativeBytes - ordinaryBytes)
            }
            return Some(IOErrorKind.Busy.statusCode)
        }
        let freeBytes = limits.ordinaryNativeBytes - ordinaryBytes
        if (ordinaryCount == limits.ordinaryCompletions) {
            if (ObserveQualificationLedger) {
                recordQualificationBudgetRefusal("credit", 0, freeBytes, s.reservedBytes(slot))
            }
            return Some(IOErrorKind.Busy.statusCode)
        }
        let needed = s.reservedBytes(slot)
        if (needed > freeBytes) {
            if (ObserveQualificationLedger) {
                recordQualificationBudgetRefusal("bytes", limits.ordinaryCompletions - ordinaryCount, freeBytes, needed)
            }
            return Some(IOErrorKind.Busy.statusCode)
        }
        None
    }

    /*
     * A deadline from another clock domain is an argument error, not a runtime
     * timeout. Checking it here keeps the failure before any admission or
     * binding state changes.
     */
    private func checkDeadline(options: IOOptions): Unit {
        if (let Some(deadline) <- options.deadline) {
            if (!refEq(deadline.domain, clockDomain)) {
                throw IllegalArgumentException("Deadline belongs to another clock domain")
            }
        }
    }

    func start<T>(s: FileState, request: OperationRequest, options: IOOptions, empty: Bool,
        project: (Int64) -> T): Operation<T> {
        checkDeadline(options)
        startOrdinary(s, FileInvocation.Request(request), options, requireIOScope(), empty, project)
    }

    func openBoundFile(s: FileState, options: IOOptions): Int64 {
        checkDeadline(options)
        let current = requireIOScope()
        synchronized(gate) {
            if (s.openingStarted) { throw IllegalStateException("The file acquisition was already claimed") }
            s.openingStarted = true
        }
        var opened = false
        try {
            let length = startOrdinary(s, FileInvocation.Bootstrap, options, current, false, { value => value }).await()
            if (length < 0) { throw IllegalStateException("An opened file reported a negative length") }
            opened = true
            return length
        } finally {
            if (!opened) {
                // Join the reserved release without replacing the opening failure.
                try { terminal(s, IOOptions(), true, internalClose: true).await() }
                catch (_: Exception) {} catch (_: Error) {}
            }
        }
    }

    func shutdownRead(s: FileState, options: IOOptions): Unit {
        checkDeadline(options)
        let current = requireIOScope()
        startOrdinary(s, FileInvocation.ShutdownRead, options, current, false, { _ => () }).await()
    }

    private func startOrdinary<T>(s: FileState, invocation: FileInvocation, options: IOOptions, current: TaskScope,
        empty: Bool, project: (Int64) -> T): Operation<T> {
        let route = OrdinaryRoute(s, invocation)
        let immediate = synchronized(gate) { immediateStatus(s, route, empty) }
        let op = Operation<T>.reserve(project, None, Some({ => storage.prepare() }))
        if (let Some(status) <- immediate) {
            op.finish(Completion(status))
            return op
        }
        let sequence = synchronized(gate) { newSequence() }
        let a = route.admission(sequence, s, current, { completion => op.finish(completion) })
        op.bindReservedStop({ kind => requestStop(a, kind) })
        op.bindWaitKey(a)
        dispatchOrdinary(a, route, invocation, options, current)
        op
    }

    func transferDirect(s: FileState, request: OperationRequest, options: IOOptions, empty: Bool): Int64 {
        checkDeadline(options)
        let current = requireIOScope()
        let invocation = FileInvocation.Request(request)
        let route = OrdinaryRoute(s, invocation)
        let immediate = synchronized(gate) { immediateStatus(s, route, empty) }
        // As with Async, even an empty or refused call observes storage failure first.
        storage.prepare()
        if (let Some(status) <- immediate) { return Completion(status).get() }
        let result = DirectStreamResult()
        let sequence = synchronized(gate) { newSequence() }
        let a = route.admission(sequence, s, current, { completion => result.finish(completion) })
        dispatchOrdinary(a, route, invocation, options, current)
        result.await(a)
    }

    private func dispatchOrdinary(a: Admission, route: OrdinaryRoute, invocation: FileInvocation,
        options: IOOptions, current: TaskScope): Unit {
        let s = a.resource
        let slot = route.slot
        /* The verdict belongs to the calling task, not to whoever dispatches. */
        a.suspendable = suspendsHere()
        /* Fallible, and deliberately before any accounting or binding. */
        let prepared = prepareCallContext(a, route.direction)
        let (reason, admitted, expiry) = try {
            register(a, current, options)
            refreshParentStop(a)
            synchronized(gate) {
                let immediate = immediateStatus(s, route, false)
                let rejection = if (let Some(status) <- immediate) { status } else { a.stops }
                let accepted = immediate.isNone() && rejection == 0
                if (accepted) {
                    ordinaryCount++
                    ordinaryBytes += s.reservedBytes(slot)
                    a.admitting = false
                    s.slots[slot] = Some(a)
                    if (route.halfClose && route.writing) { s.streamWrite = StreamWriteState.FinishingWrite }
                }
                (rejection, accepted, a.winningDeadline)
            }
        } catch (e: Exception) {
            abandon(a, Completion(0, raised: Some(e)))
            throw e
        } catch (e: Error) {
            abandon(a, Completion(0, raisedError: Some(e)))
            throw e
        }
        if (!admitted) {
            a.deliver(abandon(a, Completion(reason).withDeadlineWitness(expiry)))
            return
        }
        dispatch(a, prepared, invocation, s.reservedBytes(slot))
    }

    private func directionFinished(s: FileState, slot: Int64): Bool {
        if (slot == 0 && s.finishedReading) { return true }
        match (s.streamWrite) {
            case FinishedWrite => slot == s.streamWriteSlot()
            case _ => false
        }
    }

    /*
     * The TCP control admission. It is ordinary in every lifecycle respect
     * except where it lives: one dedicated slot per opted-in binding, no
     * ordinary completion or native-byte charge, and the same scope, stop,
     * deadline, shutdown sweep and terminal retirement as data.
     *
     * Refusals follow the same shape as data: a stopped or closing binding is
     * `Closed`, a live non-empty data direction or in-flight first half-close
     * is `Busy`. Empty observations are not admitted here at all, and a
     * repeated half-close performs no I/O, so neither blocks or is blocked by
     * a control request.
     */
    private func controlRefusal(s: FileState): Int32 {
        if (!s.tcpOptionsBound) { return IOErrorKind.Closed.statusCode }
        if (s.closing || stopping || admissionStopped || faulted) { return IOErrorKind.Closed.statusCode }
        if (s.controlSlot.isSome()) { return IOErrorKind.Busy.statusCode }
        for (entry in s.slots) {
            if (entry.isSome()) { return IOErrorKind.Busy.statusCode }
        }
        /* A first half-close in flight owns the write transition; a completed
         * one leaves the connection readable and configurable. */
        match (s.streamWrite) {
            case FinishingWrite => IOErrorKind.Busy.statusCode
            case _ => 0i32
        }
    }

    func tcpOptionQuery(s: FileState, option: ProviderTcpOption, options: IOOptions): Int64 {
        controlAdmit(s, TcpControlCall.Query(option), options, { value => value })
    }

    /*
     * Materializes the closed packet once, reading every value from `at`, and
     * then validates that same array. Admission registers the caller's deadline,
     * and a custom clock may mutate an array it can still reach from
     * `scheduleWake`; validating one array and dispatching another would let
     * such a callback swap a value after validation. The materialized array is
     * host-owned and unreachable from the caller, and because the typed
     * `oros.net` facade produces the values directly here, translating app
     * settings needs no second array either.
     */
    func tcpOptionBatchFrom(s: FileState, count: Int64, at: (Int64) -> ProviderTcpSetting,
        options: IOOptions): Unit {
        if (count < 0) { throw IllegalArgumentException("Negative TCP setting count") }
        // Daily 1.3.0-alpha.20261225001009 -O2 can emit a reference barrier for
        // indexed enum stores during GC, losing the upper 16 buffer bits. Use
        // literal stores for every admissible packet until that lowering is fixed.
        let materialized: Array<ProviderTcpSetting> = match (count) {
            case 0 => []
            case 1 => [at(0)]
            case 2 => [at(0), at(1)]
            case 3 => [at(0), at(1), at(2)]
            case 4 => [at(0), at(1), at(2), at(3)]
            // Oversized packets still evaluate the producer before the size
            // rejection below. Their elements are never read or dispatched.
            case _ => Array<ProviderTcpSetting>(count, at)
        }
        validateTcpSettings(materialized)
        controlAdmit(s, TcpControlCall.Batch(materialized), options, { _ => () })
    }

    /* The closed packet's own invariant: at most one setting per option and
     * positive buffer requests. The public `oros.net` layer validates the same
     * list in application terms before producing it. */
    private func validateTcpSettings(settings: Array<ProviderTcpSetting>): Unit {
        if (settings.size > 4) { throw IllegalArgumentException("Too many distinct TCP settings") }
        for (index in 0..settings.size) {
            let tag = tcpSettingTag(settings[index])
            for (earlier in 0..index) {
                if (tcpSettingTag(settings[earlier]) == tag) {
                    throw IllegalArgumentException("Duplicate TCP setting")
                }
            }
            match (settings[index]) {
                case ReceiveBuffer(bytes) =>
                    if (bytes <= 0) { throw IllegalArgumentException("TCP buffer size must be a positive Int32") }
                case SendBuffer(bytes) =>
                    if (bytes <= 0) { throw IllegalArgumentException("TCP buffer size must be a positive Int32") }
                case _ => ()
            }
        }
    }

    private func tcpSettingTag(setting: ProviderTcpSetting): Int64 {
        match (setting) {
            case NoDelay(_) => 0
            case KeepAlive(_) => 1
            case ReceiveBuffer(_) => 2
            case SendBuffer(_) => 3
        }
    }

    private func controlAdmit<T>(s: FileState, call: TcpControlCall, options: IOOptions,
        project: (Int64) -> T): T {
        checkDeadline(options)
        let current = requireIOScope()
        let refused = synchronized(gate) { controlRefusal(s) }
        if (refused != 0) {
            let completed = Operation<T>.reserve(project, None, Some({ => storage.prepare() }))
            completed.finish(Completion(refused))
            return completed.await()
        }
        let op = Operation<T>.reserve(project, None, Some({ => storage.prepare() }))
        /* Carrier only: the closed call names the operation, not the enum. */
        let sequence = synchronized(gate) { newSequence() }
        let a = Admission(sequence, current.identity, s, { completion => op.finish(completion) })
        op.bindReservedStop({ kind => requestStop(a, kind) })
        op.bindWaitKey(a)
        a.suspendable = suspendsHere()
        let prepared = prepareCallContext(a, Direction.Control)
        let (reason, admitted, expiry) = try {
            register(a, current, options)
            refreshParentStop(a)
            synchronized(gate) {
                let refusal = controlRefusal(s)
                let rejection = if (refusal != 0) { refusal } else { a.stops }
                let accepted = rejection == 0
                if (accepted) {
                    a.admitting = false
                    s.controlSlot = Some(a)
                }
                (rejection, accepted, a.winningDeadline)
            }
        } catch (e: Exception) {
            abandon(a, Completion(0, raised: Some(e)))
            throw e
        } catch (e: Error) {
            abandon(a, Completion(0, raisedError: Some(e)))
            throw e
        }
        if (!admitted) {
            op.finish(abandon(a, Completion(reason).withDeadlineWitness(expiry)))
            return op.await()
        }
        dispatchTcpControl(a, prepared, call)
        op.await()
    }

    /*
     * Hands the admitted control call to the adapter's closed facet and joins
     * it synchronously, so the Direct caller sees the settled result. A facet
     * that throws before delegating is settled here with that same object; it
     * never leaves the slot held with no publisher.
     */
    private func dispatchTcpControl(a: Admission, prepared: CallContext, call: TcpControlCall): Unit {
        let s = a.resource
        synchronized(gate) { s.invoking++ }
        var failure: ?Completion = None
        try {
            let facet = (s.adapter.getOrThrow() as AttachedTcpStreamOptions).getOrThrow()
            let admitted = AdmittedRequest(a, prepared, OperationRequest.Flush, 0)
            match (call) {
                case TcpControlCall.Query(option) => facet.invokeTcpOptionQuery(admitted, option)
                case TcpControlCall.Batch(settings) => facet.invokeTcpOptionBatch(admitted, settings)
            }
        } catch (e: Exception) {
            failure = Some(Completion(0, raised: Some(e)))
        } catch (e: Error) {
            failure = Some(Completion(0, raisedError: Some(e)))
        } finally {
            synchronized(gate) {
                s.invoking--
                if (s.invoking == 0) { gate.notifyAll() }
            }
        }
        if (let Some(record) <- failure) {
            /*
             * A facet that escapes without a record would otherwise strand the
             * caller and hold the control slot forever. Settle it through the
             * ordinary completion port; a provider that also publishes later is
             * a protocol fault the host already rejects as stale.
             */
            publish(a, record, true)
        }
    }

    /*
     * The host's suspendability verdict (§7). A registered scope is the only
     * authorising context this first version accepts; everything else is
     * refused before admission, so a dispatched context always says true.
     */
    private func suspendsHere(): Bool { TaskScope.current().isSome() }

    /*
     * Hands one already-prepared request to the provider. `prepared` was built
     * by prepareCallContext() before this admission was charged, so nothing here
     * allocates: a committed dispatch cannot fail for lack of host state.
     */
    private func dispatch(a: Admission, prepared: CallContext, invocation: FileInvocation, bytes: Int64): Unit {
        let s = a.resource
        synchronized(gate) { s.invoking++ }
        observeBeforeInvoke(prepared)
        try {
            if (ObserveQualificationLedger) { recordQualificationInvoke() }
            let adapter = s.adapter.getOrThrow()
            match (invocation) {
                case FileInvocation.Request(request) => adapter.invoke(AdmittedRequest(a, prepared, request, bytes))
                case FileInvocation.Bootstrap =>
                    (adapter as AttachedOpeningFile).getOrThrow().invokeOpen(a, prepared, bytes)
                case FileInvocation.ShutdownRead =>
                    (adapter as AttachedTcpReadShutdown).getOrThrow().invokeShutdownRead(a, prepared, bytes)
            }
        } catch (e: Exception) {
            dispatchFailed(a, Completion(0, raised: Some(e)))
        } catch (e: Error) {
            dispatchFailed(a, Completion(0, raisedError: Some(e)))
        } finally {
            synchronized(gate) {
                s.invoking--
                if (s.invoking == 0) { gate.notifyAll() }
            }
        }
    }
    @When[test]
    private func observeBeforeInvoke(prepared: CallContext): Unit {
        let barrier = synchronized(gate) {
            let captured = beforeProviderInvokeForTest
            beforeProviderInvokeForTest = None
            captured
        }
        if (let Some(wait) <- barrier) { wait(prepared) }
    }
    @When[!test]
    private func observeBeforeInvoke(_: CallContext): Unit {}


    /*
     * Stops new bindings and ordinary admissions before asynchronous cleanup.
     * The dispatcher calls this upon native notification failure and must keep
     * draining the requests that were already admitted.
     */
    /** 停止接收新绑定和普通请求；已有请求仍须完成退役，此调用不等待清理。 */
    public func stopAdmission(): Unit {
        synchronized(gate) {
            admissionStopped = true
            gate.notifyAll()
        }
    }

    private func dispatchFailed(a: Admission, failure: Completion): Unit {
        // A delegated request can still execute. Only the original authority
        // can resolve it; never infer non-execution from an escaping exception.
        let neverDelegated = synchronized(gate) {
            a.shuttingRead && !a.delegated && !a.settling && !a.published && !a.invalidReadRecord
        }
        if (neverDelegated) {
            publish(a, failure, true, readOutcome: Some(TcpReadShutdownOutcome.NotExecuted))
        } else {
            faultDispatch(a)
        }
    }

    private func faultDispatch(a: Admission): Unit {
        let schedule = synchronized(gate) {
            faulted = true
            admissionStopped = true
            gate.notifyAll()
            if (faultShutdownScheduled) {
                false
            } else {
                faultShutdownScheduled = true
                true
            }
        }
        requestStop(a, IOErrorKind.Closed.statusCode)
        if (schedule) { spawn { shutdown() } }
    }

    func delegate(a: Admission, authority: RequestAuthority): Unit {
        refreshParentStop(a)
        synchronized(gate) {
            if (a.published || a.settling || a.delegated || a.terminal || a.decided.isSome()) {
                faulted = true
                throw IllegalStateException("Invalid authority delegation")
            }
            authority.install(if (a.stops == 0) { None } else { Some(IOErrorKind.fromStatusCode(a.stops)) })
            a.delegated = true
            a.authority = Some(authority)
        }
    }

    func decideBeforeDelegation(a: Admission, candidate: Completion): Completion {
        refreshParentStop(a)
        synchronized(gate) {
            if (a.published || a.settling || a.delegated || a.terminal || a.decided.isSome()) {
                faulted = true
                throw IllegalStateException("Invalid host decision")
            }
            let chosen = if (a.stops != 0 && candidate.raised.isNone() && candidate.raisedError.isNone()) {
                Completion(a.stops).withDeadlineWitness(a.winningDeadline)
            } else { candidate }
            a.decided = Some(chosen)
            chosen
        }
    }

    /* The slot currently holding `a`, if any; used to validate a completion. */
    private func liveAdmission(a: Admission): Option<Admission> {
        for (entry in a.resource.slots) {
            if (let Some(live) <- entry) {
                if (refEq(live, a)) { return Some(live) }
            }
        }
        if (let Some(live) <- a.resource.controlSlot) {
            if (refEq(live, a)) { return Some(live) }
        }
        Option<Admission>.None
    }

    private func returnBudget(a: Admission): Unit {
        let s = a.resource
        /* The control slot is a separate, uncharged admission. */
        if (let Some(active) <- s.controlSlot) {
            if (refEq(active, a)) {
                s.controlSlot = None
                gate.notifyAll()
                return
            }
        }
        var found: Int64 = -1
        for (index in 0..s.slots.size) {
            if (let Some(live) <- s.slots[index]) {
                if (refEq(live, a)) { found = index }
            }
        }
        if (found < 0) { throw IllegalStateException("Admission already returned") }
        if (let FinishingWrite <- s.streamWrite) {
            if (found == s.streamWriteSlot()) { s.streamWrite = StreamWriteState.FinishedWrite }
        }
        if (let Some(TcpReadShutdownOutcome.Succeeded) <- a.readOutcome) {
            s.finishedReading = true
        }
        s.slots[found] = None
        ordinaryCount--
        ordinaryBytes -= s.reservedBytes(found)
        gate.notifyAll()
    }

    func publish(a: Admission, completion: Completion, retired: Bool, readOutcome!: ?TcpReadShutdownOutcome = None): Unit {
        let observed = synchronized(gate) {
            let live = if (a.terminal) { a.resource.terminal } else { liveAdmission(a) }
            let dataSuccess = a.payloadLimit > 0 && completion.status == 0 &&
                completion.raised.isNone() && completion.raisedError.isNone()
            /*
             * §5.1: causes are checked here too, because `publish` is the only
             * point every provider record crosses. A gap, a child larger than
             * the record, or causes on a success are protocol faults, not a
             * result the host can pass on.
             */
            var causesValid = true
            if (completion.laterCauseCount != 0) {
                if (completion.status == 0) {
                    causesValid = false
                }
                var index: Int64 = 0
                while (index < completion.laterCauseCount) {
                    let (_, _, childBytes) = completion.laterCause(index)
                    if (childBytes > completion.transferred) {
                        causesValid = false
                    }
                    index++
                }
            }
            if (!retired || a.settling || a.published || live.isNone() || !refEq(live.getOrThrow(), a) ||
                completion.transferred < 0 || completion.transferred > a.payloadLimit ||
                !causesValid || !validReceiveRecord(a, completion, readOutcome) ||
                (dataSuccess && (completion.value != completion.transferred || (a.isWrite && completion.transferred == 0)))) {
                if (a.shuttingRead) { a.invalidReadRecord = true }
                faulted = true
                throw IllegalStateException("Invalid or stale completion record")
            }
            a.readOutcome = readOutcome
            a.settling = true
            a.authority = None
            // An accepted delegated stop can be reported with a native prefix.
            // An untagged provider deadline is not proof of the caller's timer.
            if (a.delegated) { completion.withDeadlineWitness(a.winningDeadline) } else { completion }
        }
        let result = cancelSources(a, observed)
        /*
         * §3.9: for a delegated request this seals the result; the public
         * completion is committed later, in the same step that returns its
         * resources. Publishing here would make the result observable while the
         * slot and credit were still held, and would let the next call see a
         * `Busy(0)` caused only by the request that just finished.
         * Terminal results likewise wait for the binding worker to detach.
         */
        synchronized(gate) {
            if (a.delegated || a.terminal) {
                a.sealed = Some(result)
                gate.notifyAll()
                return
            }
            a.published = true
            returnBudget(a)
            gate.notifyAll()
        }
        a.deliver(result)
        retireScope(a)
    }

    /*
     * Returns a delegated request's resources and commits its sealed result
     * together, in that order and under one lock (§3.9). A late or repeated
     * call cannot publish twice or revive a settled request.
     */
    @When[!test]
    func authorityRetired(a: Admission): Unit {
        var sealed: Option<Completion> = None
        synchronized(gate) {
            if (!a.delegated || a.published || a.sealed.isNone()) {
                throw IllegalStateException("Authority is still live")
            }
            a.published = true
            returnBudget(a)
            sealed = a.sealed
            gate.notifyAll()
        }
        if (let Some(completion) <- sealed) { a.deliver(completion) }
        retireScope(a)
    }

    @When[test]
    func authorityRetired(a: Admission): Unit {
        var sealed: Option<Completion> = None
        synchronized(gate) {
            if (!a.delegated || a.published || a.sealed.isNone()) {
                throw IllegalStateException("Authority is still live")
            }
            a.published = true
            returnBudget(a)
            sealed = a.sealed
            gate.notifyAll()
        }
        let barrier = synchronized(gate) {
            let captured = authorityReturnBarrierForTest
            authorityReturnBarrierForTest = None
            captured
        }
        if (let Some(wait) <- barrier) { wait() }
        if (let Some(completion) <- sealed) { a.deliver(completion) }
        retireScope(a)
    }

    /*
     * Native close has settled and invoke has returned. Detach remaining
     * adapter state before returning the binding slot and committing Closed.
     */
    private func finishTerminal(a: Admission, release: Completion): Unit {
        let s = a.resource
        let (detached, outcome) = try {
            s.adapter.getOrThrow().shutdown()
            (true, release)
        } catch (failure: Exception) {
            (false, release.withCleanupFailure(failure, closing: true))
        } catch (failure: Error) {
            (false, release.withCleanupFailure(failure))
        }
        synchronized(gate) {
            if (detached) {
                s.adapter = None
                s.detached = true
                if (outcome.succeeded) {
                    match (s.kind) {
                        case ResourceKind.File => ()
                        case _ => s.streamEndpointReleased = true
                    }
                }
                var i: Int64 = 0
                while (i < bindings.size) {
                    if (refEq(bindings[i], s)) { bindings.remove(at: i); break }
                    i++
                }
            } else {
                // The Close request has retired, but adapter control references are unproved.
                faulted = true
            }
            a.published = true
            a.sealed = None
            s.closed = true
            s.terminal = None
            s.reservedTerminal = None
            s.terminalCell = None
            s.closeOp = None
            s.abortOp = None
            s.terminalStopView = None
            a.deliver(outcome)
            gate.notifyAll()
        }
        retireScope(a)
    }

    private func readyTerminal(a: Admission, failure: ?Completion): Unit {
        synchronized(gate) {
            if (failure.isSome()) {
                a.stopNotifier.configure(a.termination.getOrThrow(), true)
                a.decided = failure
            }
            a.admitting = false
            a.resource.terminalReady = true
            gate.notifyAll()
        }
    }

    private func installTerminalDeadline(a: Admission, due: MonotonicInstant): Unit {
        let failure = try {
            installDeadline(a, due)
            None<Completion>
        } catch (e: Exception) { Some(Completion(0, raised: Some(e))) }
          catch (e: Error) { Some(Completion(0, raisedError: Some(e))) }
        readyTerminal(a, failure)
    }

    func terminal(s: FileState, options: IOOptions, aborting: Bool, internalClose!: Bool = false): Operation<Unit> {
        checkDeadline(options)
        let owner: Option<TaskScope> = if (internalClose) { None } else { Some(requireIOScope()) }
        var created: Option<Admission> = None
        /* Verdict taken on the caller: Close is dispatched on a worker.
         * An engine-driven close has no caller context to inherit. */
        let callerSuspendable = if (internalClose) { false } else { suspendsHere() }
        var pendingUpgrade: Option<Admission> = None
        var pendingParent: Option<Admission> = None
        let op = synchronized(gate) {
            if (s.closed) { return settledSuccess }
            if (s.closing) {
                if (aborting && !internalClose && !s.aborting) {
                    let a = s.terminal.getOrThrow()
                    if (!a.settling) { pendingUpgrade = Some(a) }
                } else if (!aborting && !s.aborting && options.inheritedStop().isSome()) {
                    let a = s.terminal.getOrThrow()
                    if (!a.settling) { pendingParent = Some(a) }
                }
                if (s.aborting || aborting) { s.abortOp.getOrThrow() } else { s.closeOp.getOrThrow() }
            } else {
                let cell = s.terminalCell.getOrThrow()
                let a = s.reservedTerminal.getOrThrow()
                let ownerId = if (let Some(current) <- owner) { current.identity } else { 0 }
                a.initializeTerminalIdentity(newTerminalSequence(), ownerId)
                /*
                 * Capture the verdict here: Close is dispatched on a fresh worker,
                 * where a scope query would report false for an allowed close.
                 */
                a.suspendable = callerSuspendable
                a.termination = Some(if (aborting) { TerminationMode.Abort } else { TerminationMode.Close })
                // register() delivers existing stops before the worker can dispatch.
                a.stopNotifier.configure(a.termination.getOrThrow(), aborting)
                cell[0] = Some(a)
                s.closing = true
                s.aborting = aborting
                s.terminal = Some(a)
                created = Some(a)
                if (aborting) { s.abortOp.getOrThrow() } else { s.closeOp.getOrThrow() }
            }
        }
        if (let Some(a) <- pendingUpgrade) {
            /*
             * The decision above and the commit here are separate lock regions,
             * so a concurrent publish may have settled the close in between.
             * Re-check and commit the whole upgrade under the arbiter's lock;
             * only the provider callbacks run after it is released.
             */
            upgradeTerminal(a)
        }
        if (let Some(a) <- pendingParent) { joinParentStop(a, options) }
        /*
         * Joining an in-flight terminal has no admission of its own: the abort
         * only escalates the existing close, which is already registered.
         */
        if (let Some(a) <- created) {
            var failure: ?Completion = None
            if (let Some(current) <- owner) {
                try {
                    register(a, current, options, aborting: aborting)
                    if (!aborting) {
                        if (let Some(due) <- options.deadline) {
                            // The scope already owns retirement. Do not make the Async entry
                            // wait on application clock code or on the mandatory release.
                            current.continueIO({ => installTerminalDeadline(a, due) })
                            return op
                        }
                    }
                } catch (e: Exception) { failure = Some(Completion(0, raised: Some(e))) }
                  catch (e: Error) { failure = Some(Completion(0, raisedError: Some(e))) }
            }
            let waitForRetirement = failure.isSome() && a.scopeRegistration.isNone()
            readyTerminal(a, failure)
            if (waitForRetirement) {
                /*
                 * Without scope ownership, returning an unsettled Async close
                 * would orphan cleanup. Wait here but return the committed result
                 * through the operation, so Direct and Async observe one error.
                 */
                try { op.await() } catch (_: Exception) {} catch (_: Error) {}
            }
        }
        op
    }


    /* Upgrading Close to Abort flips both the intent and drain permission. */
    /*
     * Commit Close -> Abort for an admitted terminal, or drop it if the close
     * already settled. Latch, drain permission, intent and the subscriber
     * snapshot are one commit; delivery happens after the lock, because a
     * provider callback may re-enter this engine.
     */
    private func upgradeTerminal(a: Admission): Unit {
        var stopped: Option<StopDelivery> = None
        var escalated: Option<StopDelivery> = None
        synchronized(gate) {
            /* A published or settled terminal must not be rewritten. */
            if (a.settling || a.published || a.decided.isSome()) { return }
            if (let Some(authority) <- a.authority) {
                if (!authority.offerStop(IOErrorKind.Cancelled)) { return }
            }
            /* Capture the stop before marking the resource aborting: the
             * arbiter ignores further stops once it is aborting. */
            if (a.stops == 0) { a.stops = IOErrorKind.Cancelled.statusCode }
            stopped = Some(a.stopNotifier.commit(a.stops))
            a.resource.aborting = true
            a.termination = Some(TerminationMode.Abort)
            escalated = Some(a.stopNotifier.escalate())
        }
        if (let Some(entries) <- stopped) { a.stopNotifier.deliver(entries) }
        if (let Some(entries) <- escalated) { a.stopNotifier.deliver(entries) }
    }

    /**
     * 停止准入，通知在途请求停止并终结资源，等待引擎收尾。并发调用者等待同一轮关闭。
     *
     * @throws IllegalStateException 回调试图等待自身所在引擎退役。
     */
    public func shutdown(): Unit {
        rejectCallbackWait(this)
        let shouldStart = synchronized(gate) {
            if (stopping) {
                while (!stopped) { gate.wait() }
                false
            } else {
                stopping = true
                for (s in bindings) {
                    s.shutdownNext = None
                    if (let Some(tail) <- shutdownBindingTail) {
                        tail.shutdownNext = Some(s)
                    } else {
                        shutdownBindingHead = Some(s)
                    }
                    shutdownBindingTail = Some(s)
                    for (entry in s.slots) {
                        if (let Some(active) <- entry) {
                            active.shutdownNext = None
                            if (let Some(tail) <- shutdownStopTail) {
                                tail.shutdownNext = Some(active)
                            } else {
                                shutdownStopHead = Some(active)
                            }
                            shutdownStopTail = Some(active)
                        }
                    }
                    /* The control admission is stopped and swept with its binding. */
                    if (let Some(control) <- s.controlSlot) {
                        control.shutdownNext = None
                        if (let Some(tail) <- shutdownStopTail) {
                            tail.shutdownNext = Some(control)
                        } else {
                            shutdownStopHead = Some(control)
                        }
                        shutdownStopTail = Some(control)
                    }
                }
                gate.notifyAll()
                true
            }
        }
        if (!shouldStart) { return }

        while (true) {
            let active = synchronized(gate) {
                let next = shutdownStopHead
                if (let Some(current) <- next) {
                    shutdownStopHead = current.shutdownNext
                    current.shutdownNext = None
                    if (shutdownStopHead.isNone()) { shutdownStopTail = None }
                }
                next
            }
            if (let Some(current) <- active) { requestStop(current, IOErrorKind.Closed.statusCode) } else { break }
        }

        while (true) {
            let resource = synchronized(gate) {
                let next = shutdownBindingHead
                if (let Some(current) <- next) {
                    shutdownBindingHead = current.shutdownNext
                    current.shutdownNext = None
                    if (shutdownBindingHead.isNone()) { shutdownBindingTail = None }
                }
                next
            }
            if (let Some(current) <- resource) {
                terminal(current, IOOptions(), true, internalClose: true)
            } else {
                break
            }
        }

        synchronized(gate) {
            while (pendingBinds > 0 || bindings.size > 0 || terminalWorkers > 0) { gate.wait() }
            stopped = true
            gate.notifyAll()
        }
    }
}

/*
 * Stream views.
 *
 * A stream is not a file with missing methods: it has no shared cursor, no
 * length, no positioned access and no flush. Exposing the file facade here
 * would let a caller reach `seek` on a socket, which is `ESPIPE` at best. Each
 * direction is `None` when the profile does not include it, so a one-way pipe
 * end cannot pretend to offer the other side.
 */
/**
 * 同一流绑定的两种调用方式；双工读写槽独立，缺失方向以 None 表示。关闭任一视图都会终结整个绑定。
 */
public struct StreamViews {
    /**
     * 通过热启动操作访问流绑定。
     *
     * @return 共享底层资源的异步视图。
     */
    public let async: AsyncStream
    /**
     * 在当前任务内等待流操作完成。
     *
     * @return 共享底层资源的直接调用视图。
     */
    public let direct: DirectStream

    init(state: FileState) {
        this.async = AsyncStream(state)
        this.direct = DirectStream(this.async, state)
    }
}

/** 以可重复等待的操作访问提供方支持的流方向，不提供文件定位或长度。终结会停止各方向并等待退役。 */
public class AsyncStream <: AsyncResource {
    private let state: FileState

    /**
     * 为本资源的绝对截止时间选择时钟域。
     *
     * @return 提供方引擎绑定的时钟。
     */
    public prop clock: Clock { get() { state.engine.clockSource() } }
    /**
     * 按绑定声明访问顺序输入。
     *
     * @return 共享流的读端；只写绑定为 None。
     */
    public let reader: Option<AsyncReader>
    /**
     * 按绑定声明访问输出和写半关闭。
     *
     * @return 共享流的写端；只读绑定为 None。
     */
    public let writer: Option<AsyncStreamWriter>

    init(state: FileState) {
        this.state = state
        /*
         * The profile decides which directions exist. A one-way pipe end gets
         * `None` for the side it does not have, so a caller cannot reach a read
         * on a write-only handle at all — not even a call that would fail later.
         */
        let kind = state.kind
        this.reader = match (kind) {
            case StreamRead | StreamDuplex => Some(AsyncStreamReader(state))
            case _ => Option<AsyncReader>.None
        }
        this.writer = match (kind) {
            case StreamWrite | StreamDuplex => Some(AsyncStreamWriterImpl(state))
            case _ => Option<AsyncStreamWriter>.None
        }
    }

    /**
     * 停止接收新请求并等待在途借用退役；取消可禁止排空，但不免除必要释放。同一绑定共用终结通道，已关闭时重复调用成功。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 直到资源终结并完成清理才结算的操作。
     * @throws IOException 等待操作时报告：关闭期间停止或下层释放失败，已完成的释放不会回滚。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func close(options!: IOOptions = IOOptions()): Operation<Unit> {
        state.engine.terminal(state, options, false)
    }

    /**
     * 跳过排空并等待在途借用退役，必要时把正在进行的关闭升级为中止。同一绑定共用终结通道，已关闭时重复调用成功。
     *
     * @return 等待中止清理和借用退役的操作，不能用 requestCancel 放弃释放。
     * @throws IOException 等待操作时报告：终结清理失败。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func abort(): Operation<Unit> { state.engine.terminal(state, IOOptions(), true) }

    /**
     * 立即查询本资源的终结状态，不等待清理。
     *
     * @return 仅进入已关闭状态后为真；正在终结或仅半关闭时仍为假。
     */
    public func isClosed(): Bool { state.engine.isClosed(state) }
}

/** 在当前任务内直接访问提供方支持的流方向，不提供文件定位或长度。终结会停止各方向并等待退役。 */
public class DirectStream <: DirectResource {
    private let stream: AsyncStream

    /**
     * 为本资源的绝对截止时间选择时钟域。
     *
     * @return 提供方引擎绑定的时钟。
     */
    public prop clock: Clock { get() { state.engine.clockSource() } }
    private let state: FileState
    /**
     * 按绑定声明访问顺序输入。
     *
     * @return 共享流的读端；只写绑定为 None。
     */
    public let reader: Option<DirectReader>
    /**
     * 按绑定声明访问输出和写半关闭。
     *
     * @return 共享流的写端；只读绑定为 None。
     */
    public let writer: Option<DirectStreamWriter>

    init(stream: AsyncStream, state: FileState) {
        this.stream = stream
        this.state = state
        this.reader = stream.reader.map { _ => DirectStreamReader(state) }
        this.writer = stream.writer.map { _ => DirectStreamWriterImpl(state) }
    }

    /**
     * 停止接收新请求并等待在途借用退役；取消可禁止排空，但不免除必要释放。同一绑定共用终结通道，已关闭时重复调用成功。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @throws IOException 关闭期间停止或下层释放失败，已完成的释放不会回滚。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func close(options!: IOOptions = IOOptions()): Unit { stream.close(options: options).await() }

    /**
     * 跳过排空并等待在途借用退役，必要时把正在进行的关闭升级为中止。同一绑定共用终结通道，已关闭时重复调用成功。
     *
     * @throws IOException 终结清理失败。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func abort(): Unit { stream.abort().await() }

    /**
     * 立即查询本资源的终结状态，不等待清理。
     *
     * @return 仅进入已关闭状态后为真；正在终结或仅半关闭时仍为假。
     */
    public func isClosed(): Bool { stream.isClosed() }

    /**
     * 检查提供方是否确认端点已实际释放。
     *
     * @return 已收到端点释放证明时为真；不以关闭请求已提交为依据。
     */
    protected func endpointRetirementConfirmed(): Bool { state.engine.streamEndpointRetired(state) }

    /* Package-internal projection used by the TCP option capability. An
     * ordinary binding answers `None`, so nothing widens the public surface. */
    func tcpOptionState(): Option<FileState> {
        if (state.tcpOptionsBound) { Some(state) } else { None<FileState> }
    }
}
