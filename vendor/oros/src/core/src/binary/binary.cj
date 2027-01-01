package oros.binary

import oros.bytes.ByteView
import std.collection.ArrayList

/**
 * 指定多字节整数的字节排列顺序。
 */
public enum Endian {
    /**
     * 大端序，最高有效字节在前。
     */
    | Big
    /**
     * 小端序，最低有效字节在前。
     */
    | Little
}

/**
 * 表示二进制读写区间、字段取值或变长整数编码不合法。
 */
public class BinaryRangeError <: Exception {
    /**
     * 用范围错误说明构造异常。
     *
     * @param message 描述失败操作和边界的诊断文本。
     */
    public init(message: String) { super(message) }
}

func check(offset: Int64, size: Int64, width: Int64, operation: String): Unit {
    /*
     * Compared against the remaining span, never `offset + width`: that sum
     * can overflow at Int64.Max and leak an arithmetic exception instead of
     * the structured range error.
     */
    if (offset < 0 || width < 0 || offset > size || width > size - offset) {
        throw BinaryRangeError("${operation} needs ${width} bytes at ${offset} of ${size}")
    }
}

/* ---- fixed-width big-endian encoders ---- */

/**
 * 按大端序覆盖连续 2 字节，先检查范围再写入。
 *
 * @param destination 原地修改的目标数组。
 * @param offset 首字节的零基下标。
 * @param value 要写入的 16 位无符号整数。
 * @throws BinaryRangeError 起点为负或从起点起不足 2 字节。
 */
public func putU16BE(destination: Array<Byte>, offset: Int64, value: UInt16): Unit {
    check(offset, destination.size, 2, "u16")
    destination[offset] = UInt8((value >> 8) & 0xFF)
    destination[offset + 1] = UInt8(value & 0xFF)
}

/**
 * 按大端序覆盖连续 4 字节，先检查范围再写入。
 *
 * @param destination 原地修改的目标数组。
 * @param offset 首字节的零基下标。
 * @param value 要写入的 32 位无符号整数。
 * @throws BinaryRangeError 起点为负或从起点起不足 4 字节。
 */
public func putU32BE(destination: Array<Byte>, offset: Int64, value: UInt32): Unit {
    check(offset, destination.size, 4, "u32")
    destination[offset] = UInt8(value >> 24)
    destination[offset + 1] = UInt8((value >> 16) & 0xff)
    destination[offset + 2] = UInt8((value >> 8) & 0xff)
    destination[offset + 3] = UInt8(value & 0xff)
}

/**
 * 按大端序覆盖连续 8 字节，先检查范围再写入。
 *
 * @param destination 原地修改的目标数组。
 * @param offset 首字节的零基下标。
 * @param value 要写入的 64 位无符号整数。
 * @throws BinaryRangeError 起点为负或从起点起不足 8 字节。
 */
public func putU64BE(destination: Array<Byte>, offset: Int64, value: UInt64): Unit {
    check(offset, destination.size, 8, "u64")
    var index = offset
    var shift = 56
    while (shift >= 0) {
        destination[index] = UInt8((value >> UInt64(shift)) & 0xFF)
        index++
        shift -= 8
    }
}

/**
 * 按大端序读取连续 2 字节。
 *
 * @param source 借用的输入视图。
 * @param offset 相对视图起点的零基字节偏移。
 * @return 解码的 16 位无符号整数。
 * @throws BinaryRangeError 起点为负或从起点起不足 2 字节。
 */
public func getU16BE(source: ByteView, offset: Int64): UInt16 {
    check(offset, source.size, 2, "u16")
    u16BE(source[offset], source[offset + 1])
}

/**
 * 按大端序读取连续 4 字节。
 *
 * @param source 借用的输入视图。
 * @param offset 相对视图起点的零基字节偏移。
 * @return 解码的 32 位无符号整数。
 * @throws BinaryRangeError 起点为负或从起点起不足 4 字节。
 */
public func getU32BE(source: ByteView, offset: Int64): UInt32 {
    check(offset, source.size, 4, "u32")
    u32BE(source[offset], source[offset + 1], source[offset + 2], source[offset + 3])
}

/**
 * 按大端序读取连续 8 字节。
 *
 * @param source 借用的输入视图。
 * @param offset 相对视图起点的零基字节偏移。
 * @return 解码的 64 位无符号整数。
 * @throws BinaryRangeError 起点为负或从起点起不足 8 字节。
 */
