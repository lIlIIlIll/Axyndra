package oros.concurrent

import std.collection.ArrayList
import std.sync.{AtomicInt64, Monitor}

class CancellationEntry {
    private let gate = Monitor()
    private var callback: Option<() -> Unit>
    private var runningOn: ?Thread = None

    init(callback: () -> Unit) { this.callback = Some(callback) }

    func deliver(): Unit {
        let action = synchronized(gate) {
            let saved = callback
            callback = None
            if (saved.isSome()) { runningOn = Some(Thread.currentThread) }
            saved
        }
        if (let Some(f) <- action) {
            try { f() } finally { synchronized(gate) { runningOn = None; gate.notifyAll() } }
        }
    }

    func quiet(): Unit {
        synchronized(gate) {
            callback = None
            // A successful unsubscribe is a quiescence guarantee. Reject an
            // attempt to wait on this very callback rather than returning a
            // false guarantee or deadlocking the entire notification list.
            if (let Some(owner) <- runningOn && owner.id == Thread.currentThread.id) {
                throw IllegalStateException("Cancellation callback cannot unsubscribe itself")
            }
            while (runningOn.isSome()) { gate.wait() }
        }
    }
}

class CancellationState {
    private let gate = Monitor()
    private var entries: Option<ArrayList<CancellationEntry>> = Some(ArrayList<CancellationEntry>())

    func requested(): Bool { synchronized(gate) { entries.isNone() } }

    func prepare(callback: () -> Unit): CancellationRegistration {
        CancellationRegistration(Some(this), Some(CancellationEntry(callback)))
    }

    func activate(entry: CancellationEntry): Unit {
        let immediately = synchronized(gate) {
            if (let Some(list) <- entries) { list.add(entry); false } else { true }
        }
        if (immediately) { entry.deliver() }
    }

    func unlink(entry: CancellationEntry): Unit {
        synchronized(gate) {
            if (let Some(list) <- entries) {
                var index: Int64 = 0
                while (index < list.size) {
                    if (refEq(list[index], entry)) { list.remove(at: index); break }
                    index++
                }
            }
        }
    }

    private func detachLocked(): ?ArrayList<CancellationEntry> {
        let saved = entries
        entries = None
        saved
    }

    func cancel(): Unit { deliverCancellation(synchronized(gate) { detachLocked() }) }

    func publish(ticket: CancellationPublication): Bool {
        synchronized(gate) {
            if (let Some(saved) <- detachLocked()) { ticket.accept(saved); true } else { false }
        }
    }

    func take(ticket: CancellationPublication): ?ArrayList<CancellationEntry> {
        synchronized(gate) { ticket.take() }
    }
}

/**
 * 代表一次取消订阅，用于阻止尚未开始的回调或等待正在执行的回调结束。
 */
public class CancellationRegistration {
    private let state: Option<CancellationState>
    private let entry: Option<CancellationEntry>

    init(state: Option<CancellationState>, entry: Option<CancellationEntry>) {
        this.state = state
        this.entry = entry
    }

    func activate(): Unit {
        if (let Some(e) <- entry) { state.getOrThrow().activate(e) }
    }

    /**
     * 撤销订阅，可重复调用；正常返回后回调不再运行。
     *
     * @throws IllegalStateException 回调试图在自身执行期间撤销自己。
     */
    public func unsubscribe(): Unit {
        if (let Some(e) <- entry) {
            state.getOrThrow().unlink(e)
            e.quiet()
        }
    }
}

let emptyRegistration = CancellationRegistration(None, None)

/**
 * 共享取消来源的只读状态，可查询或订阅一次性取消请求。
 */
public struct CancellationToken {
    private let state: Option<CancellationState>
    /**
     * 永不请求取消的令牌；订阅不会执行回调。
     */
    public static let none = CancellationToken(None)

    init(state: Option<CancellationState>) { this.state = state }

    /**
     * 观察是否已发布取消，不等待回调或资源退役。
     *
     * @return 来源已请求取消时为 true，无来源时为 false。
     */
    public prop isCancellationRequested: Bool {
        get() {
            if (let Some(active) <- state) { active.requested() } else { false }
        }
    }

    func prepare(onCancel: () -> Unit): CancellationRegistration {
        if (let Some(active) <- state) { active.prepare(onCancel) } else { emptyRegistration }
    }

