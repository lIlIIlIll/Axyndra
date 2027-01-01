package oros.text

import oros.bytes.{ByteBuffer, ByteView}
import oros.text.utf8.utf8LeadShape

/*
 * Pure operations on std String. Nothing here owns a stream, a buffer or a
 * close state; parsers and stream wrappers live in their own packages.
 *
 * All slicing is by Rune (code point), never by byte, so a caller cannot cut a
 * UTF-8 sequence in half. A String is always valid UTF-8 in this SDK.
 */

/**
 * 按 Unicode 码点计数，不按 UTF-8 字节或字形计数。
 *
 * @param text 待计数的字符串。
 * @return 字符串中的码点数。
 */
public func runeCount(text: String): Int64 {
    var count: Int64 = 0
    for (_ in text.runes()) { count++ }
    count
}

/**
 * 检查整个文本能否仅用 ASCII 表示。
 *
 * @param text 待检查的字符串。
 * @return 所有字节都小于 128 时为 true，空串也满足。
 */
public func isAscii(text: String): Bool {
    for (i in 0..text.size) {
        if (text[i] >= 0x80) { return false }
    }
    true
}

/* Byte width of the UTF-8 sequence starting at `offset`; 0 when invalid. */
private func runeWidth(text: String, offset: Int64): Int64 {
    if (offset < 0 || offset >= text.size) { return 0 }
    utf8LeadShape(text[offset]).width
}

/**
 * 按码点截取子串，不切断 UTF-8 序列。
 *
 * @param text 待截取的原文。
 * @param start 从零开始的码点索引，允许指向末尾。
 * @param count 码点数量，默认 -1，任何负值均表示取到末尾。
 * @return 指定的子串，数量为零时为空串。
 * @throws IndexOutOfBoundsException 起点为负、超过末尾或码点数量超出剩余范围。
 */
public func sliceRunes(text: String, start: Int64, count!: Int64 = -1): String {
    if (start < 0) { throw IndexOutOfBoundsException("Negative rune start") }
    var offset: Int64 = 0
    var index: Int64 = 0
    while (index < start) {
        if (offset >= text.size) { throw IndexOutOfBoundsException("Rune start past the end") }
        offset += runeWidth(text, offset)
        index++
    }
    if (count < 0) { return text[offset..] }
    if (count == 0) { return "" }
    /*
     * Count down instead of computing `start + count`: that sum can overflow for
     * an extreme count, which must surface as a range error, not an arithmetic
     * exception.
     */
    var remaining = count
    var stop = offset
    while (remaining > 0) {
        if (stop >= text.size) { throw IndexOutOfBoundsException("Rune range past the end") }
        stop += runeWidth(text, stop)
        remaining--
    }
    text[offset..stop]
}

/**
 * 将码点索引换算为 UTF-8 字节偏移。
 *
 * @param text 用于定位的原文。
 * @param index 从零开始的码点索引，允许指向末尾。
 * @return 对应码点的起始字节偏移，末尾位置返回原文字节数。
 * @throws IndexOutOfBoundsException 索引为负或超过码点总数。
 */
public func byteOffsetOfRune(text: String, index: Int64): Int64 {
    if (index < 0) { throw IndexOutOfBoundsException("Negative rune index") }
    var offset: Int64 = 0
    var current: Int64 = 0
    while (current < index) {
        if (offset >= text.size) { throw IndexOutOfBoundsException("Rune index past the end") }
        offset += runeWidth(text, offset)
        current++
    }
    offset
}

/**
 * 转义反斜杠、制表符、回车和换行，其他字节保持不变。
 *
 * @param text 待转义的原文。
 * @return 可由 unescapeAscii 还原的文本。
 */
public func escapeAscii(text: String): String {
    let out = ByteBuffer()
    for (i in 0..text.size) {
        let byte = text[i]
        if (byte == 0x5c) {
            out.append(0x5c)
            out.append(0x5c)
        } else if (byte == 0x09) {
            out.append(0x5c)
            out.append(0x74)
        } else if (byte == 0x0d) {
            out.append(0x5c)
            out.append(0x72)
        } else if (byte == 0x0a) {
            out.append(0x5c)
            out.append(0x6e)
        } else {
            out.append(byte)
        }
    }
    String.fromUtf8(out.toArray())
}

/**
 * 还原 escapeAscii 生成的反斜杠、制表符、回车和换行转义。
 *
 * @param text 包含转义序列的文本。
 * @return 还原后的字符串。
 * @throws IllegalArgumentException 反斜杠后缺少字符或出现未知转义。
 */
public func unescapeAscii(text: String): String {
    let out = ByteBuffer()
    var i: Int64 = 0
    while (i < text.size) {
        let byte = text[i]
        if (byte != 0x5c) {
            out.append(byte)
            i++
            continue
        }
        i++
        if (i >= text.size) { throw IllegalArgumentException("Dangling escape at end of input") }
        match (text[i]) {
            case 0x5c => out.append(0x5c)
            case 0x74 => out.append(0x09)
            case 0x72 => out.append(0x0d)
            case 0x6e => out.append(0x0a)
            case _ => throw IllegalArgumentException("Unknown escape sequence")
        }
        i++
    }
    String.fromUtf8(out.toArray())
}

/* ASCII whitespace that `String.trimAscii()` removes at the boundaries. */
private func isAsciiSpace(byte: Byte): Bool {
    byte == 0x20 || byte == 0x09 || byte == 0x0a || byte == 0x0d || byte == 0x0b || byte == 0x0c
}

/**
 * 检查两端是否都没有 ASCII 空白，包括空格、制表符、换行、回车、垂直制表符和换页符。
 *
 * @param text 待检查的文本。
 * @return 无需裁剪时为 true，空串也满足。
 */
public func isTrimmed(text: String): Bool {
    if (text.isEmpty()) { return true }
    !isAsciiSpace(text[0]) && !isAsciiSpace(text[text.size - 1])
}
