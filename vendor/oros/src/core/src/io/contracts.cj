package oros.io

import oros.bytes.ByteView
import oros.time.{Clock, MonotonicInstant, WakeToken}
import oros.concurrent.*
import std.collection.ArrayList
import std.deriving.Derive
import std.sync.Monitor

func requireIOScope(): TaskScope {
    if (let Some(current) <- TaskScope.current()) { return current }
    throw IllegalStateException("No registered Oros task scope")
}

/** 跨提供方的 I/O 失败分类；用状态码交换，勿依赖声明顺序。 */
@Derive[Equatable, ToString]
public enum IOErrorKind {
    /** 资源或请求方向已不再接受操作。 */
    | Closed
    /** 精确读取尚未填满目标就遇到 EOF。 */
    | UnexpectedEof
    /** 非空整写过程中下层未接受任何字节。 */
    | WriteZero
    /** 输入格式非法，如 UTF-8 序列损坏。 */
    | InvalidData
    /** 超出请求限额或进度的可表示范围。 */
    | LimitExceeded
    /** 底层操作被中断。 */
    | Interrupted
    /** 绝对截止时间到期且超时赢得停止裁决。 */
    | TimedOut
    /** 调用方、作用域或操作本身请求的取消胜出。 */
    | Cancelled
    /** 互斥槽或准入配额暂不可用。 */
    | Busy
    /** 对端已放弃对应方向，传输无法继续。 */
    | BrokenPipe
    /** 先前的失败已使本层不能继续处理数据。 */
    | Faulted
    /** 未映射到专用类别的失败，包括未分类的原生错误。 */
    | Other

    /* Stable provider completion codes, independent of enum declaration order. */
    /**
     * 将失败类别编码为稳定的提供方状态码。
     *
     * @return 对应的负整数；零保留给成功。
     */
    public prop statusCode: Int32 {
        get() {
            match (this) {
                case Cancelled => -1
                case TimedOut => -2
                case Closed => -3
                case Busy => -4
                case Other => -5
                case UnexpectedEof => -6
                case WriteZero => -7
                case InvalidData => -8
                case LimitExceeded => -9
                case Interrupted => -10
                case BrokenPipe => -11
                case Faulted => -12
            }
        }
    }

    /* Classify a failure, not a successful completion. Native errno and
     * unknown provider codes are Other; the completion retains the raw code. */
    /**
     * 把非零完成状态归入 I/O 失败类别。
     *
     * @param status 提供方的原始失败状态码。
     * @return 已知负码对应的类别；原生正码和未知码归入 Other。
     * @throws IllegalArgumentException 状态为零。
     */
    public static func fromStatusCode(status: Int32): IOErrorKind {
        match (status) {
            case -1 => Cancelled
            case -2 => TimedOut
            case -3 => Closed
            case -4 => Busy
            case -5 => Other
            case -6 => UnexpectedEof
            case -7 => WriteZero
            case -8 => InvalidData
            case -9 => LimitExceeded
            case -10 => Interrupted
            case -11 => BrokenPipe
            case -12 => Faulted
            case 0 => throw IllegalArgumentException("Success is not an I/O error")
            case _ => Other
        }
    }
}

/** 提供方对主失败来源的进一步区分，不代替错误类别。 */
@Derive[Equatable, ToString]
public enum IOFailureReason {
    /** 连接被对端重置。 */
    | SocketReset
    /** 套接字写方向发生断管。 */
    | SocketBrokenPipe
    /** 内存管道的读端主动放弃消费。 */
    | PipeReadAbandoned
    /* An owned graceful terminal retired its application read, not peer EOF
     * or a lower transport closing independently. Carries no application bytes. */
    /** 本地正常终结收回应用读请求，未传输应用字节；不代表对端 EOF。 */
    | LocalReadRetired
    /* A provider classified the returned file acquisition itself. Caller
     * clock and cancellation plumbing failures do not acquire this provenance. */
    /** 提供方确认失败发生在文件获取本身，不含调用方时钟和取消通知故障。 */
    | FileAcquisition
}

/** 带精确字节进度的 I/O 失败。重试前应跳过已交付或已接受的前缀，不能把各级原因的进度相加。 */
public open class IOException <: Exception {
    private let kindValue: IOErrorKind
    /**
     * 区分停止、数据错误和资源状态等主失败。
     *
     * @return 此次裁决选定的 I/O 类别。
     */
    public prop kind: IOErrorKind { get() { kindValue } }
    /**
     * 标明本次失败前已完成的传输。
     *
     * @return 以当前调用边界计的非负字节数。
     */
    public let transferred: Int64
    /**
     * 保留下层报告的原生故障信息。
     *
     * @return 原生状态码；未提供时为零。
     */
    public let nativeStatus: Int32
    /**
     * 定位主失败的具体来源。
     *
     * @return 提供方给出的分类证据；未知时为 None。
     */
    public let failureReason: ?IOFailureReason
    private let causeSnapshot: Array<Exception>

    /**
     * 按记录顺序查看关联异常。
     *
     * @return 原因数组的浅拷贝，修改数组不影响本异常。
     */
    public prop causes: Array<Exception> {
        get() { causeSnapshot.clone() }
    }

    /**
     * 用类别、进度和可选原生状态记录失败。
     *
     * @param kind 主失败的 I/O 类别。
     * @param transferred 当前边界已经完成的非负字节数。
     * @param nativeStatus 底层原生状态码，未指定时为零。
     * @param causes 按记录顺序排列的原因数组，保存引用的浅拷贝，默认为空。
     * @throws IllegalArgumentException 字节进度为负。
     */
    public init(kind: IOErrorKind, transferred: Int64, nativeStatus!: Int32 = 0, causes!: Array<Exception> = []) {
        this(kind, transferred, nativeStatus, causes, kind.statusCode)
    }

    /**
     * 在失败记录中同时保留主失败的来源。
     *
     * @param kind 主失败的 I/O 类别。
     * @param transferred 当前边界已经完成的非负字节数。
     * @param reason 提供方确认的主失败来源。
     * @param nativeStatus 底层原生状态码，未指定时为零。
     * @param causes 按记录顺序排列的原因数组，保存引用的浅拷贝，默认为空。
     * @throws IllegalArgumentException 字节进度为负。
     */
    public init(kind: IOErrorKind, transferred: Int64, reason: IOFailureReason,
        nativeStatus!: Int32 = 0, causes!: Array<Exception> = []) {
        this(kind, transferred, nativeStatus, causes, kind.statusCode, reason: Some(reason))
    }

    init(kind: IOErrorKind, transferred: Int64, nativeStatus: Int32, causes: Array<Exception>, status: Int32,
        reason!: ?IOFailureReason = None) {
        super("I/O status ${status}, transferred ${transferred}, native status ${nativeStatus}")
        if (transferred < 0) { throw IllegalArgumentException("Negative I/O progress") }
        this.kindValue = kind
        this.transferred = transferred
        this.nativeStatus = nativeStatus
        this.failureReason = reason
        this.causeSnapshot = causes.clone()
    }

    /* Descriptive form used by tools and higher layers; progress is the count. */
    /**
     * 用说明文字描述失败，原生状态记为零。
     *
     * @param kind 主失败的 I/O 类别。
     * @param message 要随状态和进度显示的失败说明。
     * @param transferred 当前边界已经完成的非负字节数，默认为零。
     * @param causes 按记录顺序排列的原因数组，保存引用的浅拷贝，默认为空。
     * @throws IllegalArgumentException 字节进度为负。
     */
    public init(kind: IOErrorKind, message: String, transferred!: Int64 = 0, causes!: Array<Exception> = []) {
        super("I/O status ${kind.statusCode}, transferred ${transferred}: ${message}")
        if (transferred < 0) { throw IllegalArgumentException("Negative I/O progress") }
        this.kindValue = kind
        this.transferred = transferred
        this.nativeStatus = 0
        this.failureReason = None
        this.causeSnapshot = causes.clone()
    }

    /**
     * 按外层进度重建失败，以当前异常为唯一原因。
     *
     * @param transferred 当前边界已经完成的非负字节数。
     * @return 保留类别、原生状态和来源证据的新异常。
     * @throws IllegalArgumentException 字节进度为负。
     */
    public func rebasedTransfer(transferred: Int64): IOException {
        rebasedTransfer(transferred, [this])
    }

    /**
     * 按外层进度和指定原因重建失败。
     *
     * @param transferred 当前边界已经完成的非负字节数。
     * @param causes 按记录顺序排列的原因数组，保存引用的浅拷贝。
     * @return 保留类别、原生状态和来源证据的新异常。
     * @throws IllegalArgumentException 字节进度为负。
     */
    public func rebasedTransfer(transferred: Int64, causes: Array<Exception>): IOException {
        if (let Some(expired) <- (this as DeadlineExpired)) {
            return DeadlineExpired(expired.witness, transferred, nativeStatus, causes)
        }
        IOException(kind, transferred, nativeStatus, causes, kind.statusCode, reason: failureReason)
    }
}

class DeadlineWitness {}

class DeadlineExpired <: IOException {
    let witness: DeadlineWitness

    init(witness: DeadlineWitness, transferred: Int64, nativeStatus: Int32, causes: Array<Exception>) {
        super(IOErrorKind.TimedOut, transferred, nativeStatus: nativeStatus, causes: causes)
        this.witness = witness
    }
}

/*
 * Failure of a copy tool: the target accepted `writtenBytes`, while
 * `readBytes - writtenBytes` bytes were taken from the source but not accepted.
 * `pending` holds exactly that suffix.
 */
/** 复制中止时分别报告源和目标进度；继承的 transferred 等于 writtenBytes。 */
public class CopyException <: IOException {
    /**
     * 统计从源端实际取走的数据。
     *
     * @return 含待写后缀在内的累计字节数。
     */
    public let readBytes: Int64
    /**
     * 统计目标已接受的数据。
     *
     * @return 可跳过的累计前缀字节数。
     */
    public let writtenBytes: Int64
    /**
     * 保留已读但目标尚未接受的连续后缀。
     *
     * @return 长度为 readBytes 减 writtenBytes 的视图，不受调用方复用工作区影响。
     */
    public let pending: ByteView

    init(kind: IOErrorKind, message: String, readBytes!: Int64, writtenBytes!: Int64, pending!: ByteView,
        causes!: Array<Exception> = []) {
        super(kind, message, transferred: writtenBytes, causes: causes)
        this.readBytes = readBytes
        this.writtenBytes = writtenBytes
        this.pending = pending
    }
}

/** 组合一次调用的取消令牌和单调时钟截止时间。默认无显式限制，仍可受宿主作用域或父操作停止约束。 */
public struct IOOptions {
    /**
     * 观察调用方传入的取消信号。
     *
     * @return 显式取消令牌，不代表全部继承停止源。
     */
    public let token: CancellationToken
    /**
     * 给出各层共享的绝对时间预算。
     *
     * @return 单调时刻；None 表示没有截止时间。
     */
    public let deadline: Option<MonotonicInstant>
    private let parentStop: Option<StopContext>
    let deadlineWitness: ?DeadlineWitness

