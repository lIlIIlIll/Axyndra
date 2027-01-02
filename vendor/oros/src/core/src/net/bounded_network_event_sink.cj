/* Adapted from Wirestack src/observability/bounded_network_event_sink.cj
 * at d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0).
 * Uses the Oros FIFO, absolute budgets, cancellation, and task scope. */
package oros.net

import oros.concurrent.{CancellationSource, CancellationToken, ScopeTask, spawnScoped}
import oros.io.IOOptions
import oros.time.{MonotonicInstant, SystemClock}
import std.deriving.Derive
import std.sync.Monitor

/**
 * 在接收器的工作任务中按先进先出顺序导出事件。
 */
public interface NetworkEventExporter {
    /**
     * 同步导出一批事件；抛出异常或错误时接收器丢弃整批，不重试或披露错误。
     *
     * @param events 按接收顺序排列的本批事件。
     * @param options 携带关闭令牌和本次导出期限的协作式 I/O 选项。
     */
    func export(events: Array<NetworkEvent>, options: IOOptions): Unit
}

/**
 * 限定等待队列、导出批次、采样频率和单次等待时间。
 */
public struct NetworkEventSinkConfig {
    /**
     * 等待队列容量，不包括在途批次。
     *
     * @return 最多保留的事件数。
     */
    public let capacity: Int64
    /**
     * 单批导出上限。
     *
     * @return 每次最多提交的事件数。
     */
    public let batchSize: Int64
    /**
     * 按事件标识取模的采样间隔。
     *
     * @return 保留余数为零的事件，1 表示全收。
     */
    public let sampleEvery: Int64
    /**
     * 每次导出、刷新或关闭的时长上限。
     *
     * @return 不超过 5 秒的正时长。
     */
    public let shutdownCap: Duration

    /**
     * 配置有界导出器；减小队列容量时须同时检查批次上限。
     *
     * @param capacity 队列可容纳 1 至 4096 个事件，默认 256。
     * @param batchSize 每批 1 至 capacity 个事件，默认 64。
     * @param sampleEvery 采样间隔 1 至 65536，默认 1。
     * @param shutdownCap 单次等待或操作的正时长上限，最多 5 秒，默认 1 秒。
     * @throws IllegalArgumentException 任一参数越界。
     */
    public init(capacity!: Int64 = 256, batchSize!: Int64 = 64,
        sampleEvery!: Int64 = 1, shutdownCap!: Duration = Duration.second) {
        requireNetworkEventCapacity(capacity)
        if (batchSize < 1 || batchSize > capacity || sampleEvery < 1 || sampleEvery > 65536 ||
            shutdownCap <= Duration.Zero || shutdownCap > 5 * Duration.second) {
            throw IllegalArgumentException("invalid bounded event sink limits")
        }
        this.capacity = capacity
        this.batchSize = batchSize
        this.sampleEvery = sampleEvery
        this.shutdownCap = shutdownCap
    }
}

/**
 * 在同一时刻采集接收器的队列、任务和导出状态。累计计数饱和于 Int64.Max，任务退出以 Future 完成为准。
 */
