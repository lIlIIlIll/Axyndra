package oros_linux

import oros.time.{Clock, SystemClock}
import oros.bytes.ByteView
import oros.io.*
import std.collection.HashMap
import std.net.TcpSocket
import std.sync.Monitor


foreign {
    func ol_engine_new_with_file_closes(capacity: Int32, protectedCloses: Int32): CPointer<Unit>
    func ol_engine_port(engine: CPointer<Unit>): Int32
    func ol_engine_token(engine: CPointer<Unit>, index: Int32): Int32
    func ol_engine_take(engine: CPointer<Unit>): CPointer<Unit>
    func ol_engine_stop(engine: CPointer<Unit>): CPointer<Unit>
    func ol_engine_note_peer_lost(engine: CPointer<Unit>): Int32
    func ol_file_exit_outcome(control: CPointer<Unit>): Int32
    func ol_file_exit_cause(control: CPointer<Unit>): Int32
    func ol_engine_ack_exit(engine: CPointer<Unit>): Int32
    func ol_engine_exit_stage(engine: CPointer<Unit>): Int32
    func ol_engine_free(engine: CPointer<Unit>): Int32
    func ol_file_open_status(path: CString, initialPosition: Int64, error: CPointer<Int32>): CPointer<Unit>
    func ol_file_dispose(file: CPointer<Unit>): Unit
    func ol_request_new(file: CPointer<Unit>, op: Int32, arg: Int64, size: Int64, key: Int64): CPointer<Unit>
    func ol_request_buffer(request: CPointer<Unit>): CPointer<UInt8>
    func ol_request_install(request: CPointer<Unit>, stop: Int32): Int32
    func ol_request_stop(request: CPointer<Unit>, stop: Int32): Int32
    func ol_request_decide(request: CPointer<Unit>, candidate: Int32): Int32
    func ol_request_submit(engine: CPointer<Unit>, request: CPointer<Unit>): Int32
    func ol_request_key(request: CPointer<Unit>): Int64
    func ol_request_status(request: CPointer<Unit>): Int32
    func ol_request_count(request: CPointer<Unit>): Int64
    func ol_request_value(request: CPointer<Unit>): Int64
    func ol_request_ack(engine: CPointer<Unit>, request: CPointer<Unit>): Unit
    func ol_request_free(request: CPointer<Unit>): Unit
    func ol_engine_metric(engine: CPointer<Unit>, metric: Int32): Int64
    func ol_engine_counter(engine: CPointer<Unit>, which: Int32): Int64
    func ol_pointer_equal(left: CPointer<Unit>, right: CPointer<Unit>): Int32
    func ol_engine_nudge_stop(engine: CPointer<Unit>): Unit
    func ol_request_wake_error(request: CPointer<Unit>): Int32
}

// Must match OL_STATUS_SEEK_RANGE in ol_native.h, not a Linux errno.
private let nativeSeekRangeStatus: Int32 = -5

/**
 * 独立运行 Linux 文件工作线程，为已有文件和可信目录提供受限的 I/O 绑定。
 */
public class LinuxEngine {
    /* Enough slots for the maximum binding count this engine accepts. */
    private static let RegistrySlots: Int64 = 4

    let gate = Monitor()
    private let pending = HashMap<Int64, Pending>()
    private let reservedCloses: Array<?Pending>
    private var pendingCloseCount: Int64 = 0
    private let handle: CPointer<Unit>
    let socket: TcpSocket
    private var end: Option<Future<Unit>> = None
    private var dispatcher: ?Thread = None
    private let host: ProviderEngine
    private let teardown: LinuxTeardown
    private let ownsTeardown: Bool
    private var closing = false
    private var nativeExit: Option<CPointer<Unit>> = None
    private var transportExitCause: Option<Int32> = None
    private var closed = false
    private var stopSettled = false
    private var shutdownException: Option<Exception> = None
    private var shutdownError: Option<Error> = None
    // Retain final counters after the native engine and its mutex are gone.
    private let finalMetrics = Array<Int64>(Int64(LinuxEngineMetric.BlockBytes) + 1, repeat: 0)
    private let finalCounters = Array<Int64>(Int64(LinuxEngineEvent.RejectedTestRecords) + 1, repeat: 0)
    private var disconnected = false
    private let bin: CapabilitySet
    /* Package-private instrument attachment; the shipping package never sets it. */
    let probe: Option<Instrumentation>
    /*
     * Probe-only registry of this engine's committed bindings. Slots are
     * preallocated at construction, so publishing entries never allocates and
     * can therefore never fail after a binding was committed.
     */
    private let openedViews: Array<Option<FileViews>>
    private let openedHandles: Array<Option<CPointer<Unit>>>
    private let openedReserved: Array<Bool>
    private let allocationFailure: Exception

