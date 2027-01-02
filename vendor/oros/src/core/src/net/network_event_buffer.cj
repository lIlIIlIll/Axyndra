package oros.net

import std.sync.Mutex

/* Adapted for Oros from Wirestack src/network_event_buffer.cj at
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0).
 * Moved to oros.net; unchanged drop-newest FIFO and atomic counters. */

func addNetworkEventCount(previous: Int64, count: Int64): Int64 {
    if (previous > Int64.Max - count) { Int64.Max } else { previous + count }
}

func requireNetworkEventCapacity(capacity: Int64): Unit {
    if (capacity < 1 || capacity > 4096) {
        throw IllegalArgumentException("network event capacity must be from one through 4096")
    }
}

// One caller-locked queue for the passive FIFO and the optional exporter.
class NetworkEventRing {
    let capacity: Int64
    private let slots: Array<?NetworkEvent>
    private var head: Int64 = 0
    private var count: Int64 = 0
    private var fullDrops: Int64 = 0

    init(capacity: Int64) {
        requireNetworkEventCapacity(capacity)
        this.capacity = capacity
        slots = Array<?NetworkEvent>(capacity, repeat: None)
    }

    prop queued: Int64 { get() { count } }
    prop dropped: Int64 { get() { fullDrops } }

    func offer(event: NetworkEvent): Bool {
        if (count == capacity) { fullDrops = addNetworkEventCount(fullDrops, 1); return false }
        slots[(head + count) % capacity] = Some(event)
        count++
        true
    }

    func take(maximum: Int64): Array<NetworkEvent> {
        let size = min(maximum, count)
        let batch = Array<NetworkEvent>(size, { index => slots[(head + index) % capacity].getOrThrow() })
        removePrefix(size)
        batch
    }

    func discard(): Int64 {
        let removed = count
        removePrefix(removed)
        removed
    }

    private func removePrefix(size: Int64): Unit {
        for (index in 0..size) { slots[(head + index) % capacity] = None }
        head = (head + size) % capacity
        count -= size
    }
}

/**
 * 同一有界队列的原子计数快照，不按连接或请求分别计数。
 */
public struct NetworkEventBufferSnapshot {
    /**
     * 等待队列容量。
     *
     * @return 可保留的事件数上限。
     */
    public let capacity: Int64
    /**
     * 尚待排空或导出的事件。
     *
     * @return 不含在途导出批次的排队数。
     */
    public let queuedEvents: Int64
    /**
     * 累计丢弃的观察事件。
     *
     * @return 饱和于 Int64.Max 的事件数。
     */
    public let droppedEvents: Int64
    /**
     * 校验容量、占用和累计丢弃数量。
     *
     * @param capacity 可容纳的事件数，范围为 1 至 4096。
     * @param queuedEvents 当前排队事件数，不超过容量。
     * @param droppedEvents 累计丢弃事件数。
     * @throws IllegalArgumentException 容量越界、计数为负或排队数大于容量。
     */
    public init(capacity: Int64, queuedEvents: Int64, droppedEvents: Int64) {
        requireNetworkEventCapacity(capacity)
        if (queuedEvents < 0 || queuedEvents > capacity || droppedEvents < 0) {
            throw IllegalArgumentException("network event queue counters exceed their bounds")
        }
        this.capacity = capacity; this.queuedEvents = queuedEvents; this.droppedEvents = droppedEvents
    }
}

/**
 * 供有界接收器选择实现的队列统计接口。
 */
public interface NetworkEventStatistics {
    /**
     * 在同一时刻采样一个接收器的队列。
     *
     * @return 仅属于该接收器的容量、占用和丢弃计数。
     */
    func snapshot(): NetworkEventBufferSnapshot
}

/**
 * 固定容量的先进先出诊断队列，队满时保留已有事件并丢弃新事件。
 */
public class NetworkEventBuffer <: NetworkEventSink & NetworkEventStatistics {
    private let mutex = Mutex()
    private let ring: NetworkEventRing
    /**
     * 分配固定容量的事件队列。
     *
     * @param capacity 可容纳的事件数，范围为 1 至 4096，默认 256。
     * @throws IllegalArgumentException 容量不在 1 至 4096 之间。
     */
    public init(capacity!: Int64 = 256) { ring = NetworkEventRing(capacity) }
    /**
     * 尝试追加一条事件，不调用外部回调；队满时仅累计丢弃数。
     *
     * @param event 待记录的网络观察事件。
     */
    public func emit(event: NetworkEvent): Unit {
        synchronized(mutex) { let _ = ring.offer(event) }
    }
    /**
     * 按接收顺序取走全部事件并清空队列，不清除累计丢弃数。
     *
     * @return 从最早到最新的独立事件数组，无事件时为空。
     */
    public func drain(): Array<NetworkEvent> {
        synchronized(mutex) { ring.take(ring.queued) }
    }
    /**
     * 不移除事件地查看缓冲区状态。
     *
     * @return 容量、当前排队数和累计丢弃数的原子快照。
     */
    public func snapshot(): NetworkEventBufferSnapshot {
        synchronized(mutex) { NetworkEventBufferSnapshot(ring.capacity, ring.queued, ring.dropped) }
    }
}
