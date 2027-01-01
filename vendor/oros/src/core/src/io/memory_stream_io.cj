package oros.io

import oros.bytes.ByteView
import oros.time.Clock
import std.sync.AtomicInt64

/* The slot owns mutable storage. Capacity is a non-blocking snapshot. */
class ImmediateMemoryStream {
    let slot = ImmediateSlot()
    let storage: MemoryStream
    private let allocated: AtomicInt64

    init(storage: MemoryStream) {
        this.storage = storage
        this.allocated = AtomicInt64(storage.capacity)
    }

    prop capacity: Int64 { get() { allocated.load() } }

    func write(source: ByteView): Int64 {
        let count = storage.write(source)
        allocated.store(storage.capacity)
        count
    }

    func writeAt(offset: Int64, source: ByteView): Int64 {
        let count = storage.writeAt(offset, source)
        allocated.store(storage.capacity)
        count
    }

    func writeByte(value: Byte): Unit {
        storage.writeByte(value)
        allocated.store(storage.capacity)
    }

    func setLength(length: Int64): Unit {
        storage.setLength(length)
        allocated.store(storage.capacity)
    }

    func ensureCapacity(minimum: Int64): Unit {
        requireNonnegative(minimum, "minimum capacity")
        slot.exclusive({ =>
            storage.ensureCapacity(minimum)
            allocated.store(storage.capacity)
        })
    }

    func takeBytes(): Array<Byte> {
        slot.exclusive({ =>
            let content = storage.takeBytes()
            allocated.store(0)
            content
        })
    }
}

/**
 * 异步可写内存流，独立拥有数据；位置与长度分别维护，越尾写入时填零。操作在调用内结算，非空访问竞争同一槽，冲突报 Busy。空读写仅校验参数和时钟域，不竞争槽或响应取消。
 */