    /*
     * `sharedHost` lets a combined entry point assemble this driver and the
     * stream driver against one host, so both draw on the same ordinary
     * credit, byte budget and binding count (R2). It is not a general
     * dependency-injection seam: only `LinuxCombined` builds one.
     */
    init(limits: EngineLimits, maxPayloadBytes: Int64, nativeBytes: Int64, clock: Clock,
        probe: Option<Instrumentation>, host: ProviderEngine, teardown: Option<LinuxTeardown>) {
        LinuxEngine.checkFileLimits(limits, maxPayloadBytes, nativeBytes)
        this.host = host
        this.ownsTeardown = teardown.isNone()
        this.teardown = if (let Some(shared) <- teardown) { shared } else { LinuxTeardown() }
        this.bin = CapabilitySet(CapabilitySet.FileOperations, maxPayloadBytes, nativeBytes)
        this.probe = probe
        let slots = if (probe.isSome()) { LinuxEngine.RegistrySlots } else { 0 }
        this.openedViews = Array<Option<FileViews>>(slots, repeat: None)
        this.openedHandles = Array<Option<CPointer<Unit>>>(slots, repeat: None)
        this.openedReserved = Array<Bool>(slots, repeat: false)
        this.allocationFailure = IllegalStateException("Native request allocation failed")
        let selected = if (limits.maxBindings >= 3) { limits.maxBindings } else { 0 }
        this.reservedCloses = Array<?Pending>(selected, repeat: None)
        (this.handle, this.socket) = LinuxEngine.startNative(probe, Int32(selected))
        try {
            if (ObserveLinuxExit) { checkFileDispatcherStart() }
            this.end = Some(spawn {
                synchronized(gate) { dispatcher = Some(Thread.currentThread) }
                try { dispatchLoop() }
                finally { synchronized(gate) { dispatcher = None } }
            })
        } catch (failure: Exception) {
            rollbackDispatcherStart()
            throw failure
        } catch (failure: Error) {
            rollbackDispatcherStart()
            throw failure
        }
        if (ownsTeardown) {
            try { this.teardown.start({ => retireStandalone() }) }
            catch (failure: Exception) {
                try { stopDriver() } finally { throw failure }
            } catch (failure: Error) {
                try { stopDriver() } finally { throw failure }
            }
        }
    }

    private func rollbackDispatcherStart(): Unit {
        try { socket.close() }
        finally { LinuxEngine.stopNative(handle) }
        if (ObserveLinuxExit) { noteFileStartupRolledBack() }
    }

    private static func checkFileLimits(limits: EngineLimits, maxPayloadBytes: Int64, nativeBytes: Int64): Unit {
        if (limits.maxBindings > LinuxEngine.RegistrySlots || limits.ordinaryCompletions > 8 || maxPayloadBytes <= 0 ||
            nativeBytes < maxPayloadBytes || nativeBytes - maxPayloadBytes < 1024) {
            throw IllegalArgumentException("Invalid Linux backend limits")
        }
    }

    /**
     * 启动文件引擎和完成通知通道。
     *
     * @param limits 资源预算，最多 4 个绑定、8 个普通完成槽。
     * @param maxPayloadBytes 每次文件数据请求的有效载荷上限，单位为字节，须为正数。
     * @param nativeBytes 单次文件请求的原生字节预算，至少比载荷上限多 1024 字节。
     * @param clock 截止时间使用的时钟，默认 `SystemClock()`。
     * @throws IllegalArgumentException 绑定数、完成数或字节预算超出支持范围。
     * @throws IllegalStateException 原生引擎无法启动。
     */
    public init(limits: EngineLimits, maxPayloadBytes: Int64, nativeBytes: Int64, clock!: Clock = SystemClock()) {
        this(limits, maxPayloadBytes, nativeBytes, clock, Option<Instrumentation>.None,
            ProviderEngine(limits, clock), Option<LinuxTeardown>.None)
    }

    /* Starts the native file engine and authenticates the wake bridge. */
    private static func startNative(probe: Option<Instrumentation>, protectedCloses: Int32): (CPointer<Unit>, TcpSocket) {
        let workers = if (let Some(p) <- probe) { p.workers } else { 1i32 }
        let native = unsafe { ol_engine_new_with_file_closes(workers, protectedCloses) }
        if (unsafe { native.isNull() }) { throw IllegalStateException("Could not start native file engine") }
        let link = try { LinuxEngine.authenticate(native, probe) }
        catch (e: Exception) {
            stopNative(native)
            throw e
        } catch (e: Error) {
            stopNative(native)
            throw e
        }
        return (native, link)
    }

    private static func authenticate(native: CPointer<Unit>, probe: Option<Instrumentation>): TcpSocket {
        connectLinuxWake(unsafe { ol_engine_port(native) },
            { i => UInt8(unsafe { ol_engine_token(native, i) }) }, probe)
    }

    private static func stopNative(native: CPointer<Unit>): Unit {
        let confirmation = unsafe { ol_engine_stop(native) }
        observeNativeExit(native, confirmation)
        if (unsafe { ol_engine_free(native) } != 0) { throw IllegalStateException("Native engine still owns requests") }
    }

    private static func observeNativeExit(engine: CPointer<Unit>, confirmation: CPointer<Unit>): Int32 {
        var outcome = unsafe { ol_file_exit_outcome(confirmation) }
        while (outcome == 0) {
            sleep(Duration.millisecond)
            outcome = unsafe { ol_file_exit_outcome(confirmation) }
        }
        if (outcome != 1) { throw IllegalStateException("Native file join failed errno=${-outcome}") }
        let cause = unsafe { ol_file_exit_cause(confirmation) }
        if (unsafe { ol_engine_ack_exit(engine) } != 0) {
            throw IllegalStateException("Native file exit confirmation was not acknowledged")
        }
        // The confirmation is owned by the native manager after the ack.
        while (unsafe { ol_engine_exit_stage(engine) } != 3) { sleep(Duration.millisecond) }
        cause
    }

