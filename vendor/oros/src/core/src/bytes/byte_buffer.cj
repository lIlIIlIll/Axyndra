package oros.bytes

/**
 * 可增长的字节缓冲区，从尾部追加、从头部消费；没有流的位置或关闭状态。
 *
 * `view` 借出的范围只在下次修改前有效。要保留独立内容可用 `toArray` 复制，
 * 或用 `takeArray` 移交有效范围并清空缓冲区。
 */
public class ByteBuffer {
    private static let MinimumCapacity: Int64 = 8

    private var storage: Array<Byte>
    private var begin: Int64 = 0
    private var end: Int64 = 0

    /**
     * 创建长度为零的缓冲区。
     * @param initialCapacity 初始容量（字节），默认 `0` 表示采用内置起始容量 8 字节。
     * @throws IllegalArgumentException 初始容量为负。
     */
    public init(initialCapacity!: Int64 = 0) {
        if (initialCapacity < 0) { throw IllegalArgumentException("Negative buffer capacity") }
        storage = Array<Byte>(if (initialCapacity > 0) { initialCapacity } else { ByteBuffer.MinimumCapacity }, repeat: 0)
    }

    /**
     * 尚未消费的内容长度。
     * @return 有效字节数，不含空闲空间和已消费的前缀。
     */
    public prop length: Int64 {
        get() { end - begin }
    }

    /**
     * 底层存储能容纳的总量，包含可复用的前缀。
     * @return 已分配的字节数，不等于可直接追加的字节数。
     */
    public prop capacity: Int64 {
        get() { storage.size }
    }

    /**
     * 判断是否还有未消费的内容。
     * @return 有效长度为零时为 `true`，即使仍保留容量。
     */
    public prop isEmpty: Bool {
        get() { end == begin }
    }

    /**
     * 将整段内容复制到尾部。需要扩容时按几何级数增长，分配失败原样传播。
     * @param source 调用时有效的只读范围，可来自同一缓冲区；空视图不产生修改。
     */
    public func append(source: ByteView): Unit {
        if (source.size == 0) { return }
        let required = length + source.size
        /*
         * Only compaction mutates this buffer's existing array in place, and only
         * that can corrupt an input view that aliases it. Growth copies into a new
         * array and leaves the old one untouched, so an aliased source stays
         * readable there and needs no snapshot.
         */
        if (required > storage.size - begin && required <= storage.size) {
            if (source.sharesStorageWith(storage)) {
                appendCopy(source.toArray())
                return
            }
        }
        reserve(required)
        for (i in 0..source.size) { storage[end + i] = source[i] }
        end += source.size
    }

    private func appendCopy(bytes: Array<Byte>): Unit {
        reserve(length + bytes.size)
        for (i in 0..bytes.size) { storage[end + i] = bytes[i] }
        end += bytes.size
    }

    /**
     * 在尾部追加一个字节，必要时整理或扩充存储。
     * @param value 要写入的原始字节，零也计入长度。
     */
    public func append(value: Byte): Unit {
        reserve(length + 1)
        storage[end] = value
        end++
    }

    /**
     * 借用未消费内容的一段，不移动起点或复制字节。
     * @param start 相对首个有效字节的偏移，默认 `0`，允许等于当前长度。
     * @param length 字节数，负值表示直到末尾，默认 `-1`。
     * @return 与缓冲区共享存储的只读视图，仅在下次修改前有效。
     * @throws IndexOutOfBoundsException 起点或指定范围越界；缓冲区不变。
     */
    public func view(start!: Int64 = 0, length!: Int64 = -1): ByteView {
        let stored = end - begin
        /* Validate the offset before deriving the default length from it. */
        if (start < 0 || start > stored) { throw IndexOutOfBoundsException("ByteBuffer view out of bounds") }
        let count = if (length < 0) { stored - start } else { length }
        if (count < 0 || count > stored - start) { throw IndexOutOfBoundsException("ByteBuffer view out of bounds") }
        ByteView(storage, begin + start, count)
    }

    /**
     * 从头部丢弃指定数量的字节，保留容量，不复制剩余内容。
     * @param count 消费字节数，允许 `0` 和当前长度。
     * @throws IndexOutOfBoundsException 数量为负或超过当前长度；缓冲区不变。
     */
    public func consume(count: Int64): Unit {
        if (count < 0 || count > length) { throw IndexOutOfBoundsException("ByteBuffer consume out of bounds") }
        begin += count
        if (begin == end) { begin = 0; end = 0 }
    }

    /** 清空有效内容并保留容量，不擦除底层字节。 */
    public func clear(): Unit {
        begin = 0
        end = 0
    }

    /**
     * 复制全部未消费内容，不改变缓冲区。
     * @return 按当前顺序排列的独立可写数组。
     */
    public func toArray(): Array<Byte> { view().toArray() }

    /**
     * 不复制地移交有效范围，将缓冲区长度和容量归零。缓冲区可再次追加。
     * @return 与缓冲区后续写入隔离的数组切片；先前借出的视图仍可能引用这块存储。
     */
    public func takeArray(): Array<Byte> {
        let result = storage.slice(begin, length)
        storage = Array<Byte>()
        clear()
        result
    }