public class AsyncMemoryStream <: AsyncBufferedRead & AsyncByteWriter & AsyncReaderAt & AsyncWriterAt &
    AsyncSeekable & AsyncResizable {
    private let state: ImmediateMemoryStream

    /**
     * 预留存储并创建位置和长度均为零的内存流。
     *
     * @param capacity 初始预留字节数，默认为零，按需扩容。
     * @throws IllegalArgumentException 初始容量为负。
     */
    public init(capacity!: Int64 = 0) { this(MemoryStream(capacity: capacity)) }
    private init(storage: MemoryStream) { state = ImmediateMemoryStream(storage) }

    /**
     * 复制视图中的全部字节建立内存流，不与源存储共享。
     *
     * @param source 用作初始内容的字节视图。
     * @return 游标位于起点、长度等于视图大小的新流。
     */
    public static func fromBytes(source: ByteView): AsyncMemoryStream { AsyncMemoryStream(MemoryStream.fromBytes(source)) }
    /**
     * 为本资源的绝对截止时间选择时钟域。
     *
     * @return 内存操作共用的系统单调时钟。
     */
    public prop clock: Clock { get() { memoryIOClock } }
    /**
     * 查看当前存储分配量，不触发扩容。
     *
     * @return 已分配的总字节数，包含未使用空间。
     */
    public prop capacity: Int64 { get() { state.capacity } }
    /**
     * 按绝对容量下限扩容，不缩小容量，也不改变位置和长度。
     *
     * @param minimum 至少需要容纳的总字节数。
     * @throws IllegalArgumentException 容量下限为负。
     * @throws IOException 存储正由其他操作占用，类别为 Busy。
     */
    public func ensureCapacity(minimum: Int64): Unit { state.ensureCapacity(minimum) }
    /**
     * 复制全部有效内容，保留原来的数据和读取状态。
     *
     * @return 从起点到逻辑末尾的全部字节，不限于游标之后，修改副本不影响原对象。
     * @throws IOException 存储正由其他操作占用，类别为 Busy。
     */
    public func toArray(): Array<Byte> { state.slot.exclusive({ => state.storage.toArray() }) }
    /**
     * 转交逻辑内容的存储，位置、长度和容量均重置为零。
     *
     * @return 从起点到逻辑末尾的全部字节，不限于游标之后，交由调用方持有。
     * @throws IOException 存储正由其他操作占用，类别为 Busy。
     */
    public func takeBytes(): Array<Byte> { state.takeBytes() }
    /**
     * 复制内存流的全部有效字节和当前游标，不复制多余的预留空间。
     *
     * @return 拥有独立存储且保留原逻辑位置的新流。
     * @throws IOException 存储正由其他操作占用，类别为 Busy。
     */
    public func clone(): AsyncMemoryStream { state.slot.exclusive({ => AsyncMemoryStream(state.storage.clone()) }) }

    /**
     * 从当前游标复制可用前缀，按实际读取量前移游标。
     *
     * @param destination 从下标零开始接收数据的可写数组，操作完成前不可复用或修改关联存储。
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 调用内已结算的操作，等待成功后得到实际复制的字节数；目标为空或位置已到达或超过末尾时为零。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IOException 等待操作时报告：操作槽忙、取消或超时。
     */
    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Operation<Int64> {
        if (destination.size == 0) { return emptyMemoryOperation(options) }
        state.slot.start(options, { => state.storage.read(destination) })
    }

    /**
     * 从指定位置复制字节到目标数组，不改变顺序游标。
     *
     * @param offset 从起点计算的非负绝对字节偏移。
     * @param destination 从下标零开始接收数据的可写数组，操作完成前不可复用或修改关联存储。
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 调用内已结算的操作，等待成功后得到实际读取字节数；空请求或起点不早于末尾时为零。
     * @throws IllegalArgumentException 偏移为负，或完整请求的结束位置超出 Int64 范围；截止时间与所用时钟不在同一时间域。
     * @throws IOException 等待操作时报告：操作槽忙、取消或超时。
     */
    public func readAt(offset: Int64, destination: Array<Byte>, options!: IOOptions = IOOptions()): Operation<Int64> {
        validatePositionedRange(offset, destination.size)
        if (destination.size == 0) { return emptyMemoryOperation(options) }
        state.slot.start(options, { => state.storage.readAt(offset, destination) })
    }

    /**
     * 查看游标至末尾的共享字节，不复制也不移动游标。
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
     * 读取游标处字节，仅在有数据时前移一位。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 调用内已结算的操作，等待成功后得到读到的字节，当前 EOF 时为 None。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IOException 等待操作时报告：操作槽忙、取消或超时。
     */
    public func readByte(options!: IOOptions = IOOptions()): Operation<Option<Byte>> {
        state.slot.start(options, { => state.storage.readByte() })
    }

    /**
     * 立即消费当前连续可读区的前缀，不向下层补读。零字节消费不使视图失效。
     *
     * @param count 从可读区起点跳过的字节数。
     * @throws IllegalArgumentException 数量为负或超过当前连续可读字节数。
     * @throws IOException 正数消费时操作槽正忙。
     */
    public func consume(count: Int64): Unit {
        requireNonnegative(count, "consume")
        if (count != 0) { state.slot.exclusive({ => state.storage.consume(count) }) }
    }

    /**
     * 从当前游标覆盖并前移，非空越尾写入会补零扩展，空写不改变长度。
     *
     * @param source 要按顺序写入的只读字节视图，操作完成前不可复用或修改关联存储。
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 调用内已结算的操作，等待成功后得到已复制的全部源字节数。
     * @throws IOException 等待操作时报告：写入终点超出 Int64 范围；操作槽忙、取消或超时。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     */
    public func write(source: ByteView, options!: IOOptions = IOOptions()): Operation<Int64> {
        if (source.size == 0) { return emptyMemoryOperation(options) }
        state.slot.start(options, { => state.write(source) })
    }

    /**
     * 从指定位置写入源字节，空写不扩展数据，不改变顺序游标。越尾写入会给空洞补零。
     *
     * @param offset 从起点计算的非负绝对字节偏移。
     * @param source 要按顺序写入的只读字节视图，操作完成前不可复用或修改关联存储。
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 调用内已结算的操作，等待成功后得到成功时接受整个视图的字节数。
     * @throws IllegalArgumentException 偏移为负，或完整请求的结束位置超出 Int64 范围；截止时间与所用时钟不在同一时间域。
     * @throws IOException 等待操作时报告：操作槽忙、取消或超时。
     */
    public func writeAt(offset: Int64, source: ByteView, options!: IOOptions = IOOptions()): Operation<Int64> {
        validatePositionedRange(offset, source.size)
        if (source.size == 0) { return emptyMemoryOperation(options) }
        state.slot.start(options, { => state.writeAt(offset, source) })
    }

    /**
     * 在游标处写入一个字节并前移一位，越尾时补零。
     *
     * @param value 本次要写入的单个字节。
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 成功时确认接受一个字节的操作。
     * @throws IOException 等待操作时报告：写入终点超出 Int64 范围；操作槽忙、取消或超时。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     */
    public func writeByte(value: Byte, options!: IOOptions = IOOptions()): Operation<Unit> {
        state.slot.start(options, { => state.writeByte(value) })
    }

    /**
     * 按字节调整顺序游标，允许定位到末尾之后；定位本身不扩展数据。
     *
     * @param from 以起点、当前逻辑游标或末尾为基准的字节偏移。
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 调用内已结算的操作，等待成功后得到成功后的绝对字节位置。
     * @throws IllegalArgumentException 目标为负或不可表示，动态越界在等待时报告；截止时间与时钟不同域时在调用点拒绝。
     * @throws IOException 等待操作时报告：操作槽忙、取消或超时。
     */
    public func seek(from: SeekFrom, options!: IOOptions = IOOptions()): Operation<Int64> {
        validateAbsoluteSeek(from)
        state.slot.start(options, { => state.storage.seek(from) })
    }

    /**
     * 查询顺序游标，不移动位置。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 调用内已结算的操作，等待成功后得到从起点算起的逻辑字节偏移，可能超过当前长度。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IOException 等待操作时报告：操作槽忙、取消或超时。
     */
    public func position(options!: IOOptions = IOOptions()): Operation<Int64> {
        state.slot.start(options, { => state.storage.position })
    }

    /**
     * 查询总长度，不移动顺序游标。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 调用内已结算的操作，等待成功后得到从起点到逻辑末尾的字节数，不是剩余量。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IOException 等待操作时报告：操作槽忙、取消或超时。
     */
    public func length(options!: IOOptions = IOOptions()): Operation<Int64> {
        state.slot.start(options, { => state.storage.length })
    }

    /**
     * 改变逻辑长度但保留游标；扩展区补零，截断后再扩展不恢复旧数据。
     *
     * @param length 调整后的非负总字节数。
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 成功时确认逻辑长度已改变的操作。
     * @throws IllegalArgumentException 指定长度为负；截止时间与所用时钟不在同一时间域。
     * @throws IOException 等待操作时报告：操作槽忙、取消或超时。
     */
    public func setLength(length: Int64, options!: IOOptions = IOOptions()): Operation<Unit> {
        requireNonnegative(length, "length")
        state.slot.start(options, { => state.setLength(length) })
    }
}