    /**
     * 创建可向下层传递的停止选项。
     *
     * @param token 显式取消令牌，默认 CancellationToken.none。
     * @param deadline 可选的绝对单调时刻，默认 None。
     */
    public init(token!: CancellationToken = CancellationToken.none, deadline!: Option<MonotonicInstant> = None) {
        this.token = token
        this.deadline = deadline
        this.parentStop = None
        this.deadlineWitness = None
    }

    private init(token: CancellationToken, due: Option<MonotonicInstant>, stop: Option<StopContext>,
        witness!: ?DeadlineWitness = None) {
        this.token = token
        this.deadline = due
        this.parentStop = stop
        this.deadlineWitness = witness
    }

    /**
     * 为本截止时间启用来源跟踪，供支持该协议的提供方标记超时。
     *
     * @return 带跟踪身份的选项；无截止时间或已跟踪时保持原值。
     */
    public func trackingDeadline(): IOOptions {
        if (deadline.isNone() || deadlineWitness.isSome()) { return this }
        IOOptions(token, deadline, parentStop, witness: Some(DeadlineWitness()))
    }

    /**
     * 判断主失败是否由本次跟踪的截止时间直接触发。
     *
     * @param error 待核对的 I/O 失败。
     * @return 仅当来源身份吻合时为真，不递归搜索原因链。
     */
    public func deadlineCaused(error: IOException): Bool {
        if (let Some(own) <- deadlineWitness && let Some(failure) <- (error as DeadlineExpired)) {
            return refEq(own, failure.witness)
        }
        false
    }

    /**
     * 在提供方确认截止时间提议胜出后，将来源附到最终超时结果。
     *
     * @param proof 在停止源采样的超时证据，不能用交付时刻代替。
     * @param result 停止仲裁后的主失败。
     * @return 证据匹配且结果为 TimedOut 时保留其进度、原生码与原因并附上来源，否则返回原结果。
     */
    public func projectDeadlineFailure(proof: IOException, result: IOException): IOException {
        if (result.kind == IOErrorKind.TimedOut && deadlineCaused(proof) && let Some(witness) <- deadlineWitness) {
            return DeadlineExpired(witness, result.transferred, result.nativeStatus, result.causes)
        }
        result
    }

    /**
     * 为提供方安排一次到期提议；唤醒不代表超时已胜出。
     *
     * @param clock 与截止时间同域、负责安排唤醒的单调时钟。
     * @param onDue 收到到期提议的回调，已跟踪时携带证明，否则收到 None。
     * @return 用于撤销唤醒的凭据；未设置截止时间时为 None。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     */
    public func scheduleProviderDeadline(clock: Clock, onDue: (?IOException) -> Unit): ?WakeToken {
        if (let Some(due) <- deadline) {
            let proof = if (let Some(witness) <- deadlineWitness) {
                Some<IOException>(DeadlineExpired(witness, 0, 0, []))
            } else { None<IOException> }
            return Some(clock.scheduleWake(due, { => onDue(proof) }))
        }
        None
    }

    /* A protocol may tighten the caller's absolute budget, but may neither
     * extend it nor detach the provider's inherited stop on the child call. */
    /**
     * 收紧绝对截止时间，保留取消和继承停止。
     *
     * @param candidate 拟采用的绝对单调时刻。
     * @return 采用较早时刻的选项；已有截止时间不晚时保持原值。
     * @throws IllegalArgumentException 两个时刻的时钟域不同。
     */
    public func withEarlierDeadline(candidate: MonotonicInstant): IOOptions {
        if (let Some(current) <- deadline) {
            if (current <= candidate) { return this }
        }
        IOOptions(token, Some(candidate), parentStop)
    }

    /* Relative budgets are converted once, not restarted on every child I/O. */
    /**
     * 把相对时长一次换算为绝对截止时间，不延长已有预算。
     *
     * @param duration 从当前时刻起允许的时长，零表示立即到期。
     * @param clock 用于核对截止时间或采样当前时刻的单调时钟。
     * @return 后续各层可共用的限时选项。
     * @throws IllegalArgumentException 时长为负或已有截止时间与时钟不同域。
     */
    public func withTimeout(duration: Duration, clock: Clock): IOOptions {
        if (duration < Duration.Zero) { throw IllegalArgumentException("Negative I/O timeout") }
        let now = clock.now()
        if (let Some(parent) <- deadline) {
            if (parent <= now || duration >= parent - now) {
                checkChain(clock)
                return this
            }
        }
        let child = IOOptions(token, Some(now + duration), parentStop)
        child.checkChain(clock)
        child
    }

    /**
     * 按指定时钟计算剩余预算。
     *
     * @param clock 用于核对截止时间或采样当前时刻的单调时钟。
     * @return 无截止时间时为 None；已过期时为零时长。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     */
    public func remainingTime(clock: Clock): ?Duration {
        if (let Some(due) <- deadline) {
            let now = clock.now()
            checkChain(clock)
            return Some(if (due <= now) { Duration.Zero } else { due - now })
        }
        None
    }

    private func checkChain(clock: Clock): Unit {
        if (let Some(chain) <- (clock as ChainClock)) { chain.checkMembers(this) }
    }

    func withParentStop(parent: StopContext): IOOptions {
        IOOptions(token, deadline, Some(parent), witness: deadlineWitness)
    }

    /* Narrow module composition: the replacement must convey the original
     * cancellation. The caller cannot manufacture or erase an inherited stop. */
    /**
     * 为模块内组合替换令牌，保留截止时间和继承停止。
     *
     * @param replacement 必须继续传递原取消信号的令牌。
     * @return 使用替代令牌的派生选项。
     */
    protected func withToken(replacement: CancellationToken): IOOptions {
        IOOptions(replacement, deadline, parentStop, witness: deadlineWitness)
    }

    /**
     * 同步执行回调，期间任一令牌取消都转发到合并令牌；退出前注销并等待两路通知结束。
     *
     * @param owner 额外接入的资源所有者令牌。
     * @param body 仅在本次调用内使用合并选项的回调。
     * @return 回调的返回值；回调失败向外传播。
     */
    public func withAdditionalCancellation<T>(owner: CancellationToken, body: (IOOptions) -> T): T {
        withAdditionalCancellation(owner, body, duringNotify: { action => action() })
    }

    /**
     * 同步执行回调，期间任一令牌取消都转发到合并令牌；退出前注销并等待两路通知结束。通知保护可在订阅时内联执行，两路可并发。
     *
     * @param owner 额外接入的资源所有者令牌。
     * @param body 仅在本次调用内使用合并选项的回调。
     * @param duringNotify 同步执行通知动作恰好一次，不保留动作、不替换异常，也不等待自身退役。
     * @return 回调的返回值；回调失败向外传播。
     */
    public func withAdditionalCancellation<T>(owner: CancellationToken, body: (IOOptions) -> T,
        duringNotify!: (() -> Unit) -> Unit): T {
        let joined = CancellationSource()
        let notify = { => duringNotify(joined.cancel) }
        let caller = token.subscribe(notify)
        try {
            let extra = owner.subscribe(notify)
            try { body(withToken(joined.token)) } finally { extra.unsubscribe() }
        } finally { caller.unsubscribe() }
    }

    /**
     * 同步合并两路取消、继承停止及较早截止时间。双方均有明确继承停止时，调用方优先于附加方，两者均优先于单独的禁止排空、令牌取消及到期。
     *
     * @param attachment 附加资源施加的预算与停止源。
     * @param clock 用于核对截止时间或采样当前时刻的单调时钟。
     * @param body 接收派生选项的回调，不能把选项带出本次调用。
     * @return 同步回调的结果。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     */
    public func withAdditionalBudget<T>(attachment: IOOptions, clock: Clock, body: (IOOptions) -> T): T {
        checkClock(clock)
        attachment.checkClock(clock)
        let selected = if (let Some(due) <- attachment.deadline) {
            if (let Some(current) <- deadline && current <= due) { this } else { attachment }
        } else { this }
        let inherited = joinedStopParents(parentStop, attachment.parentStop)
        IOOptions(token, selected.deadline, inherited, witness: selected.deadlineWitness)
            .withAdditionalCancellation(attachment.token, body)
    }

    func inheritedStop(): Option<StopContext> { parentStop }

    /**
     * 检查父操作的停止状态，不采样本地令牌或时间。
     *
     * @param ignoreNoDrain 是否忽略单独的禁止排空信号，默认 false。
     * @return 继承的停止码；仅禁止排空时默认映射为 Closed，无停止时为零。
     */
    protected func inheritedKind(ignoreNoDrain!: Bool = false): Int32 {
        if (let Some(parent) <- parentStop) { return inheritedStopKind(parent, ignoreNoDrain: ignoreNoDrain) }
        0
    }

    func inheritedNoDrain(): Bool {
        if (let Some(parent) <- parentStop) { return parent.state().forbidsDrain }
        false
    }

    func inheritedAbort(): Bool {
        if (let Some(parent) <- parentStop) { return isAbortStop(parent) }
        false
    }

    /**
     * 校验截止时间的时钟域；链式输入还会校验各成员。
     *
     * @param clock 用于核对截止时间或采样当前时刻的单调时钟。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     */
    public func checkClock(clock: Clock): Unit {
        if (let Some(due) <- deadline) {
            if (!refEq(due.domain, clock.now().domain)) {
                throw IllegalArgumentException("Deadline belongs to another clock domain")
            }
            checkChain(clock)
        }
    }

    /* Synchronous entry check for protocol stages. Never cancels a request
     * or implies that a previously admitted request has retired. */
    /**
     * 同步检查当前步骤能否开始；不取消既有请求，也不证明请求已退役。
     *
     * @param clock 用于核对截止时间或采样当前时刻的单调时钟。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IOException 继承停止、令牌或作用域取消、截止时间到期。
     */
    public func checkActive(clock: Clock): Unit {
        checkActiveInScope(clock, TaskScope.current())
    }

    /**
     * 按注册时的作用域核实跟踪截止时间，仅在此截止时间确实导致超时时通知。
     *
     * @param clock 与截止时间同域、负责安排唤醒的单调时钟。
     * @param onExpiry 接收带来源证据的超时异常。
     * @param duringWake 同步且仅执行一次核验与通知动作，不保留动作；默认直接调用。
     * @return 唤醒凭据；未跟踪时为 None。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     */
    public func scheduleTrackedDeadline(clock: Clock, onExpiry: (IOException) -> Unit,
        duringWake!: (() -> Unit) -> Unit = { action => action() }): ?WakeToken {
        if (deadlineWitness.isNone()) { return None }
        checkClock(clock)
        let owner = TaskScope.current()
        let ownerOptions = this
        let authenticate = { =>
            try { ownerOptions.checkActiveInScope(clock, owner) }
            catch (failure: IOException) {
                if (ownerOptions.deadlineCaused(failure)) { onExpiry(failure) }
            }
        }
        let wake = IoDeadlineWake({ => duringWake(authenticate) })
        var installed = false
        try { wake.install(clock, deadline.getOrThrow()); installed = true }
        finally { if (!installed) { wake.cancelWake() } }
        Some(wake)
    }

