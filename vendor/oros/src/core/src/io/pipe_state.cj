package oros.io

import oros.bytes.ByteView
import oros.concurrent.{CancellationRegistration, RetirementRegistration, TaskScope}
import oros.time.{Clock, ClockDomain, MonotonicInstant, WakeToken}
import std.collection.ArrayList
import std.sync.Monitor

/*
 * Asynchronous capability interfaces for the managed pipe. They mirror the
 * synchronous ones but return a stable `Operation`; `consume` and `isClosed`
 * stay immediate because they are pure local state transitions.
 */
/** 异步缓冲输入，允许先借用连续前缀再按实际处理量消费。调用即启动，借用持续到操作完成。 */
public interface AsyncBufferedRead <: AsyncReader {
    /**
     * 借用当前连续可读前缀，不消费字节。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间。
     * @return 已启动的操作，等待成功后得到临时只读视图，当前 EOF 时为空；须在再次读取、预览、正数消费、定位、存储变更或关闭前使用或复制。
     * @throws IOException 等待操作时报告：读取前缀失败或资源已关闭；请求取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     */
    func peek(options!: IOOptions): Operation<ByteView>
    /**
     * 消费一个字节。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间。
     * @return 已启动的操作，等待成功后得到读到的字节，当前 EOF 时为 None。
     * @throws IOException 等待操作时报告：读取失败或资源已关闭；请求取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     */
    func readByte(options!: IOOptions): Operation<Option<Byte>>
    /**
     * 立即消费当前连续可读区的前缀，不向下层补读。零字节消费不使视图失效。
     *
     * @param count 从可读区起点跳过的字节数。
     * @throws IllegalArgumentException 数量为负或超过当前连续可读字节数。
     * @throws IOException 输入已关闭或读槽正忙。
     */
    func consume(count: Int64): Unit
}

/** 异步逐字节写入能力，保留批量短写接口。调用即启动，借用持续到操作完成。 */
public interface AsyncByteWriter <: AsyncWriter {
    /**
     * 写入一个字节，成功表示本层已接受。
     *
     * @param value 本次要写入的单个字节。
     * @param options 本次调用的取消令牌和同域绝对截止时间。
     * @return 成功时确认接受一个字节的操作。
     * @throws IOException 等待操作时报告：写入失败，进度以本次接受的字节数为准；请求取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     */
    func writeByte(value: Byte, options!: IOOptions): Operation<Unit>
}

/** 异步刷新能力，用于向下层提交待处理输出。调用即启动，借用持续到操作完成。 */
public interface AsyncFlusher <: ClockedIO {
    /**
     * 提交待处理的输出，持久化保证取决于下层。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间。
     * @return 报告本次刷新是否成功的操作。
     * @throws IOException 等待操作时报告：刷新失败，进度以本层提交的字节数为准；请求取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     */
    func flush(options!: IOOptions): Operation<Unit>
}

/** 异步写方向终结能力，不要求释放整个资源。调用即启动，借用持续到操作完成。 */
public interface AsyncWriteShutdown <: ClockedIO {
    /**
     * 结束写方向，不释放整个资源；同向操作在途时拒绝，不等待其结束。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间。
     * @return 报告写方向终结结果的操作，不代表整个资源已关闭。
     * @throws IOException 等待操作时报告：写端已关闭、方向忙或半关闭失败；请求取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     */
    func shutdownWrite(options!: IOOptions): Operation<Unit>
}

/**
 * 异步资源终结协议。正常关闭可排空，中止跳过排空；两者都要等待在途借用退役。调用即启动，借用持续到操作完成。
 */
public interface AsyncResource <: ClockedIO {
    /**
     * 停止接收新请求并等待在途借用退役；取消可禁止排空，但不免除必要释放。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间。
     * @return 直到资源终结并完成清理才结算的操作。
     * @throws IOException 等待操作时报告：关闭期间停止或下层释放失败，已完成的释放不会回滚。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     */
    func close(options!: IOOptions): Operation<Unit>
    /**
     * 跳过排空并等待在途借用退役，必要时把正在进行的关闭升级为中止。
     *
     * @return 等待中止清理和借用退役的操作，不能用 requestCancel 放弃释放。
     * @throws IOException 等待操作时报告：终结清理失败。
     */
    func abort(): Operation<Unit>
    /**
     * 立即查询本资源的终结状态，不等待清理。
     *
     * @return 仅进入已关闭状态后为真；正在终结或仅半关闭时仍为假。
     */
    func isClosed(): Bool
}

/* Direct counterparts: same semantics, the caller's task waits inline. */
/**
 * 直接调用的缓冲输入，允许先借用连续前缀再按实际处理量消费。需要等待时挂起当前任务，返回或抛出后才可复用参数。
 */
public interface DirectBufferedRead <: DirectReader {
    /**
     * 借用当前连续可读前缀，不消费字节。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间。
     * @return 临时只读视图，当前 EOF 时为空；须在再次读取、预览、正数消费、定位、存储变更或关闭前使用或复制。
     * @throws IOException 读取前缀失败或资源已关闭；请求取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     */
    func peek(options!: IOOptions): ByteView
    /**
     * 消费一个字节。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间。
     * @return 读到的字节，当前 EOF 时为 None。
     * @throws IOException 读取失败或资源已关闭；请求取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     */
    func readByte(options!: IOOptions): Option<Byte>
    /**
     * 立即消费当前连续可读区的前缀，不向下层补读。零字节消费不使视图失效。
     *
     * @param count 从可读区起点跳过的字节数。
     * @throws IllegalArgumentException 数量为负或超过当前连续可读字节数。
     * @throws IOException 输入已关闭或读槽正忙。
     */
    func consume(count: Int64): Unit
}

/** 直接调用的逐字节写入能力，保留批量短写接口。需要等待时挂起当前任务，返回或抛出后才可复用参数。 */
public interface DirectByteWriter <: DirectWriter {
    /**
     * 写入一个字节，成功表示本层已接受。
     *
     * @param value 本次要写入的单个字节。
     * @param options 本次调用的取消令牌和同域绝对截止时间。
     * @throws IOException 写入失败，进度以本次接受的字节数为准；请求取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     */
    func writeByte(value: Byte, options!: IOOptions): Unit
}

/** 直接调用的刷新能力，用于向下层提交待处理输出。需要等待时挂起当前任务，返回或抛出后才可复用参数。 */
public interface DirectFlusher <: ClockedIO {
    /**
     * 提交待处理的输出，持久化保证取决于下层。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间。
     * @throws IOException 刷新失败，进度以本层提交的字节数为准；请求取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     */
    func flush(options!: IOOptions): Unit
}

/** 直接调用的写方向终结能力，不要求释放整个资源。需要等待时挂起当前任务，返回或抛出后才可复用参数。 */
public interface DirectWriteShutdown <: ClockedIO {
    /**
     * 结束写方向，不释放整个资源；同向操作在途时拒绝，不等待其结束。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间。
     * @throws IOException 写端已关闭、方向忙或半关闭失败；请求取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     */
    func shutdownWrite(options!: IOOptions): Unit
}

/**
 * 直接调用的资源终结协议。正常关闭可排空，中止跳过排空；两者都要等待在途借用退役。需要等待时挂起当前任务，返回或抛出后才可复用参数。
 */
public interface DirectResource <: ClockedIO {
    /**
     * 停止接收新请求并等待在途借用退役；取消可禁止排空，但不免除必要释放。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间。
     * @throws IOException 关闭期间停止或下层释放失败，已完成的释放不会回滚。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     */
    func close(options!: IOOptions): Unit
    /**
     * 跳过排空并等待在途借用退役，必要时把正在进行的关闭升级为中止。
     *
     * @throws IOException 终结清理失败。
     */
    func abort(): Unit
    /**
     * 立即查询本资源的终结状态，不等待清理。
     *
     * @return 仅进入已关闭状态后为真；正在终结或仅半关闭时仍为假。
     */
    func isClosed(): Bool
}

/* Anything the pipe must hand back once it stops using it. */
interface Releasable {
    func release(key: Object, related: ?Object): PipeTerminalFault
}

/*
 * One request's stop sources: host scope, caller token and deadline wake. All
 * three route to the same latch, which is what makes a scope drain, a token
 * cancel and `Operation.requestCancel` indistinguishable to the state machine.
 *
 * Installation and retraction share one lock, so a release that wins the race
 * cannot leave a registration behind: `open` stores its parts only while not
 * retired, and otherwise hands them straight back. The subscriptions themselves
 * run outside this lock because a callback may fire inline and re-enter the
 * pipe latch.
 */
class StopSession {
    private let waitFrame: ?CallbackWaitFrame

    init(options: IOOptions) {
        // Ordinary calls without an external stop source need no frame.
        waitFrame = if (options.deadline.isSome() || options.inheritedStop().isSome()) {
            Some(CallbackWaitFrame())
        } else { None }
    }

