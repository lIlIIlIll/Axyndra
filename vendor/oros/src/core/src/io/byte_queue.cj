package oros.io

import oros.bytes.ByteView

/*
 * Single-consumer FIFO over a ring array. Writes append at the tail, reads and
 * consumes advance the head and reuse freed space. It deliberately has no
 * `Seekable`, `Sized` or `Resizable`: a queue is not random-access storage, so
 * it exposes `size` rather than `length`.
 *
 * This type is not thread-safe; one consumer and one producer must coordinate
 * externally.
 */
/** 同步可增长环形字节队列，按先进先出顺序消费。空队列立即返回当前 EOF，之后仍可追加。 */
public class ByteQueue <: BufferedRead & ByteWriter {
    private var storage: Array<Byte>
    private var head: Int64 = 0
    private var count: Int64 = 0

    /**
     * 预留存储并创建空队列。
     *
     * @param capacity 初始预留字节数，默认为零，按需扩容。
     * @throws IllegalArgumentException 初始容量为负。
     */
    public init(capacity!: Int64 = 0) {
        if (capacity < 0) { throw IllegalArgumentException("Negative capacity") }
        storage = Array<Byte>(capacity, repeat: 0)
    }

    /**
     * 查看队列尚未取走的数据量。
     *
     * @return 当前排队的字节数，可跨越环形存储末尾。
     */
    public prop size: Int64 {
        get() { count }
    }

    /**
     * 查看当前存储分配量，不触发扩容。
     *
     * @return 已分配的总字节数，包含未使用空间。
     */
    public prop capacity: Int64 {
        get() { storage.size }
    }

    /* Free space is at least `additional` more than the current size. */
    /**
     * 确保能在队尾追加指定数量的字节，不改变队列内容或长度。
     *
     * @param additional 在当前未读字节数之外还需容纳的字节数，零不扩容。
     * @throws IllegalArgumentException 追加量为负。
     * @throws IOException 当前字节数加追加量超出 Int64 范围。
     */
    public func reserve(additional: Int64): Unit {
        if (additional < 0) { throw IllegalArgumentException("Negative reservation") }
        if (additional > Int64.Max - count) {
            throw IOException(IOErrorKind.LimitExceeded, "Reservation beyond the representable range")
        }
        ensure(count + additional)
    }

    /** 丢弃所有排队数据，保留已分配容量供复用。 */
    public func clear(): Unit {
        head = 0
        count = 0
    }

    /* Snapshot in FIFO order; independent of the queue storage. */
    /**
     * 复制全部有效内容，保留原来的数据和读取状态。
     *
     * @return 按先进先出顺序排列的全部未读字节，修改副本不影响原对象。
     */
    public func toArray(): Array<Byte> {
        let copy = Array<Byte>(count, repeat: 0)
        for (i in 0..count) { copy[i] = storage[(head + i) % storage.size] }
        copy
    }

    /**
     * 取走全部数据，重置为零容量空队列；仅在数据绕过环尾时需要拼接。
     *
     * @return 按先进先出顺序排列的全部未读字节，交由调用方持有。
     */
    public func takeBytes(): Array<Byte> {
        let empty = Array<Byte>()
        let content = if (count == 0) {
            empty
        } else if (count == storage.size && head == 0) {
            storage
        } else if (count <= storage.size - head) {
            storage.slice(head, count)
        } else {
            toArray()
        }
        storage = empty
        head = 0
        count = 0
        content
    }

    @When[test]
    func takeBytesBackingForTest(): Array<Byte> { storage }

    /**
     * 查看队首到环尾之间的连续未读区，不移除数据；回绕部分须消费前段后再查看。
     *
     * @return 临时只读视图，当前 EOF 时为空；须在再次读取、预览、正数消费、定位、存储变更或关闭前使用或复制。
     */
    public func peek(): ByteView {
        if (count == 0) { return ByteView.empty }
        /* Only the contiguous run up to the array end is exposed. */
        let at = head
        let run = storage.size - at
        ByteView(storage).slice(at, if (count < run) { count } else { run })
    }

    /**
     * 立即消费当前连续可读区的前缀，不向下层补读。零字节消费不使视图失效，正数消费不能跨越环尾。
     *
     * @param amount 从可读区起点跳过的字节数。
     * @throws IllegalArgumentException 数量为负或超过当前连续可读字节数。
     */
    public func consume(amount: Int64): Unit {
        if (amount < 0 || amount > count || amount > storage.size - head) {
            throw IllegalArgumentException("Consume past the queued bytes")
        }
        advance(amount)
    }

    private func advance(amount: Int64): Unit {
        if (amount == 0) { return }
        head = (head + amount) % storage.size
        count -= amount
        if (count == 0) { head = 0 }
    }

    /**
     * 取走队首单个字节，不等待新的写入。
     *
     * @return 原队首字节；队列为空时为 None。
     */
    public func readByte(): Option<Byte> {
        if (count == 0) { return None }
        let value = ByteView(storage).byteAt(head)
        advance(1)
        value
    }

    /**
     * 从队首按顺序取走至多一个目标数组的数据，可跨越环尾。
     *
     * @param destination 从下标零开始接收数据的可写数组，调用结束前不可并发复用。
     * @return 实际移除的字节数；目标为空或当前无数据时为零。
     */
    public func read(destination: Array<Byte>): Int64 {
        if (destination.size == 0) { return 0 }
        let amount = if (destination.size < count) { destination.size } else { count }
        for (i in 0..amount) { destination[i] = storage[(head + i) % storage.size] }
        advance(amount)
        amount
    }

    /**
     * 把全部源字节按顺序复制到队尾，必要时扩容。
     *
     * @param source 要按顺序写入的只读字节视图，调用结束前不可并发复用。
     * @return 追加的字节数，等于源视图大小。
     * @throws IOException 队列总长超出 Int64 范围。
     */
    public func write(source: ByteView): Int64 {
        if (source.size == 0) { return 0 }
        if (source.size > Int64.Max - count) {
            throw IOException(IOErrorKind.LimitExceeded, "Queue length beyond the representable range")
        }
        ensure(count + source.size)
        var tail = (head + count) % storage.size
        for (i in 0..source.size) {
            storage[tail] = source[i]
            tail = (tail + 1) % storage.size
        }
        count += source.size
        source.size
    }

    /**
     * 在队尾追加一个字节，必要时扩容。
     *
     * @param value 本次要写入的单个字节。
     * @throws IOException 队列长度已达到 Int64 上限。
     */
    public func writeByte(value: Byte) {
        if (count == Int64.Max) {
            throw IOException(IOErrorKind.LimitExceeded, "Queue length beyond the representable range")
        }
        ensure(count + 1)
        let tail = (head + count) % storage.size
        storage[tail] = value
        count++
    }

    /*
     * Grows geometrically and re-lays the live range at offset zero, so later
     * contiguous runs are as long as possible.
     */
    private func ensure(required: Int64): Unit {
        if (required <= storage.size) { return }
        var next = if (storage.size == 0) { 1 } else { storage.size }
        while (next < required) {
            if (next > Int64.Max / 2) { next = required; break }
            next *= 2
        }
        let grown = Array<Byte>(next, repeat: 0)
        for (i in 0..count) { grown[i] = storage[(head + i) % storage.size] }
        storage = grown
        head = 0
    }
}