    private static func openNative(path: String, initialPosition: Int64): CPointer<Unit> {
        if (path.contains("\u{0}")) { throw IllegalArgumentException("File path must not contain a NUL character") }
        let error = Array<Int32>(1, repeat: 0)
        let native = unsafe {
            let c = LibC.mallocCString(path)
            try {
                let pin = acquireArrayRawData(error)
                try { ol_file_open_status(c, initialPosition, CPointer<Int32>(pin.pointer)) }
                finally { releaseArrayRawData(pin) }
            } finally { LibC.free(c.getChars()) }
        }
        if (unsafe { native.isNull() }) { throw IOException(IOErrorKind.Other, 0, nativeStatus: error[0]) }
        native
    }

    /**
     * 以读写方式打开已有文件，初始位置为零，不创建也不截断。
     *
     * @param path 不含 NUL 的文件路径。
     * @return 共享同一绑定和文件位置的视图，由调用方负责关闭。
     * @throws IllegalArgumentException 路径含 NUL。
     * @throws IOException 打开失败或引擎无法接纳绑定。
     */
    public func openExisting(path: String): FileViews {
        /* Positional argument is the test fixture's import position, not policy. */
        let initial = if (let Some(p) <- probe) { p.initialPosition } else { 0 }
        bindOwnedFile(openNative(path, initial))
    }

    // Ownership transfers on entry, including binding and reservation failures.
    func bindOwnedFile(native: CPointer<Unit>): FileViews {
        var reservation: Int64 = -1
        var committed = false
        try {
            if (probe.isSome()) { reservation = reserveOpened(native) }
            let binding = LinuxBinding(this, native, probe)
            let views = host.bindFile(binding, bin)
            /*
             * Committing the reservation is the last step: after the bind there
             * is no fallible operation left, so a committed binding can never be
             * followed by the rollback that disposes its descriptor.
             */
            committed = true
            if (reservation >= 0) { commitOpened(reservation, views) }
            views
        } catch (e: Exception) {
            if (!committed) {
                if (reservation >= 0) { abandonOpened(reservation) }
                unsafe { ol_file_dispose(native) }
            }
            throw e
        } catch (e: Error) {
            if (!committed) {
                if (reservation >= 0) { abandonOpened(reservation) }
                unsafe { ol_file_dispose(native) }
            }
            throw e
        }
    }

    /**
     * 打开可信配置目录，供后续相对目录描述符读取文件；配置阶段会同步访问文件系统。
     *
     * @param path 非空、无 NUL 的目录路径，最多 4096 字节；相对路径以调用时的工作目录为基准。
     * @return 由调用方关闭的目录根，占用一个绑定。
     * @throws IllegalArgumentException 引擎配置的绑定数少于 3。
     * @throws IOException 路径无效、打开失败或无法接纳目录绑定。
     */
    public func openDirectory(path: String): LinuxDirectory {
        checkRootedCapacity()
        let file = LinuxDirectory.provision(path)
        var closeNode = CPointer<Unit>()
        var bound = false
        try {
            closeNode = prepareRootedClose(file)
            let directory = LinuxDirectory(this, file)
            let facet = RootedFileBinding(this, file, closeNode, RootedFileFacet.Directory(directory))
            let owner = host.bindFileTerminal(facet)
            bound = true
            directory.installTerminal(owner)
            return directory
        } finally {
            if (!bound) { discardRootedBinding(file, closeNode) }
        }
    }

    func openBeneath(opening: RootedOpening, options: IOOptions): (ProviderReadOnlyFile, Int64) {
        let file = unsafe { ol_file_prepare_rooted() }
        if (unsafe { file.isNull() }) { throw allocationFailure }
        var closeNode = CPointer<Unit>()
        var bound = false
        let prepared = try {
            closeNode = prepareRootedClose(file)
            let capabilities = CapabilitySet(CapabilitySet.StreamReadOperations, bin.maxPayloadBytes, bin.maxNativeBytes)
            let facet = RootedFileBinding(this, file, closeNode, RootedFileFacet.Opening(opening))
            let receipt = host.bindOpeningFile(facet, capabilities)
            bound = true
            receipt
        } finally {
            if (!bound) { discardRootedBinding(file, closeNode) }
        }
        return prepared.open(options: options)
    }

    private func checkRootedCapacity(): Unit {
        if (reservedCloses.size == 0) { throw IllegalArgumentException("Rooted files require at least three bindings") }
    }

    private func prepareRootedClose(file: CPointer<Unit>): CPointer<Unit> {
        let closeNode = unsafe { ol_request_new(file, FileCloseOpcode, 0, 0, 0) }
        if (unsafe { closeNode.isNull() }) { throw allocationFailure }
        return closeNode
    }

    private func discardRootedBinding(file: CPointer<Unit>, closeNode: CPointer<Unit>): Unit {
        unsafe {
            ol_request_free(closeNode)
            ol_file_dispose(file)
        }
    }

