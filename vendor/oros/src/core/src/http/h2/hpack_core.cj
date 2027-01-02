/*
 * Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea,
 * src/internal/http2/hpack_core.cj, under Apache-2.0, with the RFC 7541
 * Appendix A static table verified entry-by-entry against
 * https://www.rfc-editor.org/rfc/rfc7541.txt and reproduced under the IETF
 * Trust Revised BSD License; see THIRD_PARTY_NOTICES.md. Modified for Oros:
 * final package `oros.http.h2` and the shared exception lives here instead of
 * a separate file.
 */
internal package oros.http.h2

import std.collection.ArrayList

/**
 * 报告 HPACK 表、表示格式或资源上限错误。
 */
public class HpackException <: Exception {
    /**
     * 创建带压缩诊断信息的异常。
     *
     * @param message 供诊断使用的错误说明。
     */
    public init(message: String) { super(message) }
    /**
     * 标识异常的诊断类型。
     *
     * @return 类名 HpackException。
     */
    protected override func getClassName(): String { "HpackException" }
}

/**
 * 具有名称、值与敏感标志的不可变 HPACK 字段。
 */
public class HpackHeaderField {
    /**
     * 保留字段名称。
     *
     * @return 用于匹配索引的名称文本。
     */
    public let name: String
    /**
     * 保留字段内容。
     *
     * @return 首部字段值文本。
     */
    public let value: String
    /**
     * 指示是否禁止索引。
     *
     * @return 字段标记为敏感时为 true。
     */
    public let sensitive: Bool

    /**
     * 按 RFC 7541 核算表项占用。
     *
     * @return 名称和值的 UTF-8 字节数之和再加 32 字节。
     */
    public prop tableSize: UInt64 {
        get() { UInt64(name.toArray().size) + UInt64(value.toArray().size) + 32u64 }
    }

    /**
     * 保存字段及其敏感性，不在此处插入动态表。
     *
     * @param name 首部字段名。
     * @param value 首部字段的值文本。
     * @param sensitive 是否禁止索引，默认 false。
     */
    public init(name: String, value: String, sensitive!: Bool = false) {
        this.name = name
        this.value = value
        this.sensitive = sensitive
    }
}

/**
 * 一次带前缀整数解码的数值和输入位置。
 */
public struct HpackIntegerResult {
    /**
     * 表示已解析的非负整数。
     *
     * @return 解码后的 64 位无符号值。
     */
    public let value: UInt64
    /**
     * 标识整数终点。
     *
     * @return 输入数组中下一未读字节的绝对偏移。
     */
    public let nextOffset: Int64
    /**
     * 保存解码值及继续解析的位置。
     *
     * @param value 要表示的无符号整数。
     * @param nextOffset 输入中下一未读字节的绝对偏移。
     */
    public init(value: UInt64, nextOffset: Int64) { this.value = value; this.nextOffset = nextOffset }
}

/**
 * 拥有独立字节存储的 HPACK 字符串解码结果。
 */
public class HpackStringResult {
    private let ownedBytes: Array<Byte>
    /**
     * 标识字符串字面量终点。
     *
     * @return 输入数组中下一未读字节的绝对偏移。
     */
    public let nextOffset: Int64

    /**
     * 隔离解码结果的外部修改。
     *
     * @return 解码后字符串字节的副本。
     */
    public prop bytes: Array<Byte> { get() { ownedBytes.clone() } }

    /**
     * 复制字节并保存后续解析偏移。
     *
     * @param bytes 已解码的字符串字节。
     * @param nextOffset 输入中下一未读字节的绝对偏移。
     */
    public init(bytes: Array<Byte>, nextOffset: Int64) {
        ownedBytes = bytes.clone()
        this.nextOffset = nextOffset
    }
}

/**
 * 编码带前缀的无符号整数，保留调用方提供的高位标志。
 *
 * @param value 要表示的无符号整数。
 * @param prefixBits 首字节用于整数的低位宽度，范围 1 至 8。
 * @param prefix 首字节高位标志，整数位须为零，默认零。
 * @return 包含首字节和必要续字节的新数组。
 * @throws IllegalArgumentException 位宽不在 1 至 8 之间或标志占用了整数位。
 */
