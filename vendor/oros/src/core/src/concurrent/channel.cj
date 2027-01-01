package oros.concurrent

import std.collection.ArrayQueue
import std.sync.Monitor

/**
 * 容量固定的线程安全先进先出通道。关闭后拒绝新发送，仍可取走已入队的值。
 */
public class Channel<T> {
    private let gate = Monitor()
    private let capacity: Int64
    private let values = ArrayQueue<T>()
    private var closed = false

    /**
     * 创建空的有界通道。
     *
     * @param capacity 最多同时排队的元素数。
     * @throws IllegalArgumentException 容量不为正数。
     */
    public init(capacity: Int64) {
        if (capacity <= 0) { throw IllegalArgumentException("Channel capacity must be positive") }
        this.capacity = capacity
    }

    /**
     * 观察尚未被接收的值的数量。
     *
     * @return 采样时的队列长度。
     */
    public prop size: Int64 {
        get() { synchronized(gate) { values.size } }
    }

    /**
     * 检查通道是否停止接收新发送。
     *
     * @return 已关闭时为 true，队列可能仍有值。
     */
    public prop isClosed: Bool {
        get() { synchronized(gate) { closed } }
    }

    /**
     * 等待空位再入队，不轮询任务取消；关闭会唤醒等待者。
     *
     * @param value 要传给接收方的值。
     * @throws IllegalStateException 已关闭或等待期间关闭，值未入队。
     */
    public func send(value: T): Unit {
        synchronized(gate) {
            while (values.size >= capacity && !closed) { gate.wait() }
            if (closed) { throw IllegalStateException("Channel is closed") }
            values.add(value)
            gate.notifyAll()
        }
    }

    /**
     * 尝试立即发送，不等待空位。
     *
     * @param value 有空位时要入队的值。
     * @return 入队成功为 true，已满或关闭为 false。
     */
    public func trySend(value: T): Bool {
        synchronized(gate) {
            if (closed || values.size >= capacity) { return false }
            values.add(value)
            gate.notifyAll()
            true
        }
    }

    /**
     * 取走队首元素；通道开放但为空时等待。
     *
     * @return 取出的值，只有关闭且排空后才返回 None。
     */
    public func receive(): Option<T> {
        synchronized(gate) {
            while (values.size == 0 && !closed) { gate.wait() }
            if (values.size == 0) { return None }
            let value = values.remove()
            gate.notifyAll()
            value
        }
    }

    /**
     * 停止新发送并唤醒等待者，保留待接收值；重复关闭无额外状态变化。
     */
    public func close(): Unit {
        synchronized(gate) {
            closed = true
            gate.notifyAll()
        }
    }
}