    func submitReservedClose(job: Pending, admission: Admission): Unit {
        if (unsafe { ol_request_close_key(job.handle, admission.sequence) } != 0) {
            throw IllegalStateException("Invalid protected file-close identity")
        }
        job.assignClose(admission)
        synchronized(gate) {
            var index = 0
            while (reservedCloses[index].isSome()) { index++ }
            reservedCloses[index] = Some(job)
            pendingCloseCount++
        }
        let status = unsafe { ol_request_submit(handle, job.handle) }
        if (status != 0) {
            claim(job.handle, admission.sequence)
            job.publish(Completion(status), probe)
        }
    }

    /* Reserves the registry slot for a binding that is about to be committed. */
    private func reserveOpened(file: CPointer<Unit>): Int64 {
        synchronized(gate) {
            for (index in 0..openedViews.size) {
                if (!openedReserved[index] && openedViews[index].isNone()) {
                    openedReserved[index] = true
                    openedHandles[index] = Some(file)
                    return index
                }
            }
        }
        throw IllegalStateException("Too many bindings for the probe registry")
    }

    /* Publishes the committed binding. Allocates nothing, so it cannot fail. */
    private func commitOpened(index: Int64, views: FileViews): Unit {
        synchronized(gate) {
            if (openedReserved[index]) {
                openedViews[index] = Some(views)
                openedReserved[index] = false
            }
        }
    }

    /* Drops a reservation that was never committed. */
    private func abandonOpened(index: Int64): Unit {
        synchronized(gate) {
            openedHandles[index] = None
            openedReserved[index] = false
        }
    }

    /* The native handle of a committed binding of this engine. */
    func fileFor(views: FileViews): CPointer<Unit> {
        for (index in 0..openedViews.size) {
            if (let Some(live) <- openedViews[index]) {
                if (refEq(live.direct, views.direct)) { return openedHandles[index].getOrThrow() }
            }
        }
        throw IllegalStateException("File binding does not belong to this engine")
    }

    func disposeFile(file: CPointer<Unit>): Unit {
        if (probe.isSome()) {
            synchronized(gate) {
                for (index in 0..openedHandles.size) {
                    if (let Some(opened) <- openedHandles[index]) {
                        if (unsafe { ol_pointer_equal(opened, file) } == 1) {
                            openedViews[index] = None
                            openedHandles[index] = None
                            openedReserved[index] = false
                            break
                        }
                    }
                }
            }
        }
        unsafe { ol_file_dispose(file) }
    }

    func submit(port: ProviderHost, admitted: AdmittedRequest, file: CPointer<Unit>): Unit {
        submitNative(port, admitted.admission, admitted.context, file, Submission.from(admitted.request))
    }

    func submitNative(port: ProviderHost, admission: Admission, context: CallContext, file: CPointer<Unit>,
        submission: Submission, opening!: ?RootedOpening = None): Unit {
        let key = admission.sequence
        let req = unsafe { ol_request_new(file, submission.opcode, submission.argument, submission.size, key) }
        if (unsafe { req.isNull() }) {
            /*
             * The Operation already has completion storage, and the engine
             * already owns this exception. No native state is needed to
             * publish or retire the admission.
             */
            let candidate = Completion(0, raised: Some(allocationFailure))
            let result = if (submission.opcode == FileCloseOpcode) { candidate } else { port.decideBeforeDelegation(admission, candidate) }
            if (submission.opcode == FileCloseOpcode) { disposeFile(file) }
            port.publish(admission, result, true)
            if (probe.isSome()) { eprintln("[host] pre-delegation publish key=${key}") }
            return
        }
        var registration: Option<StopContext> = None
        var stopToken: Option<RegistrationToken> = None
        let job: Pending
        let authority: Option<NativeAuthority>
        var rejected: Int32 = 0
        try {
            authority = if (submission.opcode == FileCloseOpcode) { None } else { Some(NativeAuthority(req, probe)) }
            job = Pending(this, port, Some(admission), req, file, submission)
            if (let Some(bytes) <- submission.source) {
                unsafe {
                    let ptr = ol_request_buffer(req)
                    for (i in 0..bytes.size) { ptr.write(i, bytes[i]) }
                }
                if (probe.isSome()) { println("[adapter] write-copy key=${key} bytes=${bytes.size}") }
            }
            if (submission.opcode != FileCloseOpcode) {
                let stops = context.stop
                registration = Some(stops)
                stopToken = Some(stops.register({ =>
                    if (let Some(p) <- probe) { p.pause(ProbePoint.BeforeStopNotification) }
                    unsafe { ol_engine_nudge_stop(handle) }
                }))
                job.stopContext = registration
                job.stopToken = stopToken
            }
            if (let Some(rooted) <- opening) {
                unsafe { rooted.fillName(ol_request_buffer(req)) }
                rejected = rooted.directory.acquire(req)
            }
            if (rejected == 0) {
                synchronized(gate) { pending.add(key, job) }
                if (let Some(p) <- probe) { p.stage(req) }
            }
        } catch (e: Exception) {
            if (opening.isSome()) { unsafe { ol_request_rooted_detach(req) } }
            if (let Some(stop) <- registration) {
                if (let Some(token) <- stopToken) { stop.unregister(token) }
            }
            failPreparation(port, admission, submission, file, req, Completion(0, raised: Some(e)))
            return
        } catch (e: Error) {
            if (opening.isSome()) { unsafe { ol_request_rooted_detach(req) } }
            if (let Some(stop) <- registration) {
                if (let Some(token) <- stopToken) { stop.unregister(token) }
            }
            failPreparation(port, admission, submission, file, req, Completion(0, raisedError: Some(e)))
            return
        }
        if (rejected != 0) {
            if (let Some(stop) <- registration) {
                if (let Some(token) <- stopToken) { stop.unregister(token) }
            }
            let failure = Completion(rejected)
            // Rooted attach is only attempted while preparing an acquisition.
            let result = if (rejected == IOErrorKind.Closed.statusCode) {
                failure.withFailureReason(IOFailureReason.FileAcquisition)
            } else { failure }
            failPreparation(port, admission, submission, file, req, result)
            return
        }
        if (let Some(prepared) <- authority) { port.delegate(admission, prepared) }
        let status = unsafe { ol_request_submit(handle, req) }
        if (status != 0) {
            synchronized(gate) { pending.remove(key) }
            if (opening.isSome()) { unsafe { ol_request_rooted_detach(req) } }
            let fixed = if (submission.opcode == 11) { status } else { unsafe { ol_request_decide(req, status) } }
            job.publish(Completion(fixed), probe)
            return
        }
        if (submission.opcode <= 4) {
            if (let Some(p) <- probe) {
                if (p.escapeInvoke) { throw IllegalStateException("Injected escape after native handoff") }
            }
        }
    }