    private func checkActiveInScope(clock: Clock, owner: ?TaskScope): Unit {
        let kind = if (let Some(due) <- deadline) {
            checkChain(clock)
            let checked = clock.now()
            if (!refEq(due.domain, checked.domain)) {
                throw IllegalArgumentException("Deadline belongs to another clock domain")
            }
            if (let Some(parent) <- parentStop) {
                let inherited = stopDecision(parent)
                let kind = inherited.kindCode()
                if (kind != 0) { throw inherited.failure(kind, 0) }
            }
            // A parent state read can take time. Sample expiry afterward, then
            // read directly published caller/scope stops instead of notifications.
            let now = if (parentStop.isSome() && due > checked) { clock.now() } else { checked }
            let requested = callerStopStatus(owner)
            if (requested != 0) { requested }
            else if (due <= now) {
                if (let Some(witness) <- deadlineWitness) { throw DeadlineExpired(witness, 0, 0, []) }
                IOErrorKind.TimedOut.statusCode
            }
            else { 0i32 }
        } else { requestedStopStatus(owner) }
        if (kind != 0) { throw IOException(IOErrorKind.fromStatusCode(kind), 0) }
    }

    /* Run a synchronous protocol wait with the same stopping sources as its
     * caller. `notify` must only wake the waiter's predicate: thread-safe,
     * nonthrowing, and prepared for invocation before registration returns.
     * Install outside the waiter's monitor, then recheck stop and readiness
     * before sleeping. Pending notifications have exited when this returns. */
    /**
     * 在等待者的锁外安装停止通知，执行完同步等待后注销并等回调退出。
     *
     * @param clock 与截止时间同域、负责安排唤醒的单调时钟。
     * @param notify 只唤醒等待者的线程安全回调，不能抛出，可在注册返回前执行。
     * @param body 等待逻辑，睡眠前须重新检查停止与就绪条件。
     * @return 等待回调的结果。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     */
    public func withStopNotifications<T>(clock: Clock, notify: () -> Unit, body: () -> T): T {
        checkClock(clock)
        let signals = ProtocolWaitSignals()
        let result = try {
            signals.attach(this, clock, notify)
            body()
        } catch (error: Exception) {
            try { signals.detach() } catch (_: Exception) {} catch (_: Error) {}
            throw error
        } catch (error: Error) {
            try { signals.detach() } catch (_: Exception) {} catch (_: Error) {}
            throw error
        }
        signals.detach()
        result
    }

    /**
     * 在请求尚未准入时转发父停止，不订阅本地令牌、截止时间或任务作用域。两种回调都可能提前或重复执行，须线程安全且不抛出。
     *
     * @param offer 可能在父锁内执行的有界提议，不做 I/O、不重入、不查询父状态。
     * @param notify 父仲裁锁外重新采样后通知，可唤醒工作者，不等待依赖本回调的工作。
     * @return 由提供方负责注销的登记；无父停止源时为 None。
     */
    public func registerInheritedStop(offer: (IOErrorKind) -> Unit,
        notify: (IOErrorKind) -> Unit): ?InheritedStopRegistration {
        if (let Some(parent) <- parentStop) {
            Some(InheritedStopRegistration.attach(parent, offer, notify))
        } else { None }
    }

    /* Module-local classification after the domain check. Release paths
     * must be able to inspect a stop and still retire their resources. */
    /**
     * 在时钟域校验后采样入口停止，便于释放路径在停止时仍完成清理。
     *
     * @param clock 已经完成时钟域校验的单调时钟。
     * @return 继承停止、取消或到期对应的状态码；仍可继续时为零。
     */
    protected func entryStopStatus(clock: Clock): Int32 {
        let requested = requestedStopStatus(TaskScope.current())
        if (requested != 0) { return requested }
        if (let Some(due) <- deadline && due <= clock.now()) { return IOErrorKind.TimedOut.statusCode }
        0
    }

    private func requestedStopStatus(owner: ?TaskScope): Int32 {
        let inherited = inheritedKind()
        if (inherited != 0) { return inherited }
        callerStopStatus(owner)
    }

    private func callerStopStatus(owner: ?TaskScope): Int32 {
        if (token.isCancellationRequested) { return IOErrorKind.Cancelled.statusCode }
        if (let Some(scope) <- owner && scope.isCancellationRequested) {
            return IOErrorKind.Cancelled.statusCode
        }
        0
    }
}

func inheritedStopKind(parent: StopContext, ignoreNoDrain!: Bool = false): Int32 {
    let state = parent.state()
    if (let Some(kind) <- state.kind) { return kind.statusCode }
    if (!ignoreNoDrain && state.forbidsDrain) { return IOErrorKind.Closed.statusCode }
    0
}

func isAbortStop(context: StopContext): Bool {
    if (let Some(TerminationMode.Abort) <- context.state().termination) { return true }
    false
}

/** 按字节指定定位基准和偏移，定位本身不扩展数据。 */
public enum SeekFrom {
    /** 从起点定位，参数是非负绝对字节位置。 */
    | Begin(Int64)
    /** 相对当前逻辑位置移动指定的有符号字节数。 */
    | Current(Int64)
    /** 相对逻辑末尾移动指定的有符号字节数。 */
    | End(Int64)
}

/* Synchronous byte capabilities. Each is independent; none implies another. */
/** 同步字节输入，允许短读；暂未就绪不应冒充 EOF。 */
public interface Reader {
    /**
     * 从当前顺序位置读取一次，允许短读。
     *
     * @param destination 从下标零开始接收数据的可写数组，调用结束前不可并发复用。
     * @return 实际交付的字节数；非空请求返回零表示本次遇到 EOF，空请求的零不能判断 EOF。
     * @throws IOException 读取失败时 transferred 为已写进目标的有效前缀字节数。
     */
    func read(destination: Array<Byte>): Int64
}

/** 同步字节输出，允许短写；接受字节不保证已持久化或被对端消费。 */
public interface Writer {
    /**
     * 顺序写入一次，接受前缀后即可返回，不保证已刷新或被对端消费。
     *
     * @param source 要按顺序写入的只读字节视图，调用结束前不可并发复用。
     * @return 本层接受的字节数，允许短写；空请求返回零。
     * @throws IOException 传输失败，已接受的前缀由 transferred 给出。
     */
    func write(source: ByteView): Int64
}

/** 同步逐字节写入能力，保留批量短写接口。 */
public interface ByteWriter <: Writer {
    /**
     * 写入一个字节，成功表示本层已接受。
     *
     * @param value 本次要写入的单个字节。
     * @throws IOException 写入失败，进度以本次接受的字节数为准。
     */
    func writeByte(value: Byte): Unit
}

/** 同步刷新能力，用于向下层提交待处理输出。 */
public interface Flusher {
    /**
     * 提交待处理的输出，持久化保证取决于下层。
     *
     * @throws IOException 刷新失败，进度以本层提交的字节数为准。
     */
    func flush(): Unit
}

/** 同步顺序游标查询与定位能力，不要求同时支持长度查询。 */
public interface Seekable {
    /**
     * 查询顺序游标，不移动位置。
     *
     * @return 从起点算起的逻辑字节偏移，可能超过当前长度。
     * @throws IOException 资源关闭或下层查询失败。
     */
    prop position: Int64
    /**
     * 按字节调整顺序游标，允许定位到末尾之后；定位本身不扩展数据。
     *
     * @param from 以起点、当前逻辑游标或末尾为基准的字节偏移。
     * @return 成功后的绝对字节位置。
     * @throws IllegalArgumentException 目标位置为负或超出可表示范围。
     * @throws IOException 资源关闭或下层定位失败。
     */
    func seek(from: SeekFrom): Int64
}

/** 同步逻辑长度查询能力，不要求可定位或可改变大小。 */
public interface Sized {
    /**
     * 查询总长度，不移动顺序游标。
     *
     * @return 从起点到逻辑末尾的字节数，不是剩余量。
     * @throws IOException 资源关闭或下层查询失败。
     */
    prop length: Int64
}

/** 同步可改变逻辑字节长度的存储能力。 */
public interface Resizable <: Sized {
    /**
     * 改变逻辑长度但保留游标；扩展区补零，截断后再扩展不恢复旧数据。
     *
     * @param length 调整后的非负总字节数。
     * @throws IllegalArgumentException 指定长度为负。
     * @throws IOException 资源不再可用或下层调整失败。
     */
    func setLength(length: Int64): Unit
}

/** 同步定位读取能力，不改变顺序游标。 */
public interface ReaderAt {
    /**
     * 从指定位置复制字节到目标数组，不改变顺序游标。
     *
     * @param offset 从起点计算的非负绝对字节偏移。
     * @param destination 从下标零开始接收数据的可写数组，调用结束前不可并发复用。
     * @return 实际读取字节数；空请求或起点不早于末尾时为零。
     * @throws IllegalArgumentException 偏移为负。
     * @throws IOException 定位传输失败；transferred 报告本次已完成的前缀字节数。
     */
    func readAt(offset: Int64, destination: Array<Byte>): Int64
}

/** 同步定位写入能力，不改变顺序游标。 */
public interface WriterAt {
    /**
     * 从指定位置写入源字节，空写不扩展数据，不改变顺序游标。
     *
     * @param offset 从起点计算的非负绝对字节偏移。
     * @param source 要按顺序写入的只读字节视图，调用结束前不可并发复用。
     * @return 实际接受的前缀字节数，允许短写，空请求为零。
     * @throws IllegalArgumentException 偏移为负。
     * @throws IOException 定位传输失败；transferred 报告本次已完成的前缀字节数。
     */
    func writeAt(offset: Int64, source: ByteView): Int64
}

/** 同步缓冲输入，允许先借用连续前缀再按实际处理量消费。 */
public interface BufferedRead <: Reader {
    /**
     * 借用当前连续可读前缀，不消费字节。
     *
     * @return 临时只读视图，当前 EOF 时为空；须在再次读取、预览、正数消费、定位、存储变更或关闭前使用或复制。
     * @throws IOException 读取前缀失败或资源已关闭。
     */
    func peek(): ByteView
    /**
     * 立即消费当前连续可读区的前缀，不向下层补读。零字节消费不使视图失效。
     *
     * @param count 从可读区起点跳过的字节数。
     * @throws IllegalArgumentException 数量为负或超过当前连续可读字节数。
     * @throws IOException 输入已关闭。
     */
    func consume(count: Int64): Unit
    /**
     * 消费一个字节。
     *
     * @return 读到的字节，当前 EOF 时为 None。
     * @throws IOException 读取失败或资源已关闭。
     */
    func readByte(): Option<Byte>
}

/*
 * Asynchronous byte capabilities. Same contract as the synchronous pair above,
 * but hot-started: the call returns a stable `Operation` instead of waiting.
 */
/** 为带取消和截止时间的能力公开其单调时钟，组合调用应使用兼容的时钟域。 */
public interface ClockedIO {
    /**
     * 为本资源的绝对截止时间选择时钟域。
     *
     * @return 当前能力使用的单调时钟。
     */
    prop clock: Clock
}