public func getU64BE(source: ByteView, offset: Int64): UInt64 {
    check(offset, source.size, 8, "u64")
    var result: UInt64 = 0
    for (i in 0..8) {
        result = (result << 8) | UInt64(source[offset + i])
    }
    result
}

/* ---- fixed-width little-endian encoders ---- */

/**
 * 按小端序覆盖连续 2 字节，先检查范围再写入。
 *
 * @param destination 原地修改的目标数组。
 * @param offset 首字节的零基下标。
 * @param value 要写入的 16 位无符号整数。
 * @throws BinaryRangeError 起点为负或从起点起不足 2 字节。
 */
public func putU16LE(destination: Array<Byte>, offset: Int64, value: UInt16): Unit {
    check(offset, destination.size, 2, "u16")
    destination[offset] = UInt8(value & 0xFF)
    destination[offset + 1] = UInt8((value >> 8) & 0xFF)
}

/**
 * 按小端序覆盖连续 4 字节，先检查范围再写入。
 *
 * @param destination 原地修改的目标数组。
 * @param offset 首字节的零基下标。
 * @param value 要写入的 32 位无符号整数。
 * @throws BinaryRangeError 起点为负或从起点起不足 4 字节。
 */
public func putU32LE(destination: Array<Byte>, offset: Int64, value: UInt32): Unit {
    check(offset, destination.size, 4, "u32")
    for (i in 0..4) {
        destination[offset + i] = UInt8((value >> UInt64(i * 8)) & 0xFF)
    }
}

/**
 * 按小端序覆盖连续 8 字节，先检查范围再写入。
 *
 * @param destination 原地修改的目标数组。
 * @param offset 首字节的零基下标。
 * @param value 要写入的 64 位无符号整数。
 * @throws BinaryRangeError 起点为负或从起点起不足 8 字节。
 */
public func putU64LE(destination: Array<Byte>, offset: Int64, value: UInt64): Unit {
    check(offset, destination.size, 8, "u64")
    for (i in 0..8) {
        destination[offset + i] = UInt8((value >> UInt64(i * 8)) & 0xFF)
    }
}

/**
 * 按小端序读取连续 2 字节。
 *
 * @param source 借用的输入视图。
 * @param offset 相对视图起点的零基字节偏移。
 * @return 解码的 16 位无符号整数。
 * @throws BinaryRangeError 起点为负或从起点起不足 2 字节。
 */
public func getU16LE(source: ByteView, offset: Int64): UInt16 {
    check(offset, source.size, 2, "u16")
    return UInt16(source[offset]) | (UInt16(source[offset + 1]) << 8)
}

/**
 * 按小端序读取连续 4 字节。
 *
 * @param source 借用的输入视图。
 * @param offset 相对视图起点的零基字节偏移。
 * @return 解码的 32 位无符号整数。
 * @throws BinaryRangeError 起点为负或从起点起不足 4 字节。
 */
public func getU32LE(source: ByteView, offset: Int64): UInt32 {
    check(offset, source.size, 4, "u32")
    var result: UInt32 = 0
    var shift = 0
    while (shift < 32) {
        result = result | (UInt32(source[offset + shift / 8]) << UInt64(shift))
        shift += 8
    }
    result
}

/**
 * 按小端序读取连续 8 字节。
 *
 * @param source 借用的输入视图。
 * @param offset 相对视图起点的零基字节偏移。
 * @return 解码的 64 位无符号整数。
 * @throws BinaryRangeError 起点为负或从起点起不足 8 字节。
 */
public func getU64LE(source: ByteView, offset: Int64): UInt64 {
    check(offset, source.size, 8, "u64")
    var result: UInt64 = 0
    var shift = 0
    while (shift < 64) {
        result = result | (UInt64(source[offset + shift / 8]) << UInt64(shift))
        shift += 8
    }
    result
}

/**
 * 按指定字节序覆盖连续 4 字节，先检查范围再写入。
 *
 * @param destination 原地修改的目标数组。
 * @param offset 首字节的零基下标。
 * @param value 要写入的 32 位无符号整数。
 * @param order 字段的高低字节排列顺序。
 * @throws BinaryRangeError 起点为负或从起点起不足 4 字节。
 */
