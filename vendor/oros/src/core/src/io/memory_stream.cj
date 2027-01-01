package oros.io

import oros.bytes.ByteView

/*
 * Writable, seekable memory storage. The instance owns its bytes: a shared
 * input array is copied on construction, so external writes cannot corrupt the
 * stream's state machine.
 *
 * Position and length move independently. Writing past `length` zero-fills the
 * hole, and truncating never re-exposes bytes that were dropped.
 */
/** 同步可写内存流，独立拥有数据；位置与长度分别维护，越尾写入时填零。 */
public class MemoryStream <: Reader & Writer & ByteWriter & Seekable & Sized & Resizable & Flusher
    & ReaderAt & WriterAt & BufferedRead {
    private var bytes: Array<Byte>
    private var used: Int64 = 0
    private var cursor: Int64 = 0

    /**
     * 预留存储并创建位置和长度均为零的内存流。
     *
     * @param capacity 初始预留字节数，默认为零，按需扩容。
     * @throws IllegalArgumentException 初始容量为负。
     */
    public init(capacity!: Int64 = 0) {
        if (capacity < 0) { throw IllegalArgumentException("Negative capacity") }
        bytes = Array<Byte>(capacity, repeat: 0)
    }

    /* Copies once; the new stream shares nothing with the source view. */
    /**
     * 复制视图中的全部字节建立内存流，不与源存储共享。
     *
     * @param source 用作初始内容的字节视图。
     * @return 游标位于起点、长度等于视图大小的新流。
     */
    public static func fromBytes(source: ByteView): MemoryStream {
        let stream = MemoryStream(capacity: source.size)
        stream.used = source.size
        stream.copyInto(source)
        stream
    }

    /**
     * 查看当前存储分配量，不触发扩容。
     *
     * @return 已分配的总字节数，包含未使用空间。
     */
    public prop capacity: Int64 {
        get() { bytes.size }
    }

    /* Absolute lower bound on capacity; never changes length or position. */
    /**
     * 按绝对容量下限扩容，不缩小容量，也不改变位置和长度。
     *
     * @param minimum 至少需要容纳的总字节数。
     * @throws IllegalArgumentException 容量下限为负。
     */
    public func ensureCapacity(minimum: Int64): Unit {
        if (minimum < 0) { throw IllegalArgumentException("Negative minimum capacity") }
        if (minimum > bytes.size) { grow(minimum) }
    }

    /* Whole logical content, not the suffix from the cursor. */
    /**
     * 复制全部有效内容，保留原来的数据和读取状态。
     *
     * @return 从起点到逻辑末尾的全部字节，不限于游标之后，修改副本不影响原对象。
     */
    public func toArray(): Array<Byte> {
        let copy = Array<Byte>(used, repeat: 0)
        for (i in 0..used) { copy[i] = bytes[i] }
        copy
    }

    /* Transfers content and resets the stream, keeping no reference to it. */
    /**
     * 转交逻辑内容的存储，位置、长度和容量均重置为零。
     *
     * @return 从起点到逻辑末尾的全部字节，不限于游标之后，交由调用方持有。
     */
    public func takeBytes(): Array<Byte> {
        let empty = Array<Byte>()
        let content = if (used == 0) {
            empty
        } else if (used == bytes.size) {
            bytes
        } else {
            bytes.slice(0, used)
        }
        bytes = empty
        used = 0
        cursor = 0
        content
    }

    @When[test]
    func takeBytesBackingForTest(): Array<Byte> { bytes }

    /**
     * 复制内存流的全部有效字节和当前游标，不复制多余的预留空间。
     *
     * @return 拥有独立存储且保留原逻辑位置的新流。
     */
    public func clone(): MemoryStream {
        let copy = MemoryStream(capacity: used)
        copy.used = used
        for (i in 0..used) { copy.bytes[i] = bytes[i] }
        copy.cursor = cursor
        copy
    }

    private func copyInto(source: ByteView): Unit {
        for (i in 0..source.size) { bytes[i] = source[i] }
    }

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
     * @return 从起点到逻辑末尾的字节数，不是剩余量。
     */
    public prop length: Int64 {
        get() { used }
    }

    /*
     * Stored bytes from `position` to the end. The view shares this stream's
     * storage, so a later write may change what it reads.
     */
    /*
     * An empty view whenever nothing remains. Slicing at a cursor beyond the
     * backing array's capacity would fail, so the empty case is returned
     * directly instead of being derived from a zero length.
     */
    /**
     * 查看游标至末尾的共享字节，不复制也不移动游标。
     *
     * @return 临时只读视图，当前 EOF 时为空；须在再次读取、预览、正数消费、定位、存储变更或关闭前使用或复制。
     */
    public func peek(): ByteView {
        if (cursor >= used) { return ByteView.empty }
        ByteView(bytes).slice(cursor, used - cursor)
    }

    /**
     * 立即消费当前连续可读区的前缀，不向下层补读。零字节消费不使视图失效。
     *
     * @param count 从可读区起点跳过的字节数。
     * @throws IllegalArgumentException 数量为负或超过当前连续可读字节数。
     */
    public func consume(count: Int64): Unit {
        let available = if (cursor >= used) { 0 } else { used - cursor }
        if (count < 0 || count > available) {
            throw IllegalArgumentException("Consume past the stored length")
        }
        cursor += count
    }

    /**
     * 读取游标处字节，仅在有数据时前移一位。
     *
     * @return 读到的字节，当前 EOF 时为 None。
     */
    public func readByte(): Option<Byte> {
        if (cursor >= used) { return None }
        let value = ByteView(bytes).byteAt(cursor)
        cursor++
        value
    }

    /**
     * 从当前游标复制可用前缀，按实际读取量前移游标。
     *
     * @param destination 从下标零开始接收数据的可写数组，调用结束前不可并发复用。
     * @return 实际复制的字节数；目标为空或位置已到达或超过末尾时为零。
     */
    public func read(destination: Array<Byte>): Int64 {
        if (destination.size == 0) { return 0 }
        let available = used - cursor
        if (available <= 0) { return 0 }
        let count = if (destination.size < available) { destination.size } else { available }
        ByteView(bytes).slice(cursor, count).copyTo(destination)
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
        if (destination.size == 0 || offset >= used) { return 0 }
        let available = used - offset
        let count = if (destination.size < available) { destination.size } else { available }
        ByteView(bytes).slice(offset, count).copyTo(destination)
        count
    }

    /* Writes at the cursor, zero-filling any gap before it. */
    /**
     * 从当前游标覆盖并前移，非空越尾写入会补零扩展，空写不改变长度。
     *
     * @param source 要按顺序写入的只读字节视图，调用结束前不可并发复用。
     * @return 已复制的全部源字节数。
     * @throws IOException 写入终点超出 Int64 范围。
     */
    public func write(source: ByteView): Int64 {
        if (source.size == 0) { return 0 }
        cursor = writeAtOffset(cursor, source)
        source.size
    }

    /* Writes at `offset` without disturbing the cursor. */
    /**
     * 从指定位置写入源字节，空写不扩展数据，不改变顺序游标。越尾写入会给空洞补零。
     *
     * @param offset 从起点计算的非负绝对字节偏移。
     * @param source 要按顺序写入的只读字节视图，调用结束前不可并发复用。
     * @return 成功时接受整个视图的字节数。
     * @throws IllegalArgumentException 偏移为负。
     * @throws IOException 写入终点超出 Int64 范围，类别为 LimitExceeded。
     */
    public func writeAt(offset: Int64, source: ByteView): Int64 {
        if (offset < 0) { throw IllegalArgumentException("Negative write offset") }
        if (source.size == 0) { return 0 }
        writeAtOffset(offset, source)
        source.size
    }

    /**
     * 在游标处写入一个字节并前移一位，越尾时补零。
     *
     * @param value 本次要写入的单个字节。
     * @throws IOException 写入终点超出 Int64 范围。
     */
    public func writeByte(value: Byte): Unit {
        let end = prepareWrite(cursor, 1)
        bytes[cursor] = value
        if (end > used) { used = end }
        cursor = end
    }

    /*
     * Validates relative offsets by subtraction so an extreme offset cannot
     * overflow before the range check. A failed seek leaves the cursor alone.
     */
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
                if (offset > 0 && offset > Int64.Max - used) {
                    throw IllegalArgumentException("Seek target beyond the representable range")
                }
                if (offset < 0 && offset < -used) { throw IllegalArgumentException("Seek before the start") }
                used + offset
        }
        if (target < 0) { throw IllegalArgumentException("Seek before the start") }
        cursor = target
        target
    }

    /* Shortening drops the suffix; growing exposes a zero-filled hole. */
    /**
     * 改变逻辑长度但保留游标；扩展区补零，截断后再扩展不恢复旧数据。
     *
     * @param length 调整后的非负总字节数。
     * @throws IllegalArgumentException 指定长度为负。
     */
    public func setLength(length: Int64): Unit {
        if (length < 0) { throw IllegalArgumentException("Negative length") }
        if (length > bytes.size) { grow(length) }
        if (length > used) {
            for (i in used..length) { bytes[i] = 0 }
        }
        /* Truncation changes only the length; the logical cursor is untouched. */
        used = length
    }

    /* Memory has no downstream, so there is nothing to hand over. */
    /** 内存写入立即生效，无需向外提交，刷新不改变内容和游标。 */
    public func flush(): Unit {}

    private func writeAtOffset(offset: Int64, source: ByteView): Int64 {
        let end = prepareWrite(offset, source.size)
        source.copyTo(bytes, destinationOffset: offset)
        if (end > used) { used = end }
        end
    }

    private func prepareWrite(offset: Int64, size: Int64): Int64 {
        if (size > Int64.Max - offset) {
            throw IOException(IOErrorKind.LimitExceeded, "Write endpoint beyond the representable range")
        }
        let end = offset + size
        if (end > bytes.size) { grow(end) }
        /* A hole between the stored end and the write offset becomes zeros. */
        for (i in used..offset) { bytes[i] = 0 }
        end
    }

    private func grow(required: Int64): Unit {
        var next = if (bytes.size == 0) { 1 } else { bytes.size }
        while (next < required) {
            if (next > Int64.Max / 2) { next = required; break }
            next *= 2
        }
        let grown = Array<Byte>(next, repeat: 0)
        for (i in 0..used) { grown[i] = bytes[i] }
        bytes = grown
    }
}
