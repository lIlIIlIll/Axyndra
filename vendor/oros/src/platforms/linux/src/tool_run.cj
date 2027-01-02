package oros_linux

@When[orosProcess == "enabled"]
import oros.io.{IOException, IOErrorKind, IOOptions}
@When[orosProcess == "enabled"]
import oros.process.{ProcessCaptureResult, ProcessLaunchError, ProcessReleaseFailure, ToolEnd, ToolResult}
@When[orosProcess == "enabled"]
import oros.time.{Clock, MonotonicInstant}
@When[orosProcess == "enabled"]
import std.sync.Monitor

// The stop subscription borrows the plan only between arm and disarm, under
// gate. After launch only the owner issues commands, before transferDone.
@When[orosProcess == "enabled"]
class ToolControl {
    private let gate = Monitor()
    private let options: IOOptions
    private let clock: Clock
    private var changed = false
    private var launching: ?CPointer<Unit> = None
    private var notified = false
    private var launchError: ?ProcessLaunchError = None
    private var exited = false
    private var completed = false
    private var decision: ?ToolEnd = None
    private var problem: ?IOException = None
    private var released = false
    private var closed: Int64 = 0

    init(options: IOOptions, clock: Clock) {
        this.options = options
        this.clock = clock
    }

    func arm(plan: CPointer<Unit>): Unit {
        synchronized(gate) {
            launching = Some(plan)
            if (notified) { unsafe { ol_proc_tool_cancel_launch(plan) } }
        }
    }

    func disarm(): Unit { synchronized(gate) { launching = None } }

    func notifyStop(): Unit {
        synchronized(gate) {
            notified = true
            if (let Some(plan) <- launching) { unsafe { ol_proc_tool_cancel_launch(plan) } }
            changed = true
            gate.notifyAll()
        }
    }

    func failedLaunch(error: ProcessLaunchError): Bool {
        if (let Some(native) <- launchError) { return refEq(native, error) }
        false
    }

    func checkLaunch(): Unit { options.checkActive(clock) }

    func wake(): Unit {
        synchronized(gate) { changed = true; gate.notifyAll() }
    }

    func stop(reason: ToolEnd): Unit {
        synchronized(gate) {
            if (decision.isNone()) { decision = Some(reason) }
            changed = true
            gate.notifyAll()
        }
    }

    func observeExit(): Unit {
        synchronized(gate) { exited = true; changed = true; gate.notifyAll() }
    }

    func complete(): Unit {
        synchronized(gate) { completed = true; changed = true; gate.notifyAll() }
    }

    private func awaitChange(until: ?MonotonicInstant): Unit {
        let timer = until.map { at => clock.scheduleWake(at, wake) }
        try {
            synchronized(gate) {
                while (!changed) { gate.wait() }
                changed = false
            }
        } finally {
            if (let Some(token) <- timer) { token.cancelWake() }
        }
    }

    func awaitLaunch(job: LinuxProcessJob): Unit {
        while (job.launch.snapshot().isNone()) {
            try { options.checkActive(clock) } catch (failure: IOException) {
                // Native claim and pre-launch withdrawal are serialized by the
                // same mutex. After claim, the real launch result owns cleanup.
                unsafe { ol_proc_tool_cancel_launch(job.native) }
                break
            }
            awaitChange(None)
        }
        let (started, status) = job.launch.awaitOwner()
        disarm()
        if (status < 0) { options.checkActive(clock) }
        if (status > 0 && started == 0) {
            let error = ProcessLaunchError(started, status)
            launchError = Some(error)
            throw error
        }
    }

    private func withdraw(job: LinuxProcessJob, count: Int64): Unit {
        while (closed < count) {
            let i = closed
            closed++
            try { job.ends[i].getOrThrow().direct.abort() }
            catch (failure: IOException) { job.releaseErrors[i] = Some(ProcessReleaseFailure.IoFailure(failure)) }
        }
    }

    private func signal(job: LinuxProcessJob, force: Int32): Unit {
        let status = unsafe { ol_proc_tool_signal(job.native, force) }
        if (status < 0 && status != -3 && problem.isNone()) {
            problem = Some(IOException(IOErrorKind.Other, 0, nativeStatus: -status))
        }
    }

    private func release(job: LinuxProcessJob): Unit {
        let status = unsafe { ol_proc_tool_release(job.native) }
        released = true
        if (status < 0 && problem.isNone()) {
            problem = Some(IOException(IOErrorKind.Other, 0, nativeStatus: -status))
        }
    }

    // Also covers a throwing clock during setup or supervision. The launch
    // record precedes descriptor rollback and is the only source of PID count.
    func rollback(job: LinuxProcessJob, committed: Bool): Unit {
        if (released) { return }
        disarm()
        unsafe { ol_proc_tool_cancel_launch(job.native) }
        let (started, _) = job.launch.awaitOwner()
        if (started > 0) { signal(job, 1) }
        release(job)
        if (committed) {
            if (let Some(pumps) <- job.pumps) { pumps.stop() }
            withdraw(job, 3)
        }
        if (started > 0) { job.children[0].waitReaped() }
    }

    private func sample(): (Bool, Bool, ?ToolEnd) {
        try { options.checkActive(clock) } catch (failure: IOException) {
            stop(if (failure.kind == IOErrorKind.TimedOut) { ToolEnd.TimedOut } else { ToolEnd.Cancelled })
        }
        synchronized(gate) {
            if (completed && decision.isNone()) { decision = Some(ToolEnd.Finished) }
            (exited, completed, decision)
        }
    }

    func supervise(job: LinuxProcessJob, handle: LinuxProcessCapture): ToolResult {
        var exitAt: ?MonotonicInstant = None
        var termAt: ?MonotonicInstant = None
        var killed = false
        while (true) {
            let (seen, done, reason) = sample()
            if (done) { break }
            let now = clock.now()
            if (seen && exitAt.isNone()) { exitAt = Some(now) }
            if (reason.isNone()) {
                let due = exitAt.map { at => at + 100 * Duration.millisecond }
                if (let Some(at) <- due && now >= at) { stop(ToolEnd.DrainTimeout); continue }
                awaitChange(due)
                continue
            }
            if (termAt.isNone()) {
                termAt = Some(now)
                withdraw(job, 1)
                signal(job, 0)
            }
            let forceAt = termAt.getOrThrow() + 100 * Duration.millisecond
            if (!killed && now >= forceAt) {
                signal(job, 1)
                killed = true
            }
            let cutoff = match (reason) {
                case Some(ToolEnd.DrainTimeout) => exitAt.getOrThrow() + Duration.second
                case _ => termAt.getOrThrow() + 250 * Duration.millisecond
            }
            if (now >= cutoff) {
                withdraw(job, 3)
                awaitChange(None)
            } else { awaitChange(Some(if (killed) { cutoff } else { forceAt })) }
        }
        release(job)
        job.children[0].waitReaped()
        let capture = handle.waitResult()
        // All owner aborts have returned here. Adapter release alone may have
        // woken the capture coordinator before an abort published its error.
        let streams = capture.streams.withOwnerReleases(job.releaseErrors)
        ToolResult(decision.getOrThrow(), ProcessCaptureResult(streams, [capture.stage(0)]), problem)
    }
}