    func withWaitFrame<T>(key: Object, body: () -> T, related!: ?Object = None): T {
        if (let Some(frame) <- waitFrame) {
            frame.enter(key, related: related)
            try { return body() } finally { frame.leave() }
        }
        body()
    }

    private let gate = Monitor()
    private var retired = false
    private var scopePart: Option<RetirementRegistration> = None
    private var tokenPart: Option<CancellationRegistration> = None
    private var wakePart: Option<WakeToken> = None
    private var parentPart: Option<(StopContext, RegistrationToken)> = None

    /*
     * Registers all available stop sources. A scope that already rejects
     * registration has started draining; that is a stop, not a caller error.
     */
    func open(clock: Clock, options: IOOptions, onStop: (Int32) -> Unit): Unit {
        var scopeReg: Option<RetirementRegistration> = None
        var tokenReg: Option<CancellationRegistration> = None
        var wakeReg: Option<WakeToken> = None
        var parentReg: Option<(StopContext, RegistrationToken)> = None
        try {
            parentReg = watchParent(options, onStop)
            if (let Some(scope) <- TaskScope.current()) {
                try {
                    scopeReg = Some(scope.registerIORetirement({ => onStop(IOErrorKind.Cancelled.statusCode) }))
                } catch (_: IllegalStateException) {
                    /* Draining: the host has already asked this task to stop. */
                    onStop(IOErrorKind.Cancelled.statusCode)
                }
            }
            tokenReg = Some(options.token.subscribe({ => onStop(IOErrorKind.Cancelled.statusCode) }))
            if (let Some(due) <- options.deadline) {
                wakeReg = Some(clock.scheduleWake(due, { => onStop(IOErrorKind.TimedOut.statusCode) }))
            }
        } catch (failure: Exception) {
            drop(scopeReg, tokenReg, wakeReg, parent: parentReg)
            throw failure
        } catch (failure: Error) {
            /* An allocation or similar failure must not strand a registration:
             * the creator's drain would wait on it forever. */
            drop(scopeReg, tokenReg, wakeReg, parent: parentReg)
            throw failure
        }
        let stored = synchronized(gate) {
            if (retired) {
                false
            } else {
                scopePart = scopeReg
                tokenPart = tokenReg
                wakePart = wakeReg
                parentPart = parentReg
                true
            }
        }
        if (!stored) { drop(scopeReg, tokenReg, wakeReg, parent: parentReg).raise() }
    }

    /* Installation owns the terminal session until it makes the terminal ready. */
    func attachTerminal(scope: TaskScope, onStop: () -> Unit): Unit {
        scopePart = Some(scope.registerIORetirement(onStop))
    }

    func watchTerminal(clock: Clock, options: IOOptions, onStop: (Int32) -> Unit, onParent: () -> Unit): Unit {
        if (let Some(parent) <- options.inheritedStop()) {
            parentPart = Some((parent, parent.register(onParent)))
        }
        tokenPart = Some(options.token.subscribe({ => onStop(IOErrorKind.Cancelled.statusCode) }))
        if (let Some(due) <- options.deadline) {
            if (!options.token.isCancellationRequested) {
                if (due - clock.now() <= Duration.Zero) { onStop(IOErrorKind.TimedOut.statusCode) }
                else { wakePart = Some(clock.scheduleWake(due, { => onStop(IOErrorKind.TimedOut.statusCode) })) }
            }
        }
    }

    func quietTerminal(): PipeTerminalFault {
        drop(None, tokenPart, wakePart, parent: parentPart)
    }

    func retireTerminal(): Unit {
        if (let Some(registration) <- scopePart) { registration.retired() }
    }

    func release(): Unit { releaseResult().raise() }

    func releaseResult(): PipeTerminalFault {
        let parts = synchronized(gate) {
            if (retired) { return PipeTerminalFault.Healthy }
            retired = true
            let saved = (wakePart, tokenPart, scopePart, parentPart)
            wakePart = None
            tokenPart = None
            scopePart = None
            parentPart = None
            saved
        }
        let (wake, token, scope, parent) = parts
        drop(scope, token, wake, parent: parent)
    }

    private func drop(scope: Option<RetirementRegistration>, token: Option<CancellationRegistration>,
        wake: Option<WakeToken>, parent!: Option<(StopContext, RegistrationToken)> = None): PipeTerminalFault {
        var fault = PipeTerminalFault.Healthy
        if (let Some((context, registration)) <- parent) {
            try { context.unregister(registration) }
            catch (error: Exception) { fault = PipeTerminalFault.Failed(error) }
            catch (error: Error) { fault = PipeTerminalFault.Raised(error) }
        }
        try {
            if (let Some(alarm) <- wake) {
                try { alarm.cancelWake() }
                catch (error: Exception) { fault = fault.followedBy(PipeTerminalFault.Failed(error)) }
                catch (error: Error) { fault = fault.followedBy(PipeTerminalFault.Raised(error)) }
            }
        } finally {
            try { if (let Some(registration) <- token) { registration.unsubscribe() } }
            finally { if (let Some(registration) <- scope) { registration.retired() } }
        }
        fault
    }

    private func watchParent(options: IOOptions, onStop: (Int32) -> Unit,
        closing!: Bool = false): Option<(StopContext, RegistrationToken)> {
        if (let Some(context) <- options.inheritedStop()) {
            return Some((context, context.register({ =>
                let kind = options.inheritedKind(ignoreNoDrain: closing)
                if (kind != 0) { onStop(kind) }
            })))
        }
        None
    }

    func parentKind(): Int32 {
        let link = synchronized(gate) { parentPart }
        if (let Some((context, _)) <- link) { return inheritedStopKind(context) }
        0
    }

}

enum PipeTerminalFault {
    | Healthy
    | Failed(Exception)
    | Raised(Error)
    | IOFailures(ArrayList<Exception>)

    private func isProgramFault(): Bool {
        match (this) {
            case Failed(error) => !(error is IOException)
            case Raised(_) => true
            case _ => false
        }
    }

    func ioCount(): Int64 {
        match (this) {
            case Failed(error) where error is IOException => 1
            case IOFailures(errors) => errors.size
            case _ => 0
        }
    }

    private func appendIO(to: ArrayList<Exception>): Unit {
        match (this) {
            case Failed(error) => to.add(error)
            case IOFailures(errors) => for (error in errors) { to.add(error) }
            case _ => ()
        }
    }

    /* These values are moved into the terminal accumulator, never shared between terminals. */
    func followedBy(next: PipeTerminalFault): PipeTerminalFault {
        if (isProgramFault()) { return this }
        if (next.isProgramFault() || ioCount() == 0) { return next }
        if (next.ioCount() == 0) { return this }
        try {
            if (let IOFailures(errors) <- this) {
                next.appendIO(errors)
                return this
            }
            let errors = ArrayList<Exception>()
            appendIO(errors)
            next.appendIO(errors)
            IOFailures(errors)
        } catch (error: Exception) { Failed(error) }
          catch (error: Error) { Raised(error) }
    }

    func outcome(stop: Int32, stopAfter: Int64): PipeTerminalFault {
        if (isProgramFault() || (stop == 0 && ioCount() == 0)) { return this }
        try {
            let io = ArrayList<Exception>()
            appendIO(io)
            let causes = Array<Exception>(io.size + (if (stop == 0) { 0 } else { 1 }), { index =>
                if (stop == 0 || index < stopAfter) { io[index] }
                else if (index == stopAfter) { pipeWriteFailure(stop, "Pipe interrupted") }
                else { io[index - 1] }
            })
            let first = (causes[0] as IOException).getOrThrow()
            Failed(IOException(first.kind, 0, first.nativeStatus, causes, first.kind.statusCode,
                reason: first.failureReason))
        } catch (error: Exception) { Failed(error) }
          catch (error: Error) { Raised(error) }
    }

    func publish(op: Operation<Unit>): Unit {
        match (this) {
            case Healthy => op.finishValue(())
            case Failed(error) => op.finishFailure(error)
            case Raised(error) => op.finishError(error)
            case IOFailures(_) => throw IllegalStateException("Unnormalized terminal result")
        }
    }

    func publishFailure<T>(op: Operation<T>): Unit {
        match (outcome(0, 0)) {
            case Failed(error) => op.finishFailure(error)
            case Raised(error) => op.finishError(error)
            case _ => throw IllegalStateException("Expected a clock failure")
        }
    }

    func raise(): Unit {
        match (this) {
            case Healthy => ()
            case Failed(error) => throw error
            case Raised(error) => throw error
            case IOFailures(errors) => throw errors[0]
        }
    }
}

private struct PipeProgressTime {
    let instant: ?MonotonicInstant
    let fault: ?PipeTerminalFault

