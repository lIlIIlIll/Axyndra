package oros_linux

import oros.bytes.ByteView
import oros.concurrent.{ScopeTask, TaskScope, spawnScoped}
import oros.io.{CapabilitySet, EngineLimits, IOException, IOErrorKind, IOOptions, ProviderEngine, StreamViews}
@When[orosProcess == "enabled"]
import oros.process.{PreparedProcessCapture, ProcessCapture, ProcessCaptureBuffers, ProcessCaptureLimits,
    ProcessCaptureResult, ProcessChild, ProcessCommand, ProcessEngine, ProcessExit, ProcessLaunchError,
    ProcessPipeline, ProcessReleaseFailure, ProcessStageOutcome, ToolEnd, ToolLimits, ToolProgram, ToolResult, ToolRunner}
@When[orosProcess == "enabled"]
import oros.env.Environment
import oros.time.{Clock, SystemClock}
import std.collection.HashMap
import std.net.TcpSocket
import std.sync.Monitor

/* Dispatcher-owned counts and caller-owned pipe transfer meet under gate. */
@When[orosProcess == "enabled"]
class LinuxProcessJob {
    let key: Int64
    let native: CPointer<Unit>
    let children: Array<LinuxProcessChild>
    let slot: Int64
    let launch = ProcessObservation<(Int64, Int32)>()
    let ends = Array<Option<StreamViews>>(3, repeat: None)
    let releases = Array<StreamRelease>(3, { _ => StreamRelease() })
    let releaseErrors = Array<Option<ProcessReleaseFailure>>(3, repeat: None)
    var pumps: Option<PreparedProcessCapture> = None
    var ownerClosed = false
    var actual: Int64 = -1
    var waited: Int64 = 0
    var transferDone = false
    var charge: Int64
    var pipeline: Option<LinuxProcessPipeline> = None
    var capture: Option<ScopeTask<Unit>> = None
    var captureFinished = false
    var tool: ?ToolControl = None

    init(key: Int64, native: CPointer<Unit>, children: Array<LinuxProcessChild>, slot: Int64, charge: Int64) {
        this.key = key
        this.native = native
        this.children = children
        this.slot = slot
        this.charge = charge
    }

    func joinCapture(): Unit {
        if (let Some(task) <- capture) {
            task.await()
            if (ObserveProcess) { noteProcessCaptureTaskExited() }
        }
    }

    func retiredEnds(): Bool {
        for (i in 0..3) {
            if (let Some(end) <- ends[i]) {
                if (!releases[i].confirmed() || !end.direct.isClosed()) { return false }
            }
        }
        true
    }

    /* Called after synchronous terminal operations or joined capture pumps.
     * Close failure is reportable; it is never evidence that an adapter let go. */
    func awaitEndReleases(): Unit {
        for (i in 0..ends.size) {
            if (ends[i].isSome()) { releases[i].awaitRelease() }
        }
    }
}

@When[orosProcess == "enabled"]
class LinuxProcessPipeline <: ProcessPipeline {
    private let input: StreamViews
    private let output: StreamViews
    private let errors: StreamViews
    private let children: Array<LinuxProcessChild>

    init(ends: Array<Option<StreamViews>>, children: Array<LinuxProcessChild>) {
        input = ends[0].getOrThrow()
        output = ends[1].getOrThrow()
        errors = ends[2].getOrThrow()
        this.children = children
    }

    public prop stdin: StreamViews { get() { input } }
    public prop stdout: StreamViews { get() { output } }
    public prop stderr: StreamViews { get() { errors } }
    public prop childCount: Int64 { get() { children.size } }
    public func child(index: Int64): ProcessChild { children[index] }
    func end(channel: Int64): StreamViews {
        if (channel == 0) { stdin } else if (channel == 1) { stdout } else { stderr }
    }

    public func closeStreams(): Unit {
        if (TaskScope.current().isNone()) { throw IllegalArgumentException("Closing process streams needs a task scope") }
        var failure: Option<Exception> = None
        var fatal: Option<Error> = None
        for (channel in 0..3) {
            try { end(channel).direct.abort() }
            catch (error: Exception) { if (failure.isNone() && fatal.isNone()) { failure = Some(error) } }
            catch (error: Error) { if (failure.isNone() && fatal.isNone()) { fatal = Some(error) } }
        }
        if (let Some(error) <- failure) { throw error }
        if (let Some(error) <- fatal) { throw error }
    }
}

