package oros.io

import oros.bytes.ByteView
import oros.time.Clock
import std.sync.AtomicInt64

class ImmediateByteQueue {
    let slot = ImmediateSlot()
    let storage: ByteQueue
    private let allocated: AtomicInt64
    private let queued = AtomicInt64(0)

    init(capacity: Int64) {
        storage = ByteQueue(capacity: capacity)
        allocated = AtomicInt64(capacity)
    }

    prop size: Int64 { get() { queued.load() } }
    prop capacity: Int64 { get() { allocated.load() } }

    func read(destination: Array<Byte>): Int64 {
        let count = storage.read(destination)
        if (count != 0) { queued.store(storage.size) }
        count
    }

    func readByte(): Option<Byte> {
        let byte = storage.readByte()
        if (byte.isSome()) { queued.store(storage.size) }
        byte
    }

    func consume(count: Int64): Unit {
        requireNonnegative(count, "consume")
        if (count == 0) { return }
        slot.exclusive({ =>
            storage.consume(count)
            queued.store(storage.size)
        })
    }

    func write(source: ByteView): Int64 {
        let count = storage.write(source)
        publishWrite()
        count
    }

    func writeByte(value: Byte): Unit {
        storage.writeByte(value)
        publishWrite()
    }

    private func publishWrite(): Unit {
        allocated.store(storage.capacity)
        queued.store(storage.size)
    }

    func reserve(additional: Int64): Unit {
        requireNonnegative(additional, "reservation")
        slot.exclusive({ =>
            storage.reserve(additional)
            allocated.store(storage.capacity)
        })
    }

    func clear(): Unit {
        slot.exclusive({ =>
            storage.clear()
            queued.store(0)
        })
    }

    func takeBytes(): Array<Byte> {
        slot.exclusive({ =>
            let content = storage.takeBytes()
            queued.store(0)
            allocated.store(0)
            content
        })
    }
}

/**
 * 异步可增长环形字节队列，按先进先出顺序消费。空队列立即返回当前 EOF，之后仍可追加。操作在调用内结算，非空访问竞争同一槽，冲突报 Busy。空读写仅校验参数和时钟域，不竞争槽或响应取消。
 */
public class AsyncByteQueue <: AsyncBufferedRead & AsyncByteWriter {
    private let state: ImmediateByteQueue

    /**
     * 预留存储并创建空队列。
     *
     * @param capacity 初始预留字节数，默认为零，按需扩容。
     * @throws IllegalArgumentException 初始容量为负。
     */
    public init(capacity!: Int64 = 0) { state = ImmediateByteQueue(capacity) }
    /**
     * 为本资源的绝对截止时间选择时钟域。
     *
     * @return 内存操作共用的系统单调时钟。
     */
    public prop clock: Clock { get() { memoryIOClock } }
    /**
     * 查看队列尚未取走的数据量。
     *
     * @return 当前排队的字节数，可跨越环形存储末尾。
     */
    public prop size: Int64 { get() { state.size } }
    /**
     * 查看当前存储分配量，不触发扩容。
     *
     * @return 已分配的总字节数，包含未使用空间。
     */
    public prop capacity: Int64 { get() { state.capacity } }
    /**
     * 确保能在队尾追加指定数量的字节，不改变队列内容或长度。
     *
     * @param additional 在当前未读字节数之外还需容纳的字节数，零不扩容。
     * @throws IllegalArgumentException 追加量为负。
     * @throws IOException 当前字节数加追加量超出 Int64 范围；存储正由其他操作占用，类别为 Busy。
     */
    public func reserve(additional: Int64): Unit { state.reserve(additional) }
    /**
     * 丢弃所有排队数据，保留已分配容量供复用。
     *
     * @throws IOException 存储正由其他操作占用，类别为 Busy。
     */
    public func clear(): Unit { state.clear() }
    /**
     * 复制全部有效内容，保留原来的数据和读取状态。
     *
     * @return 按先进先出顺序排列的全部未读字节，修改副本不影响原对象。
     * @throws IOException 存储正由其他操作占用，类别为 Busy。
     */
    public func toArray(): Array<Byte> { state.slot.exclusive({ => state.storage.toArray() }) }
    /**
     * 取走全部数据，重置为零容量空队列；仅在数据绕过环尾时需要拼接。
     *
     * @return 按先进先出顺序排列的全部未读字节，交由调用方持有。
     * @throws IOException 存储正由其他操作占用，类别为 Busy。
     */
    public func takeBytes(): Array<Byte> { state.takeBytes() }