    init(instant!: ?MonotonicInstant = None, fault!: ?PipeTerminalFault = None) {
        this.instant = instant
        this.fault = fault
    }

    func observed(): Bool { instant.isSome() || fault.isSome() }

    func expired(due: ?MonotonicInstant): Bool {
        if (let Some(deadline) <- due && let Some(now) <- instant) { return deadline <= now }
        false
    }
}

/*
 * One terminal waiter. A close reports the latched stop class; an abort that
 * upgraded a close reports the cleanup outcome, not the old close's drain
 * failure, per §8.5.
 */
class CloseWaiter {
    private let operation: Operation<Unit>
    var fromAbort: Bool

    init(operation: Operation<Unit>, fromAbort: Bool) {
        this.operation = operation
        this.fromAbort = fromAbort
    }

    func settle(close: PipeTerminalFault, abort: PipeTerminalFault): Unit {
        (if (fromAbort) { abort } else { close }).publish(operation)
    }
}

/*
 * Lifecycle of one endpoint: Open(0) -> Closing(1) -> Closed(2).
 * `isClosed` is true only for Closed. The first terminal call owns the policy:
 * its stop class and its stop sources are latched once and every later call
 * only adds a waiter.
 */
class Terminal {
    var state: Int32 = 0
    var stop: Int32 = 0
    var stopAfter: Int64 = 0
    /* Set once an abort owns this terminal, which is not the same as Closing. */
    var aborting = false
    let waiters = ArrayList<CloseWaiter>()
    var session: Option<StopSession> = None
    var retiringRequests: Int64 = 0
    var ready = false
    var finishing = false
    var committed = false
    var fault = PipeTerminalFault.Healthy
    var parent: Option<StopContext> = None
    var joined: Option<ArrayList<(StopContext, CloseWaiter)>> = None

    func recordStop(kind: Int32): Unit {
        if (stop == 0) { stop = kind; stopAfter = fault.ioCount() }
    }
}

/*
 * One shared pipe state. Endpoints of both frontends are thin views over this
 * object; there is no per-call task and no operation backlog.
 *
 * Invariants under `gate`: `0 <= count <= ring.size`; head/tail index
 * retained storage or are both zero when it has been released. There is
 * at most one active request per direction, and every lifecycle marker moves
 * only forward. One coordinator task serves a whole pipe and retires when no
 * request or terminal waiter remains, so an idle pipe owns no task and no call
 * gets a coordinator of its own. A request carrying a deadline schedules one
 * clock wake through `Clock.scheduleWake`, exactly as the provider engine does.
 */
class PipeState {
    /* Not an IOErrorKind: only the repeated-shutdown no-op uses it. */
    private static let ShutdownFinished: Int32 = Int32.Max
    private static let ReleasedRing = Array<Byte>()

    private let gate = Monitor()
    private var ring: Array<Byte>
    private var head: Int64 = 0
    private var tail: Int64 = 0
    private var count: Int64 = 0

    /* Write direction: 0 open, 1 finished normally, 2 finished abnormally. */
    private var writeEnd: Int32 = 0
    /* The peer can already observe normal end while this write slot retires. */
    private var halfClosing = false
    private var readAbandoned = false
    private var lostUnread = false

    private var pendingRead: Option<PendingPipeRead> = None
    private var pendingWrite: Option<PendingPipeWrite> = None
    private let readTerm = Terminal()
    private let writeTerm = Terminal()

    private let clock: Clock
    private let clockDomain: ClockDomain
    private let boundClock: Bool
    private var coordinated = false
    private var generation: Int64 = 0

    init(capacity: Int64, clock: Clock, bindClock!: Bool = false) {
        if (capacity <= 0) { throw IllegalArgumentException("Pipe capacity must be positive") }
        ring = Array<Byte>(capacity, repeat: 0)
        this.clock = clock
        boundClock = bindClock
        clockDomain = clock.now().domain
    }

    func clockSource(): Clock { clock }

    /* ---- coordinator ---- */

    /* Starts the single coordinator lazily; called under gate. */
    private func ensureCoordinator(): Unit {
        if (coordinated) { return }
        launchCoordinator()
        coordinated = true
    }

    @When[!test]
    private func launchCoordinator(): Unit { spawn { coordinate() }; () }

    @When[test]
    var beforeCoordinateForTest: Option<() -> Unit> = None

    @When[test]
    var failCoordinatorLaunchForTest: ?Exception = None

    @When[test]
    private func launchCoordinator(): Unit {
        if (let Some(failure) <- failCoordinatorLaunchForTest) {
            failCoordinatorLaunchForTest = None
            throw failure
        }
        let before = beforeCoordinateForTest
        beforeCoordinateForTest = None
        spawn {
            if (let Some(action) <- before) { action() }
            coordinate()
        }
        ()
    }

    /*
     * Progress to a stable state, release stop sources, then wait. Every pass
     * settles at most one request per direction, so the inner loop re-runs until
     * nothing moves: a committed terminal (for example a close's normal peer end)
     * therefore wakes a read examined earlier in the same pass.
     *
     * Releases happen with the pipe lock dropped, because an unsubscribe waits
     * for a callback that itself needs that lock. `generation` makes the gap
     * safe: a notify between the two lock regions forces another pass instead
     * of a lost wake.
     */
    private func coordinate(): Unit {
        while (true) {
            let settled = ArrayList<Releasable>()
            let (generation, stop, progressed) = driveProgress(settled, coordinator: true)
            releaseAll(settled, sharedCoordinator: !stop)
            if (stop) { return }
            if (finishReadyTerminals()) { continue }
            if (progressed) { continue }
            synchronized(gate) {
                if (this.generation == generation) { gate.wait() }
            }
        }
    }

    private func coordinatorIdle(coordinator: Bool): Bool {
        if (!coordinator) { return false }
        let idle = pendingRead.isNone() && pendingWrite.isNone() &&
            readTerm.waiters.size == 0 && writeTerm.waiters.size == 0
        if (idle) { coordinated = false }
        idle
    }

    /* One sampled action per bound-clock turn. Bytes moved by that action
     * can make another request ready, but cannot date that later readiness. */
    private func driveProgress(settled: ArrayList<Releasable>, coordinator!: Bool = false): (Int64, Bool, Bool) {
        if (!boundClock) {
            return synchronized(gate) {
                var moved = true
                while (moved) {
                    let read = progressReadLocked(settled)
                    let write = progressWriteLocked(settled)
                    moved = coordinator && (read || write)
                }
                (generation, coordinatorIdle(coordinator), false)
            }
        }
        while (true) {
            let (version, timed) = synchronized(gate) { (generation, progressNeedsTime()) }
            let time = if (timed) { observeClock() } else { PipeProgressTime() }
            let step: ?(Int64, Bool, Bool) = synchronized(gate) {
                if (generation != version) { None<(Int64, Bool, Bool)> }
                else {
                    let moved = progressReadLocked(settled, time: time) || progressWriteLocked(settled, time: time)
                    Some((generation, coordinatorIdle(coordinator), moved))
                }
            }
            if (let Some(result) <- step) { return result }
        }
        throw IllegalStateException("Pipe progress exited without a decision")
    }

    private func observeClock(): PipeProgressTime {
        try { PipeProgressTime(instant: Some(clock.now())) }
        catch (error: Exception) { PipeProgressTime(fault: Some(PipeTerminalFault.Failed(error))) }
        catch (error: Error) { PipeProgressTime(fault: Some(PipeTerminalFault.Raised(error))) }
    }

    private func progressNeedsTime(): Bool {
        if (let Some(request) <- pendingRead && readNeedsTime(request)) { return true }
        if (let Some(request) <- pendingWrite && writeNeedsTime(request)) { return true }
        false
    }

    /* Stop sources are released outside the pipe lock: unsubscribing waits for
     * a callback that itself needs this lock. */
    private func releaseAll(settled: ArrayList<Releasable>, sharedCoordinator!: Bool = false): Unit {
        for (request in settled) {
            let reading = request is PendingPipeRead
            let key = if (reading) { readTerm } else { writeTerm }
            var related = sharedCoordinator
            if (!related && let Some(write) <- (request as PendingPipeWrite)) { related = write.consumption.isSome() }
            let peer: ?Object = if (related) { Some(if (reading) { writeTerm } else { readTerm }) } else { None }
            var fault = PipeTerminalFault.Healthy
            try { fault = request.release(key, peer) }
            catch (error: Exception) { fault = PipeTerminalFault.Failed(error) }
            catch (error: Error) { fault = PipeTerminalFault.Raised(error) }
            requestRetired(request, fault)
        }
    }

    private func queueRetirement(settled: ArrayList<Releasable>, request: Releasable): Unit {
        settled.add(request)
        let term = if (request is PendingPipeRead) { readTerm } else { writeTerm }
        term.retiringRequests++
    }

