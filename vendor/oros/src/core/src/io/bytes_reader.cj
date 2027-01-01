package oros.io

import oros.bytes.ByteView

/*
 * Read-only cursor over a shared byte view. It copies nothing, so a caller that
 * mutates the original array changes what this reader returns. Its own cursor
 * may pass the end; reading then observes EOF.
 */
/** 同步只读游标，借用原字节视图的存储，外部对共享数组的修改可见。 */
public class BytesReader <: BufferedRead & ReaderAt & Seekable & Sized {
    private let source: ByteView
    private var cursor: Int64 = 0

    /**
     * 在给定视图起点建立独立游标，不复制内容。
     *
     * @param source 借用的完整字节区间，底层数组若可变则仍与调用方共享。
     */
    public init(source: ByteView) { this.source = source }

    /**
     * 查询顺序游标，不移动位置。
     *
     * @return 从起点算起的逻辑字节偏移，可能超过当前长度。
     */
    public prop position: Int64 {
        get() { cursor }
    }

    /**
     * 查询总长度，不移动顺序游标。
     *
     * @return 构造时借用的字节视图大小。
     */
    public prop length: Int64 {
        get() { source.size }
    }

    /* Empty when nothing remains; slicing at the end would be out of range. */
    /**
     * 查看游标至末尾的共享字节，不复制也不移动游标。
     *
     * @return 与输入存储共享的只读后缀，游标到达或超过末尾时为空。
     */
    public func peek(): ByteView {
        if (cursor >= source.size) { return ByteView.empty }
        source.slice(cursor, source.size - cursor)
    }

    /**
     * 立即消费当前连续可读区的前缀，不向下层补读。零字节消费不使视图失效。
     *
     * @param count 从可读区起点跳过的字节数。
     * @throws IllegalArgumentException 数量为负或超过当前连续可读字节数。
     */
    public func consume(count: Int64): Unit {
        let available = if (cursor >= source.size) { 0 } else { source.size - cursor }
        if (count < 0 || count > available) {
            throw IllegalArgumentException("Consume past the exposed interval")
        }
        cursor += count
    }

    /**
     * 读取游标处字节，仅在有数据时前移一位。
     *
     * @return 读到的字节，当前 EOF 时为 None。
     */
    public func readByte(): Option<Byte> {
        let value = source.byteAt(cursor)
        if (let Some(_) <- value) { cursor++ }
        value
    }

    /**
     * 从当前游标复制可用前缀，按实际读取量前移游标。
     *
     * @param destination 从下标零开始接收数据的可写数组，调用结束前不可并发复用。
     * @return 实际复制的字节数；目标为空或位置已到达或超过末尾时为零。
     */
    public func read(destination: Array<Byte>): Int64 {
        if (destination.size == 0 || cursor >= source.size) { return 0 }
        let available = source.size - cursor
        let count = if (destination.size < available) { destination.size } else { available }
        source.slice(cursor, count).copyTo(destination)
        cursor += count
        count
    }

    /**
     * 从指定位置复制字节到目标数组，不改变顺序游标。
     *
     * @param offset 从起点计算的非负绝对字节偏移。
     * @param destination 从下标零开始接收数据的可写数组，调用结束前不可并发复用。
     * @return 实际读取字节数；空请求或起点不早于末尾时为零。
     * @throws IllegalArgumentException 偏移为负。
     */
    public func readAt(offset: Int64, destination: Array<Byte>): Int64 {
        if (offset < 0) { throw IllegalArgumentException("Negative read offset") }
        if (destination.size == 0 || offset >= source.size) { return 0 }
        let available = source.size - offset
        let count = if (destination.size < available) { destination.size } else { available }
        source.slice(offset, count).copyTo(destination)
        count
    }

    /* Subtraction-first so an extreme offset cannot overflow before rejection. */
    /**
     * 按字节调整顺序游标，允许定位到末尾之后；定位本身不扩展数据。
     *
     * @param from 以起点、当前逻辑游标或末尾为基准的字节偏移。
     * @return 成功后的绝对字节位置。
     * @throws IllegalArgumentException 目标位置为负或超出可表示范围。
     */
    public func seek(from: SeekFrom): Int64 {
        let target = match (from) {
            case Begin(offset) => offset
            case Current(offset) =>
                if (offset > 0 && offset > Int64.Max - cursor) {
                    throw IllegalArgumentException("Seek target beyond the representable range")
                }
                if (offset < 0 && offset < -cursor) { throw IllegalArgumentException("Seek before the start") }
                cursor + offset
            case End(offset) =>
                if (offset > 0 && offset > Int64.Max - source.size) {
                    throw IllegalArgumentException("Seek target beyond the representable range")
                }
                if (offset < 0 && offset < -source.size) { throw IllegalArgumentException("Seek before the start") }
                source.size + offset
        }
        if (target < 0) { throw IllegalArgumentException("Seek before the start") }
        cursor = target
        target
    }
}
