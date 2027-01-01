package oros.bytes

foreign {
    func memmove(destination: CPointer<Byte>, source: CPointer<Byte>, count: UIntNative): CPointer<Byte>
}

/**
 * 共享一段连续字节的只读视图。构造和切片均不复制内容。
 *
 * 只读限制针对视图本身。其他数组别名写入的变化仍可见；需要独立快照时调用 `toArray()`。
 * 从 `ByteBuffer` 借出的视图只能用到缓冲区下一次修改之前。
 */
public struct ByteView {
    private let bytes: Array<Byte>
    private let start: Int64
    private let length: Int64

    /**
     * 引用整个数组，包括空数组；保留原存储，不接管写权限。
     * @param data 允许通过其他别名修改的字节数组。
     */
    public init(data: Array<Byte>) {
        bytes = data
        start = 0
        length = data.size
    }

    /**
     * 直接引用字符串的 UTF-8 编码，不导出可写别名。
     * @param text 要查看的字符串；多字节字符占用多个字节位置。
     */
    public init(text: String) {
        // Only the array descriptor is retained. No writable alias is exported.
        bytes = unsafe { text.rawData() }
        start = 0
        length = bytes.size
    }

    /* Package-internal: storage identity check for aliased buffer appends. */
    internal func sharesStorageWith(other: Array<Byte>): Bool {
        unsafe {
            let mine = acquireArrayRawData(bytes)
            let theirs = acquireArrayRawData(other)
            let same = mine.pointer.toUIntNative() == theirs.pointer.toUIntNative()
            releaseArrayRawData(mine)
            releaseArrayRawData(theirs)
            same
        }
    }

    /* Package-internal: lets other oros.bytes storage expose a view. */
    internal init(bytes: Array<Byte>, start: Int64, length: Int64) {
        this.bytes = bytes
        this.start = start
        this.length = length
    }

    /** 共享的零长度视图，可直接用作空输入。 */
    public static let empty = ByteView(Array<Byte>())

    /**
     * 当前范围包含的字节数，与底层数组容量无关。
     * @return 非负长度，也是合法空切片的最末起点。
     */
    public prop size: Int64 {
        get() { length }
    }

    /**
     * 按相对位置读取一个字节。若越界是正常情况，可改用 `byteAt`。
     * @param index 相对于视图起点的零基字节偏移。
     * @return 指定位置的原始字节。
     * @throws IndexOutOfBoundsException 偏移为负或不小于 `size`。
     */
    public operator func [](index: Int64): Byte {
        if (index < 0 || index >= length) {
            throw IndexOutOfBoundsException("ByteView index out of bounds")
        }
        bytes[start + index]
    }

    /**
     * 尝试读取一个字节，用缺省结果表示越界。
     * @param index 相对于视图起点的零基字节偏移。
     * @return 负偏移或偏移不小于 `size` 时为 `None`；有效的零字节返回 `Some(0)`。
     */
    public func byteAt(index: Int64): Option<Byte> {
        if (index < 0 || index >= length) { return None }
        // Array's generic subscript boxes UInt8 on the supported Daily.
        unsafe {
            let pin = acquireArrayRawData(bytes)
            try { Some(pin.pointer.read(start + index)) }
            finally { releaseArrayRawData(pin) }
        }
    }

    /**
     * 截取共享原存储的连续子视图，允许 `slice(size, 0)`。
     * @param start 相对于当前视图起点的字节偏移，可取 `0` 至 `size`。
     * @param length 要保留的字节数，可取 `0` 至 `size - start`。
     * @return 以所选范围首字节为零点的只读视图，不延长底层借用期限。
     * @throws IndexOutOfBoundsException 起点越界、长度为负或范围超出当前视图。
     */
    public func slice(start: Int64, length: Int64): ByteView {
        if (start < 0 || start > this.length || length < 0 || length > this.length - start) {
            throw IndexOutOfBoundsException("ByteView slice out of bounds")
        }
        ByteView(bytes, this.start + start, length)
    }