    private func requestRetired(request: Releasable, fault: PipeTerminalFault): Unit {
        synchronized(gate) {
            let write = request as PendingPipeWrite
            let term = if (write.isSome()) { writeTerm } else { readTerm }
            term.retiringRequests--
            if (term.state == 1 && !term.committed) { term.fault = term.fault.followedBy(fault) }
            if (let Some(writer) <- write) {
                if (let Some(drain) <- writer.consumption) {
                    pendingWrite = None
                    drain.publish(if (let Some(clockFault) <- writer.clockFault) { clockFault.followedBy(fault) } else { fault })
                } else if (let Some(clockFault) <- writer.clockFault) { writer.publishClockFault(clockFault) }
            } else if (boundClock && let Some(reader) <- (request as PendingPipeRead) &&
                let Some(clockFault) <- reader.clockFault) {
                reader.publishClockFault(clockFault)
            }
            bumpAndNotify()
        }
    }

    /* Wakes the coordinator and records that state changed while it released. */
    private func bumpAndNotify(): Unit {
        generation++
        gate.notifyAll()
    }

    /* ---- shared entry checks ---- */

    /* Pure argument errors precede the execution-context check. */
    private func validateEntry(options: IOOptions): Unit {
        if (let Some(due) <- options.deadline) {
            if (!refEq(due.domain, clockDomain)) {
                throw IllegalArgumentException("Deadline belongs to another clock domain")
            }
        }
        requireIOScope()
    }

    /* Stop class for a request that is about to be accepted, else 0. */
    private func untimedEntryStop(options: IOOptions): Int32 {
        let inherited = options.inheritedKind()
        if (inherited != 0) { return inherited }
        if (options.token.isCancellationRequested) { return IOErrorKind.Cancelled.statusCode }
        0
    }

    private func admissionStop(options: IOOptions, sampledExpiry: ?Bool): Int32 {
        let stopped = untimedEntryStop(options)
        if (stopped != 0) { return stopped }
        let expired = match (sampledExpiry) {
            case Some(value) => value
            case None => if (let Some(due) <- options.deadline) { due <= clock.now() } else { false }
        }
        if (expired) { return IOErrorKind.TimedOut.statusCode }
        0
    }

    /* Sample a bound clock outside both state and result monitors. Recheck
     * the slot and retry only when the observed state changed meanwhile. */
    private func sampleClock(options: IOOptions, hub: StopHub, available: () -> Int32): ?(Int64, ?MonotonicInstant) {
        let (version, needsTime) = synchronized(gate) {
            (generation, available() == 0 && untimedEntryStop(options) == 0 && hub.latched() == 0)
        }
        Some((version, if (needsTime) { Some(clock.now()) } else { None<MonotonicInstant> }))
    }

    private func sampleExpired(sample: ?(Int64, ?MonotonicInstant), options: IOOptions): ?Bool {
        if (let Some((_, instant)) <- sample) { return Some(PipeProgressTime(instant: instant).expired(options.deadline)) }
        None
    }

    private func changedSince(sample: ?(Int64, ?MonotonicInstant)): Bool {
        if (let Some((version, _)) <- sample) { return generation != version }
        false
    }

    private func admittedTime(sample: ?(Int64, ?MonotonicInstant)): PipeProgressTime {
        if (let Some((_, now)) <- sample) { return PipeProgressTime(instant: now) }
        PipeProgressTime()
    }

    private func reserveData<T>(hub: StopHub, options: IOOptions): Operation<T> {
        let cancel = Some({ kind: Int32 => hub.stop(kind) })
        /* StopSession's alarm drives deadline progress. Operation.await must
         * not call a bound clock under its own result monitor. */
        if (boundClock) { return Operation<T>.reserveCarried(cancel, None, None, None) }
        Operation<T>.reserveCarried(cancel, options.deadline, Some(clock), None)
    }

    private func openAdmission<T>(session: StopSession, hub: StopHub, options: IOOptions, op: Operation<T>): Bool {
        if (!boundClock) { session.open(clock, options, { kind => hub.stop(kind) }); return true }
        try {
            session.open(clock, options, { kind => hub.stop(kind) })
            true
        } catch (failure: Exception) { op.finishFailure(failure); false }
          catch (failure: Error) { op.finishError(failure); false }
    }

    /* No slot was claimed. Detach stop sources before publishing the original
     * clock fault. A secondary detach fault cannot replace that fault. */
    private func retireUnclaimed(session: StopSession, key: Object, peer: Object): Unit {
        try { session.withWaitFrame(key, { => let _ = session.releaseResult() }, related: Some(peer)) }
        catch (_: Exception) {} catch (_: Error) {}
    }

    private func activeStop(latched: Int32, session: StopSession, hub: StopHub): Int32 {
        if (latched != 0) { return latched }
        let parent = session.parentKind()
        if (parent != 0 || !boundClock) { return parent }
        hub.latched()
    }

    /* ---- read side ---- */

    func submitRead(destination: Array<Byte>, options: IOOptions): Operation<Int64> {
        validateEntry(options)
        let hub = StopHub()
        let op = reserveData<Int64>(hub, options)
        op.bindWaitKey(readTerm)
        if (destination.size == 0) {
            /* Empty reads prove local liveness only; stops and peer fate do not apply. */
            var refusal: Int32 = 0
            synchronized(gate) { if (readTerm.state != 0) { refusal = IOErrorKind.Closed.statusCode } }
            if (refusal != 0) {
                op.finishFailure(IOException(IOErrorKind.fromStatusCode(refusal), "Reader is closed"))
            } else {
                op.finishValue(0)
            }
            return op
        }
        let request = PendingPipeRead(destination.size, destination, hub, IntReadCompletion(op))
        hub.install({ kind => latchRead(request, kind) })
        admitRead(request, options, op)
        op
    }

    func submitPeek(options: IOOptions): Operation<ByteView> {
        validateEntry(options)
        let hub = StopHub()
        let op = reserveData<ByteView>(hub, options)
        op.bindWaitKey(readTerm)
        let request = PendingPipeRead(0, Array<Byte>(0, repeat: 0), hub, ViewReadCompletion(op))
        request.isPeek = true
        hub.install({ kind => latchRead(request, kind) })
        admitRead(request, options, op)
        op
    }

    func submitReadByte(options: IOOptions): Operation<Option<Byte>> {
        validateEntry(options)
        let hub = StopHub()
        let op = reserveData<Option<Byte>>(hub, options)
        op.bindWaitKey(readTerm)
        let request = PendingPipeRead(0, Array<Byte>(0, repeat: 0), hub, ByteReadCompletion(op))
        request.isByte = true
        hub.install({ kind => latchRead(request, kind) })
        admitRead(request, options, op)
        op
    }

    /*
     * Stop sources are opened before the slot is taken, so a host cancel or an
     * exhausted deadline that arrives while the pipe has data ready still
     * decides the result. Entry order is preserved by what admission checks,
     * not by when it subscribes: Closed, then Busy, then the stop, then data.
     */
    private func readRefusal(): Int32 {
        if (readTerm.state != 0) { return IOErrorKind.Closed.statusCode }
        if (pendingRead.isSome()) { return IOErrorKind.Busy.statusCode }
        0
    }

    private func admitRead<T>(request: PendingPipeRead, options: IOOptions, op: Operation<T>): Unit {
        let session = StopSession(options)
        if (!openAdmission(session, request.hub, options, op)) { return }
        let settled = ArrayList<Releasable>()
        var refusal: Int32 = 0
        while (true) {
            let sample: ?(Int64, ?MonotonicInstant) = try {
                if (boundClock && options.deadline.isSome()) {
                    sampleClock(options, request.hub, readRefusal)
                } else { None<(Int64, ?MonotonicInstant)> }
            } catch (failure: Exception) {
                retireUnclaimed(session, readTerm, writeTerm)
                op.finishFailure(failure)
                return
            } catch (failure: Error) {
                retireUnclaimed(session, readTerm, writeTerm)
                op.finishError(failure)
                return
            }
            let decided = synchronized(gate) {
                if (changedSince(sample)) { false }
                else {
                    refusal = readRefusal()
                    if (refusal == 0) { refusal = admissionStop(options, sampleExpired(sample, options)) }
                    if (refusal == 0) {
                        refusal = if (boundClock) { activeStop(request.stopped, session, request.hub) } else { request.stopped }
                    }
                    if (refusal == 0) {
                        request.session = Some(session)
                        if (boundClock) { request.deadline = options.deadline }
                        pendingRead = Some(request)
                        if (!progressReadLocked(settled, time: admittedTime(sample))) { ensureCoordinator() }
                        bumpAndNotify()
                    }
                    true
                }
            }
            if (decided) { break }
        }
        if (refusal != 0) {
            request.markSettled()
            session.release()
            request.fail(IOException(IOErrorKind.fromStatusCode(refusal), "Read refused"))
        }
        releaseAll(settled)
    }