@When[orosProcess == "enabled"]
class LinuxProcessCapture <: ProcessCapture {
    let result = ProcessObservation<ProcessCaptureResult>()
    private let clock: Clock

    init(clock: Clock) { this.clock = clock }

    public func waitResult(): ProcessCaptureResult { result.awaitOwner() }
    public func waitResult(options!: IOOptions): ProcessCaptureResult {
        result.awaitObserver(options, clock, { observed => observed })
    }
}

/* Construction starts streams before their owner can accept fault callbacks. */
@When[orosProcess == "enabled"]
class ProcessStreamFault {
    private let gate = Monitor()
    private var code: Option<Int32> = None
    private var owner: Option<(Int32) -> Unit> = None

    func report(error: Int32): Unit {
        let notify = synchronized(gate) {
            if (let Some(previous) <- code) {
                if (previous != 0 || error == 0) { return }
            }
            code = Some(error)
            owner
        }
        if (let Some(callback) <- notify) { callback(error) }
    }

    func install(callback: (Int32) -> Unit): Unit {
        let pending = synchronized(gate) { owner = Some(callback); code }
        if (let Some(error) <- pending) { callback(error) }
    }
}

/* A broken notification socket may be observed before its errno is latched.
 * Keep the first lane, and enrich only its own missing native fact. */
@When[orosProcess == "enabled"]
private enum ProcessShutdownCause {
    | StreamWake(Int32)
    | ProcessWake(Int32)
    | Wait(ProcessWaitCause)

    func withDetail(next: ProcessShutdownCause): ProcessShutdownCause {
        match ((this, next)) {
            case (StreamWake(0), StreamWake(_)) => next
            case (ProcessWake(0), ProcessWake(_)) => next
            case _ => this
        }
    }

    func error(): Exception {
        match (this) {
            case StreamWake(code) => IOException(IOErrorKind.Faulted, 0, nativeStatus: code)
            case ProcessWake(code) => IOException(IOErrorKind.Faulted, 0, nativeStatus: code)
            case Wait(cause) => cause.error()
        }
    }
}

/**
 * 在 Linux 上启动进程管道、捕获输出或同步执行工具。须显式选配 `orosProcess=enabled` 并链接对应原生实现，导入包不会启动进程。
 */
@When[orosProcess == "enabled"]
public class LinuxProcessEngine <: ProcessEngine & ToolRunner {
    private static let PipeMaxPayload: Int64 = 4096
    private static let PipeReservation: Int64 = 8192
    private let chunkBytes: Int64
    private static let MaxChildren: Int32 = 32
    private let gate = Monitor()
    private let sessions: Array<Option<LinuxProcessJob>>
    private let jobs = HashMap<Int64, LinuxProcessJob>()
    private let dispatchRecord = Array<Int64>(4, repeat: 0)
    private let dispatchHint = Array<Byte>(1, repeat: 0)
    private let clock: Clock
    private let streams: LinuxStreamEngine
    private let pipeHost: ProviderEngine
    private let native: CPointer<Unit>
    private let bridge: TcpSocket
    private var completedSessions = false
    private var shutdownTask: Option<ScopeTask<Unit>> = None
    private let maxLaunchBytes: Int64
    private let maxChildren: Int64
    private let maxInputBytes: Int64
    private let maxCaptureBytes: Int64
    private var dispatch: Option<Future<Unit>> = None
    private var preparing: Int64 = 0
    private var nextKey: Int64 = 0
    private var captureBytes: Int64 = 0
    private var stopping = false
    private var ending = false
    private var shutdownFailure: Option<ProcessShutdownCause> = None

