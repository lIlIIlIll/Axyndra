package oros.encoding

import oros.text.{asciiHexValue, asciiUpper}
import oros.bytes.ByteView
import oros.io.{IOErrorKind, IOException, Reader, Writer}

/**
 * 将每个输入字节写成两位小写十六进制数字。同步处理至 EOF，不关闭两端，失败时已写前缀不回滚。
 *
 * @param from 借用的输入流，达到上限后最多再读一字节以区分 EOF。
 * @param to 借用的输出流，短写时继续写入。
 * @param maxInputBytes 输入字节上限，默认 Int64.Max。
 * @param maxOutputBytes 输出字节上限，默认 Int64.Max。
 * @return 目标实际接受的输出字节数。
 * @throws IllegalArgumentException 任一字节上限为负。
 * @throws IllegalStateException 读写端返回负数或超出请求长度的计数。
 * @throws IOException 底层读写失败、写入无进展或超限；本函数产生的 WriteZero 和 LimitExceeded 按累计输出报告进度。
 */
public func hexEncodeStream(from: Reader, to: Writer,
    maxInputBytes!: Int64 = Int64.Max, maxOutputBytes!: Int64 = Int64.Max): Int64 {
    transcode(StreamCodec.HexEncode, from, to, maxInputBytes, maxOutputBytes)
}

/**
 * 将大小写十六进制数字成对还原为字节。同步处理至 EOF，不关闭两端，失败时已写前缀不回滚。
 *
 * @param from 借用的输入流，达到上限后最多再读一字节以区分 EOF。
 * @param to 借用的输出流，短写时继续写入。
 * @param maxInputBytes 输入字节上限，默认 Int64.Max。
 * @param maxOutputBytes 输出字节上限，默认 Int64.Max。
 * @return 目标实际接受的输出字节数。
 * @throws IllegalArgumentException 任一字节上限为负。
 * @throws IllegalStateException 读写端返回负数或超出请求长度的计数。
 * @throws IOException 底层读写失败、写入无进展或超限；本函数产生的 WriteZero 和 LimitExceeded 按累计输出报告进度。
 * @throws EncodingError 位数为奇数或数字非法，位置按输入字节计。
 */
public func hexDecodeStream(from: Reader, to: Writer,
    maxInputBytes!: Int64 = Int64.Max, maxOutputBytes!: Int64 = Int64.Max): Int64 {
    transcode(StreamCodec.HexDecode, from, to, maxInputBytes, maxOutputBytes)
}

/**
 * 按 RFC 4648 标准字母表编码并补齐末尾等号。同步处理至 EOF，不关闭两端，失败时已写前缀不回滚。
 *
 * @param from 借用的输入流，达到上限后最多再读一字节以区分 EOF。
 * @param to 借用的输出流，短写时继续写入。
 * @param maxInputBytes 输入字节上限，默认 Int64.Max。
 * @param maxOutputBytes 输出字节上限，默认 Int64.Max。
 * @return 目标实际接受的输出字节数。
 * @throws IllegalArgumentException 任一字节上限为负。
 * @throws IllegalStateException 读写端返回负数或超出请求长度的计数。
 * @throws IOException 底层读写失败、写入无进展或超限；本函数产生的 WriteZero 和 LimitExceeded 按累计输出报告进度。
 */
public func base64EncodeStream(from: Reader, to: Writer,
    maxInputBytes!: Int64 = Int64.Max, maxOutputBytes!: Int64 = Int64.Max): Int64 {
    transcode(StreamCodec.Base64Encode, from, to, maxInputBytes, maxOutputBytes)
}

/**
 * 严格解码 RFC 4648 标准 Base64。同步处理至 EOF，不关闭两端，失败时已写前缀不回滚。
 *
 * @param from 借用的输入流，达到上限后最多再读一字节以区分 EOF。
 * @param to 借用的输出流，短写时继续写入。
 * @param maxInputBytes 输入字节上限，默认 Int64.Max。
 * @param maxOutputBytes 输出字节上限，默认 Int64.Max。
 * @return 目标实际接受的输出字节数。
 * @throws IllegalArgumentException 任一字节上限为负。
 * @throws IllegalStateException 读写端返回负数或超出请求长度的计数。
 * @throws IOException 底层读写失败、写入无进展或超限；本函数产生的 WriteZero 和 LimitExceeded 按累计输出报告进度。
 * @throws EncodingError 长度、字符、填充或尾部未使用位不合法，位置按输入字节计。
 */