    private func readNeedsTime(request: PendingPipeRead): Bool {
        if (request.deadline.isSome() && (count > 0 || writeEnd == 1)) { return true }
        if (request.isPeek || count == 0) { return false }
        let last = if (request.isByte) { count == 1 } else { request.destinationSize >= count }
        last && drainNeedsTime()
    }

    /* Settles the active read if it can progress; true when state changed. */
    private func progressReadLocked(settled: ArrayList<Releasable>, time!: PipeProgressTime = PipeProgressTime()): Bool {
        if (let Some(request) <- pendingRead) {
            request.stopped = activeStop(request.stopped, request.session.getOrThrow(), request.hub)
            if (request.stopped == 0 && boundClock && readNeedsTime(request)) {
                if (!time.observed()) { return false }
                if (request.deadline.isSome()) {
                    request.clockFault = time.fault
                    if (time.expired(request.deadline)) { request.stopped = IOErrorKind.TimedOut.statusCode }
                }
            }
            if (request.stopped != 0 || request.clockFault.isSome()) {
                pendingRead = None
                request.markSettled()
                queueRetirement(settled, request)
                bumpAndNotify()
                if (request.stopped != 0) { request.fail(IOException(IOErrorKind.fromStatusCode(request.stopped), "Read stopped")) }
                return true
            }
            if (count == 0) {
                if (writeEnd == 2) {
                    pendingRead = None
                    request.markSettled()
                    queueRetirement(settled, request)
                    bumpAndNotify()
                    request.fail(IOException(IOErrorKind.BrokenPipe, "Writer ended abnormally"))
                    return true
                }
                if (writeEnd == 1) {
                    pendingRead = None
                    request.markSettled()
                    queueRetirement(settled, request)
                    bumpAndNotify()
                    request.complete(0, ByteView.empty, None)
                    return true
                }
                return false
            }
            if (request.isPeek) {
                /*
                 * Zero-copy: producers only append into free space and a
                 * discarded queue stops accepting writes, so this segment stays
                 * intact until the reader's own invalidation action.
                 */
                let run = ring.size - head
                let size = if (count < run) { count } else { run }
                pendingRead = None
                request.markSettled()
                queueRetirement(settled, request)
                bumpAndNotify()
                request.complete(size, ByteView(ring).slice(head, size), None)
                return true
            }
            if (request.isByte) {
                let value = ring[head]
                advanceHead(1, time)
                pendingRead = None
                request.markSettled()
                queueRetirement(settled, request)
                bumpAndNotify()
                request.complete(1, ByteView.empty, Some(value))
                return true
            }
            let want = if (request.destinationSize < count) { request.destinationSize } else { count }
            for (i in 0..want) { request.destination[i] = ring[(head + i) % ring.size] }
            advanceHead(want, time)
            pendingRead = None
            request.markSettled()
            queueRetirement(settled, request)
            bumpAndNotify()
            request.complete(want, ByteView.empty, None)
            return true
        }
        false
    }

    /* Latches a stop onto the request that owns this hub, admitted or not. */
    private func latchRead(request: PendingPipeRead, kind: Int32): Unit {
        synchronized(gate) {
            if (request.stopped == 0) {
                request.stopped = kind
                bumpAndNotify()
            }
        }
    }

    private func advanceHead(amount: Int64, time: PipeProgressTime): Unit {
        head = (head + amount) % ring.size
        count -= amount
        if (count == 0) {
            head = 0
            tail = 0
            if (let Some(request) <- pendingWrite && let Some(drain) <- request.consumption) {
                sealConsumption(request, drain, 0, time: time)
            }
            if (writeEnd != 0) { ring = ReleasedRing }
        }
    }

    private func validateConsume(amount: Int64): Unit {
        if (amount < 0) { throw IllegalArgumentException("Negative consume") }
        if (readTerm.state != 0) { throw IOException(IOErrorKind.Closed, "Reader is closed") }
        if (amount == 0) { return }
        if (pendingRead.isSome()) { throw IOException(IOErrorKind.Busy, "Read slot is busy") }
        if (writeEnd == 2 || readAbandoned) { throw IOException(IOErrorKind.BrokenPipe, "Writer ended abnormally") }
        if (amount > min(count, ring.size - head)) { throw IllegalArgumentException("Consume past the exposed interval") }
    }

    func consume(amount: Int64): Unit {
        while (true) {
            let version = synchronized(gate) {
                validateConsume(amount)
                if (amount == 0) { return }
                if (!boundClock || amount != count || !drainNeedsTime()) {
                    advanceHead(amount, PipeProgressTime())
                    bumpAndNotify()
                    return
                }
                generation
            }
            let time = observeClock()
            synchronized(gate) {
                if (generation == version) {
                    advanceHead(amount, time)
                    bumpAndNotify()
                    return
                }
            }
        }
    }

    /* ---- write side ---- */

    func submitWrite(source: ByteView, options: IOOptions): Operation<Int64> {
        validateEntry(options)
        let hub = StopHub()
        let op = reserveData<Int64>(hub, options)
        op.bindWaitKey(writeTerm)
        if (source.size == 0) {
            var refusal: Int32 = 0
            /* A finished write direction rejects even an empty write. */
            synchronized(gate) {
                if (writeTerm.state != 0 || (writeEnd != 0 && !halfClosing)) { refusal = IOErrorKind.Closed.statusCode }
            }
            if (refusal != 0) {
                op.finishFailure(IOException(IOErrorKind.fromStatusCode(refusal), "Writer is closed"))
            } else {
                op.finishValue(0)
            }
            return op
        }
        let request = PendingPipeWrite(source, hub, IntWriteCompletion(op))
        hub.install({ kind => latchWrite(request, kind) })
        admitWrite(request, options, op)
        op
    }

    func submitWriteByte(value: Byte, options: IOOptions): Operation<Unit> {
        validateEntry(options)
        let hub = StopHub()
        let op = reserveData<Unit>(hub, options)
        op.bindWaitKey(writeTerm)
        /* One byte rides in the request: writeByte never allocates an array. */
        let request = PendingPipeWrite(ByteView.empty, hub, UnitWriteCompletion(op), byte: Some(value))
        request.isByte = true
        hub.install({ kind => latchWrite(request, kind) })
        admitWrite(request, options, op)
        op
    }

    func submitFlush(options: IOOptions): Operation<Unit> {
        validateEntry(options)
        let hub = StopHub()
        let op = reserveData<Unit>(hub, options)
        op.bindWaitKey(writeTerm)
        let request = PendingPipeWrite(ByteView.empty, hub, UnitWriteCompletion(op))
        request.isFlush = true
        hub.install({ kind => latchWrite(request, kind) })
        admitWrite(request, options, op)
        op
    }

    func submitConsumption(options: IOOptions): Operation<Unit> {
        validateEntry(options)
        let hub = StopHub()
        let op = reserveData<Unit>(hub, options)
        op.bindWaitKey(writeTerm)
        let drain = PipeConsumption(op)
        let request = PendingPipeWrite(ByteView.empty, hub, drain, consumption: Some(drain))
        hub.install({ kind => latchWrite(request, kind) })
        admitWrite(request, options, op)
        op
    }

    private func writeRefusal(finishedAllowed: Bool): Int32 {
        if (writeTerm.state != 0 || (writeEnd != 0 && !halfClosing && !finishedAllowed)) {
            return IOErrorKind.Closed.statusCode
        }
        if (pendingWrite.isSome() || halfClosing) { return IOErrorKind.Busy.statusCode }
        0
    }

    private func admitWrite<T>(request: PendingPipeWrite, options: IOOptions, op: Operation<T>): Unit {
        let session = StopSession(options)
        if (!openAdmission(session, request.hub, options, op)) { return }
        let settled = ArrayList<Releasable>()
        var refusal: Int32 = 0
        let noPayload = request.isFlush || request.consumption.isSome()
        while (true) {
            let sample: ?(Int64, ?MonotonicInstant) = try {
                if (boundClock && options.deadline.isSome()) {
                    sampleClock(options, request.hub, { => writeRefusal(noPayload) })
                } else { None<(Int64, ?MonotonicInstant)> }
            } catch (failure: Exception) {
                retireUnclaimed(session, writeTerm, readTerm)
                op.finishFailure(failure)
                return
            } catch (failure: Error) {
                retireUnclaimed(session, writeTerm, readTerm)
                op.finishError(failure)
                return
            }
            let decided = synchronized(gate) {
                if (changedSince(sample)) { false }
                else {
                    refusal = writeRefusal(noPayload)
                    if (refusal == 0) { refusal = admissionStop(options, sampleExpired(sample, options)) }
                    if (refusal == 0) {
                        refusal = if (boundClock) { activeStop(request.stopped, session, request.hub) } else { request.stopped }
                    }
                    if (refusal == 0 && !noPayload && readAbandoned) { refusal = IOErrorKind.BrokenPipe.statusCode }
                    if (refusal == 0) {
                        request.session = Some(session)
                        if (boundClock) { request.deadline = options.deadline }
                        pendingWrite = Some(request)
                        if (!progressWriteLocked(settled, time: admittedTime(sample))) { ensureCoordinator() }
                        bumpAndNotify()
                    }
                    true
                }
            }
            if (decided) { break }
        }
        if (refusal != 0) {
            request.markSettled()
            session.release()
            request.fail(pipeWriteFailure(refusal, "Write refused"))
        }
        releaseAll(settled)
    }