/** 异步字节输入，允许短读；暂未就绪不应冒充 EOF。调用即启动，借用持续到操作完成。 */
public interface AsyncReader <: ClockedIO {
    /**
     * 从当前顺序位置读取一次，允许短读。空请求不代表资源可用，已关闭时仍报 Closed；暂未就绪应等待，不能返回零冒充 EOF。
     *
     * @param destination 从下标零开始接收数据的可写数组，操作完成前不可复用或修改关联存储。
     * @param options 本次调用的取消令牌和同域绝对截止时间。
     * @return 已启动的操作，等待成功后得到实际交付的字节数；非空请求返回零表示本次遇到 EOF，空请求的零不能判断 EOF。
     * @throws IOException 等待操作时报告：读取失败时 transferred 为已写进目标的有效前缀字节数；请求取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     */
    func read(destination: Array<Byte>, options!: IOOptions): Operation<Int64>
}

/** 异步字节输出，允许短写；接受字节不保证已持久化或被对端消费。调用即启动，借用持续到操作完成。 */
public interface AsyncWriter <: ClockedIO {
    /**
     * 顺序写入一次，接受前缀后即可返回，不保证已刷新或被对端消费。空请求不代表资源可用，已关闭时仍报 Closed。
     *
     * @param source 要按顺序写入的只读字节视图，操作完成前不可复用或修改关联存储。
     * @param options 本次调用的取消令牌和同域绝对截止时间。
     * @return 已启动的操作，等待成功后得到本层实际接受的前缀字节数；非空成功至少一个字节，空写返回零。
     * @throws IOException 等待操作时报告：传输失败，已接受的前缀由 transferred 给出；请求取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     */
    func write(source: ByteView, options!: IOOptions): Operation<Int64>
}

/**
 * 直接调用的字节输入，允许短读；暂未就绪不应冒充 EOF。需要等待时挂起当前任务，返回或抛出后才可复用参数。
 */
public interface DirectReader <: ClockedIO {
    /**
     * 从当前顺序位置读取一次，允许短读。空请求不代表资源可用，已关闭时仍报 Closed；暂未就绪应等待，不能返回零冒充 EOF。
     *
     * @param destination 从下标零开始接收数据的可写数组，调用结束前不可并发复用。
     * @param options 本次调用的取消令牌和同域绝对截止时间。
     * @return 实际交付的字节数；非空请求返回零表示本次遇到 EOF，空请求的零不能判断 EOF。
     * @throws IOException 读取失败时 transferred 为已写进目标的有效前缀字节数；请求取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     */
    func read(destination: Array<Byte>, options!: IOOptions): Int64
}

/**
 * 直接调用的字节输出，允许短写；接受字节不保证已持久化或被对端消费。需要等待时挂起当前任务，返回或抛出后才可复用参数。
 */
public interface DirectWriter <: ClockedIO {
    /**
     * 顺序写入一次，接受前缀后即可返回，不保证已刷新或被对端消费。空请求不代表资源可用，已关闭时仍报 Closed。
     *
     * @param source 要按顺序写入的只读字节视图，调用结束前不可并发复用。
     * @param options 本次调用的取消令牌和同域绝对截止时间。
     * @return 本层实际接受的前缀字节数；非空成功至少一个字节，空写返回零。
     * @throws IOException 传输失败，已接受的前缀由 transferred 给出；请求取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     */
    func write(source: ByteView, options!: IOOptions): Int64
}

/** 异步顺序游标查询与定位能力，不要求同时支持长度查询。调用即启动，借用持续到操作完成。 */
public interface AsyncSeekable <: ClockedIO {
    /**
     * 查询顺序游标，不移动位置。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间。
     * @return 已启动的操作，等待成功后得到从起点算起的逻辑字节偏移，可能超过当前长度。
     * @throws IOException 等待操作时报告：资源关闭或下层查询失败；请求取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     */
    func position(options!: IOOptions): Operation<Int64>
    /**
     * 按字节调整顺序游标，允许定位到末尾之后；定位本身不扩展数据。
     *
     * @param from 以起点、当前逻辑游标或末尾为基准的字节偏移。
     * @param options 本次调用的取消令牌和同域绝对截止时间。
     * @return 已启动的操作，等待成功后得到成功后的绝对字节位置。
     * @throws IllegalArgumentException 目标为负或不可表示，动态越界在等待时报告；截止时间与时钟不同域时在调用点拒绝。
     * @throws IOException 等待操作时报告：资源关闭或下层定位失败；请求取消或超时也会失败。
     */
    func seek(from: SeekFrom, options!: IOOptions): Operation<Int64>
}

/**
 * 直接调用的顺序游标查询与定位能力，不要求同时支持长度查询。需要等待时挂起当前任务，返回或抛出后才可复用参数。
 */
public interface DirectSeekable <: ClockedIO {
    /**
     * 查询顺序游标，不移动位置。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间。
     * @return 从起点算起的逻辑字节偏移，可能超过当前长度。
     * @throws IOException 资源关闭或下层查询失败；请求取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     */
    func position(options!: IOOptions): Int64
    /**
     * 按字节调整顺序游标，允许定位到末尾之后；定位本身不扩展数据。
     *
     * @param from 以起点、当前逻辑游标或末尾为基准的字节偏移。
     * @param options 本次调用的取消令牌和同域绝对截止时间。
     * @return 成功后的绝对字节位置。
     * @throws IllegalArgumentException 目标位置为负或超出可表示范围；截止时间与所用时钟不在同一时间域。
     * @throws IOException 资源关闭或下层定位失败；请求取消或超时也会失败。
     */
    func seek(from: SeekFrom, options!: IOOptions): Int64
}

/** 异步逻辑长度查询能力，不要求可定位或可改变大小。调用即启动，借用持续到操作完成。 */
public interface AsyncSized <: ClockedIO {
    /**
     * 查询总长度，不移动顺序游标。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间。
     * @return 已启动的操作，等待成功后得到从起点到逻辑末尾的字节数，不是剩余量。
     * @throws IOException 等待操作时报告：资源关闭或下层查询失败；请求取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     */
    func length(options!: IOOptions): Operation<Int64>
}

/**
 * 直接调用的逻辑长度查询能力，不要求可定位或可改变大小。需要等待时挂起当前任务，返回或抛出后才可复用参数。
 */
public interface DirectSized <: ClockedIO {
    /**
     * 查询总长度，不移动顺序游标。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间。
     * @return 从起点到逻辑末尾的字节数，不是剩余量。
     * @throws IOException 资源关闭或下层查询失败；请求取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     */
    func length(options!: IOOptions): Int64
}

/** 异步可改变逻辑字节长度的存储能力。调用即启动，借用持续到操作完成。 */
public interface AsyncResizable <: AsyncSized {
    /**
     * 改变逻辑长度但保留游标；扩展区补零，截断后再扩展不恢复旧数据。
     *
     * @param length 调整后的非负总字节数。
     * @param options 本次调用的取消令牌和同域绝对截止时间。
     * @return 成功时确认逻辑长度已改变的操作。
     * @throws IllegalArgumentException 指定长度为负；截止时间与所用时钟不在同一时间域。
     * @throws IOException 等待操作时报告：资源不再可用或下层调整失败；请求取消或超时也会失败。
     */
    func setLength(length: Int64, options!: IOOptions): Operation<Unit>
}

/** 直接调用的可改变逻辑字节长度的存储能力。需要等待时挂起当前任务，返回或抛出后才可复用参数。 */
public interface DirectResizable <: DirectSized {
    /**
     * 改变逻辑长度但保留游标；扩展区补零，截断后再扩展不恢复旧数据。
     *
     * @param length 调整后的非负总字节数。
     * @param options 本次调用的取消令牌和同域绝对截止时间。
     * @throws IllegalArgumentException 指定长度为负；截止时间与所用时钟不在同一时间域。
     * @throws IOException 资源不再可用或下层调整失败；请求取消或超时也会失败。
     */
    func setLength(length: Int64, options!: IOOptions): Unit
}

/** 异步定位读取能力，不改变顺序游标。调用即启动，借用持续到操作完成。 */
public interface AsyncReaderAt <: ClockedIO {
    /**
     * 从指定位置复制字节到目标数组，不改变顺序游标。空请求不代表资源可用，已关闭时仍报 Closed。
     *
     * @param offset 从起点计算的非负绝对字节偏移。
     * @param destination 从下标零开始接收数据的可写数组，操作完成前不可复用或修改关联存储。
     * @param options 本次调用的取消令牌和同域绝对截止时间。
     * @return 已启动的操作，等待成功后得到实际读取字节数；空请求或起点不早于末尾时为零。
     * @throws IllegalArgumentException 偏移为负，或完整请求的结束位置超出 Int64 范围；截止时间与所用时钟不在同一时间域。
     * @throws IOException 等待操作时报告：定位传输失败；transferred 报告本次已完成的前缀字节数；请求取消或超时也会失败。
     */
    func readAt(offset: Int64, destination: Array<Byte>, options!: IOOptions): Operation<Int64>
}

/** 直接调用的定位读取能力，不改变顺序游标。需要等待时挂起当前任务，返回或抛出后才可复用参数。 */
public interface DirectReaderAt <: ClockedIO {
    /**
     * 从指定位置复制字节到目标数组，不改变顺序游标。空请求不代表资源可用，已关闭时仍报 Closed。
     *
     * @param offset 从起点计算的非负绝对字节偏移。
     * @param destination 从下标零开始接收数据的可写数组，调用结束前不可并发复用。
     * @param options 本次调用的取消令牌和同域绝对截止时间。
     * @return 实际读取字节数；空请求或起点不早于末尾时为零。
     * @throws IllegalArgumentException 偏移为负，或完整请求的结束位置超出 Int64 范围；截止时间与所用时钟不在同一时间域。
     * @throws IOException 定位传输失败；transferred 报告本次已完成的前缀字节数；请求取消或超时也会失败。
     */
    func readAt(offset: Int64, destination: Array<Byte>, options!: IOOptions): Int64
}

/** 异步定位写入能力，不改变顺序游标。调用即启动，借用持续到操作完成。 */
public interface AsyncWriterAt <: ClockedIO {
    /**
     * 从指定位置写入源字节，空写不扩展数据，不改变顺序游标。空请求不代表资源可用，已关闭时仍报 Closed。
     *
     * @param offset 从起点计算的非负绝对字节偏移。
     * @param source 要按顺序写入的只读字节视图，操作完成前不可复用或修改关联存储。
     * @param options 本次调用的取消令牌和同域绝对截止时间。
     * @return 已启动的操作，等待成功后得到实际接受的前缀字节数，允许短写，空请求为零。
     * @throws IllegalArgumentException 偏移为负，或完整请求的结束位置超出 Int64 范围；截止时间与所用时钟不在同一时间域。
     * @throws IOException 等待操作时报告：定位传输失败；transferred 报告本次已完成的前缀字节数；请求取消或超时也会失败。
     */
    func writeAt(offset: Int64, source: ByteView, options!: IOOptions): Operation<Int64>
}