    /**
     * 为指定总长度预留连续空间，不改变有效内容或长度。必要时先复用已消费的前缀，
     * 容量仍不足时改用新数组。调用后需重新借用视图。
     * @param required 预期存储的总字节数，包括已有内容，不是新增量。
     * @throws IllegalArgumentException 所需总长度为负。
     */
    public func reserve(required: Int64): Unit {
        if (required < 0) { throw IllegalArgumentException("Negative required capacity") }
        if (required <= storage.size - begin) { return }
        if (required <= storage.size) {
            compact()
            return
        }
        var next = if (storage.size == 0) { ByteBuffer.MinimumCapacity } else { storage.size }
        while (next < required) {
            if (next > Int64.Max / 2) { next = required; break }
            next *= 2
        }
        let grown = Array<Byte>(next, repeat: 0)
        storage.copyTo(grown, begin, 0, end - begin)
        storage = grown
        end -= begin
        begin = 0
    }

    private func compact(): Unit {
        if (begin == 0) { return }
        storage.copyTo(storage, begin, 0, end - begin)
        end -= begin
        begin = 0
    }
}

/**
 * 按无符号字节逐个比较，公共前缀相同时短者在前。
 * @param left 排序比较的左侧字节序列。
 * @param right 排序比较的右侧字节序列。
 * @return 左侧较小时为 `LT`，较大时为 `GT`；内容相同即为 `EQ`，不比较存储身份。
 */
public func compare(left: ByteView, right: ByteView): Ordering {
    let shared = if (left.size < right.size) { left.size } else { right.size }
    for (i in 0..shared) {
        let a = left[i]
        let b = right[i]
        if (a != b) { return if (a < b) { LT } else { GT } }
    }
    if (left.size == right.size) { return EQ }
    if (left.size < right.size) { return LT } else { return GT }
}

/**
 * 从指定起点向后查找首次完整匹配。
 * @param haystack 被搜索的字节范围。
 * @param needle 连续匹配的字节序列，可为空。
 * @param from 最早允许的匹配起点，默认 `0`，允许等于 `haystack.size`。
 * @return 首个匹配的字节偏移；空序列返回 `Some(from)`，未找到返回 `None`。
 * @throws IndexOutOfBoundsException 起点为负或大于被搜索范围的长度。
 */
public func indexOf(haystack: ByteView, needle: ByteView, from!: Int64 = 0): Option<Int64> {
    if (from < 0 || from > haystack.size) { throw IndexOutOfBoundsException("Search start out of bounds") }
    if (needle.size == 0) { return Some(from) }
    if (needle.size > haystack.size - from) { return None }
    let last = haystack.size - needle.size
    var start = from
    while (start <= last) {
        var i: Int64 = 0
        while (i < needle.size && haystack[start + i] == needle[i]) { i++ }
        if (i == needle.size) { return Some(start) }
        start++
    }
    None
}

/**
 * 反向查找最后一次完整匹配。只借用两个视图，不复制内容，最坏耗时为两者长度乘积的量级。
 * @param haystack 被搜索的字节范围。
 * @param needle 连续匹配的字节序列，可为空。
 * @param from 匹配起点的上界（包含），不是结束位置；允许等于 `haystack.size`。
 * @return 最后一个匹配的字节偏移；空序列返回 `Some(from)`，未找到返回 `None`。
 * @throws IndexOutOfBoundsException 上界为负或大于被搜索范围的长度。
 */
public func lastIndexOf(haystack: ByteView, needle: ByteView, from!: Int64): Option<Int64> {
    if (from < 0 || from > haystack.size) { throw IndexOutOfBoundsException("Search start out of bounds") }
    if (needle.size == 0) { return Some(from) }
    let last = haystack.size - needle.size
    var start = if (from < last) { from } else { last }
    while (start >= 0) {
        if (startsWith(haystack.slice(start, needle.size), needle)) { return Some(start) }
        start--
    }
    None
}

/**
 * 比较起始的一段字节，不进行字符解码。
 * @param value 要检查的完整范围。
 * @param prefix 期望出现在开头的连续字节。
 * @return 前缀完整匹配时为 `true`；空前缀始终匹配。
 */
public func startsWith(value: ByteView, prefix: ByteView): Bool {
    if (prefix.size > value.size) { return false }
    for (i in 0..prefix.size) {
        if (value[i] != prefix[i]) { return false }
    }
    true
}

/**
 * 比较末尾的一段字节，不进行字符解码。
 * @param value 要检查的完整范围。
 * @param suffix 期望出现在结尾的连续字节。
 * @return 后缀完整匹配时为 `true`；空后缀始终匹配。
 */
public func endsWith(value: ByteView, suffix: ByteView): Bool {
    if (suffix.size > value.size) { return false }
    let offset = value.size - suffix.size
    for (i in 0..suffix.size) {
        if (value[offset + i] != suffix[i]) { return false }
    }
    true
}