    private func writeNeedsTime(request: PendingPipeWrite): Bool {
        if (request.deadline.isNone()) { return false }
        if (let Some(drain) <- request.consumption) {
            return drain.decision.isNone() && count == 0 && !lostUnread
        }
        request.isFlush || (!readAbandoned && count < ring.size)
    }

    private func drainNeedsTime(): Bool {
        if (let Some(request) <- pendingWrite && let Some(drain) <- request.consumption) {
            return request.deadline.isSome() && drain.decision.isNone() && consumptionStop(request) == 0
        }
        false
    }

    private func progressWriteLocked(settled: ArrayList<Releasable>, time!: PipeProgressTime = PipeProgressTime()): Bool {
        if (let Some(request) <- pendingWrite) {
            if (let Some(drain) <- request.consumption) {
                return progressConsumptionLocked(request, drain, settled, time)
            }
            request.stopped = activeStop(request.stopped, request.session.getOrThrow(), request.hub)
            if (request.stopped == 0 && boundClock && writeNeedsTime(request)) {
                if (!time.observed()) { return false }
                request.clockFault = time.fault
                if (time.expired(request.deadline)) { request.stopped = IOErrorKind.TimedOut.statusCode }
            }
            if (request.stopped != 0 || request.clockFault.isSome()) {
                pendingWrite = None
                request.markSettled()
                queueRetirement(settled, request)
                bumpAndNotify()
                if (request.stopped != 0) { request.fail(pipeWriteFailure(request.stopped, "Write stopped")) }
                return true
            }
            /* A finished direction's flush is a no-op and owes nothing to the peer. */
            if (request.isFlush) {
                pendingWrite = None
                request.markSettled()
                queueRetirement(settled, request)
                bumpAndNotify()
                request.complete(0)
                return true
            }
            if (readAbandoned) {
                pendingWrite = None
                request.markSettled()
                queueRetirement(settled, request)
                bumpAndNotify()
                request.fail(pipeWriteFailure(IOErrorKind.BrokenPipe.statusCode, "Reader abandoned"))
                return true
            }
            if (request.isByte) {
                if (count == ring.size) { return false }
                ring[tail] = request.byte.getOrThrow()
                tail = (tail + 1) % ring.size
                count++
                pendingWrite = None
                request.markSettled()
                queueRetirement(settled, request)
                bumpAndNotify()
                request.complete(1)
                return true
            }
            let room = ring.size - count
            if (room == 0) { return false }
            let accepted = if (request.source.size < room) { request.source.size } else { room }
            for (i in 0..accepted) { ring[(tail + i) % ring.size] = request.source[i] }
            tail = (tail + accepted) % ring.size
            count += accepted
            pendingWrite = None
            request.markSettled()
            queueRetirement(settled, request)
            bumpAndNotify()
            request.complete(accepted)
            return true
        }
        false
    }

    private func consumptionStop(request: PendingPipeWrite): Int32 {
        activeStop(request.stopped, request.session.getOrThrow(), request.hub)
    }

    /* Called at final consumption or actual discard, not a later wake. */
    private func sealConsumption(request: PendingPipeWrite, drain: PipeConsumption, result: Int32,
        time!: PipeProgressTime = PipeProgressTime()): Unit {
        if (drain.decision.isNone()) {
            var stop = consumptionStop(request)
            if (stop == 0 && result == 0 && request.deadline.isSome()) {
                request.clockFault = time.fault
                if (time.expired(request.deadline)) { stop = IOErrorKind.TimedOut.statusCode }
            }
            drain.decision = Some(if (stop == 0) { result } else { stop })
        }
    }

    private func progressConsumptionLocked(request: PendingPipeWrite, drain: PipeConsumption,
        settled: ArrayList<Releasable>, time: PipeProgressTime): Bool {
        if (drain.retiring) { return false }
        if (drain.decision.isNone()) {
            let stop = consumptionStop(request)
            if (stop != 0) { drain.decision = Some(stop) }
            else if (lostUnread) { drain.decision = Some(IOErrorKind.BrokenPipe.statusCode) }
            else if (count == 0) {
                if (request.deadline.isSome() && !time.observed()) { return false }
                sealConsumption(request, drain, 0, time: time)
            }
            else { return false }
        }
        /* The slot stays occupied while stop registrations are being removed. */
        drain.retiring = true
        request.markSettled()
        queueRetirement(settled, request)
        bumpAndNotify()
        true
    }

    private func latchWrite(request: PendingPipeWrite, kind: Int32): Unit {
        synchronized(gate) {
            if (let Some(drain) <- request.consumption && drain.decision.isSome()) { return }
            if (request.stopped == 0) {
                request.stopped = kind
                bumpAndNotify()
            }
        }
    }

    /* ---- terminals ---- */

    /*
     * shutdownWrite takes the ordinary write slot: an in-flight write makes it
     * Busy. Acceptance commits a normal end and keeps queued bytes for readers.
     * The host scope participates so a drain cannot lose this call.
     */
    private func shutdownRefusal(): Int32 {
        let refusal = writeRefusal(true)
        if (refusal != 0) { return refusal }
        if (writeEnd != 0) { return ShutdownFinished }
        0
    }

    func shutdownWrite(options: IOOptions): Operation<Unit> {
        validateEntry(options)
        let hub = StopHub()
        let session = StopSession(options)
        let op = reserveData<Unit>(hub, options)
        if (!openAdmission(session, hub, options, op)) { return op }
        op.bindWaitKey(writeTerm)
        var refusal: Int32 = 0
        while (true) {
            let sample: ?(Int64, ?MonotonicInstant) = try {
                if (boundClock && options.deadline.isSome()) {
                    sampleClock(options, hub, shutdownRefusal)
                } else { None<(Int64, ?MonotonicInstant)> }
            } catch (failure: Exception) {
                retireUnclaimed(session, writeTerm, readTerm)
                op.finishFailure(failure)
                return op
            } catch (failure: Error) {
                retireUnclaimed(session, writeTerm, readTerm)
                op.finishError(failure)
                return op
            }
            let decided = synchronized(gate) {
                if (changedSince(sample)) { false }
                else {
                    refusal = shutdownRefusal()
                    if (refusal == 0) { refusal = admissionStop(options, sampleExpired(sample, options)) }
                    if (refusal == 0) { refusal = hub.latched() }
                    if (refusal == 0) {
                        halfClosing = true
                        writeEnd = 1
                        if (count == 0) { ring = ReleasedRing }
                        bumpAndNotify()
                    }
                    true
                }
            }
            if (decided) { break }
        }
        if (refusal != 0) {
            session.release()
            if (refusal == ShutdownFinished) { op.finishValue(()) }
            else { op.finishFailure(IOException(IOErrorKind.fromStatusCode(refusal), "Shutdown refused")) }
            return op
        }

        var fault = PipeTerminalFault.Healthy
        try { fault = session.withWaitFrame(writeTerm, { => session.quietTerminal() }) }
        catch (error: Exception) { fault = PipeTerminalFault.Failed(error) }
        catch (error: Error) { fault = PipeTerminalFault.Raised(error) }
        if (boundClock) { session.retireTerminal() }
        try {
            synchronized(gate) {
                halfClosing = false
                fault.outcome(0, 0).publish(op)
                bumpAndNotify()
            }
        } finally { if (!boundClock) { session.retireTerminal() } }
        op
    }

    /*
     * Writer close: reject new writes, stop the in-flight one, keep the queue.
     * The first call owns the policy; later calls only add a waiter.
     */
    func closeWriter(options: IOOptions, waiting!: Bool = false): Operation<Unit> {
        validateEntry(options)
        terminate(writeTerm, options, false, waiting)
    }

    func closeReader(options: IOOptions, waiting!: Bool = false): Operation<Unit> {
        validateEntry(options)
        terminate(readTerm, options, false, waiting)
    }