    func freeRequest(request: CPointer<Unit>): Unit {
        if (let Some(instrument) <- probe) { instrument.retire(request) }
        unsafe { ol_request_free(request) }
    }

    private func failPreparation(port: ProviderHost, admission: Admission, submission: Submission, file: CPointer<Unit>,
        req: CPointer<Unit>, candidate: Completion): Unit {
        synchronized(gate) { pending.remove(admission.sequence) }
        freeRequest(req)
        if (submission.opcode == 11) { disposeFile(file) }
        let result = if (submission.opcode == 11) { candidate } else { port.decideBeforeDelegation(admission, candidate) }
        port.publish(admission, result, true)
    }

    /*
     * Claims the record's identity before touching any data. The native record
     * pointer is the identity the adapter registered at admission, and the key
     * maps to the request it belongs to: a record whose key is no longer live,
     * whose key was already consumed, or whose pointer is not the one
     * registered for that key is retired without reading its count, its payload
     * or any destination buffer.
     */
    private func claim(req: CPointer<Unit>, key: Int64): Option<Pending> {
        synchronized(gate) {
            if (let Some(job) <- pending.get(key)) {
                if (unsafe { ol_pointer_equal(req, job.handle) } == 1) {
                    pending.remove(key)
                    return Some(job)
                }
            }
            if (pendingCloseCount > 0) {
                for (i in 0..reservedCloses.size) {
                    if (let Some(job) <- reservedCloses[i] && job.admission.sequence == key &&
                        unsafe { ol_pointer_equal(req, job.handle) } == 1) {
                        reservedCloses[i] = None
                        pendingCloseCount--
                        return Some(job)
                    }
                }
            }
            None
        }
    }

    private func drain(): Unit {
        if (let Some(p) <- probe) {
            if (metric(LinuxEngineMetric.PendingDone) > 0) { p.pause(ProbePoint.BeforeTake) }
        }
        while (true) {
            let req = unsafe { ol_engine_take(handle) }
            if (unsafe { req.isNull() }) { return }
            if (let Some(p) <- probe) { p.pause(ProbePoint.BeforeDrain) }
            let key = unsafe { ol_request_key(req) }
            let claimed = claim(req, key)
            if (claimed.isNone()) {
                /*
                 * Identity mismatch: nothing in this adapter owns that record, so
                 * no count is read, no destination is written and no live buffer
                 * is released. The record is still acknowledged, which retires its
                 * own native lifetime without touching any other request.
                 */
                println("[host] rejected-record key=${key} reason=identity-mismatch")
                /*
                 * Acknowledge only. A record whose completion path already owns
                 * its lifetime is destroyed by this ack, so freeing it here as
                 * well would be a second owner and a use after free.
                 */
                unsafe { ol_request_ack(handle, req) }
                if (let Some(p) <- probe) { p.pause(ProbePoint.AfterAck) }
                continue
            }
            returnRecord(claimed.getOrThrow(), req)
        }
    }