public struct NetworkEventSinkSnapshot {
    /**
     * 等待队列容量。
     *
     * @return 不含在途批次的事件数上限。
     */
    public let capacity: Int64
    /**
     * 等待导出器处理的队列占用。
     *
     * @return 不含已取出批次的事件数。
     */
    public let queuedEvents: Int64
    /**
     * 活动批次的规模。
     *
     * @return 已取出但尚未结算的事件数。
     */
    public let inFlightEvents: Int64
    /**
     * 导出任务是否仍未结束。
     *
     * @return 包含作用域退役时间的运行状态。
     */
    public let workerRunning: Bool
    /**
     * 关闭取消通知是否仍在派发。
     *
     * @return 派发任务启动但未结束时为真。
     */
    public let dispatcherRunning: Bool
    /**
     * 取消通知是否已派发完毕。
     *
     * @return 派发任务已结束时为真。
     */
    public let cancellationCompleted: Bool
    /**
     * 接收器是否已停止接纳。
     *
     * @return 封闭后即为真，不保证工作任务已退出。
     */
    public let closed: Bool
    /**
     * 累计被采样规则过滤的事件数。
     *
     * @return 未通过标识取模筛选的数量，不算队满丢弃。
     */
    public let sampledOutEvents: Int64
    /**
     * 累计因队列满而丢弃的新事件数。
     *
     * @return 保留旧事件而拒绝新事件的次数。
     */
    public let queueFullDroppedEvents: Int64
    /**
     * 累计在停止接纳后提交的事件数。
     *
     * @return 队列封闭后被拒的事件总数。
     */
    public let closedDroppedEvents: Int64
    /**
     * 累计因关闭或内部故障清退的事件数。
     *
     * @return 包含内部故障中未结算的在途事件。
     */
    public let shutdownDroppedEvents: Int64
    /**
     * 累计因导出回调失败而丢弃的事件数。
     *
     * @return 所有失败批次的事件总数。
     */
    public let exportFaultDroppedEvents: Int64
    /**
     * 累计导出故障。
     *
     * @return 抛出异常或错误的批次数，而非事件数。
     */
    public let exportFaults: Int64
    /**
     * 累计完成导出的事件数。
     *
     * @return 回调正常返回的批次所含事件总数，不保证送达。
     */
    public let exportedEvents: Int64

    init(ring: NetworkEventRing, counts: NetworkExportCounters, inFlight: Int64, workerRunning: Bool,
        dispatch: NetworkDispatchState, closed: Bool) {
        capacity = ring.capacity
        queuedEvents = ring.queued
        inFlightEvents = inFlight
        this.workerRunning = workerRunning
        dispatcherRunning = dispatch == NetworkDispatchState.Running
        cancellationCompleted = dispatch == NetworkDispatchState.Returned
        this.closed = closed
        sampledOutEvents = counts.sampled
        queueFullDroppedEvents = ring.dropped
        closedDroppedEvents = counts.afterClose
        shutdownDroppedEvents = counts.shutdown
        exportFaultDroppedEvents = counts.faultDrops
        exportFaults = counts.faults
        exportedEvents = counts.exported
    }
}

class NetworkExportCounters {
    var sampled: Int64 = 0
    var afterClose: Int64 = 0
    var shutdown: Int64 = 0
    var faultDrops: Int64 = 0
    var faults: Int64 = 0
    var exported: Int64 = 0
}

@Derive[Equatable]
enum NetworkDispatchState { | Unstarted | Running | Returned }

private enum NetworkExportFailure {
    | Failed(Exception)
    | Panicked(Error)

    func raise(): Nothing {
        match (this) {
            case Failed(problem) => throw problem
            case Panicked(problem) => throw problem
        }
    }
}

/**
 * 用一个工作任务分批导出事件；提交不等待导出回调，队满时丢弃新事件。所有者须显式关闭，接收器不接管导出传输。
 */
public class BoundedNetworkEventSink <: NetworkEventSink & NetworkEventStatistics {
    private let config: NetworkEventSinkConfig
    private let exporter: NetworkEventExporter
    private let gate = Monitor()
    private let ring: NetworkEventRing
    private let counts = NetworkExportCounters()
    private let cancellation = CancellationSource()
    private let clock = SystemClock()
    private var worker: ?ScopeTask<Unit> = None
    private var dispatcher: ?Future<Unit> = None
    private var workerThread: ?Thread = None
    private var dispatcherThread: ?Thread = None
    private var workerBodyReturned = false
    @When[test]
    var beforeWaitForTest: ?() -> Unit = None

    @When[test]
    private func observeWait(): Unit {
        if (let Some(notify) <- beforeWaitForTest) { notify() }
    }

    @When[!test]
    private func observeWait(): Unit { () }
    private var dispatcherBodyReturned = false
    private var inFlight: Int64 = 0
    private var closed = false
    private var internalFailure: ?NetworkExportFailure = None