/** 直接调用的定位写入能力，不改变顺序游标。需要等待时挂起当前任务，返回或抛出后才可复用参数。 */
public interface DirectWriterAt <: ClockedIO {
    /**
     * 从指定位置写入源字节，空写不扩展数据，不改变顺序游标。空请求不代表资源可用，已关闭时仍报 Closed。
     *
     * @param offset 从起点计算的非负绝对字节偏移。
     * @param source 要按顺序写入的只读字节视图，调用结束前不可并发复用。
     * @param options 本次调用的取消令牌和同域绝对截止时间。
     * @return 实际接受的前缀字节数，允许短写，空请求为零。
     * @throws IllegalArgumentException 偏移为负，或完整请求的结束位置超出 Int64 范围；截止时间与所用时钟不在同一时间域。
     * @throws IOException 定位传输失败；transferred 报告本次已完成的前缀字节数；请求取消或超时也会失败。
     */
    func writeAt(offset: Int64, source: ByteView, options!: IOOptions): Int64
}

/*
 * A stream's write side additionally owns the half-close. Neither interface
 * exists for a file: ending a file's write direction would mean closing it.
 */
/** 异步流式输出，可单独结束写方向；文件不提供这一半关闭语义。调用即启动，借用持续到操作完成。 */
public interface AsyncStreamWriter <: AsyncWriter & AsyncWriteShutdown {}

/**
 * 直接调用的流式输出，可单独结束写方向；文件不提供这一半关闭语义。需要等待时挂起当前任务，返回或抛出后才可复用参数。
 */
public interface DirectStreamWriter <: DirectWriter & DirectWriteShutdown {}

/** 提供方在一次准入内执行的操作；读写区仅借用到原请求退役。 */
public enum OperationRequest {
    /** 按当前游标顺序读，携带目标数组和本次最多可写的字节数。 */
    | ReadSeq(Array<Byte>, Int64)
    /** 从非负绝对字节偏移读取，后两项为目标数组和允许写入的字节数。 */
    | ReadAt(Int64, Array<Byte>, Int64)
    /** 顺序写入所给视图，按实际接受量推进游标。 */
    | WriteSeq(ByteView)
    /** 在指定绝对字节偏移写入所给视图，不推进顺序游标。 */
    | WriteAt(Int64, ByteView)
    /** 按所给基准和字节偏移调整游标。 */
    | Seek(SeekFrom)
    /** 查询逻辑游标的绝对字节位置。 */
    | Position
    /** 查询逻辑长度，单位为字节。 */
    | Length
    /** 请求下层提交待刷新输出。 */
    | Flush
    /* Ends the write direction only; the resource stays open for reading. */
    /** 结束流的写方向，保留独立的读方向。 */
    | ShutdownWrite
    /** 释放整个绑定，依据停止上下文区分正常关闭和中止。 */
    | Close
}

/** 记录一次提供方请求的最终状态、精确进度和结果。提交记录与向调用方公开结果可能相隔一次裁决权退役。 */
public struct Completion {
    /*
     * Outside both the Oros kind range and positive errno values, so a real
     * kind such as UnexpectedEof (-6) can never be mistaken for this one.
     */
    private static let SeekRangeError: Int32 = Int32.Min
    private var seekRangeFailure = false

    /**
     * 记录原请求的状态码。零只表示没有状态码型失败，不能据此单独判定成功。
     *
     * @return Oros 负码、原生正码或零。还须考虑 `raised`、`raisedError`、关闭和定位的失败结果。
     */
    public let status: Int32
    /**
     * 标明原请求实际交付或接受的前缀。
     *
     * @return 最终字节数，不累加后续原因的进度。
     */
    public let transferred: Int64
    /**
     * 承载请求成功时的数值结果。成功读写必须与 `transferred` 一致，非空写入还必须有正进度。
     *
     * @return 读写字节数，或定位后的字节位置、文件长度、选项有效值等非传输结果。
     */
    public let value: Int64
    /**
     * 单独记录唤醒通道的错误。
     *
     * @return 唤醒错误码，零表示未报告错误。
     */
    public let wakeError: Int32
    /**
     * 保留需在观察时重新抛出的异常。
     *
     * @return 原异常对象；没有时为 None。
     */
    public let raised: Option<Exception>
    /**
     * 保留需在观察时重新抛出的程序错误。
     *
     * @return 原错误对象；没有时为 None。
     */
    public let raisedError: Option<Error>
    private var closeStop: Option<Int32> = None
    // Actual I/O thrown by the two post-record terminal steps: deadline
    // retirement and adapter teardown. Preserve the objects until observation.
    private var firstCloseCleanup: ?IOException = None
    private var secondCloseCleanup: ?IOException = None
    /*
     * Later I/O causes, held inline. Three fixed slots rather than an array:
     * the retirement path writes these without allocating, and observation
     * materializes them into `IOException.causes` only if someone looks.
     */
    private var firstCauseNative: Int32 = 0
    private var failureReason: ?IOFailureReason = None
    private var deadlineWitness: ?DeadlineWitness = None
    private var laterCount: Int64 = 0
    private var laterKind1: Int32 = 0
    private var laterNative1: Int32 = 0
    private var laterBytes1: Int64 = 0
    private var laterKind2: Int32 = 0
    private var laterNative2: Int32 = 0
    private var laterBytes2: Int64 = 0
    private var laterKind3: Int32 = 0
    private var laterNative3: Int32 = 0
    private var laterBytes3: Int64 = 0

    /**
     * 组装完成记录；提供方须确保各字段与请求种类及实际进度一致。
     *
     * 成功读写若两个计数不一致，或非空写入报告零进度，宿主在发布时拒绝记录并将引擎置为故障。
     *
     * @param status 状态码型失败用 Oros 负码或原生正码；无此类失败时填零，仍可携带异常或错误。
     * @param transferred 当前边界已经完成的非负字节数，默认为零。
     * @param value 请求的数值结果，默认零。成功读写须填入与 `transferred` 相同的字节数。
     * @param raised 在观察时抛出的原异常，默认 None。
     * @param raisedError 在观察时抛出的原错误，默认 None。
     * @param wakeError 唤醒通道错误码，默认零。
     */
    public init(status: Int32, transferred!: Int64 = 0, value!: Int64 = 0, raised!: Option<Exception> = None,
        raisedError!: Option<Error> = None, wakeError!: Int32 = 0) {
        this.status = status
        this.transferred = transferred
        this.value = value
        this.raised = raised
        this.raisedError = raisedError
        this.wakeError = wakeError
    }

    /*
     * An I/O failure with the first cause plus up to three later ones, in the
     * order they were recorded (§5.1). `kind` and `nativeStatus` describe the
     * first cause; `transferred` is the request's final exact amount. Later
     * causes each carry their own progress and are never added to it.
     */
    /**
     * 按发生顺序记录主失败和最多三个后续原因，后续进度不累加到主进度。
     *
     * @param kind 主失败的非零状态码。
     * @param transferred 当前边界已经完成的非负字节数。
     * @param nativeStatus 底层原生状态码，未指定时为零。
     * @param later1 第1个后续原因的状态码、原生码及字节进度，默认 None。
     * @param later2 第2个后续原因的状态码、原生码及字节进度，默认 None。
     * @param later3 第3个后续原因的状态码、原生码及字节进度，默认 None。
     * @return 可提交给宿主的失败记录。
     * @throws IllegalArgumentException 任一失败码为零、总进度为负、后续项有空缺或其字节数不在零至总进度之间。
     */
    public static func forIOFailure(kind: Int32, transferred: Int64, nativeStatus!: Int32 = 0,
        later1!: Option<(Int32, Int32, Int64)> = None, later2!: Option<(Int32, Int32, Int64)> = None,
        later3!: Option<(Int32, Int32, Int64)> = None): Completion {
        /*
         * §5.1: the slots are filled in order with no gaps, and a child's
         * progress is never negative or larger than the record's own amount.
         * Rejecting here keeps a malformed record from reaching `publish`,
         * where the only remaining option would be a protocol fault.
         */
        if (kind == 0 || transferred < 0) {
            throw IllegalArgumentException("A failure requires a nonzero status and nonnegative progress")
        }
        if (later1.isNone() && (later2.isSome() || later3.isSome())) {
            throw IllegalArgumentException("Later causes must be filled without a gap")
        }
        if (later2.isNone() && later3.isSome()) {
            throw IllegalArgumentException("Later causes must be filled without a gap")
        }
        var result = Completion(kind, transferred: transferred)
        result.firstCauseNative = nativeStatus
        if (let Some((laterKind, laterNative, laterBytes)) <- later1) {
            validateLaterCause(laterKind, laterBytes, transferred)
            result.laterCount = 1
            result.laterKind1 = laterKind
            result.laterNative1 = laterNative
            result.laterBytes1 = laterBytes
        }
        if (let Some((laterKind, laterNative, laterBytes)) <- later2) {
            validateLaterCause(laterKind, laterBytes, transferred)
            result.laterCount = 2
            result.laterKind2 = laterKind
            result.laterNative2 = laterNative
            result.laterBytes2 = laterBytes
        }
        if (let Some((laterKind, laterNative, laterBytes)) <- later3) {
            validateLaterCause(laterKind, laterBytes, transferred)
            result.laterCount = 3
            result.laterKind3 = laterKind
            result.laterNative3 = laterNative
            result.laterBytes3 = laterBytes
        }
        result
    }

    /**
     * 为主失败标记来源，不给嵌套原因或停止提议附加证据。
     *
     * @param reason 提供方确认的主失败来源。
     * @return 带来源标记的完成记录副本。
     * @throws IllegalArgumentException 携带抛出对象或状态不是正原生码；FileAcquisition 另接受 Closed、InvalidData 和 LimitExceeded。
     */
    public func withFailureReason(reason: IOFailureReason): Completion {
        let fileResult = reason == IOFailureReason.FileAcquisition &&
            (status == IOErrorKind.Closed.statusCode || status == IOErrorKind.InvalidData.statusCode ||
                status == IOErrorKind.LimitExceeded.statusCode)
        if ((!fileResult && status <= 0) || raised.isSome() || raisedError.isSome()) {
            throw IllegalArgumentException("Only a native failure can carry an I/O failure reason")
        }
        var annotated = this
        annotated.failureReason = Some(reason)
        annotated
    }

    func withDeadlineWitness(witness: ?DeadlineWitness): Completion {
        if (witness.isNone() || status != IOErrorKind.TimedOut.statusCode || raised.isSome() || raisedError.isSome()) {
            return this
        }
        var result = this
        result.deadlineWitness = witness
        result
    }

    private static func validateLaterCause(kind: Int32, bytes: Int64, total: Int64): Unit {
        if (kind == 0) { throw IllegalArgumentException("Success is not a later failure") }
        if (bytes < 0 || bytes > total) {
            throw IllegalArgumentException("Later cause progress is out of range")
        }
    }

    /* A release I/O status is not a program error. Report the first program
     * object across all cleanup steps, or keep the first I/O failure. */
    private func hasProgramFailure(): Bool {
        if (let Some(error) <- raised) { return !(error is IOException) }
        raisedError.isSome() || seekRangeFailure
    }