public func encodeHpackInteger(value: UInt64, prefixBits: UInt8, prefix!: Byte = 0u8): Array<Byte> {
    let prefixMaximum = hpackPrefixMaximum(prefixBits)
    let lowMask = UInt8(prefixMaximum)
    if ((prefix & lowMask) != 0u8) {
        throw IllegalArgumentException("HPACK integer prefix already uses value bits")
    }
    let output = ArrayList<Byte>()
    if (value < prefixMaximum) {
        output.add(prefix | UInt8(value))
        return output.toArray()
    }
    output.add(prefix | lowMask)
    var remaining = value - prefixMaximum
    while (remaining >= 128u64) {
        output.add(UInt8(remaining & 0x7fu64) | 0x80u8)
        remaining = remaining / 128u64
    }
    output.add(UInt8(remaining))
    output.toArray()
}

/**
 * 读取带前缀的整数并检查截断和溢出。
 *
 * @param input 待解析的输入字节数组。
 * @param offset 首字节在输入数组中的下标。
 * @param prefixBits 首字节用于整数的低位宽度，范围 1 至 8。
 * @return 无符号数值与下一字节的绝对偏移。
 * @throws IllegalArgumentException 前缀位宽不在 1 至 8 之间。
 * @throws HpackException 输入截断、续字节过多或数值溢出。
 */
public func decodeHpackInteger(input: Array<Byte>, offset: Int64, prefixBits: UInt8): HpackIntegerResult {
    if (offset < 0 || offset >= input.size) {
        throw HpackException("HPACK integer is truncated")
    }
    let prefixMaximum = hpackPrefixMaximum(prefixBits)
    var value = UInt64(input[offset] & UInt8(prefixMaximum))
    if (value < prefixMaximum) { return HpackIntegerResult(value, offset + 1) }

    var cursor = offset + 1
    var multiplier = 1u64
    var continuationCount: Int64 = 0
    while (cursor < input.size && continuationCount < 10) {
        let octet = input[cursor]
        let digit = UInt64(octet & 0x7fu8)
        if (digit > (UInt64.Max - value) / multiplier) {
            throw HpackException("HPACK integer overflows UInt64")
        }
        value += digit * multiplier
        cursor += 1
        continuationCount += 1
        if ((octet & 0x80u8) == 0u8) { return HpackIntegerResult(value, cursor) }
        if (multiplier > UInt64.Max / 128u64) {
            throw HpackException("HPACK integer continuation is too long")
        }
        multiplier *= 128u64
    }
    if (cursor >= input.size) {
        throw HpackException("HPACK integer continuation is truncated")
    }
    throw HpackException("HPACK integer continuation is too long")
}

/**
 * 编码字符串字面量，可选用 RFC 哈夫曼编码。
 *
 * @param value 未编码的字符串字节。
 * @param huffman 是否使用 HPACK 哈夫曼表，默认 false。
 * @param maxEncodedBytes 编码载荷字节上限，不含长度前缀，默认 65536。
 * @return 含长度前缀、哈夫曼标志及载荷的独立数组。
 * @throws HpackException 编码输出超出指定上限。
 */
public func encodeHpackString(
    value: Array<Byte>,
    huffman!: Bool = false,
    maxEncodedBytes!: UInt64 = 65536u64
): Array<Byte> {
    let encoded = if (huffman) {
        encodeHpackHuffman(value, maxOutputBytes: maxEncodedBytes)
    } else {
        if (UInt64(value.size) > maxEncodedBytes) {
            throw HpackException("HPACK string exceeds the configured encoded limit")
        }
        value.clone()
    }
    let prefix = encodeHpackInteger(UInt64(encoded.size), 7u8, prefix: if (huffman) { 0x80u8 } else { 0u8 })
    let output = ArrayList<Byte>()
    for (octet in prefix) { output.add(octet) }
    for (octet in encoded) { output.add(octet) }
    output.toArray()
}

/**
 * 读取一个字符串字面量，分别限制编码与解码大小。
 *
 * @param input 待解析的输入字节数组。
 * @param offset 首字节在输入数组中的下标。
 * @param maxBytes 解码后的字节上限。
 * @param maxEncodedBytes 编码载荷字节上限，不含长度前缀，默认 65536。
 * @return 拥有解码字节的结果及下一输入偏移。
 * @throws HpackException 长度或载荷截断、哈夫曼数据无效或超出字节限制。
 */