    /**
     * 订阅一次性取消通知，已请求取消时在本次调用内同步执行。
     *
     * @param onCancel 取消时执行的回调，即时执行时的失败向调用者传播。
     * @return 可用于撤销并等待回调结束的注册凭据。
     * @throws Exception 同步回调抛出异常。
     * @throws Error 同步回调抛出错误。
     */
    public func subscribe(onCancel: () -> Unit): CancellationRegistration {
        let registration = prepare(onCancel)
        registration.activate()
        registration
    }
}

/**
 * 持有一次性取消状态，允许直接取消或分两步发布和通知。
 */
public class CancellationSource {
    private let state = CancellationState()
    /**
     * 向消费者共享当前来源的只读取消状态。
     *
     * @return 与本来源绑定的令牌。
     */
    public let token: CancellationToken

    /**
     * 创建独立且尚未请求取消的来源。
     */
    public init() { token = CancellationToken(Some(state)) }

    /**
     * 首次请求取消时同步交付订阅，继续通知后重抛首个失败；重复调用不等待其他交付。
     *
     * @throws Exception 首个回调失败为异常。
     * @throws Error 首个回调失败为错误。
     */
    public func cancel(): Unit { state.cancel() }

    /**
     * 预分配发布凭据，不改变取消状态。
     *
     * @return 与本来源绑定的凭据，发布成功者负责交付。
     */
    public func preparePublication(): CancellationPublication { CancellationPublication(state) }
}

let installedScope = ThreadLocal<TaskScope>()
let continuationScope = ThreadLocal<Bool>()
let scopeSequence = AtomicInt64(0)

/**
 * 跟踪作用域任务拥有的异步操作。任务体结束后请求停止并等待全部注册项退役。
 */
public class TaskScope {
    /**
     * 区分不同作用域的所有权。
     *
     * @return 创建作用域时分配的序号。
     */
    public let identity: Int64
    private let gate = Monitor()
    private let cancellation = CancellationSource()
    private var draining = false
    private var remaining: Int64 = 0
    @When[test]
    private var nextRegistrationError: Option<Error> = None

    init() { identity = scopeSequence.fetchAdd(1) + 1 }

    /**
     * 查询当前任务安装的作用域。
     *
     * @return 当前作用域，未安装时为 None。
     */
    public static func current(): Option<TaskScope> { installedScope.get() }

    /**
     * 观察所属任务是否已收到停止请求。
     *
     * @return 已请求取消时为 true，不表示已经排空。
     */
    public prop isCancellationRequested: Bool {
        get() { cancellation.token.isCancellationRequested }
    }

    /**
     * 在活动所有者任务中登记一项待退役工作；已取消时同步通知，回调失败会撤销本次登记。
     *
     * @param onStop 请求停止时执行的回调，不能把停止请求当作退役完成。
     * @return 工作实际结束后须调用 retired 的凭据。
     * @throws IllegalStateException 当前任务不是活动所有者或已开始排空。
     * @throws Exception 即时回调抛出异常。
     * @throws Error 即时回调抛出错误。
     */
    public func registerRetirement(onStop: () -> Unit): RetirementRegistration {
        register(onStop, false)
    }

    /**
     * 登记 I/O 退役。排空期间仅允许仍有注册项支撑的同作用域 I/O 续体登记。
     *
     * @param onStop 停止时调用，已取消时可能同步执行。
     * @return 须在 I/O 实际退役后完成的登记。
     * @throws IllegalStateException 缺少允许登记的所有者或续体上下文。
     * @throws Exception 即时回调抛出异常。
     * @throws Error 即时回调抛出错误。
     */
    protected func registerIORetirement(onStop: () -> Unit): RetirementRegistration {
        register(onStop, true)
    }

    private func register(onStop: () -> Unit, continuationAllowed: Bool): RetirementRegistration {
        synchronized(gate) {
            if (!canRegisterHere(continuationAllowed)) {
                throw IllegalStateException("Scope registration requires its active owner task")
            }
            remaining++
        }
        var result: Option<RetirementRegistration> = None
        var stop: Option<CancellationRegistration> = None
        try {
            let subscriber = cancellation.token.prepare(onStop)
            stop = Some(subscriber)
            checkRetirementRegistration()
            let registration = RetirementRegistration(this, subscriber)
            /* Already-stopped activation can synchronously call user code.
             * Everything needed for the successful return now exists. */
            subscriber.activate()
            result = Some(registration)
            registration
        } finally {
            if (result.isNone()) {
                if (let Some(subscriber) <- stop) { subscriber.unsubscribe() }
                unregistered()
            }
        }
    }