    /**
     * 启动进程管理器并为每个会话预留三条管道绑定。
     *
     * @param maxChildren 可管理的子进程上限，1 至 32，默认 8。
     * @param maxLaunchBytes 启动计划字节上限，含路径、参数、环境和原生结构，须为正数，默认 262144。
     * @param maxCaptureBytes 并发捕获共享的字节预算，至少为两个工作块，默认 1048576。
     * @param maxInputBytes 每次捕获的非负输入字节上限，默认 1048576。
     * @param maxSessions 会话槽数，1 至 32，默认 `None` 表示与子进程上限相同。
     * @param chunkBytes 捕获工作块字节数，1 至 4096，默认 4096。
     * @param clock 管道和工具期限使用的时钟，默认为 `SystemClock()`。
     * @throws IllegalArgumentException 限额超出范围或管道预留不足。
     * @throws IllegalStateException 原生驱动无法启动。
     */
    public init(maxChildren!: Int32 = 8, maxLaunchBytes!: Int64 = 262144, maxCaptureBytes!: Int64 = 1048576,
        maxInputBytes!: Int64 = 1048576, maxSessions!: Option<Int32> = None, chunkBytes!: Int64 = 4096,
        clock!: Clock = SystemClock()) {
        let sessionLimit = maxSessions.getOrDefault({ => maxChildren })
        if (maxChildren <= 0 || maxChildren > MaxChildren || sessionLimit <= 0 || sessionLimit > MaxChildren ||
            maxLaunchBytes <= 0 || maxInputBytes < 0 || chunkBytes <= 0 || chunkBytes > PipeMaxPayload ||
            maxCaptureBytes < 2 * chunkBytes) {
            throw IllegalArgumentException("Invalid Linux process engine limits")
        }
        this.clock = clock
        this.chunkBytes = chunkBytes
        this.maxLaunchBytes = maxLaunchBytes
        this.maxCaptureBytes = maxCaptureBytes
        this.maxChildren = Int64(maxChildren)
        this.maxInputBytes = maxInputBytes
        this.sessions = Array<Option<LinuxProcessJob>>(Int64(sessionLimit), repeat: None)
        let bindings = Int64(sessionLimit) * 3
        let required = EngineLimits(bindings * PipeReservation, bindings, bindings)
        let limits = if (ObserveProcess) { processIOCapacity(required) } else { required }
        if (limits.ordinaryNativeBytes < bindings * PipeReservation || limits.ordinaryCompletions < bindings ||
            limits.maxBindings < bindings || unsafe { ol_stream_request_overhead() } > PipeReservation - PipeMaxPayload) {
            throw IllegalArgumentException("Process pipes require one complete ordinary reservation per direction")
        }
        this.pipeHost = ProviderEngine(limits, clock)
        let streamFault = ProcessStreamFault()
        this.streams = LinuxStreamEngine(pipeHost, clock, limits, None, None,
            externalFault: Some({ code => streamFault.report(code) }))
        (this.native, this.bridge) = startDriver(streams, maxChildren, maxLaunchBytes)
        try {
            dispatch = Some(spawn { dispatchLoop() })
            shutdownTask = Some(spawnScoped { supervise() })
            streamFault.install({ code => fence(Some(ProcessShutdownCause.StreamWake(code))) })
        } catch (failure: Exception) {
            rollbackDriver()
            throw failure
        } catch (failure: Error) {
            rollbackDriver()
            throw failure
        }
    }

    private func rollbackDriver(): Unit {
        /* The constructor has not admitted any caller. */
        try {
            fence(None)
            if (let Some(task) <- shutdownTask) { task.await() }
            else { stopDrivers() }
        } catch (_: Exception) { () }
        catch (_: Error) { () }
    }

    private static func startDriver(streams: LinuxStreamEngine, maxChildren: Int32,
        maxLaunchBytes: Int64): (CPointer<Unit>, TcpSocket) {
        var engine: Option<CPointer<Unit>> = None
        var ready = false
        try {
            let native = newProcessDriver(maxChildren, maxLaunchBytes)
            engine = Some(native)
            let bridge = connectLinuxWake(unsafe { ol_proc_port(native) },
                { i => UInt8(unsafe { ol_proc_token(native, i) }) }, None)
            ready = true
            (native, bridge)
        } finally {
            if (!ready) {
                try {
                    if (let Some(native) <- engine) {
                        unsafe { ol_proc_end_dispatch(native) }
                        joinProcessDriver(native)
                    }
                } finally {
                    streams.stopDriver()
                }
            }
        }
    }

    /**
     * 按顺序连接并启动命令，等待管道就绪，不等待子进程结束。
     *
     * @param stages 按管道顺序给出的非空命令数组，每条命令显式指定程序、参数和环境。
     * @return 调用方负责处理标准输入、输出和错误流并观察子进程状态的管道。
     * @throws IllegalArgumentException 管道为空。
     * @throws ProcessLaunchError 启动失败，包含已启动的阶段数和原生状态。
     * @throws IOException 超过配置限额、资源暂时用尽、引擎停止或管道创建失败。
     */
    public func startPipeline(stages: Array<ProcessCommand>): ProcessPipeline {
        let vectors = validateStages(stages)
        spawnScoped {
            let (job, _) = admit(stages.size, vectors, 0, { => None })
            var committed = false
            try {
                let pipeline = openPipeline(job)
                commitSession(job, pipeline, None)
                committed = true
                pipeline
            } finally {
                finishSetup(job, committed)
            }
        }.await()
    }