    /* Consumes one claimed record: bounds check, single prefix copy, publish. */
    private func returnRecord(job: Pending, req: CPointer<Unit>): Unit {
        let key = job.admission.sequence
        let count = unsafe { ol_request_count(req) }
        if (count < 0 || count > job.submission.size) { throw IllegalStateException("Invalid native completion count") }
        if (let Some(dst) <- job.submission.destination) {
            unsafe {
                let ptr = ol_request_buffer(req)
                for (i in 0..count) { dst[i] = ptr.read(i) }
            }
            if (let Some(p) <- probe && count > 0) {
                p.recordFileTrace("[adapter] read-copy key=${key} bytes=${count}")
            }
        }
        let status = unsafe { ol_request_status(req) }
        let result = if (status == nativeSeekRangeStatus) {
            Completion.seekOutOfRange()
        } else {
            /*
             * The file lane keeps its established representation: the wake
             * diagnostic stays in `wakeError`, and the completed observation
             * shape does not change (§6 "file observations unchanged").
             * §5.1's first-cause-plus-`causes` model applies to stream
             * requests, where the stream adapter records it per generation.
             */
            Completion(status, transferred: count,
                value: if (job.submission.opcode <= 4) { count } else { unsafe { ol_request_value(req) } },
                wakeError: unsafe { ol_request_wake_error(req) })
        }
        unsafe { ol_request_ack(handle, req) }
        if (let Some(p) <- probe) { p.pause(ProbePoint.AfterAck) }
        job.publish(if (job.submission.opcode == OpenBeneathOpcode && isFileAcquisitionFailure(status)) {
            result.withFailureReason(IOFailureReason.FileAcquisition)
        } else { result }, probe)
    }

    private func isFileAcquisitionFailure(status: Int32): Bool {
        status > 0 || status == IOErrorKind.InvalidData.statusCode || status == IOErrorKind.LimitExceeded.statusCode
    }

    // User wake cleanup runs inline on this dispatcher. A blocking call on
    // it cannot wait for a record that only this same dispatcher can return.
    func requireOutsideFileDispatcher(): Unit {
        if (let Some(owner) <- synchronized(gate) { dispatcher }) {
            if (owner.id == Thread.currentThread.id) { throw IllegalStateException("Cannot join the file dispatcher") }
        }
    }

    private func dispatchLoop(): Unit {
        let wake = Array<Byte>(1, repeat: 0)
        while (true) {
            drain()
            if (let Some(p) <- probe) { p.pause(ProbePoint.AfterEmptyDrain) }
            let confirmation = synchronized(gate) {
                // Synthetic records do not enter pending; native stop fences their submission.
                if (nativeExit.isSome() && pending.size == 0 && pendingCloseCount == 0 &&
                    unsafe { ol_engine_metric(handle, LinuxEngineMetric.PendingDone) } == 0) { nativeExit }
                else { Option<CPointer<Unit>>.None }
            }
            if (let Some(control) <- confirmation) {
                let cause = LinuxEngine.observeNativeExit(handle, control)
                synchronized(gate) { transportExitCause = Some(cause) }
                return
            }
            if (!disconnected) {
                try { disconnected = socket.read(wake) == 0 }
                catch (_: Exception) { disconnected = true }
                if (disconnected && unsafe { ol_engine_note_peer_lost(handle) } != 0) {
                    host.stopAdmission()
                    if (let Some(p) <- probe) { p.markAdmissionStopped() }
                    teardown.request()
                }
            } else {
                sleep(Duration.millisecond * 5)
            }
        }
    }

    /* Only the qualification overlay calls this. The action must not suspend. */
    func withLiveFileProbe<T>(action: (CPointer<Unit>) -> T): Option<T> {
        synchronized(gate) {
            if (probe.isNone() || nativeExit.isSome()) { return None }
            Some(action(handle))
        }
    }

    /**
     * 读取单项文件引擎指标，关闭后读取终态快照。
     *
     * @param which `LinuxEngineMetric` 中的指标编号。
     * @return 相应计数、字节数或状态值；编号无效时为 `-22`。
     */
    public func metric(which: Int32): Int64 {
        synchronized(gate) {
            if (closed) { return finalValue(finalMetrics, which) }
            unsafe { ol_engine_metric(handle, which) }
        }
    }

    /**
     * 读取累计事件次数，关闭后仍可查询最后的记录。
     *
     * @param which `LinuxEngineEvent` 中的事件编号。
     * @return 事件发生次数，编号无效时为 `-22`。
     */
    public func counter(which: Int32): Int64 {
        synchronized(gate) {
            if (closed) { return finalValue(finalCounters, which) }
            unsafe { ol_engine_counter(handle, which) }
        }
    }

    private func finalValue(values: Array<Int64>, which: Int32): Int64 {
        let index = Int64(which)
        if (index <= 0 || index >= values.size) { return -22 } // EINVAL, same as the native ABI.
        values[index]
    }

    /**
     * 停止接纳并等待绑定及文件工作线程退役。并发关闭共享一次退出结果。
     *
     * @throws IllegalStateException 在文件完成分发线程上等待自身退出，或原生线程未能确认退出。
     */
    public func shutdown(): Unit {
        requireOutsideFileDispatcher()
        host.stopAdmission()
        if (!teardown.request()) {
            synchronized(gate) {
                if (!stopSettled) {
                    if (let Some(instrument) <- probe) { instrument.markFileShutdownFollower() }
                }
            }
        }
        teardown.awaitExit()
    }

    private func retireStandalone(): Unit {
        host.shutdown()
        stopDriver()
    }

    func nativeFreed(): Bool { synchronized(gate) { closed } }

    func nativeExitCause(): Option<Int32> { synchronized(gate) { transportExitCause } }