public func putU32(destination: Array<Byte>, offset: Int64, value: UInt32, order: Endian): Unit {
    match (order) {
        case Endian.Big => putU32BE(destination, offset, value)
        case Endian.Little => putU32LE(destination, offset, value)
    }
}

/**
 * 按指定字节序读取连续 4 字节。
 *
 * @param source 借用的输入视图。
 * @param offset 相对视图起点的零基字节偏移。
 * @param order 字段的高低字节排列顺序。
 * @return 解码的 32 位无符号整数。
 * @throws BinaryRangeError 起点为负或从起点起不足 4 字节。
 */
public func getU32(source: ByteView, offset: Int64, order: Endian): UInt32 {
    match (order) {
        case Endian.Big => getU32BE(source, offset)
        case Endian.Little => getU32LE(source, offset)
    }
}

/**
 * 按指定字节序覆盖连续 8 字节，先检查范围再写入。
 *
 * @param destination 原地修改的目标数组。
 * @param offset 首字节的零基下标。
 * @param value 要写入的 64 位无符号整数。
 * @param order 字段的高低字节排列顺序。
 * @throws BinaryRangeError 起点为负或从起点起不足 8 字节。
 */
public func putU64(destination: Array<Byte>, offset: Int64, value: UInt64, order: Endian): Unit {
    match (order) {
        case Endian.Big => putU64BE(destination, offset, value)
        case Endian.Little => putU64LE(destination, offset, value)
    }
}

/**
 * 按指定字节序读取连续 8 字节。
 *
 * @param source 借用的输入视图。
 * @param offset 相对视图起点的零基字节偏移。
 * @param order 字段的高低字节排列顺序。
 * @return 解码的 64 位无符号整数。
 * @throws BinaryRangeError 起点为负或从起点起不足 8 字节。
 */
public func getU64(source: ByteView, offset: Int64, order: Endian): UInt64 {
    match (order) {
        case Endian.Big => getU64BE(source, offset)
        case Endian.Little => getU64LE(source, offset)
    }
}

/* ---- LEB128 varints ---- */

/**
 * 在列表末尾追加最短无符号 LEB128 编码。
 *
 * @param buffer 保留已有前缀的目标列表。
 * @param value 待编码的无符号整数。
 */
public func appendVarUInt(buffer: ArrayList<Byte>, value: UInt64): Unit {
    var remaining = value
    while (true) {
        let low = UInt8(remaining & 0x7F)
        remaining = remaining >> 7
        if (remaining == 0) {
            buffer.add(low)
            return
        }
        buffer.add(low | 0x80u8)
    }
}

/**
 * 先做 ZigZag 映射，再追加最短无符号 LEB128 编码。
 *
 * @param buffer 保留已有前缀的目标列表。
 * @param value 待编码的有符号整数。
 */
public func appendVarInt(buffer: ArrayList<Byte>, value: Int64): Unit {
    if (value >= 0) {
        appendVarUInt(buffer, UInt64(value) << 1)
        return
    }
    let magnitude = if (value == Int64.Min) { UInt64(Int64.Max) + 1 } else { UInt64(-value) }
    /* Written as `m + (m - 1)` so the largest magnitude (2^63) cannot wrap. */
    appendVarUInt(buffer, magnitude + (magnitude - 1))
}

/**
 * 将无符号整数编码为最短 LEB128。
 *
 * @param value 输入的 64 位无符号数。
 * @return 仅包含该编码的新数组，长度为 1 至 10 字节。
 */
public func encodeVarUInt(value: UInt64): Array<Byte> {
    let out = ArrayList<Byte>()
    appendVarUInt(out, value)
    out.toArray()
}

/**
 * 将有符号整数经 ZigZag 映射后编码为最短 LEB128。
 *
 * @param value 输入的 64 位有符号数。
 * @return 仅包含该编码的新数组，长度为 1 至 10 字节。
 */
public func encodeVarInt(value: Int64): Array<Byte> {
    let out = ArrayList<Byte>()
    appendVarInt(out, value)
    out.toArray()
}

/**
 * 记录一个变长整数的解码位模式和下一读取位置。
 */
public struct VarintRead {
    /**
     * 保存解码后的整数位模式。
     *
     * @return 无符号值，或有符号数的补码位，可用 signedValue 解释。
     */
    public let value: UInt64
    /**
     * 标记已解码字段的右开边界。
     *
     * @return 相对输入视图起点的下一字节偏移。
     */
    public let next: Int64