    /**
     * 启动管道并在后台写入输入、排空标准输出和错误流。捕获预算计入输入、两个保留上限及两个工作块。
     *
     * @param stages 按管道顺序给出的非空命令数组，每条命令显式指定程序、参数和环境。
     * @param input 启动时复制的标准输入字节，允许为空。
     * @param limits 标准输出和错误流各自保留的字节上限，超出部分仍排空。
     * @return 可通过 `waitResult` 等待流和各阶段结果的捕获句柄。
     * @throws IllegalArgumentException 管道为空。
     * @throws ProcessLaunchError 启动失败，包含已启动的阶段数和原生状态。
     * @throws IOException 超过配置限额、资源暂时用尽、引擎停止或管道创建失败。
     */
    public func capturePipeline(stages: Array<ProcessCommand>, input: ByteView,
        limits: ProcessCaptureLimits): ProcessCapture {
        let handle = LinuxProcessCapture(clock)
        spawnScoped { startCapture(stages, input, limits, handle, None) }.await()
        handle
    }

    /**
     * 直接运行单个工具，不使用 shell 或环境中隐含的搜索路径。同步等到流退役和原始子进程回收，清理可能晚于截止时间。
     *
     * @param program 绝对路径命令，或裸程序名和用于解析相对搜索项的绝对基目录。
     * @param environment 子进程环境；搜索模式只读取这里的 `PATH`。
     * @param input 送至标准输入的字节，可为空。
     * @param limits 输出保留和停止策略。
     * @param options 必须提供与引擎同域的截止时间，可附取消信号。
     * @return 停止原因、捕获结果及可能的 I/O 故障；非零退出码由结果报告。
     * @throws IllegalArgumentException 无截止时间、期限时钟域不匹配或程序参数无效。
     * @throws IllegalStateException 未在受管任务作用域内调用。
     * @throws ProcessLaunchError 找不到程序或启动失败。
     * @throws IOException 启动前已停止、引擎关闭或预算不足。
     * @throws ProcessWaitError 丢失等待权等故障导致无法确认原始子进程的等待状态。
     */
    public func runTool(program: ToolProgram, environment: Environment, input: ByteView, limits: ToolLimits,
        options!: IOOptions): ToolResult {
        let commands = ToolCommands(program, environment)
        if (options.deadline.isNone()) { throw IllegalArgumentException("Tool execution requires a deadline") }
        if (TaskScope.current().isNone()) { throw IllegalStateException("Tool execution requires a managed scope") }
        options.checkActive(clock)
        commands.launch(maxLaunchBytes, clock, options, { command, control =>
            let handle = LinuxProcessCapture(clock)
            options.withStopNotifications(clock, control.notifyStop, { =>
                options.checkActive(clock)
                let job = startCapture([command], input, limits.retain, handle, Some((control, limits)))
                try {
                    control.supervise(job, handle)
                } finally {
                    try { control.rollback(job, true) }
                    finally {
                        job.joinCapture()
                        finishSetup(job, true)
                    }
                }
            })
        })
    }