    @When[test]
    private func checkRetirementRegistration(): Unit {
        let injected = synchronized(gate) {
            let failure = nextRegistrationError
            nextRegistrationError = None
            failure
        }
        if (let Some(error) <- injected) { throw error }
    }

    @When[!test]
    private func checkRetirementRegistration(): Unit { () }

    @When[test]
    public func failNextRetirementRegistrationForTest(error: Error): Unit {
        synchronized(gate) {
            if (nextRegistrationError.isSome()) {
                throw IllegalStateException("A retirement registration error is already armed")
            }
            nextRegistrationError = Some(error)
        }
    }

    private func canRegisterHere(continuationAllowed: Bool): Bool {
        if (let Some(current) <- installedScope.get()) {
            return refEq(current, this) && (!draining ||
                (continuationAllowed && remaining != 0 && continuationScope.get().getOrDefault({ => false })))
        }
        false
    }

    /**
     * 在同一所有者作用域异步派发 I/O 续体，父操作须保持登记，嵌套请求仍须各自登记。
     *
     * @param body 在新任务中运行的续体。
     * @throws IllegalStateException 当前作用域缺失或不属于此所有者。
     */
    protected func continueIO(body: () -> Unit): Unit {
        if (let Some(current) <- installedScope.get()) {
            if (!refEq(current, this)) { throw IllegalStateException("Foreign continuation owner") }
        } else {
            throw IllegalStateException("Missing continuation owner")
        }
        spawn {
            installedScope.set(Some(this))
            continuationScope.set(Some(true))
            try { body() } finally {
                continuationScope.set(None)
                installedScope.set(None)
            }
        }
        ()
    }


    func requestCancel(): Unit { cancellation.cancel() }

    func drain(): Unit {
        synchronized(gate) { draining = true }
        try { cancellation.cancel() }
        finally { synchronized(gate) { while (remaining != 0) { gate.wait() } } }
    }

    func unregistered(): Unit {
        synchronized(gate) {
            remaining--
            if (remaining == 0) { gate.notifyAll() }
        }
    }
}

/**
 * 将一项实际工作计入所有者的排空条件，停止通知本身不结束登记。
 */
public class RetirementRegistration {
    private let gate = Monitor()
    private let owner: TaskScope
    private let subscriber: CancellationRegistration
    private var done = false

    init(owner: TaskScope, subscriber: CancellationRegistration) {
        this.owner = owner
        this.subscriber = subscriber
    }

    /**
     * 确认工作已退役，先撤销并等待停止回调，再释放一次登记；可重复调用。
     *
     * @throws IllegalStateException 在本登记的停止回调内试图等待自身。
     */
    public func retired(): Unit {
        subscriber.unsubscribe()
        synchronized(gate) {
            if (done) { return }
            owner.unregistered()
            done = true
        }
    }
}

/* Crossing the SDK Future with an uncaught Error can replace its object and
 * emit diagnostics. Carry the original outcome as data after scope drain. */
private enum ScopedOutcome<T> {
    | Value(T)
    | Failed(Exception)
    | Panicked(Error)

    func value(): T {
        match (this) {
            case Value(result) => result
            case Failed(problem) => throw problem
            case Panicked(problem) => throw problem
        }
    }
}

/**
 * 作用域任务的结果句柄，结果可用前先排空其拥有的退役登记。
 */
public class ScopeTask<T> {
    private let task: Future<ScopedOutcome<T>>
    private let owner: TaskScope

    /* The join handle exists before the SDK can start executing the body.
     * Once spawn returns, storing its Future cannot lose the task. */
    init(owner: TaskScope, body: () -> T, drained!: ?() -> Unit = None) {
        this.owner = owner
        this.task = spawn {
            try {
                installedScope.set(Some(owner))
                let result = try { body() }
                    finally {
                        try { owner.drain() }
                        finally {
                            installedScope.set(None)
                            if (let Some(notify) <- drained) { notify() }
                        }
                    }
                ScopedOutcome<T>.Value(result)
            } catch (failure: Exception) { ScopedOutcome<T>.Failed(failure) }
              catch (failure: Error) { ScopedOutcome<T>.Panicked(failure) }
        }
    }

    /**
     * 协作请求任务停止，可能同步运行停止回调，不等待任务退出。
     *
     * @throws Exception 首个停止回调失败为异常。
     * @throws Error 首个停止回调失败为错误。
     */
    public func requestCancel(): Unit { owner.requestCancel() }

