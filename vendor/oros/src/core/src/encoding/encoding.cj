package oros.encoding

import oros.text.{asciiHexValue, asciiUpper}
import oros.bytes.{ByteView, ByteBuffer}
import std.collection.ArrayList

/*
 * Encodings are pure byte transforms. Nothing here reads a stream implicitly:
 * a caller passes an exact view and gets an exact array, so a size cap or a
 * cancellation decision stays with the caller.
 */

/**
 * 表示字节编码不合法，诊断中包含输入字节位置。
 */
public class EncodingError <: Exception {
    /**
     * 定位错误在输入中的位置。
     *
     * @return 从零开始的字节偏移，可能指向输入末尾。
     */
    public let position: Int64

    /**
     * 在诊断消息中附加字节位置。
     *
     * @param message 描述编码错误的文本。
     * @param position 相对输入起点的字节偏移。
     */
    public init(message: String, position: Int64) {
        super("${message} at ${position}")
        this.position = position
    }
}

func hexDigit(value: Byte): Byte {
    if (value < 10) { return value + 0x30 }
    value - 10 + 0x61
}

/**
 * 将每个字节转换成两位小写十六进制字符。
 *
 * @param source 要编码的全部字节。
 * @return 不含前缀或分隔符的十六进制文本。
 */
public func hexEncode(source: ByteView): String {
    let out = Array<Byte>(source.size * 2, repeat: 0)
    for (i in 0..source.size) {
        let byte = source[i]
        out[i * 2] = hexDigit(byte >> 4)
        out[i * 2 + 1] = hexDigit(byte & 0x0F)
    }
    String.fromUtf8(out)
}

/**
 * 按每两位一个字节解码，接受大小写十六进制数字。
 *
 * @param text 不含前缀或空白的十六进制文本。
 * @return 按原顺序还原的新字节数组。
 * @throws EncodingError 长度为奇数或含非十六进制字符。
 */
public func hexDecode(text: String): Array<Byte> {
    if (text.size % 2 != 0) { throw EncodingError("odd hex length", text.size - 1) }
    let out = Array<Byte>(text.size / 2, repeat: 0)
    var index: Int64 = 0
    while (index < text.size) {
        let high = asciiHexValue(text[index]) ?? -1
        if (high < 0) { throw EncodingError("invalid hex digit", index) }
        let low = asciiHexValue(text[index + 1]) ?? -1
        if (low < 0) { throw EncodingError("invalid hex digit", index + 1) }
        out[index / 2] = UInt8((high << 4) | low)
        index += 2
    }
    out
}

/*
 * RFC 4648 alphabet index <-> byte, by arithmetic rather than a table: the
 * ranges are contiguous, so no global state is needed at all.
 */
func alphabetByte(value: Byte): Byte {
    let index = Int64(value)
    if (index < 26) { return UInt8(0x41 + index) }
    if (index < 52) { return UInt8(0x61 + index - 26) }
    if (index < 62) { return UInt8(0x30 + index - 52) }
    if (index == 62) { return 0x2B }
    0x2F
}

func alphabetValue(byte: Byte): Int64 {
    if (byte >= 0x41 && byte <= 0x5A) { return Int64(byte - 0x41) }
    if (byte >= 0x61 && byte <= 0x7A) { return Int64(byte - 0x61) + 26 }
    if (byte >= 0x30 && byte <= 0x39) { return Int64(byte - 0x30) + 52 }
    if (byte == 0x2B) { return 62 }
    if (byte == 0x2F) { return 63 }
    -1
}

// The last significant sextet has four unused bits for two pads and two for one.
func canonicalTail(sextet: Byte, padding: Int64): Bool {
    (sextet & (if (padding == 2) { 0x0Fu8 } else { 0x03u8 })) == 0
}

/**
 * 直接校验标准 RFC 4648 Base64，不构造解码数组或错误对象。
 *
 * @param text 待检查的完整文本。
 * @return 字母表、填充和尾部未使用位均规范时为 true，空串也有效。
 */