/**
 * 直接调用的可写内存流，独立拥有数据；位置与长度分别维护，越尾写入时填零。操作在调用内结算，非空访问竞争同一槽，冲突报 Busy。空读写仅校验参数和时钟域，不竞争槽或响应取消。
 */
public class DirectMemoryStream <: DirectBufferedRead & DirectByteWriter & DirectReaderAt & DirectWriterAt &
    DirectSeekable & DirectResizable {
    private let state: ImmediateMemoryStream

    /**
     * 预留存储并创建位置和长度均为零的内存流。
     *
     * @param capacity 初始预留字节数，默认为零，按需扩容。
     * @throws IllegalArgumentException 初始容量为负。
     */
    public init(capacity!: Int64 = 0) { this(MemoryStream(capacity: capacity)) }
    private init(storage: MemoryStream) { state = ImmediateMemoryStream(storage) }

    /**
     * 复制视图中的全部字节建立内存流，不与源存储共享。
     *
     * @param source 用作初始内容的字节视图。
     * @return 游标位于起点、长度等于视图大小的新流。
     */
    public static func fromBytes(source: ByteView): DirectMemoryStream { DirectMemoryStream(MemoryStream.fromBytes(source)) }
    /**
     * 为本资源的绝对截止时间选择时钟域。
     *
     * @return 内存操作共用的系统单调时钟。
     */
    public prop clock: Clock { get() { memoryIOClock } }
    /**
     * 查看当前存储分配量，不触发扩容。
     *
     * @return 已分配的总字节数，包含未使用空间。
     */
    public prop capacity: Int64 { get() { state.capacity } }
    /**
     * 按绝对容量下限扩容，不缩小容量，也不改变位置和长度。
     *
     * @param minimum 至少需要容纳的总字节数。
     * @throws IllegalArgumentException 容量下限为负。
     * @throws IOException 存储正由其他操作占用，类别为 Busy。
     */
    public func ensureCapacity(minimum: Int64): Unit { state.ensureCapacity(minimum) }
    /**
     * 复制全部有效内容，保留原来的数据和读取状态。
     *
     * @return 从起点到逻辑末尾的全部字节，不限于游标之后，修改副本不影响原对象。
     * @throws IOException 存储正由其他操作占用，类别为 Busy。
     */
    public func toArray(): Array<Byte> { state.slot.exclusive({ => state.storage.toArray() }) }
    /**
     * 转交逻辑内容的存储，位置、长度和容量均重置为零。
     *
     * @return 从起点到逻辑末尾的全部字节，不限于游标之后，交由调用方持有。
     * @throws IOException 存储正由其他操作占用，类别为 Busy。
     */
    public func takeBytes(): Array<Byte> { state.takeBytes() }
    /**
     * 复制内存流的全部有效字节和当前游标，不复制多余的预留空间。
     *
     * @return 拥有独立存储且保留原逻辑位置的新流。
     * @throws IOException 存储正由其他操作占用，类别为 Busy。
     */
    public func clone(): DirectMemoryStream { state.slot.exclusive({ => DirectMemoryStream(state.storage.clone()) }) }

    /**
     * 从当前游标复制可用前缀，按实际读取量前移游标。
     *
     * @param destination 从下标零开始接收数据的可写数组，调用结束前不可并发复用。
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 实际复制的字节数；目标为空或位置已到达或超过末尾时为零。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IOException 操作槽忙、取消或超时。
     */
    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        if (destination.size == 0) { options.checkClock(clock); return 0 }
        state.slot.run(options, { => state.storage.read(destination) })
    }

    /**
     * 从指定位置复制字节到目标数组，不改变顺序游标。
     *
     * @param offset 从起点计算的非负绝对字节偏移。
     * @param destination 从下标零开始接收数据的可写数组，调用结束前不可并发复用。
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 实际读取字节数；空请求或起点不早于末尾时为零。
     * @throws IllegalArgumentException 偏移为负，或完整请求的结束位置超出 Int64 范围；截止时间与所用时钟不在同一时间域。
     * @throws IOException 操作槽忙、取消或超时。
     */
    public func readAt(offset: Int64, destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        validatePositionedRange(offset, destination.size)
        if (destination.size == 0) { options.checkClock(clock); return 0 }
        state.slot.run(options, { => state.storage.readAt(offset, destination) })
    }

    /**
     * 查看游标至末尾的共享字节，不复制也不移动游标。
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
     * 读取游标处字节，仅在有数据时前移一位。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 读到的字节，当前 EOF 时为 None。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IOException 操作槽忙、取消或超时。
     */
    public func readByte(options!: IOOptions = IOOptions()): Option<Byte> {
        state.slot.run(options, { => state.storage.readByte() })
    }

    /**
     * 立即消费当前连续可读区的前缀，不向下层补读。零字节消费不使视图失效。
     *
     * @param count 从可读区起点跳过的字节数。
     * @throws IllegalArgumentException 数量为负或超过当前连续可读字节数。
     * @throws IOException 正数消费时操作槽正忙。
     */
    public func consume(count: Int64): Unit {
        requireNonnegative(count, "consume")
        if (count != 0) { state.slot.exclusive({ => state.storage.consume(count) }) }
    }

    /**
     * 从当前游标覆盖并前移，非空越尾写入会补零扩展，空写不改变长度。
     *
     * @param source 要按顺序写入的只读字节视图，调用结束前不可并发复用。
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 已复制的全部源字节数。
     * @throws IOException 写入终点超出 Int64 范围；操作槽忙、取消或超时。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     */
    public func write(source: ByteView, options!: IOOptions = IOOptions()): Int64 {
        if (source.size == 0) { options.checkClock(clock); return 0 }
        state.slot.run(options, { => state.write(source) })
    }

    /**
     * 从指定位置写入源字节，空写不扩展数据，不改变顺序游标。越尾写入会给空洞补零。
     *
     * @param offset 从起点计算的非负绝对字节偏移。
     * @param source 要按顺序写入的只读字节视图，调用结束前不可并发复用。
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 成功时接受整个视图的字节数。
     * @throws IllegalArgumentException 偏移为负，或完整请求的结束位置超出 Int64 范围；截止时间与所用时钟不在同一时间域。
     * @throws IOException 操作槽忙、取消或超时。
     */
    public func writeAt(offset: Int64, source: ByteView, options!: IOOptions = IOOptions()): Int64 {
        validatePositionedRange(offset, source.size)
        if (source.size == 0) { options.checkClock(clock); return 0 }
        state.slot.run(options, { => state.writeAt(offset, source) })
    }

    /**
     * 在游标处写入一个字节并前移一位，越尾时补零。
     *
     * @param value 本次要写入的单个字节。
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @throws IOException 写入终点超出 Int64 范围；操作槽忙、取消或超时。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     */
    public func writeByte(value: Byte, options!: IOOptions = IOOptions()): Unit {
        state.slot.run(options, { => state.writeByte(value) })
    }

    /**
     * 按字节调整顺序游标，允许定位到末尾之后；定位本身不扩展数据。
     *
     * @param from 以起点、当前逻辑游标或末尾为基准的字节偏移。
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 成功后的绝对字节位置。
     * @throws IllegalArgumentException 目标位置为负或超出可表示范围；截止时间与所用时钟不在同一时间域。
     * @throws IOException 操作槽忙、取消或超时。
     */
    public func seek(from: SeekFrom, options!: IOOptions = IOOptions()): Int64 {
        validateAbsoluteSeek(from)
        state.slot.run(options, { => state.storage.seek(from) })
    }

    /**
     * 查询顺序游标，不移动位置。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 从起点算起的逻辑字节偏移，可能超过当前长度。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IOException 操作槽忙、取消或超时。
     */
    public func position(options!: IOOptions = IOOptions()): Int64 {
        state.slot.run(options, { => state.storage.position })
    }

    /**
     * 查询总长度，不移动顺序游标。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 从起点到逻辑末尾的字节数，不是剩余量。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IOException 操作槽忙、取消或超时。
     */
    public func length(options!: IOOptions = IOOptions()): Int64 {
        state.slot.run(options, { => state.storage.length })
    }

    /**
     * 改变逻辑长度但保留游标；扩展区补零，截断后再扩展不恢复旧数据。
     *
     * @param length 调整后的非负总字节数。
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @throws IllegalArgumentException 指定长度为负；截止时间与所用时钟不在同一时间域。
     * @throws IOException 操作槽忙、取消或超时。
     */
    public func setLength(length: Int64, options!: IOOptions = IOOptions()): Unit {
        requireNonnegative(length, "length")
        state.slot.run(options, { => state.setLength(length) })
    }
}