    /* Mixed assembly owns the host; it retires bindings before stopping the driver. */
    func stopDriver(): Unit {
        synchronized(gate) {
            if (closing) {
                while (!stopSettled) { gate.wait() }
                if (let Some(failure) <- shutdownException) { throw failure }
                if (let Some(failure) <- shutdownError) { throw failure }
                return
            }
            closing = true
        }
        try {
            stopNativeDriver()
        } catch (failure: Exception) {
            synchronized(gate) { shutdownException = Some(failure) }
            throw failure
        } catch (failure: Error) {
            synchronized(gate) { shutdownError = Some(failure) }
            throw failure
        } finally {
            synchronized(gate) { stopSettled = true; gate.notifyAll() }
        }
    }

    private func stopNativeDriver(): Unit {
        try { checkShutdownProbe(ProbePoint.BeforeNativeStop) }
        catch (failure: Exception) {
            try { retireNativeDriver() } finally { throw failure }
        } catch (failure: Error) {
            try { retireNativeDriver() } finally { throw failure }
        }
        retireNativeDriver()
    }

    private func checkShutdownProbe(point: Int32): Unit {
        if (let Some(p) <- probe) {
            p.pause(point)
            if (let Some(failure) <- p.takeFileShutdownFailure(point)) { throw failure }
        }
    }

    private func retireNativeDriver(): Unit {
        synchronized(gate) {
            // Fence both submission paths; authenticated wakes remain live until quiescence.
            nativeExit = Some(unsafe { ol_engine_stop(handle) })
        }
        if (let Some(p) <- probe) { p.markFileNativeStopRequested() }
        end.getOrThrow().get()
        socket.close()
        try { checkShutdownProbe(ProbePoint.BeforeNativeFree) }
        catch (failure: Exception) {
            try { releaseNativeDriver() } finally { throw failure }
        } catch (failure: Error) {
            try { releaseNativeDriver() } finally { throw failure }
        }
        releaseNativeDriver()
    }

    private func releaseNativeDriver(): Unit {
        synchronized(gate) {
            // No wait or join holds this gate; it only fences readers from free.
            for (which in 1..finalMetrics.size) {
                finalMetrics[which] = unsafe { ol_engine_metric(handle, Int32(which)) }
            }
            for (which in 1..finalCounters.size) {
                finalCounters[which] = unsafe { ol_engine_counter(handle, Int32(which)) }
            }
            if (unsafe { ol_engine_free(handle) } != 0) { throw IllegalStateException("Native engine still owns requests") }
            closed = true
        }
        if (let Some(p) <- probe) { p.markFileNativeFreed() }
    }
}

class LinuxBinding <: ProviderBinding {
    private let native: LinuxEngine
    private let file: CPointer<Unit>
    private let probe: Option<Instrumentation>
    private var attached = false

    init(native: LinuxEngine, file: CPointer<Unit>, probe: Option<Instrumentation>) {
        this.native = native
        this.file = file
        this.probe = probe
    }

    public func attach(host: ProviderHost): AttachedProvider {
        if (attached) { throw IllegalStateException("File binding already used") }
        attached = true
        let adapter = LinuxFile(native, file, host)
        if (let Some(p) <- probe) { p.pause(ProbePoint.BeforeBindCommit) }
        adapter
    }
}

class LinuxFile <: AttachedProvider {
    private let native: LinuxEngine
    private let file: CPointer<Unit>
    private let host: ProviderHost

    init(native: LinuxEngine, file: CPointer<Unit>, host: ProviderHost) {
        this.native = native
        this.file = file
        this.host = host
    }

    private let gate = Monitor()
    private var invoking = 0
    private var detached = false

    public func invoke(admitted: AdmittedRequest): Unit {
        synchronized(gate) {
            if (detached) { throw IllegalStateException("File binding retired") }
            invoking++
        }
        try { native.submit(host, admitted, file) }
        finally { synchronized(gate) { invoking--; gate.notifyAll() } }
    }

    public func shutdown(): Unit {
        synchronized(gate) {
            while (invoking > 0) { gate.wait() }
            detached = true
        }
    }
}

/**
 * 选择 `LinuxEngine.metric` 的查询项。字节统计从提交持续到确认回收，不含固定设施、线程栈或文件对象。
 */