    private func startCapture(stages: Array<ProcessCommand>, input: ByteView, limits: ProcessCaptureLimits,
        handle: LinuxProcessCapture, tool: ?(ToolControl, ToolLimits)): LinuxProcessJob {
        let vectors = validateStages(stages)
        var remaining = maxCaptureBytes - 2 * chunkBytes
        if (input.size > maxInputBytes || input.size > remaining) { throw IOException(IOErrorKind.LimitExceeded, 0) }
        remaining -= input.size
        if (limits.stdoutBytes > remaining) { throw IOException(IOErrorKind.LimitExceeded, 0) }
        remaining -= limits.stdoutBytes
        if (limits.stderrBytes > remaining) { throw IOException(IOErrorKind.LimitExceeded, 0) }
        let charge = maxCaptureBytes - (remaining - limits.stderrBytes)
        let activated = ProcessObservation<Bool>()
        let control = tool.map { pair => pair[0] }
        if (let Some(owner) <- control) { owner.checkLaunch() }
        let (job, storage) = admit(stages.size, vectors, charge, { =>
            if (let Some((owner, policy)) <- tool) {
                Some(ProcessCaptureBuffers.forTool(input, policy, chunkBytes, owner.stop))
            } else { Some(ProcessCaptureBuffers(input, limits, chunkBytes)) }
        }, tool: control)
        var committed = false
        try {
            if (let Some(owner) <- control) { owner.awaitLaunch(job) }
            let pipeline = openPipeline(job)
            let pumps = PreparedProcessCapture(pipeline.stdin, pipeline.stdout, pipeline.stderr, storage.getOrThrow())
            job.pumps = Some(pumps)
            job.capture = Some(spawnScoped {
                if (activated.awaitOwner()) { completeCapture(job, pumps, handle) }
            })
            commitSession(job, pipeline, Some(pumps))
            committed = true
            activated.succeed(true)
            job
        } finally {
            try {
                if (!committed) {
                    activated.succeed(false)
                    if (let Some(pumps) <- job.pumps) { pumps.discard() }
                    job.joinCapture()
                    if (let Some(owner) <- control) { owner.rollback(job, false) }
                }
            } finally {
                storage.getOrThrow().clear()
                // A tool retains the setup lease through the last native command.
                if (!committed || control.isNone()) { finishSetup(job, committed) }
            }
        }
    }

    private func completeCapture(job: LinuxProcessJob, pumps: PreparedProcessCapture,
        handle: LinuxProcessCapture): Unit {
        try {
            var joined = false
            let captured = try {
                let report = pumps.awaitStreams()
                joined = true
                report
            } finally {
                synchronized(gate) { while (stopping && !job.ownerClosed && job.tool.isNone()) { gate.wait() } }
                job.awaitEndReleases()
                if (!joined) { for (child in job.children) { child.awaitOutcome() } }
            }
            let outcomes = Array<ProcessStageOutcome>(job.children.size, { i => job.children[i].awaitOutcome() })
            let report = if (job.tool.isSome()) { captured } else { captured.withOwnerReleases(job.releaseErrors) }
            handle.result.succeed(ProcessCaptureResult(report, outcomes))
        } catch (failure: Exception) {
            synchronized(gate) { handle.result.fail(failure) }
        } catch (failure: Error) {
            synchronized(gate) { handle.result.fail(failure) }
        } finally {
            /* The public result is not a control-reference receipt.  Keep
             * the lease until the coordinator's last action and true join. */
            try { if (ObserveProcess) { noteProcessBeforeCaptureExit() } }
            finally { synchronized(gate) { finishCapture(job) } }
        }
    }

    /* Final action of the coordinator. A joining admission never waits on
     * another action needing the engine gate after this publication. */
    private func finishCapture(job: LinuxProcessJob): Unit {
        job.pumps = None
        job.captureFinished = true
        if (let Some(owner) <- job.tool) { owner.complete() }
        completedSessions = true
        gate.notifyAll()
    }

    private func commitSession(job: LinuxProcessJob, pipeline: LinuxProcessPipeline,
        capture: Option<PreparedProcessCapture>): Unit {
        if (ObserveProcess) { noteProcessBeforeCommit(capture.isSome()) }
        synchronized(gate) {
            if (stopping) { throw IOException(IOErrorKind.Closed, 0) }
            job.pipeline = Some(pipeline)
            if (let Some(pumps) <- capture) { pumps.activate() }
        }
        if (ObserveProcess) { noteProcessAfterCommit(capture.isSome()) }
    }

    private func validateStages(stages: Array<ProcessCommand>): ProcessLaunchVectors {
        if (stages.size == 0) { throw IllegalArgumentException("A pipeline needs at least one stage") }
        if (stages.size > maxChildren) { throw IOException(IOErrorKind.LimitExceeded, 0) }
        let vectors = ProcessLaunchVectors(stages, maxLaunchBytes)
        if (ObserveProcess) { noteProcessStagesSnapshotted() }
        vectors
    }

