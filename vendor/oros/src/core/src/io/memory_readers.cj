package oros.io

import oros.bytes.ByteView
import oros.time.Clock

/**
 * 异步只读游标，借用原字节视图的存储，外部对共享数组的修改可见。操作在调用内结算，非空访问竞争同一槽，冲突报 Busy。空读仅校验参数和时钟域，不竞争槽或响应取消。
 */
public class AsyncBytesReader <: AsyncBufferedRead & AsyncReaderAt & AsyncSeekable & AsyncSized {
    private let storage: BytesReader
    private let slot = ImmediateSlot()

    /**
     * 在给定视图起点建立独立游标，不复制内容。
     *
     * @param source 借用的完整字节区间，底层数组若可变则仍与调用方共享。
     */
    public init(source: ByteView) { storage = BytesReader(source) }
    /**
     * 为本资源的绝对截止时间选择时钟域。
     *
     * @return 内存操作共用的系统单调时钟。
     */
    public prop clock: Clock { get() { memoryIOClock } }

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
        slot.start(options, { => storage.read(destination) })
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
        slot.start(options, { => storage.readAt(offset, destination) })
    }

    /**
     * 查看游标至末尾的共享字节，不复制也不移动游标。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 调用内已结算的操作，等待成功后得到与输入存储共享的只读后缀，游标到达或超过末尾时为空。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IOException 等待操作时报告：操作槽忙、取消或超时。
     */
    public func peek(options!: IOOptions = IOOptions()): Operation<ByteView> {
        slot.start(options, { => storage.peek() })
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
        slot.start(options, { => storage.readByte() })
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
        if (count != 0) { slot.exclusive({ => storage.consume(count) }) }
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
        slot.start(options, { => storage.position })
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
        slot.start(options, { => storage.seek(from) })
    }

    /**
     * 查询总长度，不移动顺序游标。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 调用内已结算的操作，等待成功后得到构造时借用的字节视图大小。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IOException 等待操作时报告：操作槽忙、取消或超时。
     */
    public func length(options!: IOOptions = IOOptions()): Operation<Int64> {
        slot.start(options, { => storage.length })
    }
}

/**
 * 直接调用的只读游标，借用原字节视图的存储，外部对共享数组的修改可见。操作在调用内结算，非空访问竞争同一槽，冲突报 Busy。空读仅校验参数和时钟域，不竞争槽或响应取消。
 */
public class DirectBytesReader <: DirectBufferedRead & DirectReaderAt & DirectSeekable & DirectSized {
    private let storage: BytesReader
    private let slot = ImmediateSlot()

    /**
     * 在给定视图起点建立独立游标，不复制内容。
     *
     * @param source 借用的完整字节区间，底层数组若可变则仍与调用方共享。
     */
    public init(source: ByteView) { storage = BytesReader(source) }
    /**
     * 为本资源的绝对截止时间选择时钟域。
     *
     * @return 内存操作共用的系统单调时钟。
     */
    public prop clock: Clock { get() { memoryIOClock } }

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
        slot.run(options, { => storage.read(destination) })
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
        slot.run(options, { => storage.readAt(offset, destination) })
    }

    /**
     * 查看游标至末尾的共享字节，不复制也不移动游标。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 与输入存储共享的只读后缀，游标到达或超过末尾时为空。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IOException 操作槽忙、取消或超时。
     */
    public func peek(options!: IOOptions = IOOptions()): ByteView {
        slot.run(options, { => storage.peek() })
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
        slot.run(options, { => storage.readByte() })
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
        if (count != 0) { slot.exclusive({ => storage.consume(count) }) }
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
        slot.run(options, { => storage.position })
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
        slot.run(options, { => storage.seek(from) })
    }

    /**
     * 查询总长度，不移动顺序游标。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 构造时借用的字节视图大小。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IOException 操作槽忙、取消或超时。
     */
    public func length(options!: IOOptions = IOOptions()): Int64 {
        slot.run(options, { => storage.length })
    }
}