    /**
     * 等待任务结束并排空所属登记，失败时重抛原失败对象。
     *
     * @return 任务体正常返回的值。
     * @throws Exception 任务执行或收尾抛出异常。
     * @throws Error 任务执行或收尾抛出错误。
     */
    public func await(): T { task.get().value() }

    /**
     * 不等待地观察完成结果，已完成的失败仍会重抛。
     *
     * @return 已排空并成功完成时的任务值；未完成时为 None。
     * @throws Exception 已完成的任务以异常失败。
     * @throws Error 已完成的任务以错误失败。
     */
    public func tryAwait(): ?T { task.tryGet().map { result => result.value() } }
}

/**
 * 在新作用域异步执行任务，退出时请求停止并等待登记退役。
 *
 * @param body 在新任务中执行并产生结果的函数。
 * @return 用于请求取消或观察结果的句柄。
 */
public func spawnScoped<T>(body: () -> T): ScopeTask<T> {
    ScopeTask<T>(TaskScope(), body)
}

/**
 * 启动新作用域任务，在排空后、结果可等待完成之前发送通知。
 *
 * @param body 在新任务中执行并产生结果的函数。
 * @param notify 排空后执行的通知，不得抛错、阻塞或等待本任务。
 * @return 用于请求取消或观察结果的句柄。
 */
public func spawnScopedAfterDrain<T>(body: () -> T, notify: () -> Unit): ScopeTask<T> {
    ScopeTask<T>(TaskScope(), body, drained: Some(notify))
}

/**
 * 以可归还的许可限制并发任务数，额度用尽时可等待或立即放弃。
 */
public class Limiter {
    private let gate = Monitor()
    private let capacity: Int64
    private var inUse: Int64 = 0
    @When[test]
    private var nextPermitError: Option<Error> = None

    /**
     * 创建初始额度全可用的并发限制器。
     *
     * @param capacity 同时可借出的最大许可数。
     * @throws IllegalArgumentException 容量不为正数。
     */
    public init(capacity: Int64) {
        if (capacity <= 0) { throw IllegalArgumentException("Limiter capacity must be positive") }
        this.capacity = capacity
    }

    /**
     * 观察尚可借出的额度。
     *
     * @return 当前可用许可数，查询不会预留额度。
     */
    public prop available: Int64 {
        get() { synchronized(gate) { capacity - inUse } }
    }

    /**
     * 等待直到能借出一份额度。
     *
     * @return 用完后必须关闭的许可。
     */
    public func acquire(): Permit {
        synchronized(gate) {
            while (inUse >= capacity) { gate.wait() }
            reservePermit()
        }
    }

    /**
     * 尝试借出一份额度，不等待其他任务释放。
     *
     * @return 成功时须关闭的许可，额度用尽时为 None。
     */
    public func tryAcquire(): Option<Permit> {
        synchronized(gate) {
            if (inUse >= capacity) { return None }
            Some(reservePermit())
        }
    }

    /* The monitor is held. Do not charge a permit until allocation succeeds. */
    private func reservePermit(): Permit {
        let permit = allocatePermit()
        inUse++
        permit
    }

    @When[!test]
    private func allocatePermit(): Permit { Permit(this) }

    @When[test]
    private func allocatePermit(): Permit {
        if (let Some(error) <- nextPermitError) { nextPermitError = None; throw error }
        Permit(this)
    }

    @When[test]
    func failNextPermitForTest(error: Error): Unit {
        synchronized(gate) { nextPermitError = Some(error) }
    }

    func release(): Unit {
        synchronized(gate) {
            if (inUse <= 0) { throw IllegalStateException("Limiter permit released twice") }
            inUse--
            gate.notifyAll()
        }
    }
}

/**
 * 代表一份并发额度，使用结束后关闭以归还额度。
 */
public class Permit <: Resource {
    private let gate = Monitor()
    private let limiter: Option<Limiter>
    private var released = false

    init(limiter: Limiter) { this.limiter = Some(limiter) }

    /**
     * 观察是否已有调用负责归还额度。
     *
     * @return 已开始关闭时为 true。
     */
    public func isClosed(): Bool { synchronized(gate) { released } }

    /**
     * 归还一份额度；并发或重复关闭只归还一次。
     */
    public func close(): Unit {
        let first = synchronized(gate) {
            if (released) {
                false
            } else {
                released = true
                true
            }
        }
        if (first) {
            if (let Some(owner) <- limiter) { owner.release() }
        }
    }
}