public func base64DecodeStream(from: Reader, to: Writer,
    maxInputBytes!: Int64 = Int64.Max, maxOutputBytes!: Int64 = Int64.Max): Int64 {
    transcode(StreamCodec.Base64Decode, from, to, maxInputBytes, maxOutputBytes)
}

/**
 * 将非保留字符集之外的字节转为大写十六进制百分号转义。同步处理至 EOF，不关闭两端，失败时已写前缀不回滚。
 *
 * @param from 借用的输入流，达到上限后最多再读一字节以区分 EOF。
 * @param to 借用的输出流，短写时继续写入。
 * @param maxInputBytes 输入字节上限，默认 Int64.Max。
 * @param maxOutputBytes 输出字节上限，默认 Int64.Max。
 * @return 目标实际接受的输出字节数。
 * @throws IllegalArgumentException 任一字节上限为负。
 * @throws IllegalStateException 读写端返回负数或超出请求长度的计数。
 * @throws IOException 底层读写失败、写入无进展或超限；本函数产生的 WriteZero 和 LimitExceeded 按累计输出报告进度。
 */
public func percentEncodeStream(from: Reader, to: Writer,
    maxInputBytes!: Int64 = Int64.Max, maxOutputBytes!: Int64 = Int64.Max): Int64 {
    transcode(StreamCodec.PercentEncode, from, to, maxInputBytes, maxOutputBytes)
}

/**
 * 还原百分号转义，保留加号，不检查 UTF-8。同步处理至 EOF，不关闭两端，失败时已写前缀不回滚。
 *
 * @param from 借用的输入流，达到上限后最多再读一字节以区分 EOF。
 * @param to 借用的输出流，短写时继续写入。
 * @param maxInputBytes 输入字节上限，默认 Int64.Max。
 * @param maxOutputBytes 输出字节上限，默认 Int64.Max。
 * @return 目标实际接受的输出字节数。
 * @throws IllegalArgumentException 任一字节上限为负。
 * @throws IllegalStateException 读写端返回负数或超出请求长度的计数。
 * @throws IOException 底层读写失败、写入无进展或超限；本函数产生的 WriteZero 和 LimitExceeded 按累计输出报告进度。
 * @throws EncodingError 百分号转义不完整或数字无效，位置按输入字节计。
 */
public func percentDecodeStream(from: Reader, to: Writer,
    maxInputBytes!: Int64 = Int64.Max, maxOutputBytes!: Int64 = Int64.Max): Int64 {
    transcode(StreamCodec.PercentDecode, from, to, maxInputBytes, maxOutputBytes)
}

/**
 * 编码一个表单分量，空格写成加号，字面加号转义。同步处理至 EOF，不关闭两端，失败时已写前缀不回滚。
 *
 * @param from 借用的输入流，达到上限后最多再读一字节以区分 EOF。
 * @param to 借用的输出流，短写时继续写入。
 * @param maxInputBytes 输入字节上限，默认 Int64.Max。
 * @param maxOutputBytes 输出字节上限，默认 Int64.Max。
 * @return 目标实际接受的输出字节数。
 * @throws IllegalArgumentException 任一字节上限为负。
 * @throws IllegalStateException 读写端返回负数或超出请求长度的计数。
 * @throws IOException 底层读写失败、写入无进展或超限；本函数产生的 WriteZero 和 LimitExceeded 按累计输出报告进度。
 */
public func formEncodeStream(from: Reader, to: Writer,
    maxInputBytes!: Int64 = Int64.Max, maxOutputBytes!: Int64 = Int64.Max): Int64 {
    transcode(StreamCodec.FormEncode, from, to, maxInputBytes, maxOutputBytes)
}

/**
 * 解码一个表单分量，加号还原为空格，不检查 UTF-8。同步处理至 EOF，不关闭两端，失败时已写前缀不回滚。
 *
 * @param from 借用的输入流，达到上限后最多再读一字节以区分 EOF。
 * @param to 借用的输出流，短写时继续写入。
 * @param maxInputBytes 输入字节上限，默认 Int64.Max。
 * @param maxOutputBytes 输出字节上限，默认 Int64.Max。
 * @return 目标实际接受的输出字节数。
 * @throws IllegalArgumentException 任一字节上限为负。
 * @throws IllegalStateException 读写端返回负数或超出请求长度的计数。
 * @throws IOException 底层读写失败、写入无进展或超限；本函数产生的 WriteZero 和 LimitExceeded 按累计输出报告进度。
 * @throws EncodingError 百分号转义不完整或数字无效，位置按输入字节计。
 */