    private func admit(count: Int64, vectors: ProcessLaunchVectors, charge: Int64,
        reserve: () -> Option<ProcessCaptureBuffers>, tool!: ?ToolControl = None): (LinuxProcessJob, Option<ProcessCaptureBuffers>) {
        let prepared = synchronized(gate) {
            if (stopping) { throw IOException(IOErrorKind.Closed, 0) }
            let slot = findPipelineSlot()
            if (slot == sessions.size || charge > maxCaptureBytes - captureBytes) { throw IOException(IOErrorKind.Busy, 0) }
            if (nextKey == Int64.Max) { throw IllegalStateException("Process key space exhausted") }
            let key = nextKey
            nextKey++
            let plan = vectors.prepare(native, key)
            captureBytes += charge
            var reserved = false
            try {
                let storage = reserve()
                if (ObserveProcess) { checkProcessChildrenAllocation() }
                let children = Array<LinuxProcessChild>(count, { _ => LinuxProcessChild(clock) })
                let job = LinuxProcessJob(key, plan, children, slot, charge)
                job.tool = tool
                if (let Some(owner) <- tool) {
                    checkProcessStatus(unsafe { ol_proc_tool_enable(plan) })
                    owner.arm(plan)
                }
                jobs[key] = job
                sessions[slot] = Some(job)
                if (tool.isNone()) { checkProcessStatus(unsafe { ol_proc_submit(plan) }) }
                preparing++
                reserved = true
                (job, storage)
            } finally {
                if (!reserved) {
                    if (let Some(owner) <- tool) { owner.disarm() }
                    sessions[slot] = None
                    jobs.remove(key)
                    captureBytes -= charge
                    unsafe { ol_proc_plan_free(plan) }
                    if (ObserveProcess) { reportRollback(slot) }
                }
            }
        }
        if (let Some(owner) <- tool) {
            let job = prepared[0]
            var submitted = false
            try {
                // A stop may already be published while delivery is deferred.
                // The reservation pins the plan; never sample a clock under gate.
                if (ObserveProcess) { noteToolBeforeSubmit() }
                owner.checkLaunch()
                synchronized(gate) {
                    if (stopping) { throw IOException(IOErrorKind.Closed, 0) }
                    checkProcessStatus(unsafe { ol_proc_submit(job.native) })
                    submitted = true
                }
            } finally {
                if (!submitted) {
                    owner.disarm()
                    synchronized(gate) {
                        jobs.remove(job.key)
                        releaseSession(job)
                        unsafe { ol_proc_plan_free(job.native) }
                        preparing--
                        gate.notifyAll()
                    }
                }
            }
        }
        prepared
    }

    /* Reclaim completed captures even when an empty slot exists: aggregate
     * capture bytes are independent of both session count and PID credits. */
    private func findPipelineSlot(): Int64 {
        var slot = sessions.size
        for (i in 0..sessions.size) {
            if (let Some(job) <- sessions[i]) {
                if (job.transferDone && job.retiredEnds() && (job.capture.isNone() || job.captureFinished)) {
                    job.joinCapture()
                    releaseSession(job)
                }
            }
            if (slot == sessions.size && sessions[i].isNone()) { slot = i }
        }
        slot
    }


    private func openPipeline(job: LinuxProcessJob): LinuxProcessPipeline {
        let (started, status) = job.launch.awaitOwner()
        if (status < 0) { throw IOException(IOErrorKind.Closed, 0) }
        if (status > 0) { throw ProcessLaunchError(started, status) }
        for (channel in 0..3) {
            let fd = unsafe { ol_proc_take_fd(job.native, Int32(channel)) }
            checkProcessStatus(fd)
            var transferred = false
            try {
                if (ObserveProcess) {
                    noteProcessDescriptor(channel, fd)
                    checkProcessAttachment(channel, fd)
                }
                let ops = if (channel == 0) { CapabilitySet.StreamWriteOperations } else { CapabilitySet.StreamReadOperations }
                let views = streams.adoptTracked(fd, CapabilitySet(ops, PipeMaxPayload, PipeReservation), job.releases[channel])
                transferred = true
                job.ends[channel] = Some(views)
            } finally {
                if (!transferred) { discardProcessFD(fd) }
            }
        }
        LinuxProcessPipeline(job.ends, job.children)
    }

    private static func discardProcessFD(fd: Int32): Unit {
        let status = unsafe { close(fd) }
        if (ObserveProcess) { noteProcessDiscard(fd, status) }
    }