    func withCleanupFailure(error: Exception, closing!: Bool = false): Completion {
        if (hasProgramFailure()) { return this }
        if (let Some(io) <- (error as IOException)) {
            if (closing) {
                if (let Some(original) <- raised) { if (refEq(original, io)) { return this } }
                var recorded = this
                if (let Some(first) <- firstCloseCleanup) {
                    if (refEq(first, io)) { return this }
                    recorded.secondCloseCleanup = Some(io)
                } else { recorded.firstCloseCleanup = Some(io) }
                return recorded
            }
            // Ordinary records keep their native result and file wakeError policy.
            if (status != 0 || raised.isSome()) { return this }
        }
        Completion(0, raised: Some(error))
    }

    func withCleanupFailure(error: Error): Completion {
        if (hasProgramFailure()) { return this }
        Completion(0, raisedError: Some(error))
    }

    /* Native status of the first cause; 0 for a host-side stop with no errno. */
    /**
     * 查看构造失败记录时单独提供的底层状态。
     *
     * @return 主原因的原生码，未提供时为零。
     */
    public prop causeNativeStatus: Int32 {
        get() { firstCauseNative }
    }

    /* Only the filled prefix is observable, in recording order. */
    /**
     * 统计主失败之后已记录的原因。
     *
     * @return 连续填入的条数，范围为零至三。
     */
    public prop laterCauseCount: Int64 {
        get() { laterCount }
    }

    /* One later cause by index, in recording order. */
    /**
     * 按记录顺序查看一个后续失败。
     *
     * @param index 从零开始的后续原因下标，不含主失败。
     * @return 该原因的状态码、原生码和独立字节进度。
     * @throws IndexOutOfBoundsException 下标为负或不小于 laterCauseCount。
     */
    public func laterCause(index: Int64): (Int32, Int32, Int64) {
        if (index < 0 || index >= laterCount) { throw IndexOutOfBoundsException("No recorded I/O cause at that index") }
        if (index == 0) { return (laterKind1, laterNative1, laterBytes1) }
        if (index == 1) { return (laterKind2, laterNative2, laterBytes2) }
        (laterKind3, laterNative3, laterBytes3)
    }

    // A dynamic range error is raised at observation, not while retiring provider state.
    /**
     * 报告只有执行时才能确定的定位越界。
     *
     * @return 在观察时抛出 IllegalArgumentException 的专用记录。
     */
    public static func seekOutOfRange(): Completion {
        var record = Completion(SeekRangeError)
        record.seekRangeFailure = true
        record
    }

    // Carry raw causes to the observer without allocating on the release path.
    func forClose(stop: Int32): Completion {
        if (stop == 0 && status == 0 && raised.isNone() && firstCloseCleanup.isNone()) { return this }
        var result = this
        result.closeStop = Some(stop)
        result
    }

    prop succeeded: Bool {
        get() { status == 0 && raised.isNone() && raisedError.isNone() && closeStop.isNone() && !seekRangeFailure }
    }

    func get(): Int64 {
        if (let Some(e) <- raised) { if (closeStop.isNone() || !(e is IOException)) { throw e } }
        if (let Some(e) <- raisedError) { throw e }
        if (seekRangeFailure) { throw IllegalArgumentException("Seek target out of range") }
        if (let Some(stop) <- closeStop) {
            let release = if (let Some(io) <- raised) { io as IOException }
                else if (status != 0) { Some(ioFailure()) } else { None<IOException> }
            let first = if (stop != 0) { IOException(IOErrorKind.fromStatusCode(stop), 0) }
                else if (let Some(io) <- release) { io } else { firstCloseCleanup.getOrThrow() }
            var index: Int64 = if (stop != 0) { 1 } else { 0 }
            let size = index + (if (release.isSome()) { 1 } else { 0 }) +
                (if (firstCloseCleanup.isSome()) { 1 } else { 0 }) + (if (secondCloseCleanup.isSome()) { 1 } else { 0 })
            let causes = Array<Exception>(size, repeat: first)
            if (let Some(io) <- release) { causes[index] = io; index++ }
            if (let Some(io) <- firstCloseCleanup) { causes[index] = io; index++ }
            if (let Some(io) <- secondCloseCleanup) { causes[index] = io }
            throw IOException(first.kind, 0, nativeStatus: first.nativeStatus, causes: causes)
        }
        if (status != 0) {
            throw ioFailure()
        }
        value
    }

    /*
     * The first cause, carrying its own native code, and — when the record was
     * built by `forIOFailure` — the later causes in recording order. Later
     * causes keep their own progress and are never added to `transferred`.
     */
    private func ioFailure(): IOException {
        let kind = IOErrorKind.fromStatusCode(status)
        let native = if (firstCauseNative != 0) {
            firstCauseNative
        } else if (status > 0) {
            status
        } else {
            wakeError
        }
        if (laterCount == 0) {
            return primaryFailure(kind, native, [])
        }
        let causes = ArrayList<Exception>()
        var index: Int64 = 0
        while (index < laterCount) {
            let (laterKind, laterNative, laterBytes) = laterCause(index)
            causes.add(IOException(IOErrorKind.fromStatusCode(laterKind), laterBytes, laterNative, [], laterKind))
            index++
        }
        primaryFailure(kind, native, causes.toArray())
    }

    private func primaryFailure(kind: IOErrorKind, native: Int32, causes: Array<Exception>): IOException {
        if (let Some(witness) <- deadlineWitness) { return DeadlineExpired(witness, transferred, native, causes) }
        IOException(kind, transferred, native, causes, status, reason: failureReason)
    }
}

/* Execution-local wait dependencies of an external callback. A prepared frame
 * belongs to one call at a time. Nesting adds a link, never an allocated list;
 * leaving clears all references even when the outward call throws. */
private let callbackWaitStack = ThreadLocal<CallbackWaitFrame>()

/* Membership can change after a clock callback starts: a result sealed on
 * another execution no longer needs that callback's terminal stop. */
interface CallbackWaitSet { func blocks(key: Object): Bool }

class CallbackWaitFrame {
    private var previous: ?CallbackWaitFrame = None
    private var own: ?Object = None
    private var relatedKey: ?Object = None
    private var hostKey: ?Object = None
    private var pendingSet: ?CallbackWaitSet = None

    func enter(key: Object, related!: ?Object = None, host!: ?Object = None, pending!: ?CallbackWaitSet = None): Unit {
        previous = callbackWaitStack.get()
        own = Some(key)
        relatedKey = related
        hostKey = host
        pendingSet = pending
        callbackWaitStack.set(Some(this))
    }

    func leave(): Unit {
        callbackWaitStack.set(previous)
        previous = None
        own = None
        relatedKey = None
        hostKey = None
        pendingSet = None
    }

    private func matches(key: Object, candidate: ?Object): Bool {
        if (let Some(other) <- candidate) { return refEq(key, other) }
        false
    }

    func check(key: Object): Unit {
        var cursor: ?CallbackWaitFrame = Some(this)
        while (let Some(frame) <- cursor) {
            if (matches(key, frame.own) || matches(key, frame.relatedKey) || matches(key, frame.hostKey)) {
                throw IllegalStateException("A callback cannot wait for its own retirement")
            }
            if (let Some(pending) <- frame.pendingSet) {
                if (pending.blocks(key)) { throw IllegalStateException("A callback cannot wait for its own retirement") }
            }
            cursor = frame.previous
        }
    }
}

func rejectCallbackWait(key: Object): Unit {
    if (let Some(frame) <- callbackWaitStack.get()) { frame.check(key) }
}

/*
 * A stable, repeatable operation result. It normally projects an `Int64`
 * completion into `T`, but a pipe can also commit an already-typed value such
 * as a `ByteView` or `Option<Byte>`, and a failure that must be thrown at
 * observation. `await` never replays I/O: it returns the committed value.
 */
/**
 * 表示调用时已启动的操作，多个观察者可重复等待同一结果。创建作用域负责收拢在途借用，丢弃句柄或发出取消都不解除该责任。参数检查可在调用点抛出；已启动请求的 I/O 失败在 await 时观察。
 */
public class Operation<T> {
    private let gate = Monitor()
    private let project: Option<(Int64) -> T>
    private var result: Option<Completion> = None
    private var value: Option<T> = None
    private var failure: Option<Exception> = None
    private var programError: Option<Error> = None
    private var stopAction: Option<(Int32) -> Unit>
    private var waitKey: ?Object = None
    private let deadline: Option<MonotonicInstant>
    private let clock: Option<Clock>

    private init(project: Option<(Int64) -> T>, stopAction: Option<(Int32) -> Unit>,
        deadline: Option<MonotonicInstant>, clock: Option<Clock>) {
        this.project = project
        this.stopAction = stopAction
        this.deadline = deadline
        this.clock = clock
    }

    static func reserve(project: (Int64) -> T, cancel: Option<() -> Unit>,
        beforeAllocation: Option<() -> Unit>): Operation<T> {
        if (let Some(check) <- beforeAllocation) { check() }
        let stop: Option<(Int32) -> Unit> = match (cancel) {
            case Some(action) => Some({ kind: Int32 => if (kind == IOErrorKind.Cancelled.statusCode) { action() } })
            case None => Option<(Int32) -> Unit>.None
        }
        Operation<T>(Some(project), stop, Option<MonotonicInstant>.None, Option<Clock>.None)
    }

    /*
     * Timer-free reservation: an absolute deadline is honoured by a timed wait
     * on this operation's own monitor, so no extra task is created per call.
     */
    static func reserveCarried(cancel: Option<(Int32) -> Unit>, deadline: Option<MonotonicInstant>,
        clock: Option<Clock>, beforeAllocation: Option<() -> Unit>): Operation<T> {
        if (let Some(check) <- beforeAllocation) { check() }
        Operation<T>(None, cancel, deadline, clock)
    }

    // Only during host admission, before registration, dispatch or publication.
    // finish drops the reference to the original admission.
    func bindReservedStop(action: (Int32) -> Unit): Unit {
        stopAction = Some(action)
    }

    // Bound once before exposure. Completion drops this ownership link.
    func bindWaitKey(key: Object): Unit { waitKey = Some(key) }

    static func completed(value: T): Operation<T> {
        let op = Operation<T>.reserveCarried(None, None, None, None)
        op.finishValue(value)
        op
    }

    /**
     * 非阻塞检查操作是否已结算，不主动等待。
     *
     * @return 结果或失败已经固定且调用方借用已退役时为真；不表示成功。
     */
    public prop isCompleted: Bool {
        get() {
            synchronized(gate) { completedLocked() }
        }
    }

    /**
     * 幂等地请求取消共享操作，不等待退役。已提交的结果不会改变，中止释放忽略取消；复用借用区前仍须等待完成。
     */
    public func requestCancel(): Unit {
        let action = synchronized(gate) { stopAction }
        if (let Some(stop) <- action) { stop(IOErrorKind.Cancelled.statusCode) }
    }