public func formDecodeStream(from: Reader, to: Writer,
    maxInputBytes!: Int64 = Int64.Max, maxOutputBytes!: Int64 = Int64.Max): Int64 {
    transcode(StreamCodec.FormDecode, from, to, maxInputBytes, maxOutputBytes)
}

private enum StreamCodec {
    | HexEncode | HexDecode | Base64Encode | Base64Decode
    | PercentEncode | PercentDecode | FormEncode | FormDecode
}

private func transcode(codec: StreamCodec, from: Reader, to: Writer,
    maxInputBytes: Int64, maxOutputBytes: Int64): Int64 {
    if (maxInputBytes < 0 || maxOutputBytes < 0) { throw IllegalArgumentException("Negative encoding byte limit") }
    StreamTranscoder(codec, to, maxOutputBytes).run(from, maxInputBytes)
}

private class StreamTranscoder {
    private let codec: StreamCodec
    private let to: Writer
    private let maxOutputBytes: Int64
    private let output = Array<Byte>(4096, repeat: 0)
    private var queued: Int64 = 0
    private var written: Int64 = 0

    private let carry = Array<Byte>(4, repeat: 0)
    private var pending: Int64 = 0
    private var paddingOffset: Int64 = -1

    init(codec: StreamCodec, to: Writer, maxOutputBytes: Int64) {
        this.codec = codec
        this.to = to
        this.maxOutputBytes = maxOutputBytes
    }

    func run(from: Reader, maxInputBytes: Int64): Int64 {
        let input = Array<Byte>(4096, repeat: 0)
        var position: Int64 = 0
        while (true) {
            let remaining = maxInputBytes - position
            let request = if (remaining >= input.size) { input }
                else { input.slice(0, if (remaining == 0) { 1 } else { remaining }) }
            let count = from.read(request)
            checkCount(count, request.size, "Reader")
            if (count == 0) {
                finish(position)
                drain()
                return written
            }
            // At the exact limit the one-byte read only distinguishes EOF from excess input.
            if (remaining == 0) { limit("Encoding input limit exceeded") }
            for (i in 0..count) {
                consume(input[i], position + i)
            }
            position += count
            drain()
        }
        written
    }

    private func consume(byte: Byte, position: Int64): Unit {
        match (codec) {
            case StreamCodec.HexEncode =>
                let at = reserve(2)
                output[at] = hexDigit(byte >> 4)
                output[at + 1] = hexDigit(byte & 0x0F)
            case StreamCodec.HexDecode =>
                if (pending == 0) {
                    carry[0] = byte
                    pending = 1
                } else {
                    let value = hexPair(carry[0], byte, position - 1, "invalid hex digit")
                    output[reserve(1)] = value
                    pending = 0
                }
            case StreamCodec.Base64Encode =>
                carry[pending] = byte
                pending++
                if (pending == 3) { encodeBase64Group(); pending = 0 }
            case StreamCodec.Base64Decode =>
                if (paddingOffset >= 0) { invalid("padding before the end", paddingOffset) }
                carry[pending] = byte
                pending++
                if (pending == 4) { decodeBase64Group(position - 3) }
            case StreamCodec.PercentEncode => encodePercent(byte, false)
            case StreamCodec.FormEncode => encodePercent(byte, true)
            case StreamCodec.PercentDecode => decodePercent(byte, position, false)
            case StreamCodec.FormDecode => decodePercent(byte, position, true)
        }
    }

    private func finish(position: Int64): Unit {
        match (codec) {
            case StreamCodec.HexDecode =>
                if (pending != 0) { invalid("odd hex length", position - 1) }
            case StreamCodec.Base64Encode =>
                if (pending != 0) { encodeBase64Group() }
            case StreamCodec.Base64Decode =>
                if (paddingOffset >= 0) { emitBase64(pending) }
                else if (pending != 0) { invalid("base64 length not a multiple of four", position) }
            case StreamCodec.PercentDecode | StreamCodec.FormDecode =>
                if (pending != 0) { invalid("truncated percent escape", position - pending) }
            case _ => ()
        }
    }

    private func hexPair(highByte: Byte, lowByte: Byte, offset: Int64, message: String): Byte {
        let high = asciiHexValue(highByte) ?? -1
        if (high < 0) { invalid(message, offset) }
        let low = asciiHexValue(lowByte) ?? -1
        if (low < 0) { invalid(message, offset + 1) }
        UInt8((high << 4) | low)
    }