    private func finishSetup(job: LinuxProcessJob, committed: Bool): Unit {
        if (!committed) {
            /* No reaper wait: drop the untransferred fds and reverse the
             * successfully adopted endpoints before delivering the refusal. */
            for (offset in 0..3) {
                let i = 2 - offset
                if (let Some(end) <- job.ends[i]) {
                    try { end.direct.abort() }
                    catch (_: Exception) { () }
                    catch (_: Error) { () }
                } else {
                    let fd = unsafe { ol_proc_take_fd(job.native, Int32(i)) }
                    if (fd >= 0) {
                        if (ObserveProcess) { noteProcessDescriptor(i, fd) }
                        discardProcessFD(fd)
                    }
                }
            }
            job.awaitEndReleases()
        }
        synchronized(gate) {
            job.transferDone = true
            if (!committed || job.tool.isSome()) {
                releaseSession(job)
                if (!committed && ObserveProcess) { reportRollback(job.slot) }
            }
            advance(job)
            preparing--
            if (job.captureFinished) { completedSessions = true }
            gate.notifyAll()
        }
    }

    private func reportRollback(releasedSlot: Int64): Unit {
        var occupied: Int64 = 0
        for (slot in sessions) { if (slot.isSome()) { occupied++ } }
        let resultActive = if (let Some(job) <- sessions[releasedSlot]) { job.capture.isSome() } else { false }
        noteProcessRollback(captureBytes, occupied, resultActive)
    }

    /* Engine gate held. Local session and native terminal record lifetimes
     * are independent; neither uses a recyclable slot to identify the other. */
    private func releaseSession(job: LinuxProcessJob): Unit {
        sessions[job.slot] = None
        captureBytes -= job.charge
        job.charge = 0
        job.capture = None
        job.pumps = None
        job.pipeline = None
        for (i in 0..3) { job.ends[i] = None }
    }

    private func advance(job: LinuxProcessJob): Unit {
        if (job.transferDone && job.actual == job.waited && jobs.contains(job.key)) {
            checkProcessStatus(unsafe { ol_proc_plan_free(job.native) })
            jobs.remove(job.key)
            gate.notifyAll()
        }
    }

    private func dispatchLoop(): Unit {
        let record = dispatchRecord
        let hint = dispatchHint
        var disconnected = false
        while (true) {
            let fault = unsafe { ol_proc_take_fault(native) }
            if (fault != 0) {
                disconnected = true
                fence(Some(ProcessShutdownCause.ProcessWake(-fault)))
            }
            if (ObserveProcess) { noteProcessWakeSample(native, bridge) }
            let available = unsafe {
                let pin = acquireArrayRawData(record)
                try { ol_proc_take(native, pin.pointer) }
                finally { releaseArrayRawData(pin) }
            }
            if (available == 1) {
                deliver(record[0], record[1], record[2], Int32(record[3]))
            } else if (synchronized(gate) { ending }) {
                return
            } else if (disconnected) {
                // Only a broken bridge uses cooperative polling to drain real records.
                sleep(Duration.millisecond * 5)
            } else {
                try { disconnected = bridge.read(hint) == 0 }
                catch (_: Exception) { disconnected = true }
                if (disconnected && !synchronized(gate) { ending }) {
                    let code = unsafe { ol_proc_take_fault(native) }
                    fence(Some(ProcessShutdownCause.ProcessWake(-code)))
                }
            }
        }
    }

    private func deliver(key: Int64, kind: Int64, index: Int64, detail: Int32): Unit {
        let job = synchronized(gate) { jobs[key] }
        if (kind == ProcLaunch) {
            synchronized(gate) { job.actual = index }
            job.launch.succeed((index, detail))
            if (let Some(owner) <- job.tool) { owner.wake() }
        } else if (kind == ProcExited) {
            job.children[index].observe(ProcessExit.Exited(detail))
            if (let Some(owner) <- job.tool) { owner.observeExit() }
        } else if (kind == ProcSignalled) {
            job.children[index].observe(ProcessExit.Signalled(detail))
            if (let Some(owner) <- job.tool) { owner.observeExit() }
        } else if (kind == ProcReaped) {
            job.children[index].reap()
            if (ObserveProcess) { noteProcessReap() }
            synchronized(gate) { job.waited++; advance(job) }
            return
        } else if (kind == ProcWaitFailure) {
            let child = job.children[index]
            child.waitCause.record(detail)
            fence(Some(ProcessShutdownCause.Wait(child.waitCause)))
            child.loseWait()
            synchronized(gate) { job.waited++; advance(job) }
            return
        } else {
            throw IllegalStateException("Unknown native process event ${kind}")
        }
        synchronized(gate) { advance(job) }
    }