    /**
     * 建立有界队列并启动导出工作任务。
     *
     * @param exporter 借用的批量导出回调实现。
     * @param config 队列和导出限额，默认采用 NetworkEventSinkConfig 的默认配置。
     */
    public init(exporter: NetworkEventExporter, config!: NetworkEventSinkConfig = NetworkEventSinkConfig()) {
        this.exporter = exporter
        this.config = config
        ring = NetworkEventRing(config.capacity)
        synchronized(gate) { worker = Some(spawnScoped { work() }) }
    }

    @When[test]
    func awaitWorkerForTest(): Unit {
        let handle = synchronized(gate) { worker.getOrThrow() }
        handle.await()
    }

    @When[test]
    func awaitDispatcherForTest(): Unit {
        let handle = synchronized(gate) { dispatcher.getOrThrow() }
        handle.get()
    }

    /**
     * 依次选用请求、尝试或连接标识采样，均缺失时按零处理。命中后尝试入队，已关闭或队满时丢弃。
     *
     * @param event 待记录的网络观察事件。
     */
    public func emit(event: NetworkEvent): Unit {
        synchronized(gate) {
            if (closed) { counts.afterClose = addNetworkEventCount(counts.afterClose, 1); return }
            if (config.sampleEvery > 1) {
                let id = event.requestId ?? (event.attemptId ?? (event.connectionId ?? 0))
                if (id % config.sampleEvery != 0) { counts.sampled = addNetworkEventCount(counts.sampled, 1); return }
            }
            if (ring.offer(event) && ring.queued == 1) { gate.notifyAll() }
        }
    }

    /**
     * 汇总队列占用和丢弃情况，不计采样过滤。
     *
     * @return 本接收器的容量、排队数及累计丢弃数。
     */
    public func snapshot(): NetworkEventBufferSnapshot {
        synchronized(gate) {
            let dropped = addNetworkEventCount(addNetworkEventCount(ring.dropped, counts.afterClose),
                addNetworkEventCount(counts.shutdown, counts.faultDrops))
            NetworkEventBufferSnapshot(ring.capacity, ring.queued, dropped)
        }
    }

    /**
     * 同时观察队列、在途批次、任务和导出结果。
     *
     * @return 本接收器在同一时刻的详细快照。
     */
    public func detailedSnapshot(): NetworkEventSinkSnapshot {
        synchronized(gate) {
            NetworkEventSinkSnapshot(ring, counts, inFlight, workerRunningLocked(), dispatchLocked(), closed)
        }
    }

    /**
     * 等待队列为空且没有在途导出，不保证已送达或工作任务已退出。
     *
     * @param token 停止等待的令牌，默认不取消。
     * @param deadline 系统单调时钟下的绝对期限，默认仅受 shutdownCap 限制，指定时取较早者。
     * @return 观察到空闲时为真；取消、到期或从工作或派发线程重入时为假。
     */
    public func flush(token!: CancellationToken = CancellationToken.none, deadline!: ?MonotonicInstant = None): Bool {
        awaitIdle(token, waitLimit(deadline), join: false)
    }

    /**
     * 即使调用方已停止也封闭队列、丢弃排队事件并请求取消导出。不会强制终止导出器。
     *
     * @param token 停止等待的令牌，默认不取消。
     * @param deadline 系统单调时钟下的绝对期限，默认仅受 shutdownCap 限制，指定时取较早者。
     * @return 仅在工作作用域和取消派发任务均结束后返回真；取消、到期或重入时返回假。
     * @throws Exception 收拢工作任务时发现内部异常，导出回调失败不在此列。
     * @throws Error 收拢工作任务时发现内部错误。
     */
    public func close(token!: CancellationToken = CancellationToken.none, deadline!: ?MonotonicInstant = None): Bool {
        let limit = waitLimit(deadline)
        synchronized(gate) {
            sealLocked()
            if (dispatcher.isNone()) { dispatcher = Some(spawn { dispatchCancellation() }) }
        }
        awaitIdle(token, limit, join: true)
    }

    private func waitLimit(requested: ?MonotonicInstant): MonotonicInstant {
        let cap = clock.now() + config.shutdownCap
        if (let Some(value) <- requested && value - cap < Duration.Zero) { return value }
        cap
    }

