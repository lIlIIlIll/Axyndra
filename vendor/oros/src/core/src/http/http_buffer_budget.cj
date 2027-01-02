/* Content reservation adapted from Wirestack d496a242, src/internal/http_resource_budget.cj
 * (Apache-2.0). This queue owns only bytes, never a request, stream or socket. */
package oros.http

import oros.concurrent.TaskScope
import oros.io.{IOErrorKind, IOException, IOOptions}
import oros.time.Clock
import std.collection.ArrayList
import std.sync.Monitor

/**
 * HTTP 内容存储额度的瞬时占用统计。
 */
public struct HttpBufferSnapshot {
    /**
     * 记录当前尚未归还的预留字节数。
     * @return 当前尚未归还的预留字节数。
     */
    public let reservedBytes: UInt64
    /**
     * 记录同时预留字节数的峰值。
     * @return 同时预留字节数的峰值。
     */
    public let highWaterBytes: UInt64
    /**
     * 记录等待内容存储额度的人数。
     * @return 等待内容存储额度的人数。
     */
    public let waiting: Int64
    /**
     * 记录预算是否已关闭。
     * @return 预算是否已关闭。
     */
    public let isClosed: Bool

    init(used: UInt64, peak: UInt64, waiting: Int64, closed: Bool) {
        reservedBytes = used
        highWaterBytes = peak
        this.waiting = waiting
        isClosed = closed
    }
}

/**
 * 代表一次内容存储字节预留，使用结束必须归还。
 */
public class HttpBufferLease {
    private let budget: HttpBufferBudget
    let bytes: UInt64
    internal var groupTicket: ?HttpAdmissionTicket = None
    var released = false // Guarded by the budget monitor.

    init(budget: HttpBufferBudget, bytes: UInt64) { this.budget = budget; this.bytes = bytes }

    func leaveGroupTicket(): Unit {
        if (let Some(ticket) <- groupTicket) {
            groupTicket = None
            ticket.leave()
        }
    }

    /**
     * 归还本次额度，预算已关闭也有效；并发调用仅归还一次。
     */
    public func close(): Unit { budget.release(this) }
}

/**
 * 跨 HTTP 内容存储共享的线程安全字节额度，按先进先出排队，不代替传输或请求额度。
 */
public class HttpBufferBudget {
    private let maximumBytes: UInt64
    private let maximumWaiters: Int64
    private let group: ?HttpAdmissionGroup
    private let gate = Monitor()
    private let queue = ArrayList<HttpBufferLease>()
    private let entering = ThreadLocal<Bool>()
    private var used = 0u64
    private var peak = 0u64
    private var closed = false
    private var revision = 0u64

    /**
     * 创建独立预算。
     * @param maximumBytes 可预留的总字节数，必须为正。
     * @param maximumWaiters 零至 65536，默认零，无法即时取得就失败。
     * @throws IllegalArgumentException 字节数为零或队列容量越界。
     */
    public init(maximumBytes: UInt64, maximumWaiters!: Int64 = 0) {
        this(None, maximumBytes, maximumWaiters)
    }

    /**
     * 共享组的封闭和排队上限，保留本预算的独立字节限制。
     * @param group 参与的接纳组。
     * @param maximumBytes 可预留的正字节数。
     * @param maximumWaiters 本地队列容量，默认零。
     * @throws IllegalArgumentException 字节数为零或队列容量不在零至 65536。
     */
    public init(group: HttpAdmissionGroup, maximumBytes: UInt64, maximumWaiters!: Int64 = 0) {
        this(Some(group), maximumBytes, maximumWaiters)
    }

    private init(group: ?HttpAdmissionGroup, maximumBytes: UInt64, maximumWaiters: Int64) {
        if (maximumBytes == 0 || maximumWaiters < 0 || maximumWaiters > 65536) {
            throw IllegalArgumentException("Invalid HTTP content buffer bounds")
        }
        this.maximumBytes = maximumBytes
        this.maximumWaiters = maximumWaiters
        this.group = group
    }

    /**
     * 观察预算占用，不预留字节。
     * @return 字节占用、峰值、排队和关闭状态。
     */
    public func snapshot(): HttpBufferSnapshot {
        synchronized(gate) { HttpBufferSnapshot(used, peak, queue.size, closed) }
    }

    /**
     * 预留内容存储额度；等待时不能持有归还较早租约所需的资源。
     * @param bytes 从一到预算总量的字节数。
     * @param clock 判断期限的时钟，回调不能重入。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @return 使用后须关闭的租约。
     * @throws IllegalArgumentException 字节数越界或期限时钟不匹配。
     * @throws IllegalStateException 重入预留。
     * @throws IOException 队满报 Busy(0)，关闭、取消或到期也会失败。
     */
    public func reserve(bytes: UInt64, clock: Clock, options!: IOOptions = IOOptions()): HttpBufferLease {
        reserve(bytes, clock, options, immediateOnly: false)
    }

    /**
     * 为已持有 HTTP/2 流的操作预留额度，绑定共享组时不得排队等待。
     * @param bytes 从一到预算总量的字节数。
     * @param clock 判断期限的时钟。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @return 须归还的内容租约。
     * @throws IllegalArgumentException 字节数越界或期限时钟不匹配。
     * @throws IllegalStateException 重入预留。
     * @throws IOException 无可用额度且不可等待、关闭或停止。
     */
    protected func reserveForOpenStream(
        bytes: UInt64,
        clock: Clock,
        options!: IOOptions = IOOptions()
    ): HttpBufferLease {
        reserve(bytes, clock, options, immediateOnly: true)
    }