    /**
     * 直接组合解码结果，不校验偏移。
     *
     * @param value 整数的 64 位位模式。
     * @param next 下一字节相对输入视图的偏移。
     */
    public init(value: UInt64, next: Int64) {
        this.value = value
        this.next = next
    }
}

/**
 * 从指定位置解码一个最短无符号 LEB128 字段。
 *
 * @param source 包含编码的输入视图。
 * @param offset 起始字节偏移，默认为 0。
 * @return 无符号值及下一字节偏移。
 * @throws BinaryRangeError 偏移为负、输入截断、编码溢出或非最短。
 */
public func readVarUInt(source: ByteView, offset!: Int64 = 0): VarintRead {
    if (offset < 0) { throw BinaryRangeError("negative varint offset") }
    var result: UInt64 = 0
    var shift = 0
    var index = offset
    while (true) {
        if (index >= source.size) { throw BinaryRangeError("truncated varint") }
        let byte = source[index]
        let payload = UInt64(byte & 0x7F)
        if (shift >= 64) { throw BinaryRangeError("varint overflow") }
        /*
         * A tenth group is the last permitted one, and only its lowest bit can
         * survive: higher bits would be shifted out silently.
         */
        if (shift == 63 && payload > 1) { throw BinaryRangeError("varint overflow") }
        result = result | (payload << UInt64(shift))
        index++
        if ((byte & 0x80) == 0) {
            /* A zero payload in a multi-byte group is a non-minimal encoding. */
            if (payload == 0 && index - offset > 1) {
                throw BinaryRangeError("non-minimal varint")
            }
            return VarintRead(result, index)
        }
        shift += 7
        if (shift > 70) { throw BinaryRangeError("varint too long") }
    }
    VarintRead(0, offset)
}

/**
 * 将 64 位补码按有符号数解释，不再执行 ZigZag 逆变换。
 *
 * @param bits 例如 readVarInt 返回的 value。
 * @return 保留原位模式的有符号整数。
 */
public func signedValue(bits: UInt64): Int64 {
    if (bits <= UInt64(Int64.Max)) { return Int64(bits) }
    Int64.Min + Int64(bits - (UInt64(Int64.Max) + 1))
}

/**
 * 读取最短无符号 LEB128 并执行 ZigZag 逆变换。
 *
 * @param source 包含编码的输入视图。
 * @param offset 起始字节偏移，默认为 0。
 * @return 有符号数的补码位及下一字节偏移，用 signedValue 取有符号值。
 * @throws BinaryRangeError 偏移为负、输入截断、编码溢出或非最短。
 */
public func readVarInt(source: ByteView, offset!: Int64 = 0): VarintRead {
    let read = readVarUInt(source, offset: offset)
    /*
     * Zig-zag inverse in unsigned arithmetic: `(u >> 1) ^ -(u & 1)`. Taking the
     * negation in `Int64` would overflow for the minimum value, so the mask is
     * formed as an unsigned all-ones value instead.
     */
    let lowBit = read.value & 1
    let mask = if (lowBit == 1) { UInt64.Max } else { 0u64 }
    VarintRead((read.value >> 1) ^ mask, read.next)
}

/* ---- bit fields ---- */

/**
 * 从每字节最高位向最低位打包布尔值。
 *
 * @param values 依次映射到各位的值，true 对应 1。
 * @return 末字节低位不足处补零的新数组。
 */
public func packBits(values: Array<Bool>): Array<Byte> {
    let out = Array<Byte>((values.size + 7) / 8, repeat: 0)
    for (i in 0..values.size) {
        if (values[i]) {
            let target = i / 8
            out[target] = out[target] | UInt8(0x80 >> UInt64(i % 8))
        }
    }
    out
}

/**
 * 从每字节最高位开始解出指定数量的位。
 *
 * @param source 存放位串的字节视图。
 * @param count 要读取的位数，可以为零。
 * @return 每个置位对应 true 的布尔数组。
 * @throws BinaryRangeError 位数为负或超过输入总位数。
 */