    /**
     * 同步复制整个视图到原生内存。重叠按 `memmove` 处理，目标剩余字节不变。
     *
     * 调用方须保证目标容量真实且全程可写，托管目标须固定，禁止写入字符串存储。
     * 复制期间不得并发修改源或访问正在写入的目标。调用结束后不保留地址，也不接管目标。
     * 时间 O(n)，额外空间 O(1)。
     * @param destination 目标首地址；只有空视图允许空指针。
     * @param capacity 从目标首地址开始可写的字节数，至少为 `size`；空视图可传零。
     * @throws IllegalArgumentException 容量不足（含负值）或非空视图传入空指针；失败发生在写入前。
     */
    public unsafe func copyToNative(destination: CPointer<Byte>, capacity: Int64): Unit {
        if (capacity < length || (length != 0 && destination.isNull())) {
            throw IllegalArgumentException("Invalid native destination for byte view")
        }
        if (length == 0) { return }
        // The view bounds were checked at construction. memmove only reads the pinned source.
        let pin = acquireArrayRawData(bytes)
        try { let _ = memmove(destination, pin.pointer + start, UIntNative(length)) }
        finally { releaseArrayRawData(pin) }
    }

    /**
     * 将全部字节复制到数组指定位置，源和目标可以重叠，范围外的字节不变。
     * @param destination 接收字节的可写数组。
     * @param destinationOffset 目标起始字节偏移，默认 `0`；空视图允许从数组末尾开始。
     * @throws IndexOutOfBoundsException 偏移越界或剩余空间不足；目标保持不变。
     */
    public func copyTo(destination: Array<Byte>, destinationOffset!: Int64 = 0): Unit {
        if (destinationOffset < 0 || destinationOffset > destination.size || length > destination.size - destinationOffset) {
            throw IndexOutOfBoundsException("ByteView destination out of bounds")
        }
        if (length == 0) { return }
        /*
         * At or below this bound one Array.copyTo is a single memmove, so the
         * common path keeps a single call and no address inspection.
         */
        if (length <= ByteView.CopyChunk) {
            bytes.copyTo(destination, start, destinationOffset, length)
            return
        }
        /*
         * The compiler lowers a longer dynamic copy as ascending chunks of
         * 0x7FFFFFF8 bytes, which is not memmove when the destination is ahead
         * of the source: a later chunk would read bytes the previous one
         * overwrote. Chunk below that limit and walk such an overlap backwards.
         */
        if (destinationAhead(bytes, start, destination, destinationOffset, length)) {
            var offset = length
            while (offset > 0) {
                let count = if (offset > ByteView.CopyChunk) { ByteView.CopyChunk } else { offset }
                offset -= count
                bytes.copyTo(destination, start + offset, destinationOffset + offset, count)
            }
        } else {
            var offset: Int64 = 0
            while (offset < length) {
                let count = if (length - offset > ByteView.CopyChunk) { ByteView.CopyChunk } else { length - offset }
                bytes.copyTo(destination, start + offset, destinationOffset + offset, count)
                offset += count
            }
        }
    }

    /*
     * Bytes accepted by one Array.copyTo before its own chunking starts. The
     * pinned code generator splits a dynamic length into segments of
     * 0x7FFFFFF8 bytes, so matching that value keeps every emitted call a
     * single memmove.
     */
    private static let CopyChunk: Int64 = 2147483640

    /*
     * True when both ranges live in the same storage and the destination starts
     * after the source. Distinct live allocations cannot overlap, so intersecting
     * addresses imply one storage. Only address reads happen while the arrays are
     * acquired.
     */
    private static func destinationAhead(source: Array<Byte>, sourceStart: Int64, destination: Array<Byte>,
        destinationStart: Int64, count: Int64): Bool {
        unsafe {
            let sourceHandle = acquireArrayRawData(source)
            let destinationHandle = acquireArrayRawData(destination)
            let sourceBase = sourceHandle.pointer.toUIntNative()
            let destinationBase = destinationHandle.pointer.toUIntNative()
            releaseArrayRawData(sourceHandle)
            releaseArrayRawData(destinationHandle)
            let from = sourceBase + UIntNative(sourceStart)
            let to = destinationBase + UIntNative(destinationStart)
            from < to && to - from < UIntNative(count)
        }
    }

    /**
     * 复制当前范围，脱离原存储的借用期限。
     * @return 由调用方独立修改的数组，长度为 `size`。
     */
    public func toArray(): Array<Byte> { bytes.slice(start, length).clone() }
}