    private func awaitIdle(token: CancellationToken, limit: MonotonicInstant, join!: Bool): Bool {
        synchronized(gate) {
            let current = Thread.currentThread.id
            if (workerThread.map { owner => owner.id == current } ?? false) { return false }
            if (dispatcherThread.map { owner => owner.id == current } ?? false) { return false }
        }
        let registration = token.subscribe({ => synchronized(gate) { gate.notifyAll() } })
        try {
            synchronized(gate) {
                while (true) {
                    let remaining = limit - clock.now()
                    if (token.isCancellationRequested || remaining <= Duration.Zero) { return false }
                    let workerLive = join && workerRunningLocked()
                    let dispatcherLive = join && dispatchLocked() != NetworkDispatchState.Returned
                    if (!workerLive && !dispatcherLive && ring.queued == 0 && inFlight == 0) {
                        if (join) {
                            let _ = worker.getOrThrow().tryAwait()
                            if (let Some(problem) <- internalFailure) { problem.raise() }
                        }
                        return !token.isCancellationRequested && limit - clock.now() > Duration.Zero
                    }
                    let publishing = (workerLive && workerBodyReturned) || (dispatcherLive && dispatcherBodyReturned)
                    // Probe the Future only while its body has already issued
                    // the last notification. Return from that body isn't exit.
                    observeWait()
                    gate.wait(timeout: if (publishing) { min(remaining, Duration.millisecond) } else { remaining })
                }
            }
            false
        } finally { registration.unsubscribe() }
    }

    private func sealLocked(): Unit {
        if (!closed) {
            closed = true
            counts.shutdown = addNetworkEventCount(counts.shutdown, ring.discard())
            gate.notifyAll()
        }
    }

    private func workerRunningLocked(): Bool {
        try { worker.getOrThrow().tryAwait().isNone() }
        catch (_: Exception) { false }
        catch (_: Error) { false }
    }

    private func dispatchLocked(): NetworkDispatchState {
        if (let Some(task) <- dispatcher) {
            if (task.tryGet().isSome()) { return NetworkDispatchState.Returned }
            return NetworkDispatchState.Running
        }
        NetworkDispatchState.Unstarted
    }

    private func dispatchCancellation(): Unit {
        synchronized(gate) { dispatcherThread = Some(Thread.currentThread) }
        try { cancellation.cancel() }
        catch (_: Exception) { () }
        catch (_: Error) { () }
        finally { synchronized(gate) { dispatcherBodyReturned = true; gate.notifyAll() } }
    }

    private func work(): Unit {
        synchronized(gate) { workerThread = Some(Thread.currentThread) }
        try {
            while (true) {
                let batch = synchronized(gate) {
                    while (ring.queued == 0 && !closed) { gate.wait() }
                    if (closed) { return }
                    let selected = ring.take(config.batchSize)
                    inFlight = selected.size
                    selected
                }
                let options = IOOptions(token: cancellation.token, deadline: Some(clock.now() + config.shutdownCap))
                settleBatch(exportBatch(batch, options))
            }
        } catch (problem: Exception) { stopAfterInternalFailure(NetworkExportFailure.Failed(problem)) }
          catch (problem: Error) { stopAfterInternalFailure(NetworkExportFailure.Panicked(problem)) }
        finally { synchronized(gate) { workerBodyReturned = true; gate.notifyAll() } }
    }

    private func exportBatch(batch: Array<NetworkEvent>, options: IOOptions): Bool {
        try { exporter.export(batch, options); true }
        catch (_: Exception) { false }
        catch (_: Error) { false }
    }

    private func settleBatch(exported: Bool): Unit {
        synchronized(gate) {
            if (exported) { counts.exported = addNetworkEventCount(counts.exported, inFlight) }
            else {
                counts.faults = addNetworkEventCount(counts.faults, 1)
                counts.faultDrops = addNetworkEventCount(counts.faultDrops, inFlight)
            }
            inFlight = 0
            gate.notifyAll()
        }
    }

    private func stopAfterInternalFailure(problem: NetworkExportFailure): Unit {
        synchronized(gate) {
            internalFailure = Some(problem)
            counts.shutdown = addNetworkEventCount(counts.shutdown, inFlight)
            inFlight = 0
            sealLocked()
        }
    }
}