    private func encodeBase64Group(): Unit {
        let a = carry[0]
        let b = if (pending >= 2) { carry[1] } else { 0u8 }
        let c = if (pending == 3) { carry[2] } else { 0u8 }
        let at = reserve(4)
        output[at] = alphabetByte(a >> 2)
        output[at + 1] = alphabetByte(((a & 0x03) << 4) | (b >> 4))
        output[at + 2] = if (pending >= 2) { alphabetByte(((b & 0x0F) << 2) | (c >> 6)) } else { 0x3Du8 }
        output[at + 3] = if (pending == 3) { alphabetByte(c & 0x3F) } else { 0x3Du8 }
    }

    private func base64Digit(byte: Byte, position: Int64): Byte {
        if (byte == 0x3D) { invalid("unexpected padding", position) }
        let value = alphabetValue(byte)
        if (value < 0) { invalid("invalid base64 character", position) }
        UInt8(value)
    }

    private func decodeBase64Group(start: Int64): Unit {
        let a = base64Digit(carry[0], start)
        let b = base64Digit(carry[1], start + 1)
        let padC = carry[2] == 0x3D
        let padD = carry[3] == 0x3D
        if (padC && !padD) { invalid("padding must be trailing", start + 2) }
        if (padC && !canonicalTail(b, 2)) { invalid("non-canonical trailing bits", start + 1) }
        let c = if (padC) { 0u8 } else { base64Digit(carry[2], start + 2) }
        let d = if (padD) { 0u8 } else { base64Digit(carry[3], start + 3) }
        if (padD && !canonicalTail(c, 1)) { invalid("non-canonical trailing bits", start + 2) }

        carry[0] = (a << 2) | (b >> 4)
        carry[1] = ((b & 0x0F) << 4) | (c >> 2)
        carry[2] = ((c & 0x03) << 6) | d
        if (padD) {
            // A padded group is not output until EOF confirms it was terminal.
            paddingOffset = start + (if (padC) { 2 } else { 3 })
            pending = if (padC) { 1 } else { 2 }
        } else {
            emitBase64(3)
            pending = 0
        }
    }

    private func emitBase64(count: Int64): Unit {
        let at = reserve(count)
        for (i in 0..count) { output[at + i] = carry[i] }
    }

    private func encodePercent(byte: Byte, form: Bool): Unit {
        if (form && byte == 0x20) { output[reserve(1)] = 0x2B }
        else if (isUnreserved(byte)) { output[reserve(1)] = byte }
        else {
            let at = reserve(3)
            output[at] = 0x25
            output[at + 1] = asciiUpper(hexDigit(byte >> 4))
            output[at + 2] = asciiUpper(hexDigit(byte & 0x0F))
        }
    }

    private func decodePercent(byte: Byte, position: Int64, form: Bool): Unit {
        if (pending == 0) {
            if (byte == 0x25) { pending = 1 }
            else { output[reserve(1)] = if (form && byte == 0x2B) { 0x20u8 } else { byte } }
        } else if (pending == 1) {
            carry[0] = byte
            pending = 2
        } else {
            let value = hexPair(carry[0], byte, position - 1, "invalid percent escape")
            output[reserve(1)] = value
            pending = 0
        }
    }

    private func reserve(count: Int64): Int64 {
        if (count > maxOutputBytes - written - queued) { limit("Encoding output limit exceeded") }
        if (count > output.size - queued) { drain() }
        let at = queued
        queued += count
        at
    }

    private func drain(): Unit {
        var sent: Int64 = 0
        let view = ByteView(output)
        while (sent < queued) {
            let remaining = queued - sent
            let count = to.write(view.slice(sent, remaining))
            checkCount(count, remaining, "Writer")
            if (count == 0) {
                throw IOException(IOErrorKind.WriteZero, "Encoding target accepted no bytes", transferred: written)
            }
            sent += count
            written += count
        }
        queued = 0
    }

    private func limit(message: String): Nothing {
        drain()
        throw IOException(IOErrorKind.LimitExceeded, message, transferred: written)
    }

    private func invalid(message: String, position: Int64): Nothing {
        drain()
        throw EncodingError(message, position)
    }
}

private func checkCount(count: Int64, requested: Int64, role: String): Unit {
    if (count < 0 || count > requested) { throw IllegalStateException("${role} returned an invalid byte count") }
}
