package oros.binary

import oros.bytes.{ByteBuffer, ByteView}

func checkU24(value: UInt32): Unit {
    if (value > 0xffffffu32) { throw BinaryRangeError("value does not fit u24") }
}

func u24Bytes(value: UInt32, order: Endian): (Byte, Byte, Byte) {
    let high = UInt8(value >> 16)
    let middle = UInt8((value >> 8) & 0xff)
    let low = UInt8(value & 0xff)
    match (order) {
        case Endian.Big => (high, middle, low)
        case Endian.Little => (low, middle, high)
    }
}

// Fixed envelopes already have a verified extent; consume their octets directly.
/**
 * 按网络字节序组合两个字节。
 *
 * @param a 高 8 位。
 * @param b 低 8 位。
 * @return 拼合后的 16 位无符号数。
 */
protected func u16BE(a: Byte, b: Byte): UInt16 {
    (UInt16(a) << 8) | UInt16(b)
}

/**
 * 按网络字节序组合三个字节。
 *
 * @param a 最高字节。
 * @param b 中间字节。
 * @param c 最低字节。
 * @return 高 8 位为零的 24 位字段值。
 */
protected func u24BE(a: Byte, b: Byte, c: Byte): UInt32 {
    (UInt32(a) << 16) | (UInt32(b) << 8) | UInt32(c)
}

/**
 * 按网络字节序组合四个字节。
 *
 * @param a 第 31 至 24 位。
 * @param b 第 23 至 16 位。
 * @param c 第 15 至 8 位。
 * @param d 第 7 至 0 位。
 * @return 拼合后的 32 位无符号数。
 */
protected func u32BE(a: Byte, b: Byte, c: Byte, d: Byte): UInt32 {
    (UInt32(a) << 24) | u24BE(b, c, d)
}

/**
 * 按指定字节序读取连续 3 字节。
 *
 * @param source 借用的输入视图。
 * @param offset 相对视图起点的零基字节偏移。
 * @param order 字段的高低字节排列顺序。
 * @return 解码的 24 位无符号整数。
 * @throws BinaryRangeError 起点为负或从起点起不足 3 字节。
 */
public func getU24(source: ByteView, offset: Int64, order: Endian): UInt32 {
    check(offset, source.size, 3, "u24")
    let a = source[offset]
    let b = source[offset + 1]
    let c = source[offset + 2]
    match (order) {
        case Endian.Big => u24BE(a, b, c)
        case Endian.Little => u24BE(c, b, a)
    }
}

/**
 * 按指定字节序覆盖连续 3 字节，先检查范围再写入。
 *
 * @param destination 原地修改的目标数组。
 * @param offset 首字节的零基下标。
 * @param value 要写入的 24 位无符号整数。
 * @param order 字段的高低字节排列顺序。
 * @throws BinaryRangeError 起点为负或从起点起不足 3 字节，或数值超过 0xFFFFFF。
 */
public func putU24(destination: Array<Byte>, offset: Int64, value: UInt32, order: Endian): Unit {
    check(offset, destination.size, 3, "u24")
    checkU24(value)
    let (a, b, c) = u24Bytes(value, order)
    destination[offset] = a
    destination[offset + 1] = b
    destination[offset + 2] = c
}

private func reserveField(buffer: ByteBuffer, width: Int64): Unit {
    if (buffer.length > Int64.Max - width) { throw BinaryRangeError("field exceeds buffer range") }
    buffer.reserve(buffer.length + width)
}

/**
 * 直接向缓冲区追加两字节网络序字段，无需中间数组。
 *
 * @param buffer 接收字段的可增长缓冲区。
 * @param value 待写入的 16 位无符号数。
 * @throws BinaryRangeError 追加后长度超出 Int64 范围。
 */
public func appendU16BE(buffer: ByteBuffer, value: UInt16): Unit {
    reserveField(buffer, 2)
    buffer.append(UInt8(value >> 8))
    buffer.append(UInt8(value & 0xff))
}

/**
 * 向缓冲区追加三字节字段，数值越界时不改动缓冲区。
 *
 * @param buffer 接收字段的可增长缓冲区。
 * @param value 范围为 0 至 0xFFFFFF 的整数。
 * @param order 字段的字节排列顺序。
 * @throws BinaryRangeError 数值越界或追加后长度超出 Int64 范围。
 */
public func appendU24(buffer: ByteBuffer, value: UInt32, order: Endian): Unit {
    checkU24(value)
    reserveField(buffer, 3)
    let (a, b, c) = u24Bytes(value, order)
    buffer.append(a)
    buffer.append(b)
    buffer.append(c)
}