    @When[test]
    func holdSlotForTest(body: () -> Unit): Unit { state.slot.exclusive(body) }

    /**
     * 从队首按顺序取走至多一个目标数组的数据，可跨越环尾。
     *
     * @param destination 从下标零开始接收数据的可写数组，操作完成前不可复用或修改关联存储。
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 调用内已结算的操作，等待成功后得到实际移除的字节数；目标为空或当前无数据时为零。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IOException 等待操作时报告：操作槽忙、取消或超时。
     */
    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Operation<Int64> {
        if (destination.size == 0) { return emptyMemoryOperation(options) }
        state.slot.start(options, { => state.read(destination) })
    }

    /**
     * 取走队首单个字节，不等待新的写入。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 调用内已结算的操作，等待成功后得到原队首字节；队列为空时为 None。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IOException 等待操作时报告：操作槽忙、取消或超时。
     */
    public func readByte(options!: IOOptions = IOOptions()): Operation<Option<Byte>> {
        state.slot.start(options, { => state.readByte() })
    }

    /**
     * 查看队首到环尾之间的连续未读区，不移除数据；回绕部分须消费前段后再查看。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 调用内已结算的操作，等待成功后得到临时只读视图，当前 EOF 时为空；须在再次读取、预览、正数消费、定位、存储变更或关闭前使用或复制。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IOException 等待操作时报告：操作槽忙、取消或超时。
     */
    public func peek(options!: IOOptions = IOOptions()): Operation<ByteView> {
        state.slot.start(options, { => state.storage.peek() })
    }

    /**
     * 立即消费当前连续可读区的前缀，不向下层补读。零字节消费不使视图失效，正数消费不能跨越环尾。
     *
     * @param count 从可读区起点跳过的字节数。
     * @throws IllegalArgumentException 数量为负或超过当前连续可读字节数。
     * @throws IOException 正数消费时操作槽正忙。
     */
    public func consume(count: Int64): Unit { state.consume(count) }

    /**
     * 把全部源字节按顺序复制到队尾，必要时扩容。
     *
     * @param source 要按顺序写入的只读字节视图，操作完成前不可复用或修改关联存储。
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 调用内已结算的操作，等待成功后得到追加的字节数，等于源视图大小。
     * @throws IOException 等待操作时报告：队列总长超出 Int64 范围；操作槽忙、取消或超时。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     */
    public func write(source: ByteView, options!: IOOptions = IOOptions()): Operation<Int64> {
        if (source.size == 0) { return emptyMemoryOperation(options) }
        state.slot.start(options, { => state.write(source) })
    }

    /**
     * 在队尾追加一个字节，必要时扩容。
     *
     * @param value 本次要写入的单个字节。
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 成功时确认接受一个字节的操作。
     * @throws IOException 等待操作时报告：队列长度已达到 Int64 上限；操作槽忙、取消或超时。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     */
    public func writeByte(value: Byte, options!: IOOptions = IOOptions()): Operation<Unit> {
        state.slot.start(options, { => state.writeByte(value) })
    }
}

/**
 * 直接调用的可增长环形字节队列，按先进先出顺序消费。空队列立即返回当前 EOF，之后仍可追加。操作在调用内结算，非空访问竞争同一槽，冲突报 Busy。空读写仅校验参数和时钟域，不竞争槽或响应取消。
 */
public class DirectByteQueue <: DirectBufferedRead & DirectByteWriter {
    private let state: ImmediateByteQueue