public func unpackBits(source: ByteView, count: Int64): Array<Bool> {
    if (count < 0 || count > source.size * 8) { throw BinaryRangeError("bit count out of range") }
    let out = Array<Bool>(count, repeat: false)
    for (i in 0..count) {
        let byte = source[i / 8]
        out[i] = (byte & UInt8(0x80 >> UInt64(i % 8))) != 0
    }
    out
}

/* ---- cursor ---- */

/**
 * 按字节顺序读取借用视图，剩余不足时抛错而不返回短值，失败时位置不变。
 */
public class ByteCursor {
    private let source: ByteView
    private var offset: Int64 = 0

    /**
     * 在视图起点创建游标，不复制内容。
     *
     * @param source 读取期间须保持稳定的字节视图。
     */
    public init(source: ByteView) { this.source = source }

    /**
     * 定位下一次读取的起点。
     *
     * @return 相对视图起点已消耗的字节数。
     */
    public prop position: Int64 { get() { offset } }
    /**
     * 计算当前位置至末尾的距离。
     *
     * @return 尚未读取的字节数。
     */
    public prop remaining: Int64 { get() { source.size - offset } }

    /**
     * 读取一个字节并前进一字节。
     *
     * @return 该字节的无符号值。
     * @throws BinaryRangeError 游标已到末尾。
     */
    public func u8(): UInt8 {
        if (offset >= source.size) { throw BinaryRangeError("truncated u8") }
        let value = source[offset]
        offset++
        value
    }

    /**
     * 解码成功后前进 2 字节。
     *
     * @param order 字段的字节序，默认为大端序。
     * @return 读出的 16 位无符号整数。
     * @throws BinaryRangeError 剩余不足 2 字节，位置不变。
     */
    public func u16(order!: Endian = Endian.Big): UInt16 {
        let value = match (order) {
            case Endian.Big => getU16BE(source, offset)
            case Endian.Little => getU16LE(source, offset)
        }
        offset += 2
        value
    }

    /**
     * 解码成功后前进 3 字节。
     *
     * @param order 字段的字节序，默认为大端序。
     * @return 读出的 24 位无符号整数。
     * @throws BinaryRangeError 剩余不足 3 字节，位置不变。
     */
    public func u24(order!: Endian = Endian.Big): UInt32 {
        let value = getU24(source, offset, order)
        offset += 3
        value
    }

    /**
     * 解码成功后前进 4 字节。
     *
     * @param order 字段的字节序，默认为大端序。
     * @return 读出的 32 位无符号整数。
     * @throws BinaryRangeError 剩余不足 4 字节，位置不变。
     */
    public func u32(order!: Endian = Endian.Big): UInt32 {
        let value = match (order) {
            case Endian.Big => getU32BE(source, offset)
            case Endian.Little => getU32LE(source, offset)
        }
        offset += 4
        value
    }

    /**
     * 解码成功后前进 8 字节。
     *
     * @param order 字段的字节序，默认为大端序。
     * @return 读出的 64 位无符号整数。
     * @throws BinaryRangeError 剩余不足 8 字节，位置不变。
     */
    public func u64(order!: Endian = Endian.Big): UInt64 {
        let value = match (order) {
            case Endian.Big => getU64BE(source, offset)
            case Endian.Little => getU64LE(source, offset)
        }
        offset += 8
        value
    }

    /**
     * 借用当前位置起的一段内容，并越过该段。
     *
     * @param count 读取的字节数，可以为零。
     * @return 与输入共享存储的子视图。
     * @throws BinaryRangeError 数量为负或超出剩余范围。
     */
    public func bytes(count: Int64): ByteView {
        if (count < 0) { throw BinaryRangeError("negative byte count") }
        check(offset, source.size, count, "bytes")
        let slice = source.slice(offset, count)
        offset += count
        slice
    }

    /**
     * 读取最短无符号 LEB128，成功后移至下一字段。
     *
     * @return 解码出的无符号数。
     * @throws BinaryRangeError 输入截断、溢出或编码非最短。
     */
    public func varUInt(): UInt64 {
        let read = readVarUInt(source, offset: offset)
        offset = read.next
        read.value
    }

    /**
     * 读取变长整数并撤销 ZigZag 映射，成功后移至下一字段。
     *
     * @return 解码出的有符号数。
     * @throws BinaryRangeError 输入截断、溢出或编码非最短。
     */
    public func varInt(): Int64 { signedValue(varIntBits()) }

