package oros.http

import oros.concurrent.{CancellationToken, TaskScope}
import oros.io.{IOErrorKind, IOException, IOOptions}
import std.sync.Monitor

/**
 * 跨资源的接纳组等待统计。
 */
public struct HttpAdmissionSnapshot {
    /**
     * 记录组是否已永久封闭。
     * @return 组是否已永久封闭。
     */
    public let isSealed: Bool
    /**
     * 记录组内当前排队人数。
     * @return 组内当前排队人数。
     */
    public let waiting: Int64
    /**
     * 记录同时排队人数的历史峰值。
     * @return 同时排队人数的历史峰值。
     */
    public let highWaterWaiters: Int64

    init(closed: Bool, count: Int64, peak: Int64) {
        isSealed = closed
        waiting = count
        highWaterWaiters = peak
    }
}

/**
 * 线程安全地共享等待人数上限与单向封闭状态；排队仍由各资源负责，组不接管池和未归还租约。
 */
public class HttpAdmissionGroup {
    private let gate = Monitor()
    private let limit: Int64
    private let resources: ?HttpResourceLedger
    private var sealed = false
    private var waiting = 0
    private var peak = 0
    private var revision = 0u64

    /**
     * 仅共享排队上限和封闭信号。
     * @param maximumWaiters 零至 65536；零只允许即时接纳和物理握手。
     * @throws IllegalArgumentException 上限超出范围。
     */
    public init(maximumWaiters: Int64) {
        this(maximumWaiters, None)
    }

    /**
     * 同时执行分层资源限制；参与的池须配置请求接纳并能核实物理退役。
     * @param resources 共享资源策略。
     * @param maximumWaiters 零至 65536 的组内等待上限。
     * @throws IllegalArgumentException 等待上限超出范围。
     */
    public init(resources: HttpResourcePolicy, maximumWaiters: Int64) {
        this(maximumWaiters, Some(resources))
    }

    private init(maximumWaiters: Int64, policy: ?HttpResourcePolicy) {
        if (maximumWaiters < 0 || maximumWaiters > 65536) {
            throw IllegalArgumentException("Invalid shared HTTP waiter limit")
        }
        limit = maximumWaiters
        resources = policy.map { selected => HttpResourceLedger(selected) }
    }

    /**
     * 永久拒绝新授权并唤醒等待者，不撤销此前授权或等待清理，重复调用无效。
     */
    public func seal(): Unit {
        synchronized(gate) {
            if (sealed) { return }
            sealed = true
            waiting = 0
            gate.notifyAll()
        }
    }

    /**
     * 以常数时间观察本组排队状态。
     * @return 当前封闭状态、等待数和峰值。
     */
    public func snapshot(): HttpAdmissionSnapshot {
        synchronized(gate) { HttpAdmissionSnapshot(sealed, waiting, peak) }
    }

    prop metered: Bool { get() { resources.isSome() } }

    @When[test]
    internal var failNextResourceInsert: ?OutOfMemoryError = None

    /**
     * 按非空行数线性复制资源统计，时间戳来自系统单调时钟。
     * @return 无资源策略时为 None，否则为独立快照。
     */
    public func resourceSnapshot(): ?HttpResourceSnapshot {
        synchronized(gate) {
            resources.map { ledger => ledger.snapshot(HttpAdmissionSnapshot(sealed, waiting, peak)) }
        }
    }

    func reserveResource(key: HttpResourceKey, kind: HttpResourceKind, options: IOOptions,
        ticket!: ?HttpAdmissionTicket = None, caller!: CancellationToken = CancellationToken.none): ?HttpResourceCharge {
        synchronized(gate) {
            checkLocked(options, caller)
            let charge = resources.getOrThrow().reserve(this, key, kind)
            if (charge.isSome() && let Some(active) <- ticket) { removeLocked(active) }
            charge
        }
    }

    func activateResource(charge: HttpResourceCharge): Unit {
        synchronized(gate) { resources.getOrThrow().activate(charge) }
    }

    func releaseResource(charge: HttpResourceCharge): Unit {
        synchronized(gate) { resources.getOrThrow().release(charge) }
    }

    func selectIdle(key: HttpResourceKey, kind: HttpResourceKind, options: IOOptions,
        candidates: Array<HttpIdleCandidate>, local!: HttpIdleConstraint = HttpIdleConstraint.AnySlot): ?Array<Int64> {
        let selection = HttpIdleSelection(candidates)
        synchronized(gate) {
            checkLocked(options, CancellationToken.none)
            selection.select(resources.getOrThrow(), key, kind, local)
        }
    }

    // Local owner -> group only. Never sample user clocks or call back into an owner here.
    private func checkLocked(options: IOOptions, caller: CancellationToken): Unit {
        // A joined notification can lag the original caller's published stop.
        if (caller.isCancellationRequested || options.token.isCancellationRequested ||
            (TaskScope.current().map { s => s.isCancellationRequested } ?? false)) {
            throw IOException(IOErrorKind.Cancelled, 0)
        }
        if (sealed) { throw IOException(IOErrorKind.Closed, 0) }
    }

    func check(options: IOOptions, caller!: CancellationToken = CancellationToken.none): Unit {
        synchronized(gate) { checkLocked(options, caller) }
    }

    func register(options: IOOptions, caller!: CancellationToken = CancellationToken.none): HttpAdmissionTicket {
        synchronized(gate) {
            checkLocked(options, caller)
            if (waiting >= limit) { throw IOException(IOErrorKind.Busy, 0) }
            let ticket = HttpAdmissionTicket(this)
            waiting++
            peak = max(peak, waiting)
            ticket
        }
    }

    func remove(ticket: HttpAdmissionTicket, claim: ?IOOptions): Unit {
        synchronized(gate) {
            if (let Some(options) <- claim) { checkLocked(options, CancellationToken.none) }
            removeLocked(ticket)
        }
    }

    private func removeLocked(ticket: HttpAdmissionTicket): Unit {
        if (ticket.pending) {
            ticket.pending = false
            if (!sealed) { waiting-- }
        }
    }

    // Capture before releasing the local predicate lock; park without that lock.
    func version(): UInt64 { synchronized(gate) { revision } }

    func signal(): Unit {
        synchronized(gate) {
            if (sealed) { return }
            revision++
            gate.notifyAll()
        }
    }

    func waitForChange(observed: UInt64): Unit {
        synchronized(gate) {
            while (!sealed && observed == revision) { gate.wait() }
        }
    }
}

class HttpAdmissionTicket {
    private let group: HttpAdmissionGroup
    var pending = true // Protected by the group, including concurrent local and group seals.

    init(group: HttpAdmissionGroup) { this.group = group }

    func claim(options: IOOptions): Unit { group.remove(this, Some(options)) }
    func leave(): Unit { group.remove(this, None) }
}

func checkPoolAdmission(bound: ?HttpAdmissionGroup, options: IOOptions): Unit {
    if (let Some(group) <- bound) {
        group.check(options)
    } else if (options.token.isCancellationRequested ||
        (TaskScope.current().map { scope => scope.isCancellationRequested } ?? false)) {
        throw IOException(IOErrorKind.Cancelled, 0)
    }
}