    /**
     * 预留存储并创建空队列。
     *
     * @param capacity 初始预留字节数，默认为零，按需扩容。
     * @throws IllegalArgumentException 初始容量为负。
     */
    public init(capacity!: Int64 = 0) { state = ImmediateByteQueue(capacity) }
    /**
     * 为本资源的绝对截止时间选择时钟域。
     *
     * @return 内存操作共用的系统单调时钟。
     */
    public prop clock: Clock { get() { memoryIOClock } }
    /**
     * 查看队列尚未取走的数据量。
     *
     * @return 当前排队的字节数，可跨越环形存储末尾。
     */
    public prop size: Int64 { get() { state.size } }
    /**
     * 查看当前存储分配量，不触发扩容。
     *
     * @return 已分配的总字节数，包含未使用空间。
     */
    public prop capacity: Int64 { get() { state.capacity } }
    /**
     * 确保能在队尾追加指定数量的字节，不改变队列内容或长度。
     *
     * @param additional 在当前未读字节数之外还需容纳的字节数，零不扩容。
     * @throws IllegalArgumentException 追加量为负。
     * @throws IOException 当前字节数加追加量超出 Int64 范围；存储正由其他操作占用，类别为 Busy。
     */
    public func reserve(additional: Int64): Unit { state.reserve(additional) }
    /**
     * 丢弃所有排队数据，保留已分配容量供复用。
     *
     * @throws IOException 存储正由其他操作占用，类别为 Busy。
     */
    public func clear(): Unit { state.clear() }
    /**
     * 复制全部有效内容，保留原来的数据和读取状态。
     *
     * @return 按先进先出顺序排列的全部未读字节，修改副本不影响原对象。
     * @throws IOException 存储正由其他操作占用，类别为 Busy。
     */
    public func toArray(): Array<Byte> { state.slot.exclusive({ => state.storage.toArray() }) }
    /**
     * 取走全部数据，重置为零容量空队列；仅在数据绕过环尾时需要拼接。
     *
     * @return 按先进先出顺序排列的全部未读字节，交由调用方持有。
     * @throws IOException 存储正由其他操作占用，类别为 Busy。
     */
    public func takeBytes(): Array<Byte> { state.takeBytes() }

    @When[test]
    func holdSlotForTest(body: () -> Unit): Unit { state.slot.exclusive(body) }

    /**
     * 从队首按顺序取走至多一个目标数组的数据，可跨越环尾。
     *
     * @param destination 从下标零开始接收数据的可写数组，调用结束前不可并发复用。
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 实际移除的字节数；目标为空或当前无数据时为零。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IOException 操作槽忙、取消或超时。
     */
    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        if (destination.size == 0) { options.checkClock(clock); return 0 }
        state.slot.run(options, { => state.read(destination) })
    }

    /**
     * 取走队首单个字节，不等待新的写入。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 原队首字节；队列为空时为 None。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IOException 操作槽忙、取消或超时。
     */
    public func readByte(options!: IOOptions = IOOptions()): Option<Byte> {
        state.slot.run(options, { => state.readByte() })
    }

    /**
     * 查看队首到环尾之间的连续未读区，不移除数据；回绕部分须消费前段后再查看。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 临时只读视图，当前 EOF 时为空；须在再次读取、预览、正数消费、定位、存储变更或关闭前使用或复制。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IOException 操作槽忙、取消或超时。
     */
    public func peek(options!: IOOptions = IOOptions()): ByteView {
        state.slot.run(options, { => state.storage.peek() })
    }

    /**
     * 立即消费当前连续可读区的前缀，不向下层补读。零字节消费不使视图失效，正数消费不能跨越环尾。
     *
     * @param count 从可读区起点跳过的字节数。
     * @throws IllegalArgumentException 数量为负或超过当前连续可读字节数。
     * @throws IOException 正数消费时操作槽正忙。
     */
    public func consume(count: Int64): Unit { state.consume(count) }

    /**
     * 把全部源字节按顺序复制到队尾，必要时扩容。
     *
     * @param source 要按顺序写入的只读字节视图，调用结束前不可并发复用。
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 追加的字节数，等于源视图大小。
     * @throws IOException 队列总长超出 Int64 范围；操作槽忙、取消或超时。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     */
    public func write(source: ByteView, options!: IOOptions = IOOptions()): Int64 {
        if (source.size == 0) { options.checkClock(clock); return 0 }
        state.slot.run(options, { => state.write(source) })
    }

    /**
     * 在队尾追加一个字节，必要时扩容。
     *
     * @param value 本次要写入的单个字节。
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @throws IOException 队列长度已达到 Int64 上限；操作槽忙、取消或超时。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     */
    public func writeByte(value: Byte, options!: IOOptions = IOOptions()): Unit {
        state.slot.run(options, { => state.writeByte(value) })
    }
}