public func isCanonicalBase64(text: String): Bool {
    if (text.isEmpty()) { return true }
    if (text.size % 4 != 0) { return false }
    var end = text.size
    if (text[end - 1] == b'=') {
        end--
        if (text[end - 1] == b'=') { end-- }
    }
    for (i in 0..(end - 1)) {
        if (alphabetValue(text[i]) < 0) { return false }
    }
    let last = alphabetValue(text[end - 1])
    last >= 0 && (end == text.size || canonicalTail(UInt8(last), text.size - end))
}

/**
 * 使用 RFC 4648 标准字母表编码，每组三字节，不足时补等号。
 *
 * @param source 要编码的原始字节。
 * @return 长度为四的倍数的 Base64 文本。
 */
public func base64Encode(source: ByteView): String {
    let out = ArrayList<Byte>()
    var index: Int64 = 0
    while (index + 3 <= source.size) {
        let a = source[index]
        let b = source[index + 1]
        let c = source[index + 2]
        out.add(alphabetByte((a >> 2) & 0x3F))
        out.add(alphabetByte(((a & 0x03) << 4) | ((b >> 4) & 0x0F)))
        out.add(alphabetByte(((b & 0x0F) << 2) | ((c >> 6) & 0x03)))
        out.add(alphabetByte(c & 0x3F))
        index += 3
    }
    let remaining = source.size - index
    if (remaining == 1) {
        let a = source[index]
        out.add(alphabetByte((a >> 2) & 0x3F))
        out.add(alphabetByte((a & 0x03) << 4))
        out.add(0x3D)
        out.add(0x3D)
    } else if (remaining == 2) {
        let a = source[index]
        let b = source[index + 1]
        out.add(alphabetByte((a >> 2) & 0x3F))
        out.add(alphabetByte(((a & 0x03) << 4) | ((b >> 4) & 0x0F)))
        out.add(alphabetByte((b & 0x0F) << 2))
        out.add(0x3D)
    }
    String.fromUtf8(out.toArray())
}

/**
 * 严格解码标准 RFC 4648 Base64，要求长度为四的倍数、填充仅在末尾且未使用位为零，不忽略空白。
 *
 * @param text 按需补齐等号的规范文本。
 * @return 解码得到的新字节数组。
 * @throws EncodingError 长度、字符、填充位置或尾部未使用位不合法。
 */
public func base64Decode(text: String): Array<Byte> {
    if (text.size % 4 != 0) { throw EncodingError("base64 length not a multiple of four", text.size) }
    let out = ArrayList<Byte>()
    var index: Int64 = 0
    while (index < text.size) {
        let last = index + 4 >= text.size
        let a = readBase64(text, index)
        let b = readBase64(text, index + 1)
        let cIsPad = text[index + 2] == 0x3D
        let dIsPad = text[index + 3] == 0x3D
        if (cIsPad && !dIsPad) { throw EncodingError("padding must be trailing", index + 2) }
        if ((cIsPad || dIsPad) && !last) {
            throw EncodingError("padding before the end", if (cIsPad) { index + 2 } else { index + 3 })
        }
        if (cIsPad && !canonicalTail(b, 2)) { throw EncodingError("non-canonical trailing bits", index + 1) }
        let c = if (cIsPad) { 0u8 } else { readBase64(text, index + 2) }
        let d = if (dIsPad) { 0u8 } else { readBase64(text, index + 3) }
        if (dIsPad && !canonicalTail(c, 1)) { throw EncodingError("non-canonical trailing bits", index + 2) }
        out.add((a << 2) | ((b >> 4) & 0x03))
        if (!cIsPad) { out.add(((b & 0x0F) << 4) | ((c >> 2) & 0x0F)) }
        if (!dIsPad) { out.add(((c & 0x03) << 6) | d) }
        index += 4
    }
    out.toArray()
}

/* Decodes one non-padding character to its six-bit value. */
func readBase64(text: String, index: Int64): Byte {
    let byte = text[index]
    if (byte == 0x3D) { throw EncodingError("unexpected padding", index) }
    let value = alphabetValue(byte)
    if (value < 0) { throw EncodingError("invalid base64 character", index) }
    UInt8(value)
}

/* ---- URL / form encoding ---- */