    /**
     * 等待并观察已提交的结果，不重做 I/O，也不转移操作归属。完成后可在作用域外重复观察。
     *
     * @return 同一操作固定的成功值，失败时重新抛出已记录的异常或错误。
     * @throws IllegalStateException 等待未完成操作时没有注册任务作用域，或回调将等待自身退役。
     * @throws IOException 操作以 I/O 失败结算，transferred 保留最终字节进度。
     */
    public func await(): T {
        /*
         * Waiting on an unsettled operation requires a registered host scope.
         * A settled one stays observable from anywhere, which is what lets an
         * abandoned handle be awaited after completion.
         */
        let (settled, key) = synchronized(gate) { (completedLocked(), waitKey) }
        if (!settled) {
            // A dynamic dependency reads the owning host's slots. Never hold
            // the operation monitor while acquiring that host's monitor.
            if (let Some(owner) <- key) { rejectCallbackWait(owner) }
            requireIOScope()
        }
        while (true) {
            var timedOut = false
            synchronized(gate) {
                while (!completedLocked()) {
                    match (deadline) {
                        case Some(due) =>
                            let left = due - clock.getOrThrow().now()
                            if (left <= Duration.Zero) {
                                timedOut = true
                                break
                            }
                            gate.wait(timeout: left)
                        case None => gate.wait()
                    }
                }
            }
            if (timedOut) {
                /* Latch the timeout, then wait for the arbiter to settle it. */
                let action = synchronized(gate) { stopAction }
                if (let Some(stop) <- action) { stop(IOErrorKind.TimedOut.statusCode) }
                synchronized(gate) {
                    while (!completedLocked()) { gate.wait() }
                }
            }
            let raw = synchronized(gate) {
                if (let Some(e) <- failure) { throw e }
                if (let Some(e) <- programError) { throw e }
                if (let Some(v) <- value) { return v }
                /* Materialize native failure on observation, not retirement.
                 * All observers of this one operation share its original fault. */
                try { result.getOrThrow().get() }
                catch (e: IOException) { failure = Some(e); throw e }
            }
            return project.getOrThrow()(raw)
        }
        /* Unreachable: the loop returns above. */
        throw IllegalStateException("Operation settled without a result")
    }

    func finish(value: Completion): Unit {
        synchronized(gate) {
            result = Some(value)
            stopAction = None
            waitKey = None
            gate.notifyAll()
        }
    }

    func finishValue(value: T): Unit {
        synchronized(gate) {
            this.value = Some(value)
            stopAction = None
            waitKey = None
            gate.notifyAll()
        }
    }

    func finishFailure(error: Exception): Unit {
        synchronized(gate) {
            failure = Some(error)
            stopAction = None
            waitKey = None
            gate.notifyAll()
        }
    }

    private func completedLocked(): Bool {
        result.isSome() || value.isSome() || failure.isSome() || programError.isSome()
    }

    func finishError(error: Error): Unit {
        synchronized(gate) {
            programError = Some(error)
            stopAction = None
            waitKey = None
            gate.notifyAll()
        }
    }
}

/** 提供方接手单次请求后，用同一裁决状态串行决定停止和原生操作许可。 */
public interface RequestAuthority {
    /**
     * 在宿主移交裁决权时接收初始停止状态。不得在安装期间启动原生请求或重入宿主。
     *
     * @param initialStop 移交前已锁存的停止类别；无停止时为 None。
     */
    func install(initialStop: Option<IOErrorKind>): Unit
    /**
     * 同步竞争首次停止锁存，与后续原生尝试使用同一裁决状态。
     *
     * @param kind 宿主提议的停止类别。
     * @return 本次提议首次胜出时为真；已有决议或处在不可打断的定位阶段时为假。
     */
    func offerStop(kind: IOErrorKind): Bool
}

/*
 * One subscription to a stop signal. Unlike a one-shot cancellation entry it
 * survives a first delivery, because Close -> Abort is a second, stricter
 * state that registrants must also observe (§3.4).
 */
class StopEntry {
    private let gate = Monitor()
    private let action: () -> Unit
    private var running = false
    private var pending = false
    private var detached = false
    /*
     * A delivery that arrives while one is running is coalesced into a single
     * re-run instead of a concurrent second callback: one registration sees one
     * serial stream (§5), and `quiet` can only return once all of it finished.
     */
    private var draining = false

    init(action: () -> Unit) { this.action = action }

    func deliver(): Unit {
        synchronized(gate) {
            if (detached) { return }
            if (draining) {
                pending = true
                return
            }
            draining = true
        }
        while (true) {
            synchronized(gate) {
                if (detached) {
                    draining = false
                    gate.notifyAll()
                    return
                }
                pending = false
                running = true
            }
            try {
                action()
            } finally {
                let again = synchronized(gate) {
                    running = false
                    gate.notifyAll()
                    if (pending && !detached) { true } else {
                        draining = false
                        gate.notifyAll()
                        false
                    }
                }
                if (!again) { return }
            }
        }
    }

    /* Suppresses later deliveries and waits for an entered one to return. */
    func quiet(): Unit {
        synchronized(gate) {
            detached = true
            pending = false
            gate.notifyAll()
            while (running || draining) { gate.wait() }
        }
    }
}
class StopNode {
    let entry: StopEntry
    var next: Option<StopNode> = None
    var detached = false

    init(entry: StopEntry) { this.entry = entry }
}

struct StopDelivery {
    let first: Option<StopNode>
    let last: Option<StopNode>

    init(first: Option<StopNode>, last: Option<StopNode>) {
        this.first = first
        this.last = last
    }
}

/*
 * The authoritative stop view of one admission. Latching the stop class,
 * withdrawing drain permission and capturing a linked-list boundary happen
 * under one lock. Delivery walks the prepared nodes without copying a snapshot.
 */
class StopNotifier {
    private let gate = Monitor()
    private var latched: Int32 = 0
    private var deadline: ?DeadlineWitness = None
    private var forbids = false
    private var termination: Option<TerminationMode> = None
    private var first: Option<StopNode> = None
    private var last: Option<StopNode> = None
    private var activeDeliveries: Int64 = 0

    func snapshot(): StopState { decision().state }

    func decision(): StopDecision {
        synchronized(gate) {
            let kind: Option<IOErrorKind> = if (latched == 0) { None } else { Some(IOErrorKind.fromStatusCode(latched)) }
            StopDecision(StopState(kind, forbids, termination), deadline: deadline)
        }
    }

    /* Records the terminal intent before dispatch; a stopped close may not drain. */
    func configure(mode: TerminationMode, stopped: Bool): Unit {
        synchronized(gate) {
            termination = Some(mode)
            if (stopped) { forbids = true }
        }
    }

    /*
     * First stop class wins and always withdraws drain permission. Commit runs
     * under the caller's arbitration lock; delivery happens after it is
     * released, because a provider callback may re-enter the engine.
     */
    func commit(kind: Int32, abort!: Bool = false, witness!: ?DeadlineWitness = None): StopDelivery {
        synchronized(gate) {
            if (abort) { termination = Some(TerminationMode.Abort) }
            if (latched == 0) {
                latched = kind
                deadline = witness
            }
            forbids = true
            activeDeliveries++
            StopDelivery(first, last)
        }
    }

    func prohibitDrain(): Option<StopDelivery> {
        synchronized(gate) {
            if (forbids) { return None }
            forbids = true
            activeDeliveries++
            Some(StopDelivery(first, last))
        }
    }

    func deliver(targets: StopDelivery): Unit { deliverAll(targets) }

    /* Latched stop class, for the one arbitration state the host publishes. */
    func stopKind(): Int32 { synchronized(gate) { latched } }

    /* Close -> Abort: a second, stricter state for live registrants. */
    func escalate(): StopDelivery {
        synchronized(gate) {
            termination = Some(TerminationMode.Abort)
            forbids = true
            activeDeliveries++
            StopDelivery(first, last)
        }
    }

    func register(action: () -> Unit): RegistrationToken {
        let entry = StopEntry(action)
        let node = StopNode(entry)
        let registration = RegistrationToken({ => detach(entry) })
        var alreadyStopped = false
        synchronized(gate) {
            if (let Some(tail) <- last) { tail.next = Some(node) } else { first = Some(node) }
            last = Some(node)
            alreadyStopped = latched != 0 || forbids
        }
        /* A stop that is already latched is delivered before returning. */
        if (alreadyStopped) {
            var delivered = false
            try { entry.deliver(); delivered = true }
            finally { if (!delivered) { detach(entry) } }
        }
        registration
    }

    private func detach(entry: StopEntry): Unit {
        synchronized(gate) {
            var previous: Option<StopNode> = None
            var current = first
            while (let Some(node) <- current) {
                if (refEq(node.entry, entry)) {
                    if (activeDeliveries > 0) {
                        node.detached = true
                    } else {
                        if (let Some(before) <- previous) { before.next = node.next } else { first = node.next }
                        if (let Some(tail) <- last) {
                            if (refEq(tail, node)) { last = previous }
                        }
                        node.next = None
                    }
                    break
                }
                previous = Some(node)
                current = node.next
            }
        }
        entry.quiet()
    }

    private func deliverAll(targets: StopDelivery): Unit {
        try {
            var current = targets.first
            while (let Some(node) <- current) {
                let shouldDeliver = synchronized(gate) { !node.detached }
                if (shouldDeliver) { node.entry.deliver() }
                if (let Some(boundary) <- targets.last) {
                    if (refEq(node, boundary)) { break }
                } else {
                    break
                }
                current = synchronized(gate) { node.next }
            }
        } finally {
            synchronized(gate) {
                activeDeliveries--
                if (activeDeliveries == 0) { compactDetached() }
            }
        }
    }

    /* Called under gate, after every captured boundary has finished walking. */
    private func compactDetached(): Unit {
        var keptFirst: Option<StopNode> = None
        var keptLast: Option<StopNode> = None
        var current = first
        while (let Some(node) <- current) {
            let next = node.next
            if (!node.detached) {
                if (let Some(tail) <- keptLast) { tail.next = Some(node) } else { keptFirst = Some(node) }
                keptLast = Some(node)
            }
            current = next
        }
        if (let Some(tail) <- keptLast) { tail.next = None }
        first = keptFirst
        last = keptLast
    }
}

/* Why a terminal request exists. A host may upgrade Close to Abort, never back. */
/** 指示资源终结方式；正常关闭可升级为中止，不可逆转。 */
public enum TerminationMode {
    /** 在仍允许排空时先提交缓存，再释放资源。 */
    | Close
    /** 禁止继续排空，等待借用退役后释放资源。 */
    | Abort
}

/*
 * What the provider can observe about stopping (§3.4). Progress and drain
 * permission are separate from the failure kind: a pre-cancelled close still
 * performs the release while drain is forbidden.
 */
/** 一次准入的停止快照，停止类别、排空许可和终结意图分别判定。 */
public struct StopState {
    /**
     * 辨认已锁存的首个停止。
     *
     * @return 胜出的类别；尚无停止时为 None。
     */
    public let kind: Option<IOErrorKind>
    /**
     * 判断能否继续提交缓存数据。
     *
     * @return 为真时禁止排空，但仍须完成必要释放。
     */
    public let forbidsDrain: Bool
    /**
     * 判定请求是否承担终结职责。
     *
     * @return 普通操作为 None，终结时为 Close 或 Abort。
     */
    public let termination: Option<TerminationMode>

    init(kind: Option<IOErrorKind>, forbidsDrain: Bool, termination: Option<TerminationMode>) {
        this.kind = kind
        this.forbidsDrain = forbidsDrain
        this.termination = termination
    }
}