public func decodeHpackString(
    input: Array<Byte>,
    offset: Int64,
    maxBytes: UInt64,
    maxEncodedBytes!: UInt64 = 65536u64
): HpackStringResult {
    if (offset < 0 || offset >= input.size) {
        throw HpackException("HPACK string is truncated")
    }
    let huffman = (input[offset] & 0x80u8) != 0u8
    let length = decodeHpackInteger(input, offset, 7u8)
    if (length.value > maxEncodedBytes || length.value > UInt64(Int64.Max)) {
        throw HpackException("HPACK string exceeds the configured encoded limit")
    }
    let count = Int64(length.value)
    if (length.nextOffset > input.size || count > input.size - length.nextOffset) {
        throw HpackException("HPACK string payload is truncated")
    }
    let encoded = Array<Byte>(count, repeat: 0u8)
    for (index in 0..count) { encoded[index] = input[length.nextOffset + index] }
    let output = if (huffman) {
        decodeHpackHuffman(encoded, maxOutputBytes: maxBytes)
    } else {
        if (length.value > maxBytes) {
            throw HpackException("HPACK string exceeds the configured decoded limit")
        }
        encoded
    }
    HpackStringResult(output, length.nextOffset + count)
}

/**
 * 查询 RFC 7541 附录 A 固定表规模。
 *
 * @return 固定条目数 61。
 */
public func hpackStaticTableSize(): UInt64 { 61u64 }

/*
 * RFC 7541 Appendix A static table, transcribed and verified against the RFC
 * text. Static table: IETF RFC 7541; see THIRD_PARTY_NOTICES.md.
 */
private let HpackStaticNames: Array<String> = [
    ":authority", ":method", ":method", ":path", ":path", ":scheme",
    ":scheme", ":status", ":status", ":status", ":status", ":status",
    ":status", ":status", "accept-charset", "accept-encoding", "accept-language", "accept-ranges",
    "accept", "access-control-allow-origin", "age", "allow", "authorization", "cache-control",
    "content-disposition", "content-encoding", "content-language", "content-length", "content-location", "content-range",
    "content-type", "cookie", "date", "etag", "expect", "expires",
    "from", "host", "if-match", "if-modified-since", "if-none-match", "if-range",
    "if-unmodified-since", "last-modified", "link", "location", "max-forwards", "proxy-authenticate",
    "proxy-authorization", "range", "referer", "refresh", "retry-after", "server",
    "set-cookie", "strict-transport-security", "transfer-encoding", "user-agent", "vary", "via",
    "www-authenticate"
]

private let HpackStaticValues: Array<String> = [
    "", "GET", "POST", "/", "/index.html", "http", "https", "200", "204", "206", "304", "400",
    "404", "500", "", "gzip, deflate", "", "", "", "", "", "", "", "",
    "", "", "", "", "", "", "", "", "", "", "", "",
    "", "", "", "", "", "", "", "", "", "", "", "",
    "", "", "", "", "", "", "", "", "", "", "", "",
    ""
]

/**
 * 按从一开始的索引查静态表。
 *
 * @param index 从一开始的 HPACK 线索引。
 * @return 指定的固定首部字段。
 * @throws HpackException 索引不在 1 至 61 之间。
 */
public func hpackStaticTableEntry(index: UInt64): HpackHeaderField {
    if (index < 1u64 || index > hpackStaticTableSize()) {
        throw HpackException("HPACK static-table index is outside [1, 61]")
    }
    HpackHeaderField(HpackStaticNames[Int64(index - 1u64)], HpackStaticValues[Int64(index - 1u64)])
}

private func hpackPrefixMaximum(prefixBits: UInt8): UInt64 {
    if (prefixBits == 0u8 || prefixBits > 8u8) {
        throw IllegalArgumentException("HPACK integer prefix width must be in [1, 8]")
    }
    if (prefixBits == 8u8) { 255u64 } else { (1u64 << UInt64(prefixBits)) - 1u64 }
}