    /**
     * 停止接纳，通知工具和捕获任务停止，关闭管道并等待驱动退出；重复调用等待同一次清理。
     *
     * @throws IOException 管道释放或完成通知失败。
     * @throws ProcessWaitError 无法确认原始子进程的等待状态；若与 `runTool` 报告同一等待故障，保留原异常对象。
     * @throws IllegalStateException 原生驱动无法确认退出。
     */
    public func shutdown(): Unit {
        fence(None)
        if (ObserveProcess) { noteProcessShutdownCaller() }
        shutdownTask.getOrThrow().await()
    }

    private func fence(fault: Option<ProcessShutdownCause>): Unit {
        synchronized(gate) {
            if (let Some(next) <- fault) {
                shutdownFailure = if (let Some(first) <- shutdownFailure) { Some(first.withDetail(next)) } else { fault }
            }
            if (stopping || ending) { return }
            stopping = true
            unsafe { ol_proc_stop_admission(native) }
            for (entry in sessions) {
                if (let Some(job) <- entry) {
                    if (let Some(owner) <- job.tool) {
                        owner.stop(ToolEnd.EngineStopped)
                    } else if (job.pipeline.isSome()) {
                        if (let Some(pumps) <- job.pumps) { pumps.stop() }
                    }
                }
            }
            pipeHost.stopAdmission()
            gate.notifyAll()
        }
        if (ObserveProcess) { noteProcessAdmissionFenced() }
    }

    private func supervise(): Unit {
        synchronized(gate) {
            while (!stopping) {
                if (completedSessions) {
                    completedSessions = false
                    findPipelineSlot()
                } else { gate.wait() }
            }
        }
        retire()
    }

    private func retire(): Unit {
        synchronized(gate) { while (preparing != 0) { gate.wait() } }
        var first: Option<Exception> = None
        var fatal: Option<Error> = None
        /* No sessions can enter or leave this array after the fence and
         * preparation barrier. Close every stdin before touching any output. */
        for (i in 0..3) {
            for (entry in sessions) {
                if (let Some(job) <- entry) {
                    if (let Some(end) <- job.ends[i]) {
                        try { end.direct.abort() }
                        catch (error: IOException) {
                            job.releaseErrors[i] = Some(ProcessReleaseFailure.IoFailure(error))
                            if (first.isNone() && fatal.isNone()) { first = Some(error) }
                        } catch (error: Exception) {
                            job.releaseErrors[i] = Some(ProcessReleaseFailure.Raised(error))
                            if (first.isNone() && fatal.isNone()) { first = Some(error) }
                        } catch (error: Error) {
                            job.releaseErrors[i] = Some(ProcessReleaseFailure.RaisedError(error))
                            if (first.isNone() && fatal.isNone()) { fatal = Some(error) }
                        }
                    }
                }
            }
        }
        /* No capture may wait for a different session's original child.
         * All end reports are final before any coordinator is joined. */
        synchronized(gate) {
            for (entry in sessions) {
                if (let Some(job) <- entry) { job.ownerClosed = true }
            }
            gate.notifyAll()
        }
        for (entry in sessions) {
            if (let Some(job) <- entry) {
                job.joinCapture()
                if (ObserveProcess && job.capture.isSome()) { noteProcessBeforeReferenceReturn() }
                job.awaitEndReleases()
                synchronized(gate) { releaseSession(job) }
            }
        }
        synchronized(gate) { while (jobs.size != 0) { gate.wait() } }
        try { stopDrivers() }
        catch (error: Exception) { if (first.isNone() && fatal.isNone()) { first = Some(error) } }
        catch (error: Error) { if (first.isNone() && fatal.isNone()) { fatal = Some(error) } }
        if (let Some(failure) <- synchronized(gate) { shutdownFailure }) { throw failure.error() }
        if (let Some(error) <- first) { throw error }
        if (let Some(error) <- fatal) { throw error }
    }

    private func stopDrivers(): Unit {
        synchronized(gate) { ending = true }
        unsafe { ol_proc_end_dispatch(native) }
        if (ObserveProcess) { noteProcessDispatchEnded() }
        try {
            if (let Some(task) <- dispatch) { task.get() }
            // The native end fence excludes new wake errors. A dispatcher
            // whose last sample preceded that fence may have missed one.
            let pending = unsafe { ol_proc_take_fault(native) }
            if (pending != 0) { fence(Some(ProcessShutdownCause.ProcessWake(-pending))) }
        } finally {
            try { bridge.close() }
            finally {
                try { joinProcessDriver(native) }
                finally {
                    try { pipeHost.shutdown() }
                    finally { streams.stopDriver() }
                }
            }
        }
    }
}