func isUnreserved(byte: Byte): Bool {
    if (byte >= 0x30 && byte <= 0x39) { return true }
    if (byte >= 0x41 && byte <= 0x5A) { return true }
    if (byte >= 0x61 && byte <= 0x7A) { return true }
    byte == 0x2D || byte == 0x2E || byte == 0x5F || byte == 0x7E
}

/**
 * 保留 ASCII 字母、数字及 `-._~`，其余字节用大写十六进制转义。
 *
 * @param source 要编码的字节序列。
 * @return 以 `%XX` 形式转义的文本，空格写作 `%20`。
 */
public func percentEncode(source: ByteView): String {
    let out = ArrayList<Byte>()
    for (i in 0..source.size) {
        let byte = source[i]
        if (isUnreserved(byte)) {
            out.add(byte)
        } else {
            out.add(0x25)
            out.add(asciiUpper(hexDigit(byte >> 4)))
            out.add(asciiUpper(hexDigit(byte & 0x0F)))
        }
    }
    String.fromUtf8(out.toArray())
}

/**
 * 解码大小写均可的百分号转义，保留加号。
 *
 * @param text 包含 `%XX` 转义的文本。
 * @return 不检查 UTF-8 合法性的原始字节数组。
 * @throws EncodingError 转义不完整或含无效十六进制数字。
 */
public func percentDecode(text: String): Array<Byte> {
    let out = ArrayList<Byte>()
    var index: Int64 = 0
    while (index < text.size) {
        let byte = text[index]
        if (byte != 0x25) {
            out.add(byte)
            index++
            continue
        }
        if (index + 2 >= text.size) { throw EncodingError("truncated percent escape", index) }
        let high = asciiHexValue(text[index + 1]) ?? -1
        if (high < 0) { throw EncodingError("invalid percent escape", index + 1) }
        let low = asciiHexValue(text[index + 2]) ?? -1
        if (low < 0) { throw EncodingError("invalid percent escape", index + 2) }
        out.add(UInt8((high << 4) | low))
        index += 3
    }
    out.toArray()
}

/**
 * 编码单个表单分量，空格变为加号，字面加号变为 `%2B`。
 *
 * @param source 要编码的分量字节。
 * @return 除空格外遵循百分号编码规则的文本。
 */
public func formEncode(source: ByteView): String {
    let out = ArrayList<Byte>()
    for (i in 0..source.size) {
        let byte = source[i]
        if (byte == 0x20) {
            out.add(0x2B)
        } else if (isUnreserved(byte)) {
            out.add(byte)
        } else {
            out.add(0x25)
            out.add(asciiUpper(hexDigit(byte >> 4)))
            out.add(asciiUpper(hexDigit(byte & 0x0F)))
        }
    }
    String.fromUtf8(out.toArray())
}

/**
 * 先将字面加号还原为空格，再解码百分号转义。
 *
 * @param text 一个已编码的表单分量。
 * @return 不检查 UTF-8 合法性的原始字节数组。
 * @throws EncodingError 转义不完整或含无效十六进制数字。
 */
public func formDecode(text: String): Array<Byte> {
    let replaced = ArrayList<Byte>()
    for (i in 0..text.size) {
        replaced.add(if (text[i] == 0x2B) { 0x20u8 } else { text[i] })
    }
    percentDecode(String.fromUtf8(replaced.toArray()))
}

/**
 * 直接追加小写十六进制字节，追加前读完输入，允许输入引用目标缓冲区。
 *
 * @param source 待编码的字节视图，空视图不产生输出。
 * @param buffer 保留已有前缀的目标缓冲区。
 * @throws IllegalArgumentException 编码长度超过 Int64 可表示范围。
 */
public func hexEncodeTo(source: ByteView, buffer: ByteBuffer): Unit {
    if (source.size == 0) { return }
    if (source.size > Int64.Max / 2) { throw IllegalArgumentException("hex output too large") }
    /*
     * Read the complete source before appending: it may be a view into this
     * buffer, and append can compact the destination in place.
     */
    let encoded = Array<Byte>(source.size * 2, repeat: 0)
    for (i in 0..source.size) {
        let byte = source[i]
        encoded[i * 2] = hexDigit(byte >> 4)
        encoded[i * 2 + 1] = hexDigit(byte & 0x0F)
    }
    buffer.append(ByteView(encoded))
}