    func abortWriter(waiting!: Bool = false): Operation<Unit> {
        requireIOScope()
        terminate(writeTerm, IOOptions(), true, waiting)
    }

    func abortReader(waiting!: Bool = false): Operation<Unit> {
        requireIOScope()
        terminate(readTerm, IOOptions(), true, waiting)
    }

    private func terminate(term: Terminal, options: IOOptions, fromAbort: Bool, waiting: Bool): Operation<Unit> {
        let op = Operation<Unit>.reserveCarried(
            if (fromAbort) { None } else { Some({ kind => stopSharedClose(term, kind) }) }, None, None, None)
        op.bindWaitKey(term)
        let waiter = CloseWaiter(op, fromAbort)
        let parent = options.inheritedStop()
        let session = StopSession(options)
        synchronized(gate) {
            if (term.state == 2) { op.finishValue(()); return op }
            if (waiting) { rejectCallbackWait(term) }
            if (term.state == 1) {
                /* Do not add an unobservable waiter if storing its parent fails. */
                if (!term.committed && parent.isSome()) {
                    let context = parent.getOrThrow()
                    if (term.joined.isNone()) { term.joined = Some(ArrayList<(StopContext, CloseWaiter)>()) }
                    term.joined.getOrThrow().add((context, waiter))
                }
                term.waiters.add(waiter)
                waiter.fromAbort = fromAbort || term.aborting
                if (fromAbort && !term.committed) { upgradePipeTerminal(term, IOErrorKind.Cancelled.statusCode) }
                return op
            }
            term.waiters.add(waiter)
            term.session = Some(session)
            term.parent = parent
            term.state = 1
            term.aborting = fromAbort
            if (refEq(term, readTerm)) {
                readAbandoned = true
                discardQueueLocked()
            } else if (fromAbort) {
                abnormalEndLocked(term)
            } else if (let Some(request) <- pendingWrite) {
                if (request.stopped == 0) { request.stopped = IOErrorKind.Closed.statusCode }
            }
            bumpAndNotify()
        }

        var registered = false
        var fault = PipeTerminalFault.Healthy
        try {
            session.attachTerminal(requireIOScope(),
                if (fromAbort) { { => () } } else { { => stopSharedClose(term, IOErrorKind.Cancelled.statusCode) } })
            registered = true
            if (!fromAbort) {
                if (let Some(context) <- parent) {
                    let state = context.state()
                    synchronized(gate) {
                        if (let Some(TerminationMode.Abort) <- state.termination) {
                            waiter.fromAbort = true
                            term.aborting = true
                            abnormalEndLocked(term)
                        } else { applyTerminalParent(term, state) }
                    }
                }
                session.withWaitFrame(term, { =>
                    session.watchTerminal(clock, options, { kind => stopSharedClose(term, kind) }, { =>
                        if (let Some(context) <- parent) { observeTerminalParent(term, context) }
                    })
                })
            }
        } catch (error: Exception) { fault = PipeTerminalFault.Failed(error) }
          catch (error: Error) { fault = PipeTerminalFault.Raised(error) }

        let launched = synchronized(gate) {
            term.fault = term.fault.followedBy(fault)
            term.ready = true
            bumpAndNotify()
            try { ensureCoordinator(); true }
            catch (error: Exception) { term.fault = term.fault.followedBy(PipeTerminalFault.Failed(error)); false }
            catch (error: Error) { term.fault = term.fault.followedBy(PipeTerminalFault.Raised(error)); false }
        }
        if (!launched) { driveInline(term) }
        if (!registered) {
            /* No owning registration: return a settled Async result, without throwing it here. */
            try { op.await() } catch (_: Exception) {} catch (_: Error) {}
        }
        op
    }

    private func stopSharedClose(term: Terminal, kind: Int32): Unit {
        synchronized(gate) {
            if (term.state == 1 && !term.committed && !term.aborting && term.stop == 0) {
                term.recordStop(kind)
                bumpAndNotify()
            }
        }
    }

    /* A failed coordinator launch leaves this caller responsible for release. */
    private func driveInline(term: Terminal): Unit {
        while (true) {
            let settled = ArrayList<Releasable>()
            let (before, _, progressed) = driveProgress(settled)
            releaseAll(settled, sharedCoordinator: true)
            finishReadyTerminals()
            synchronized(gate) {
                if (term.state == 2) { return }
                if (!progressed && generation == before) { gate.wait() }
            }
        }
    }

    private func upgradePipeTerminal(term: Terminal, reason: Int32): Unit {
        if (term.aborting) { return }
        term.aborting = true
        term.recordStop(reason)
        abnormalEndLocked(term)
        bumpAndNotify()
    }

    private func applyTerminalParent(term: Terminal, state: StopState): Unit {
        if (term.committed || term.aborting) { return }
        if (let Some(kind) <- state.kind) {
            term.recordStop(kind.statusCode)
        }
        if (let Some(TerminationMode.Abort) <- state.termination) {
            upgradePipeTerminal(term, IOErrorKind.Cancelled.statusCode)
        }
    }

    private func observeTerminalParent(term: Terminal, parent: StopContext, joining!: Option<CloseWaiter> = None): Unit {
        try {
            let state = parent.state()
            synchronized(gate) {
                if (let Some(waiter) <- joining) {
                    if (let Some(TerminationMode.Abort) <- state.termination) { waiter.fromAbort = true }
                }
                applyTerminalParent(term, state)
            }
        } catch (error: Exception) {
            synchronized(gate) { if (!term.committed) { term.fault = term.fault.followedBy(PipeTerminalFault.Failed(error)) } }
        } catch (error: Error) {
            synchronized(gate) { if (!term.committed) { term.fault = term.fault.followedBy(PipeTerminalFault.Raised(error)) } }
        }
    }

    /*
     * Abnormal write end: only effective before a normal end is committed.
     * Discards the queue, fails pending readers, and stops an in-flight write.
     */
    private func abnormalEndLocked(term: Terminal): Unit {
        if (!refEq(term, writeTerm)) { return }
        if (writeEnd == 0) {
            writeEnd = 2
            count = 0
            head = 0
            tail = 0
            ring = ReleasedRing
            if (let Some(request) <- pendingRead) {
                if (request.stopped == 0) { request.stopped = IOErrorKind.BrokenPipe.statusCode }
            }
        }
        if (let Some(request) <- pendingWrite) {
            if (request.stopped == 0) { request.stopped = IOErrorKind.Closed.statusCode }
        }
    }

    /* Discards the logical queue; published peek views keep their own bytes. */
    private func discardQueueLocked(): Unit {
        if (count != 0) { lostUnread = true }
        count = 0
        head = 0
        tail = 0
        ring = ReleasedRing
        if (let Some(request) <- pendingRead) {
            if (request.stopped == 0) { request.stopped = IOErrorKind.Closed.statusCode }
        }
        if (let Some(request) <- pendingWrite) {
            if (let Some(drain) <- request.consumption) {
                if (lostUnread) { sealConsumption(request, drain, IOErrorKind.BrokenPipe.statusCode) }
            } else if (request.stopped == 0) { request.stopped = IOErrorKind.BrokenPipe.statusCode }
        }
    }

    private func finishReadyTerminals(): Bool {
        let reader = finishTerminal(readTerm, reading: true)
        let writer = finishTerminal(writeTerm, reading: false)
        reader || writer
    }

    private func finishTerminal(term: Terminal, reading!: Bool): Bool {
        let session = synchronized(gate) {
            let busy = if (reading) { pendingRead.isSome() } else { pendingWrite.isSome() || halfClosing }
            if (!term.ready || term.finishing || busy || term.retiringRequests != 0) { return false }
            term.finishing = true
            term.session.getOrThrow()
        }
        if (let Some(parent) <- term.parent) { observeTerminalParent(term, parent) }
        var next: Int64 = 0
        while (true) {
            let join = synchronized(gate) {
                if (let Some(joins) <- term.joined) {
                    if (next < joins.size) { Some(joins[next]) }
                    else { commitTerminalEnd(term, reading); Option<(StopContext, CloseWaiter)>.None }
                } else { commitTerminalEnd(term, reading); Option<(StopContext, CloseWaiter)>.None }
            }
            if (let Some((parent, waiter)) <- join) {
                observeTerminalParent(term, parent, joining: Some(waiter))
                next++
            } else { break }
        }
        var releaseFault = PipeTerminalFault.Healthy
        let peer: Object = if (reading) { writeTerm } else { readTerm }
        try { releaseFault = session.withWaitFrame(term, { => session.quietTerminal() }, related: Some(peer)) }
        catch (error: Exception) { releaseFault = PipeTerminalFault.Failed(error) }
        catch (error: Error) { releaseFault = PipeTerminalFault.Raised(error) }
        if (boundClock) { session.retireTerminal() }
        try {
            synchronized(gate) {
                term.state = 2
                let faults = term.fault.followedBy(releaseFault)
                let abort = faults.outcome(0, 0)
                let close = if (term.stop == 0) { abort } else { faults.outcome(term.stop, term.stopAfter) }
                for (waiter in term.waiters) { waiter.settle(close, abort) }
                term.waiters.clear()
                term.session = None
                term.parent = None
                term.joined = None
                term.fault = PipeTerminalFault.Healthy
                bumpAndNotify()
            }
        } finally { if (!boundClock) { session.retireTerminal() } }
        true
    }