/* Returned by `register`; opaque so a provider cannot forge a subscription. */
/** 标识一次停止通知订阅；须交还创建它的停止上下文注销。 */
public class RegistrationToken {
    private let action: () -> Unit

    init(action: () -> Unit) { this.action = action }

    func fire(): Unit { action() }
}

/*
 * The provider's view of stopping. Registration may notify before it returns,
 * and unregister waits for a callback that already took effect to exit, so a
 * provider never treats "unregistered" as "not running".
 */
/** 提供宿主裁决后的停止状态与变更通知，包括正常关闭升级为中止。 */
public interface StopContext {
    /**
     * 同时采样停止类别、排空许可与终结意图。
     *
     * @return 本次读取的状态快照，后续通知到达时应重新读取。
     */
    func state(): StopState
    /**
     * 登记停止回调，已有停止时可能在注册返回前通知；同一登记串行接收后续升级。
     *
     * @param onStop 可重复执行的无抛出回调，通知后重新采样状态。
     * @return 用于注销本次订阅的凭据。
     */
    func register(onStop: () -> Unit): RegistrationToken
    /**
     * 撤销订阅并等已进入的回调退出；应在回调外且不持有其所需锁时调用。
     *
     * @param token 本上下文返回的订阅凭据。
     */
    func unregister(token: RegistrationToken): Unit
}

/* The direction the receiving resource instance owns; provider cannot rewrite it. */
/** 标识资源占用的互斥方向。 */
public enum Direction {
    /** 输入操作使用的方向。 */
    | Read
    /** 输出与写半关闭使用的方向。 */
    | Write
    /** 资源控制操作使用的方向。 */
    | Control
}

/*
 * Slot identity for the exclusivity rules: one resource instance plus the
 * direction whose slot this request occupies. `owner` is the resource's
 * host-owned identity, never the calling scope: aliases of one file share it,
 * and two files in one scope never do.
 */
/** 以资源身份和方向确定互斥槽，资源别名共享同一身份。 */
public struct SlotKey {
    /**
     * 识别宿主管理的资源实例。
     *
     * @return 资源标识，不是调用任务的作用域标识。
     */
    public let owner: Int64
    /**
     * 区分同一资源的独立操作槽。
     *
     * @return 该槽所属的方向。
     */
    public let direction: Direction

    init(owner: Int64, direction: Direction) {
        this.owner = owner
        this.direction = direction
    }
}

/*
 * Everything the provider needs about the caller, built by the host and never
 * constructed, replaced or reused by a provider (§3.3). `suspendable` is the
 * host's own verdict: a context it would judge non-suspendable is refused
 * before admission, so a dispatched context always says `true`.
 */
/** 宿主在调用入口构造的上下文，提供方不得替换或跨请求复用。 */
public struct CallContext {
    /**
     * 追踪准入时捕获的调用方。
     *
     * @return 调用作用域标识；引擎自行关闭时为零。
     */
    public let owner: Int64
    /**
     * 读取或订阅本次请求的停止状态。
     *
     * @return 宿主管理的停止上下文。
     */
    public let stop: StopContext
    /**
     * 定位该次准入占用的互斥槽。
     *
     * @return 资源身份与槽方向的组合。
     */
    public let slot: SlotKey
    /**
     * 区分本次派发的操作方向。
     *
     * @return 宿主指定的读、写或控制方向。
     */
    public let direction: Direction
    /**
     * 保留入口处的挂起资格判定。
     *
     * @return 调用方获准挂起时为真；引擎自身发起的关闭为假。
     */
    public let suspendable: Bool

    /* Internal on purpose: a provider must never mint a caller context. */
    init(owner: Int64, stop: StopContext, slot: SlotKey, direction: Direction, suspendable: Bool) {
        this.owner = owner
        this.stop = stop
        this.slot = slot
        this.direction = direction
        this.suspendable = suspendable
    }
}

/** 把已获准的请求与本次调用的身份、停止源和原生预算一起交付提供方。 */
public struct AdmittedRequest {
    /**
     * 关联本次派发与后续裁决、发布和退役。
     *
     * @return 必须原样传回宿主的准入对象。
     */
    public let admission: Admission
    /**
     * 保留宿主在入口处采集的调用信息。
     *
     * @return 本次准入的上下文。
     */
    public let context: CallContext
    /**
     * 说明提供方需执行的具体工作。
     *
     * @return 带借用数据或控制参数的请求。
     */
    public let request: OperationRequest
    /**
     * 限定本次派发可占用的原生内存。
     *
     * @return 本次预留的字节预算，不是已传输量。
     */
    public let nativeBytes: Int64

    init(admission: Admission, context: CallContext, request: OperationRequest, nativeBytes: Int64) {
        this.admission = admission
        this.context = context
        this.request = request
        this.nativeBytes = nativeBytes
    }
}

/** 已绑定到一个宿主的提供方适配器，承担请求执行和终结后的清理。 */
public interface AttachedProvider {
    /**
     * 执行一次已准入请求，按绑定协议向宿主发布唯一完成记录；不得把取消确认当作原请求退役。
     *
     * @param admitted 宿主本次派发的准入对象、上下文、请求及预算。
     */
    func invoke(admitted: AdmittedRequest): Unit
    /** 在原生关闭结算且调用退出后释放适配器持有的剩余控制引用。 */
    func shutdown(): Unit
}

/** 为一个资源创建专属适配器；同一绑定实例不得重复装配。 */
public interface ProviderBinding {
    /**
     * 接入宿主提供的停止裁决和完成发布通道。
     *
     * @param host 本次绑定的宿主，后续发布必须使用它。
     * @return 本资源专用的适配器。
     */
    func attach(host: ProviderHost): AttachedProvider
}

/** 宿主为提供方开放的裁决、结果封存与资源退役协议。 */
public interface ProviderHost {
    /**
     * 在启动原生操作前一次性移交普通请求的裁决权，同步安装已锁存的停止。
     *
     * @param admission 与当前请求对应的原始准入凭据。
     * @param authority 接管后续停止与执行许可仲裁的对象。
     * @throws IllegalStateException 请求已决议、已委托、正在结算或属于终结请求。
     */
    func delegate(admission: Admission, authority: RequestAuthority): Unit
    /**
     * 在未委托时由宿主决定结果；已锁存的停止优先于普通候选，不覆盖显式抛出对象。
     *
     * @param admission 与当前请求对应的原始准入凭据。
     * @param candidate 提供方尚未取得裁决权时提出的结果。
     * @return 必须原样发布的裁决记录。
     * @throws IllegalStateException 请求已决议、已委托、正在结算或属于终结请求。
     */
    func decideBeforeDelegation(admission: Admission, candidate: Completion): Completion
    /**
     * 原请求确认不再访问借用区后提交唯一结果。已委托时这里只封存结果，还须报告裁决权退役。
     *
     * @param admission 与当前请求对应的原始准入凭据。
     * @param completion 按最终精确进度构造的完成记录。
     * @param retired 原请求已停止访问借用存储且进度确定，发布时必须为真。
     * @throws IllegalStateException 准入失效、重复发布、原请求未退役或记录不符合请求契约。
     */
    func publish(admission: Admission, completion: Completion, retired: Bool): Unit
    /**
     * 在已委托结果封存且提供方放弃裁决权后通知宿主；宿主先归还槽和配额，再公开结果。
     *
     * @param admission 与当前请求对应的原始准入凭据。
     * @throws IllegalStateException 未委托、结果尚未封存或已报告退役。
     */
    func authorityRetired(admission: Admission): Unit
}

/** 允许流提供方单独报告底层端点确已释放。 */
public interface ProviderStreamRetirement {
    /**
     * 仅在观察到原生端点释放且已丢弃自身句柄后确认。关闭提交失败不能作为证明。
     *
     * @throws IllegalStateException 绑定不是流，或没有活动的流终结请求。
     */
    func confirmStreamEndpointReleased(): Unit
}

/** 描述提供方操作位集和容量上限；装配入口另外决定资源种类并校验能力。 */
public struct CapabilitySet {
    /**
     * 声明可派发的操作集合。
     *
     * @return 供装配入口核对的操作位掩码。
     */
    public let operations: UInt64
    /**
     * 限制单次读写交付给提供方的有效载荷。
     *
     * @return 每次请求最多传输的字节数。
     */
    public let maxPayloadBytes: Int64
    /**
     * 为绑定划定原生存储预算。
     *
     * @return 原生字节上限，双工流在读写方向间分摊。
     */
    public let maxNativeBytes: Int64
    /**
     * 声明完整文件能力。
     *
     * @return 顺序及定位读写、定位、位置、长度、刷新与关闭的位集。
     */
    public static let FileOperations: UInt64 = 511
    /* OS pipe read end: ReadSeq and Close. */
    /**
     * 声明只读流端点。
     *
     * @return 顺序读和关闭的位集。
     */
    public static let StreamReadOperations: UInt64 = 1 | 256
    /* OS pipe write end: WriteSeq, ShutdownWrite and Close. */
    /**
     * 声明只写流端点。
     *
     * @return 顺序写、写半关闭和关闭的位集。
     */
    public static let StreamWriteOperations: UInt64 = 4 | 512 | 256
    /* Connected TCP: both directions plus the shared close. */
    /**
     * 声明双工流端点。
     *
     * @return 顺序读写、写半关闭和共享关闭的位集。
     */
    public static let StreamDuplexOperations: UInt64 = 1 | 4 | 512 | 256

    /**
     * 记录能力与预算，数值在绑定时校验。
     *
     * @param operations 与资源装配入口匹配的操作位集。
     * @param maxPayloadBytes 单次有效载荷上限，须为正字节数。
     * @param maxNativeBytes 非负原生字节预算，双工流共用。
     */
    public init(operations: UInt64, maxPayloadBytes: Int64, maxNativeBytes: Int64) {
        this.operations = operations
        this.maxPayloadBytes = maxPayloadBytes
        this.maxNativeBytes = maxNativeBytes
    }
}

/** 配置引擎准入配额，普通请求耗尽配额时不会占用预留的终结通道。 */
public struct EngineLimits {
    /**
     * 限制普通在途请求的原生预算总和。
     *
     * @return 可用原生字节总数，允许为零。
     */
    public let ordinaryNativeBytes: Int64
    /**
     * 限制同时占用普通完成记录的请求数。
     *
     * @return 普通完成记录的正整数配额。
     */
    public let ordinaryCompletions: Int64
    /**
     * 限制引擎同时容纳的资源绑定。
     *
     * @return 包含装配中预留名额的绑定上限。
     */
    public let maxBindings: Int64

    /**
     * 保存配额，创建引擎时校验范围。
     *
     * @param ordinaryNativeBytes 普通请求共享的非负原生字节预算。
     * @param ordinaryCompletions 可同时预留的普通完成记录数，须为正。
     * @param maxBindings 并存资源绑定上限，须为正。
     */
    public init(ordinaryNativeBytes: Int64, ordinaryCompletions: Int64, maxBindings: Int64) {
        this.ordinaryNativeBytes = ordinaryNativeBytes
        this.ordinaryCompletions = ordinaryCompletions
        this.maxBindings = maxBindings
    }
}