public class LinuxEngineMetric {
    /**
     * 查询累计提交的请求数。
     *
     * @return 传给 `metric` 的指标编号 `1`。
     */
    public static let Submitted: Int32 = 1
    /**
     * 查询累计完成的请求数。
     *
     * @return 传给 `metric` 的指标编号 `2`。
     */
    public static let Completed: Int32 = 2
    /**
     * 查询累计已确认回收的请求数。
     *
     * @return 传给 `metric` 的指标编号 `3`。
     */
    public static let Acknowledged: Int32 = 3
    /**
     * 查询完成通知的唤醒次数。
     *
     * @return 传给 `metric` 的指标编号 `4`。
     */
    public static let Wakes: Int32 = 4
    /**
     * 查询排空完成队列时未取到记录的次数。
     *
     * @return 传给 `metric` 的指标编号 `5`。
     */
    public static let EmptyDrains: Int32 = 5
    /**
     * 查询完成通知失败次数。
     *
     * @return 传给 `metric` 的指标编号 `6`。
     */
    public static let NotifyErrors: Int32 = 6
    /**
     * 查询完成队列中待取的记录数。
     *
     * @return 传给 `metric` 的指标编号 `7`。
     */
    public static let PendingDone: Int32 = 7
    /**
     * 查询尚未确认回收的普通请求数。
     *
     * @return 传给 `metric` 的指标编号 `8`。
     */
    public static let Outstanding: Int32 = 8
    /**
     * 查询尚未确认回收的控制请求数。
     *
     * @return 传给 `metric` 的指标编号 `9`。
     */
    public static let OutstandingControl: Int32 = 9
    /**
     * 查询引擎记录的致命故障状态。
     *
     * @return 传给 `metric` 的指标编号 `10`。
     */
    public static let Fatal: Int32 = 10
    /**
     * 查询原生工作线程是否已汇合。
     *
     * @return 传给 `metric` 的指标编号 `11`。
     */
    public static let Joined: Int32 = 11
    /**
     * 查询引擎是否正在停止。
     *
     * @return 传给 `metric` 的指标编号 `12`。
     */
    public static let Stopping: Int32 = 12
    /**
     * 查询当前请求缓冲区占用的字节数。
     *
     * @return 传给 `metric` 的指标编号 `13`。
     */
    public static let BufferBytes: Int32 = 13
    /**
     * 查询请求缓冲区占用字节数的峰值。
     *
     * @return 传给 `metric` 的指标编号 `14`。
     */
    public static let BufferBytesPeak: Int32 = 14
    /**
     * 查询当前原生请求块占用的字节数。
     *
     * @return 传给 `metric` 的指标编号 `15`。
     */
    public static let RequestBytes: Int32 = 15
    /**
     * 查询原生请求块占用字节数的峰值。
     *
     * @return 传给 `metric` 的指标编号 `16`。
     */
    public static let RequestBytesPeak: Int32 = 16
    /**
     * 查询当前存活的数据请求数。
     *
     * @return 传给 `metric` 的指标编号 `17`。
     */
    public static let DataLive: Int32 = 17
    /**
     * 查询同时存活的数据请求数峰值。
     *
     * @return 传给 `metric` 的指标编号 `18`。
     */
    public static let DataPeak: Int32 = 18
    /**
     * 查询当前存活的控制请求数。
     *
     * @return 传给 `metric` 的指标编号 `19`。
     */
    public static let ControlLive: Int32 = 19
    /**
     * 查询当前缓冲区与请求块合计占用的字节数。
     *
     * @return 传给 `metric` 的指标编号 `20`。
     */
    public static let RetainedBytes: Int32 = 20
    /**
     * 查询缓冲区与请求块合计占用字节数的峰值。
     *
     * @return 传给 `metric` 的指标编号 `21`。
     */
    public static let RetainedBytesPeak: Int32 = 21
    /**
     * 查询文件工作线程容量。
     *
     * @return 传给 `metric` 的指标编号 `22`。
     */
    public static let Capacity: Int32 = 22
    /**
     * 查询允许同时在途的普通请求数上限。
     *
     * @return 传给 `metric` 的指标编号 `23`。
     */
    public static let Quota: Int32 = 23
    /**
     * 查询单个原生请求块的字节数。
     *
     * @return 传给 `metric` 的指标编号 `24`。
     */
    public static let BlockBytes: Int32 = 24
}

/**
 * 选择 `LinuxEngine.counter` 要查询的累计事件，常量本身不代表发生次数。
 */
public class LinuxEngineEvent {
    /**
     * 统计请求执行系统调用的次数。
     *
     * @return 传给 `counter` 的事件编号 `1`。
     */
    public static let Syscalls: Int32 = 1
    /**
     * 统计工作线程认领前已停止的请求数。
     *
     * @return 传给 `counter` 的事件编号 `2`。
     */
    public static let StopBeforeClaim: Int32 = 2
    /**
     * 统计延迟发送唤醒通知的次数。
     *
     * @return 传给 `counter` 的事件编号 `3`。
     */
    public static let WakeDeferred: Int32 = 3
    /**
     * 统计测试同步点被命中的次数。
     *
     * @return 传给 `counter` 的事件编号 `4`。
     */
    public static let GateHits: Int32 = 4
    /**
     * 统计提交的数据读写请求数。
     *
     * @return 传给 `counter` 的事件编号 `5`。
     */
    public static let SubmittedData: Int32 = 5
    /**
     * 统计提交的定位请求数。
     *
     * @return 传给 `counter` 的事件编号 `6`。
     */
    public static let SubmittedSeek: Int32 = 6
    /**
     * 统计提交的位置查询请求数。
     *
     * @return 传给 `counter` 的事件编号 `7`。
     */
    public static let SubmittedPosition: Int32 = 7
    /**
     * 统计提交的刷新请求数。
     *
     * @return 传给 `counter` 的事件编号 `8`。
     */
    public static let SubmittedFlush: Int32 = 8
    /**
     * 统计提交的关闭请求数。
     *
     * @return 传给 `counter` 的事件编号 `9`。
     */
    public static let SubmittedClose: Int32 = 9
    /**
     * 统计遭拒绝的测试完成记录数。
     *
     * @return 传给 `counter` 的事件编号 `10`。
     */
    public static let RejectedTestRecords: Int32 = 10
}