    /**
     * 读取变长整数并撤销 ZigZag 映射，成功后移至下一字段。
     *
     * @return 有符号结果的 64 位补码位模式。
     * @throws BinaryRangeError 输入截断、溢出或编码非最短。
     */
    public func varIntBits(): UInt64 {
        let read = readVarInt(source, offset: offset)
        offset = read.next
        read.value
    }

    /**
     * 越过指定长度，不复制内容。
     *
     * @param count 跳过的字节数，零表示不移动。
     * @throws BinaryRangeError 数量为负或超出剩余范围。
     */
    public func skip(count: Int64): Unit {
        if (count < 0) { throw BinaryRangeError("negative skip") }
        check(offset, source.size, count, "skip")
        offset += count
    }
}

/**
 * 按调用顺序累积二进制字段，可导出内容快照。
 */
public class ByteWriter {
    private let out = ArrayList<Byte>()

    /**
     * 统计当前累积的内容长度。
     *
     * @return 已追加的字节数。
     */
    public prop length: Int64 { get() { out.size } }

    /**
     * 在末尾追加一个字节。
     *
     * @param value 按原位模式写入的无符号数。
     */
    public func u8(value: UInt8): Unit { out.add(value) }

    /**
     * 在末尾追加 2 字节的定宽字段。
     *
     * @param value 待写入的 16 位无符号整数。
     * @param order 字段的字节序，默认为大端序。
     */
    public func u16(value: UInt16, order!: Endian = Endian.Big): Unit {
        let scratch = Array<Byte>(2, repeat: 0)
        match (order) {
            case Endian.Big => putU16BE(scratch, 0, value)
            case Endian.Little => putU16LE(scratch, 0, value)
        }
        for (b in scratch) { out.add(b) }
    }

    /**
     * 在末尾追加 3 字节的定宽字段。
     *
     * @param value 待写入的 24 位无符号整数。
     * @param order 字段的字节序，默认为大端序。
     * @throws BinaryRangeError 数值超过 0xFFFFFF，不追加任何字节。
     */
    public func u24(value: UInt32, order!: Endian = Endian.Big): Unit {
        checkU24(value)
        let (a, b, c) = u24Bytes(value, order)
        out.add(a)
        out.add(b)
        out.add(c)
    }

    /**
     * 在末尾追加 4 字节的定宽字段。
     *
     * @param value 待写入的 32 位无符号整数。
     * @param order 字段的字节序，默认为大端序。
     */
    public func u32(value: UInt32, order!: Endian = Endian.Big): Unit {
        let scratch = Array<Byte>(4, repeat: 0)
        match (order) {
            case Endian.Big => putU32BE(scratch, 0, value)
            case Endian.Little => putU32LE(scratch, 0, value)
        }
        for (b in scratch) { out.add(b) }
    }

    /**
     * 在末尾追加 8 字节的定宽字段。
     *
     * @param value 待写入的 64 位无符号整数。
     * @param order 字段的字节序，默认为大端序。
     */
    public func u64(value: UInt64, order!: Endian = Endian.Big): Unit {
        let scratch = Array<Byte>(8, repeat: 0)
        match (order) {
            case Endian.Big => putU64BE(scratch, 0, value)
            case Endian.Little => putU64LE(scratch, 0, value)
        }
        for (b in scratch) { out.add(b) }
    }

    /**
     * 将视图的当前内容复制到末尾。
     *
     * @param source 要追加的全部字节。
     */
    public func bytes(source: ByteView): Unit {
        for (b in source.toArray()) { out.add(b) }
    }

    /**
     * 在末尾追加最短无符号 LEB128 编码。
     *
     * @param value 要编码的无符号值。
     */
    public func varUInt(value: UInt64): Unit { appendVarUInt(out, value) }

    /**
     * 经 ZigZag 映射后追加最短无符号 LEB128 编码。
     *
     * @param value 要编码的有符号值。
     */
    public func varInt(value: Int64): Unit { appendVarInt(out, value) }

    /**
     * 复制当前全部内容。
     *
     * @return 不受后续追加影响的字节数组。
     */
    public func toArray(): Array<Byte> { out.toArray() }

    /**
     * 以只读视图导出当前内容快照。
     *
     * @return 持有已复制字节的视图。
     */
    public func view(): ByteView { ByteView(out.toArray()) }
}