    private func commitTerminalEnd(term: Terminal, reading: Bool): Unit {
        if (!reading && writeEnd == 0) {
            writeEnd = 1
            if (count == 0) { ring = ReleasedRing }
        }
        term.committed = true
        bumpAndNotify()
    }

    /* ---- endpoint visibility ---- */

    func readerIsClosed(): Bool { synchronized(gate) { readTerm.state == 2 } }
    func writerIsClosed(): Bool { synchronized(gate) { writeTerm.state == 2 } }
    func queuedBytes(): Int64 { synchronized(gate) { count } }

    @When[test]
    func retainedCapacityForTest(): Int64 { synchronized(gate) { ring.size } }
}

/* Routes a stop to one request and remembers one that arrives first. */
class StopHub {
    private let gate = Monitor()
    private var pending: Int32 = 0
    private var action: Option<(Int32) -> Unit> = None

    func install(latch: (Int32) -> Unit): Unit {
        let replay = synchronized(gate) {
            action = Some(latch)
            pending
        }
        if (replay != 0) { latch(replay) }
    }

    func latched(): Int32 { synchronized(gate) { pending } }

    func stop(kind: Int32): Unit {
        let target = synchronized(gate) {
            if (pending == 0) { pending = kind }
            action
        }
        if (let Some(latch) <- target) { latch(kind) }
    }
}

/* One accepted read request; mutable fields change only under the pipe lock. */
class PendingPipeRead <: Releasable {
    let destinationSize: Int64
    let destination: Array<Byte>
    let hub: StopHub
    var session: Option<StopSession> = None
    var isPeek = false
    var isByte = false
    var stopped: Int32 = 0
    var deadline: ?MonotonicInstant = None
    var clockFault: ?PipeTerminalFault = None

    private let result: PipeReadCompletion
    private let gate = Monitor()
    private var settled = false

    init(destinationSize: Int64, destination: Array<Byte>, hub: StopHub, result: PipeReadCompletion) {
        this.destinationSize = destinationSize
        this.destination = destination
        this.hub = hub
        this.result = result
    }

    func isSettled(): Bool { synchronized(gate) { settled } }
    func markSettled(): Unit { synchronized(gate) { settled = true } }

    public func release(key: Object, related: ?Object): PipeTerminalFault {
        if (let Some(active) <- synchronized(gate) { let s = session; session = None; s }) {
            return active.withWaitFrame(key, { => active.releaseResult() }, related: related)
        }
        PipeTerminalFault.Healthy
    }

    func fail(error: IOException): Unit { result.fail(error) }
    func publishClockFault(fault: PipeTerminalFault): Unit { result.publishClockFault(fault) }
    func complete(n: Int64, view: ByteView, byte: Option<Byte>): Unit { result.complete(n, view, byte) }
}

/* One accepted write request. */
class PendingPipeWrite <: Releasable {
    let source: ByteView
    let byte: Option<Byte>
    let hub: StopHub
    var session: Option<StopSession> = None
    let consumption: ?PipeConsumption
    var isByte = false
    var isFlush = false
    var stopped: Int32 = 0
    var deadline: ?MonotonicInstant = None
    var clockFault: ?PipeTerminalFault = None

    private let result: PipeWriteCompletion
    private let gate = Monitor()
    private var settled = false

    init(source: ByteView, hub: StopHub, result: PipeWriteCompletion, byte!: Option<Byte> = None,
        consumption!: ?PipeConsumption = None) {
        this.source = source
        this.byte = byte
        this.hub = hub
        this.result = result
        this.consumption = consumption
    }

    func isSettled(): Bool { synchronized(gate) { settled } }
    func markSettled(): Unit { synchronized(gate) { settled = true } }

    public func release(key: Object, related: ?Object): PipeTerminalFault {
        if (let Some(active) <- synchronized(gate) { let s = session; session = None; s }) {
            return active.withWaitFrame(key, { => active.releaseResult() }, related: related)
        }
        PipeTerminalFault.Healthy
    }

    func fail(error: IOException): Unit { result.fail(error) }
    func publishClockFault(fault: PipeTerminalFault): Unit { result.publishClockFault(fault) }
    func complete(n: Int64): Unit { result.complete(n) }
}

/* One barrier owns the existing write slot; the queue stores no new bytes. */
class PipeConsumption <: PipeWriteCompletion {
    private let operation: Operation<Unit>
    var decision: ?Int32 = None
    var retiring = false

    init(operation: Operation<Unit>) { this.operation = operation }

    public func complete(_: Int64): Unit { operation.finishValue(()) }
    public func fail(error: IOException): Unit { operation.finishFailure(error) }
    public func publishClockFault(fault: PipeTerminalFault): Unit { fault.publishFailure(operation) }

    func publish(fault: PipeTerminalFault): Unit {
        let stop = decision.getOrThrow()
        match (fault) {
            case PipeTerminalFault.Healthy =>
                if (stop == 0) { complete(0) }
                else { fail(pipeWriteFailure(stop, "Pipe consumption interrupted")) }
            case _ => fault.outcome(stop, 0).publish(operation)
        }
    }
}

/* BrokenPipe in a selected write/consumption stop comes only from this
 * pipe's abandoned reader, not from an injected clock or detach callback. */
private func pipeWriteFailure(status: Int32, message: String): IOException {
    let kind = IOErrorKind.fromStatusCode(status)
    if (kind == IOErrorKind.BrokenPipe) { return IOException(kind, 0, IOFailureReason.PipeReadAbandoned) }
    IOException(kind, message)
}

/*
 * Result adapters: each owns one public Operation and forwards only the shape
 * its caller asked for, so `await` never recomputes anything from live state.
 */
interface PipeReadCompletion {
    func complete(n: Int64, view: ByteView, byte: Option<Byte>): Unit
    func fail(error: IOException): Unit
    func publishClockFault(fault: PipeTerminalFault): Unit
}

class IntReadCompletion <: PipeReadCompletion {
    private let operation: Operation<Int64>
    init(operation: Operation<Int64>) { this.operation = operation }
    public func complete(n: Int64, view: ByteView, byte: Option<Byte>): Unit { operation.finishValue(n) }
    public func fail(error: IOException): Unit { operation.finishFailure(error) }
    public func publishClockFault(fault: PipeTerminalFault): Unit { fault.publishFailure(operation) }
}

class ViewReadCompletion <: PipeReadCompletion {
    private let operation: Operation<ByteView>
    init(operation: Operation<ByteView>) { this.operation = operation }
    public func complete(n: Int64, view: ByteView, byte: Option<Byte>): Unit { operation.finishValue(view) }
    public func fail(error: IOException): Unit { operation.finishFailure(error) }
    public func publishClockFault(fault: PipeTerminalFault): Unit { fault.publishFailure(operation) }
}

class ByteReadCompletion <: PipeReadCompletion {
    private let operation: Operation<Option<Byte>>
    init(operation: Operation<Option<Byte>>) { this.operation = operation }
    public func complete(n: Int64, view: ByteView, byte: Option<Byte>): Unit { operation.finishValue(byte) }
    public func fail(error: IOException): Unit { operation.finishFailure(error) }
    public func publishClockFault(fault: PipeTerminalFault): Unit { fault.publishFailure(operation) }
}

interface PipeWriteCompletion {
    func complete(n: Int64): Unit
    func fail(error: IOException): Unit
    func publishClockFault(fault: PipeTerminalFault): Unit
}

class IntWriteCompletion <: PipeWriteCompletion {
    private let operation: Operation<Int64>
    init(operation: Operation<Int64>) { this.operation = operation }
    public func complete(n: Int64): Unit { operation.finishValue(n) }
    public func fail(error: IOException): Unit { operation.finishFailure(error) }
    public func publishClockFault(fault: PipeTerminalFault): Unit { fault.publishFailure(operation) }
}

class UnitWriteCompletion <: PipeWriteCompletion {
    private let operation: Operation<Unit>
    init(operation: Operation<Unit>) { this.operation = operation }
    public func complete(n: Int64): Unit { operation.finishValue(()) }
    public func fail(error: IOException): Unit { operation.finishFailure(error) }
    public func publishClockFault(fault: PipeTerminalFault): Unit { fault.publishFailure(operation) }
}