    private func reserve(bytes: UInt64, clock: Clock, options: IOOptions, immediateOnly!: Bool): HttpBufferLease {
        if (bytes == 0 || bytes > maximumBytes) {
            throw IllegalArgumentException("HTTP buffer reservation must fit the budget")
        }
        if (entering.get().isSome()) { throw IllegalStateException("Reentrant HTTP buffer reservation") }
        entering.set(Some(true))
        try {
            let lease = HttpBufferLease(this, bytes)
            if (enter(lease, clock, options, immediateOnly)) { return lease }
            var admitted = false
            try {
                awaitCapacity(lease, clock, options)
                // Keep the head in place through detach. Other grants cannot reduce
                // its available capacity while a clock or stop callback runs.
                options.checkActive(clock)
                synchronized(gate) {
                    checkAdmission(options)
                    if (let Some(ticket) <- lease.groupTicket) {
                        ticket.claim(options)
                        lease.groupTicket = None
                    }
                    queue.remove(at: 0)
                    charge(lease)
                    admitted = true
                    signalLocked()
                    lease
                }
            } finally { if (!admitted) { withdraw(lease) } }
        } finally { entering.set(None<Bool>) }
    }

    // Even the fast path needs a sample taken after capacity became available.
    // Never call an application clock under the budget monitor.
    private func enter(lease: HttpBufferLease, clock: Clock, options: IOOptions, immediateOnly: Bool): Bool {
        while (true) {
            let before = synchronized(gate) { revision }
            options.checkActive(clock)
            synchronized(gate) {
                if (revision != before) { continue }
                checkAdmission(options)
                if (let Some(admission) <- group) { admission.check(options) }
                if (queue.isEmpty() && lease.bytes <= maximumBytes - used) {
                    charge(lease)
                    return true
                }
                if (immediateOnly && group.isSome()) { throw IOException(IOErrorKind.Busy, 0) }
                if (queue.size >= maximumWaiters) { throw IOException(IOErrorKind.Busy, 0) }
                if (let Some(admission) <- group) {
                    lease.groupTicket = Some(admission.register(options))
                }
                var queued = false
                try {
                    queue.add(lease)
                    queued = true
                } finally { if (!queued) { lease.leaveGroupTicket() } }
                revision++
                return false
            }
        }
        false
    }

    private func checkAdmission(options: IOOptions): Unit {
        if (options.token.isCancellationRequested || (TaskScope.current().map { s => s.isCancellationRequested } ?? false)) {
            throw IOException(IOErrorKind.Cancelled, 0)
        }
        if (closed) { throw IOException(IOErrorKind.Closed, 0) }
    }

    private func charge(lease: HttpBufferLease): Unit {
        revision++
        used += lease.bytes
        peak = max(peak, used)
    }

    private func awaitCapacity(lease: HttpBufferLease, clock: Clock, options: IOOptions): Unit {
        options.withStopNotifications(clock, { => synchronized(gate) { signalLocked() } }, { =>
            var ready = false
            try {
                while (true) {
                    let before = synchronized(gate) { revision }
                    options.checkActive(clock)
                    if (let Some(admission) <- group) {
                        let version = synchronized(gate) {
                            if (before != revision) { continue }
                            checkAdmission(options)
                            let currentVersion = admission.version()
                            admission.check(options)
                            if (refEq(queue[0], lease) && lease.bytes <= maximumBytes - used) { ready = true; return }
                            currentVersion
                        }
                        admission.waitForChange(version)
                    } else {
                        synchronized(gate) {
                            if (before != revision) { continue }
                            checkAdmission(options)
                            if (refEq(queue[0], lease) && lease.bytes <= maximumBytes - used) { ready = true; return }
                            gate.wait()
                        }
                    }
                }
            } finally {
                if (!ready && group.isSome()) { synchronized(gate) { lease.leaveGroupTicket() } }
            }
        })
    }

    private func withdraw(lease: HttpBufferLease): Unit {
        synchronized(gate) {
            lease.leaveGroupTicket()
            for (i in 0..queue.size) {
                if (refEq(queue[i], lease)) {
                    queue.remove(at: i)
                    if (i == 0) { signalLocked() } else { revision++ }
                    return
                }
            }
        }
    }

    func release(lease: HttpBufferLease): Unit {
        synchronized(gate) {
            if (lease.released) { return }
            lease.released = true
            used -= lease.bytes
            if (!queue.isEmpty()) { signalLocked() } else { revision++ }
        }
    }

    /**
     * 拒绝新预留并唤醒等待者，不撤销已发租约；可重复关闭。
     */
    public func close(): Unit {
        synchronized(gate) {
            if (closed) { return }
            closed = true
            if (group.isSome()) {
                for (lease in queue) { lease.leaveGroupTicket() }
            }
            signalLocked()
        }
    }

    private func signalLocked(): Unit {
        revision++
        gate.notifyAll()
        if (let Some(admission) <- group) { admission.signal() }
    }
}
