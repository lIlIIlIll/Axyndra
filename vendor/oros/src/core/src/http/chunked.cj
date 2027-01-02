/* Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea,
 * src/internal/http1/chunked.cj, under Apache-2.0. Modified for Oros: pure package, bounded byte views and exact encoder allocation.
 */
package oros.http

import oros.text.asciiHexValue
import oros.text.fmt.unsigned
import std.collection.ArrayList
import oros.bytes.{ByteBuffer, ByteView}

/**
 * 区分 HTTP/1 分块格式、容量和状态错误。
 */
public enum Http1ChunkErrorCode {
    /**
     * 块长度不是可表示的十六进制数。
     */
    | InvalidChunkSize
    /**
     * 块大小行超过字节上限。
     */
    | ChunkLineTooLong
    /**
     * 分块扩展不符合语法。
     */
    | InvalidChunkExtension
    /**
     * 块数据后缺少正确的 CRLF。
     */
    | InvalidChunkTerminator
    /**
     * 有效载荷超限或编码大小无法表示。
     */
    | BodyTooLarge
    /**
     * 尾部字段格式非法或包含禁用字段。
     */
    | InvalidTrailer
    /**
     * 尾部字节数或条数超限。
     */
    | TrailerTooLarge
    /**
     * 终块和尾部尚未收齐就遇到 EOF。
     */
    | UnexpectedEof
    /**
     * 终块之后再次输入数据。
     */
    | DecoderAlreadyCompleted
    /**
     * 已失败的解码器再次收到数据。
     */
    | DecoderFailed
}

/**
 * 报告分块编解码错误。
 */
public class Http1ChunkException <: Exception {
    /**
     * 记录分块处理失败的类别。
     * @return 分块处理失败的类别。
     */
    public let code: Http1ChunkErrorCode

    /**
     * 保存分块错误及诊断。
     * @param code 错误类别。
     * @param message 失败说明。
     */
    public init(code: Http1ChunkErrorCode, message: String) {
        super(message)
        this.code = code
    }

    /**
     * 提供异常显示名称。
     * @return 分块异常的类名。
     */
    protected override func getClassName(): String { "Http1ChunkException" }
}

/**
 * 单次输入产生的正文、尾部和下一条消息的前缀。
 */
public struct Http1ChunkDecodeBatch {
    /**
     * 记录本批去除块边界后的正文，可能为空。
     * @return 本批去除块边界后的正文，可能为空。
     */
    public let data: ByteView
    /**
     * 记录尾部终止行之后的独立字节，未完成时为空。
     * @return 尾部终止行之后的独立字节，未完成时为空。
     */
    public let remaining: ByteView
    /**
     * 记录解码完成后的尾部字段，此前为 None。
     * @return 解码完成后的尾部字段，此前为 None。
     */
    public let trailer: Option<HttpTrailer>
    /**
     * 记录是否已收到终块和完整尾部。
     * @return 是否已收到终块和完整尾部。
     */
    public let complete: Bool

    init(data: ByteView, remaining: ByteView, trailer: Option<HttpTrailer>, complete: Bool) {
        this.data = data
        this.remaining = remaining
        this.trailer = trailer
        this.complete = complete
    }
}

private enum ChunkDecoderState {
    | SizeLine
    | Data
    | DataTerminator
    | Trailers
    | Complete
    | Failed
}

/**
 * 有界增量解码一份分块正文，成功或失败后不能再输入。
 */
public class Http1ChunkedDecoder {
    private let limits: HttpLimits
    private let enforceCumulativeBodyLimit: Bool
    private var state = ChunkDecoderState.SizeLine
    private var line = ArrayList<Byte>()
    private var lineSawCr = false
    private var chunkRemaining: Int64 = 0
    private var terminatorProgress: Int64 = 0
    private var decodedBytes: Int64 = 0
    private var trailerBytes: Int64 = 0
    private let trailerFields = ArrayList<HttpHeader>()
    private var completedTrailer: ?HttpTrailer = None<HttpTrailer>

    /**
     * 创建空解码器。
     * @param limits 块行、累计正文和尾部限制，默认使用 HttpLimits 的默认值。
     */
    public init(limits!: HttpLimits = HttpLimits()) {
        this.limits = limits
        enforceCumulativeBodyLimit = true
    }

    /** Response streams retain per-chunk bounds without imposing a lifetime byte ceiling. */
    internal init(limits: HttpLimits, streamingResponse!: Bool) {
        this.limits = limits
        enforceCumulativeBodyLimit = !streamingResponse
    }

    /**
     * 追加任意切分的字节，在尾部结束处停止。
     * @param input 本批编码字节。
     * @return 本批正文及完成状态，完成时另含剩余字节与尾部。
     * @throws Http1ChunkException 分块非法、超限，或解码器已完成或失败。
     */
    public func feed(input: ByteView): Http1ChunkDecodeBatch {
        match (state) {
            case ChunkDecoderState.Complete =>
                throw Http1ChunkException(
                    Http1ChunkErrorCode.DecoderAlreadyCompleted,
                    "chunked decoder cannot be reused after completion"
                )
            case ChunkDecoderState.Failed =>
                throw Http1ChunkException(Http1ChunkErrorCode.DecoderFailed, "chunked decoder already rejected framing")
            case _ => ()
        }
        var returned = false
        try {
            let batch = consume(input)
            returned = true
            batch
        } finally {
            if (!returned) { state = ChunkDecoderState.Failed }
        }
    }

    private func consume(input: ByteView): Http1ChunkDecodeBatch {
        var output: Option<ByteBuffer> = None
        var index = 0
        while (index < input.size) {
            match (state) {
                case ChunkDecoderState.SizeLine =>
                    let complete = consumeLineByte(input[index], limits.maxChunkLineBytes)
                    index += 1
                    if (complete) { processSizeLine() }
                case ChunkDecoderState.Data =>
                    let count = min(chunkRemaining, input.size - index)
                    if (output.isNone()) { output = Some(ByteBuffer(initialCapacity: count)) }
                    output.getOrThrow().append(input.slice(index, count))
                    index += count
                    chunkRemaining -= count
                    if (chunkRemaining == 0) {
                        state = ChunkDecoderState.DataTerminator
                        terminatorProgress = 0
                    }
                case ChunkDecoderState.DataTerminator =>
                    let expected = if (terminatorProgress == 0) { 13u8 } else { 10u8 }
                    if (input[index] != expected) {
                        throw Http1ChunkException(Http1ChunkErrorCode.InvalidChunkTerminator, "chunk data must end with CRLF")
                    }
                    terminatorProgress += 1
                    index += 1
                    if (terminatorProgress == 2) {
                        state = ChunkDecoderState.SizeLine
                        terminatorProgress = 0
                    }
                case ChunkDecoderState.Trailers =>
                    let complete = consumeLineByte(input[index], min(limits.maxHeaderLineBytes, limits.maxTrailerBytes))
                    index += 1
                    if (complete) { processTrailerLine() }
                case ChunkDecoderState.Complete => break
                case ChunkDecoderState.Failed => throw IllegalStateException("Failed decoder entered its consume loop")
            }
        }
        let complete = isChunkComplete()
        let remaining = if (complete && index < input.size) {
            ByteView(input.slice(index, input.size - index).toArray())
        } else { ByteView.empty }
        let data = if (let Some(buffer) <- output) { buffer.view() } else { ByteView.empty }
        Http1ChunkDecodeBatch(data, remaining, completedTrailer, complete)
    }

    /**
     * 传输报告 EOF 时检查是否收到终块和完整尾部。
     * @throws Http1ChunkException 消息未完成或缓冲中的格式错误，解码器进入失败状态。
     */
    public func finish(): Unit {
        if (!isChunkComplete()) {
            try {
                let _ = validateBufferedAtCutoff()
                throw Http1ChunkException(Http1ChunkErrorCode.UnexpectedEof, "EOF arrived before the final chunk and trailers")
            } finally { state = ChunkDecoderState.Failed }
        }
    }

    internal func validateBufferedAtCutoff(): Bool {
        match (state) {
            case ChunkDecoderState.SizeLine =>
                if (lineSawCr) { processSizeLine() }
                else { validateSizePrefix() }
            case ChunkDecoderState.Trailers =>
                if (lineSawCr) { processTrailerLine() }
                for (field in trailerFields) {
                    if (HttpTrailer.forbids(field.name)) { invalidTrailer("trailer contains a forbidden field") }
                }
                /* No CR: the parser has not verified this field at all. */
                if (!line.isEmpty()) { return false }
            case _ => ()
        }
        true
    }

    private func consumeLineByte(value: Byte, maximum: Int64): Bool {
        if (lineSawCr) {
            if (value != 10u8) {
                throw Http1ChunkException(Http1ChunkErrorCode.InvalidChunkTerminator, "chunk lines require exact CRLF")
            }
            lineSawCr = false
            return true
        }
        if (value == 13u8) {
            lineSawCr = true
            return false
        }
        if (value == 10u8) {
            throw Http1ChunkException(Http1ChunkErrorCode.InvalidChunkTerminator, "bare LF is forbidden in chunked coding")
        }
        line.add(value)
        if (line.size > maximum) {
            throw Http1ChunkException(Http1ChunkErrorCode.ChunkLineTooLong, "chunk or trailer line exceeds configured limit")
        }
        false
    }

    /* Digits already received can be rejected without assuming the rest of
     * a partial extension. Once CR arrives, the complete line is validated. */
    private func validateSizePrefix(): Unit {
        if (line.isEmpty()) { return }
        let bytes = line.toArray()
        let separator = chunkFind(bytes, b';', 0)
        let end = if (separator < 0) { bytes.size } else { separator }
        let start = chunkTrimStart(bytes, 0, end)
        if (start < end || separator >= 0) {
            validateChunkSizeLimit(parseChunkSize(bytes, start, chunkTrimEnd(bytes, start, end)))
        }
        if (separator >= 0) { validateChunkExtensions(bytes, separator, bytes.size, prefix: true) }
    }

    private func processSizeLine(): Unit {
        let bytes = takeLine()
        let semicolon = chunkFind(bytes, b';', 0)
        let sizeEnd = if (semicolon < 0) { bytes.size } else { semicolon }
        let left = chunkTrimStart(bytes, 0, sizeEnd)
        let right = chunkTrimEnd(bytes, left, sizeEnd)
        let size = parseChunkSize(bytes, left, right)
        if (semicolon >= 0) { validateChunkExtensions(bytes, semicolon, bytes.size) }
        validateChunkSizeLimit(size)
        if (enforceCumulativeBodyLimit) { decodedBytes += size }
        if (size == 0) {
            state = ChunkDecoderState.Trailers
        } else {
            chunkRemaining = size
            state = ChunkDecoderState.Data
        }
    }

    private func validateChunkSizeLimit(size: Int64): Unit {
        if (size > limits.maxBodyBytes ||
            (enforceCumulativeBodyLimit && size > limits.maxBodyBytes - decodedBytes)) {
            throw Http1ChunkException(Http1ChunkErrorCode.BodyTooLarge, "decoded chunked body exceeds configured limit")
        }
    }

    private func processTrailerLine(): Unit {
        let bytes = takeLine()
        if (!bytes.isEmpty() && bytes.size > limits.maxHeaderLineBytes - 2) { trailerTooLarge() }
        if (bytes.size > limits.maxTrailerBytes - trailerBytes - 2) { trailerTooLarge() }
        trailerBytes += bytes.size + 2
        if (bytes.isEmpty()) {
            let lineLimit = min(limits.maxHeaderLineBytes, limits.maxTrailerBytes)
            let trailerLimits = HttpLimits(
                maxHeaderLineBytes: lineLimit,
                maxHeaderBytes: limits.maxTrailerBytes,
                maxHeaderCount: limits.maxTrailerCount,
                maxChunkLineBytes: limits.maxChunkLineBytes,
                maxTrailerBytes: limits.maxTrailerBytes,
                maxTrailerCount: limits.maxTrailerCount,
                maxBodyBytes: limits.maxBodyBytes
            )
            let fields = try {
                HttpHeaders(entries: trailerFields.toArray(), limits: trailerLimits)
            } catch (_: IllegalArgumentException) {
                invalidTrailer("trailer fields exceed configured bounds")
            }
            completedTrailer = try {
                Some(HttpTrailer(headers: fields))
            } catch (_: IllegalArgumentException) {
                invalidTrailer("trailer contains a forbidden field")
            }
            state = ChunkDecoderState.Complete
            return
        }
        if (bytes[0] == b' ' || bytes[0] == 9u8) { invalidTrailer("obs-fold is forbidden in trailers") }
        let colon = chunkFind(bytes, b':', 0)
        if (colon <= 0) { invalidTrailer("trailer line has no valid field name") }
        let start = chunkTrimStart(bytes, colon + 1, bytes.size)
        let end = chunkTrimEnd(bytes, start, bytes.size)
        let field = try {
            HttpHeader(chunkString(bytes, 0, colon), chunkString(bytes, start, end))
        } catch (_: IllegalArgumentException) {
            invalidTrailer("trailer field is invalid")
        }
        trailerFields.add(field)
        if (trailerFields.size > limits.maxTrailerCount) { trailerTooLarge() }
    }

    private func takeLine(): Array<Byte> {
        let result = line.toArray()
        line = ArrayList<Byte>()
        result
    }

    private func isChunkComplete(): Bool {
        match (state) { case ChunkDecoderState.Complete => true; case _ => false }
    }
}

/**
 * 编码一个非终止数据块并补齐 CRLF。
 * @param data 非空正文视图。
 * @param extension 不含起始分号的扩展，默认省略。
 * @param limits 正文与块大小行限制，默认使用 HttpLimits 的默认值。
 * @return 含十六进制长度、扩展和载荷的新数组。
 * @throws IllegalArgumentException 数据为空。
 * @throws Http1ChunkException 扩展非法、长度超限或编码总大小不可表示。
 */
public func encodeHttp1Chunk(
    data: ByteView,
    extension!: Option<String> = None,
    limits!: HttpLimits = HttpLimits()
): Array<Byte> {
    if (data.size == 0) { throw IllegalArgumentException("A non-final HTTP/1 chunk cannot be empty") }
    if (data.size > limits.maxBodyBytes) {
        throw Http1ChunkException(Http1ChunkErrorCode.BodyTooLarge, "encoded chunk exceeds configured body limit")
    }
    let size = ByteView(unsigned(UInt64(data.size), radix: 16))
    let suffix = if (let Some(value) <- extension) {
        let text = ";" + value
        let bytes = unsafe { text.rawData() }
        validateChunkExtensions(bytes, 0, bytes.size)
        ByteView(bytes)
    } else { ByteView.empty }
    if (size.size > limits.maxChunkLineBytes || suffix.size > limits.maxChunkLineBytes - size.size) {
        throw Http1ChunkException(Http1ChunkErrorCode.ChunkLineTooLong, "encoded chunk line exceeds configured limit")
    }
    let lineBytes = size.size + suffix.size
    if (data.size > Int64.Max - lineBytes - 4) {
        throw Http1ChunkException(Http1ChunkErrorCode.BodyTooLarge, "encoded chunk cannot be represented")
    }
    let output = Array<Byte>(lineBytes + data.size + 4, repeat: 0)
    size.copyTo(output)
    suffix.copyTo(output, destinationOffset: size.size)
    output[lineBytes] = 13
    output[lineBytes + 1] = 10
    data.copyTo(output, destinationOffset: lineBytes + 2)
    output[output.size - 2] = 13
    output[output.size - 1] = 10
    output
}

/**
 * 编码零长度终块和尾部终止空行。
 * @param trailer 尾部字段，默认为空。
 * @param limits 字段行长、尾部条数和字节限制，默认使用 HttpLimits 的默认值。
 * @return 可直接发送的终块及尾部字节数组。
 * @throws Http1ChunkException 尾部超限，终止空行也计入两字节。
 */
public func encodeHttp1FinalChunk(
    trailer!: HttpTrailer = HttpTrailer(),
    limits!: HttpLimits = HttpLimits()
): Array<Byte> {
    if (limits.maxTrailerBytes < 2) { trailerTooLarge() }
    let output = ArrayList<Byte>()
    appendChunkText(output, "0\r\n")
    var total: Int64 = 2
    if (trailer.headers.size > limits.maxTrailerCount) { trailerTooLarge() }
    for (entry in trailer.headers.entries) {
        let lineBytes = entry.name.size + entry.value.size + 4
        if (lineBytes > limits.maxHeaderLineBytes || lineBytes > limits.maxTrailerBytes - total) {
            trailerTooLarge()
        }
        total += lineBytes
        appendChunkText(output, "${entry.name}: ${entry.value}\r\n")
    }
    appendChunkText(output, "\r\n")
    output.toArray()
}

private func parseChunkSize(bytes: Array<Byte>, start: Int64, end: Int64): Int64 {
    if (start >= end || end - start > 16) { invalidChunkSize() }
    var result: Int64 = 0
    for (index in start..end) {
        let digit = asciiHexValue(bytes[index]) ?? -1
        if (digit < 0 || result > (Int64.Max - digit) / 16) { invalidChunkSize() }
        result = result * 16 + digit
    }
    result
}

private func validateChunkExtensions(bytes: Array<Byte>, start: Int64, end: Int64, prefix!: Bool = false): Unit {
    var index = start
    while (index < end) {
        index = chunkSkipOws(bytes, index, end)
        if (index == end && prefix) { return }
        if (index >= end || bytes[index] != b';') { invalidChunkExtension() }
        index = chunkSkipOws(bytes, index + 1, end)
        if (index == end && prefix) { return }
        let nameStart = index
        while (index < end && isChunkToken(bytes[index])) { index += 1 }
        if (index == nameStart) { invalidChunkExtension() }
        index = chunkSkipOws(bytes, index, end)
        if (index < end && bytes[index] == b'=') {
            index = chunkSkipOws(bytes, index + 1, end)
            if (index == end && prefix) { return }
            if (index >= end) { invalidChunkExtension() }
            if (bytes[index] == b'"') {
                index += 1
                var closed = false
                while (index < end) {
                    let value = bytes[index]
                    if (value == b'"') { closed = true; index += 1; break }
                    if (value == b'\\') {
                        index += 1
                        if (index == end && prefix) { return }
                        if (index >= end) { invalidChunkExtension() }
                        let escaped = bytes[index]
                        if ((escaped < 32u8 && escaped != 9u8) || escaped == 127u8) { invalidChunkExtension() }
                    } else if ((value < 32u8 && value != 9u8) || value == 127u8) {
                        invalidChunkExtension()
                    }
                    index += 1
                }
                if (!closed && !prefix) { invalidChunkExtension() }
            } else {
                let valueStart = index
                while (index < end && isChunkToken(bytes[index])) { index += 1 }
                if (index == valueStart) { invalidChunkExtension() }
            }
            index = chunkSkipOws(bytes, index, end)
        }
        if (index < end && bytes[index] != b';') { invalidChunkExtension() }
    }
}

private func isChunkToken(value: Byte): Bool {
    (value >= b'0' && value <= b'9') || (value >= b'A' && value <= b'Z') ||
        (value >= b'a' && value <= b'z') || value == b'!' || value == b'#' ||
        value == b'$' || value == b'%' || value == b'&' || value == b'\'' ||
        value == b'*' || value == b'+' || value == b'-' || value == b'.' ||
        value == b'^' || value == b'_' || value == b'`' || value == b'|' || value == b'~'
}

private func chunkSkipOws(bytes: Array<Byte>, start: Int64, end: Int64): Int64 {
    var index = start
    while (index < end && (bytes[index] == b' ' || bytes[index] == 9u8)) { index += 1 }
    index
}

private func chunkTrimStart(bytes: Array<Byte>, start: Int64, end: Int64): Int64 {
    chunkSkipOws(bytes, start, end)
}

private func chunkTrimEnd(bytes: Array<Byte>, start: Int64, end: Int64): Int64 {
    var index = end
    while (index > start && (bytes[index - 1] == b' ' || bytes[index - 1] == 9u8)) { index -= 1 }
    index
}

private func chunkFind(bytes: Array<Byte>, needle: Byte, start: Int64): Int64 {
    for (index in start..bytes.size) { if (bytes[index] == needle) { return index } }
    -1
}

private func chunkString(bytes: Array<Byte>, start: Int64, end: Int64): String {
    String.fromUtf8(bytes.slice(start, end - start))
}

private func appendChunkText(output: ArrayList<Byte>, value: String): Unit {
    let text = ByteView(value)
    for (i in 0..text.size) { output.add(text[i]) }
}

private func invalidChunkSize(): Nothing {
    throw Http1ChunkException(Http1ChunkErrorCode.InvalidChunkSize, "chunk size is not a bounded hexadecimal integer")
}

private func invalidChunkExtension(): Nothing {
    throw Http1ChunkException(Http1ChunkErrorCode.InvalidChunkExtension, "chunk extension syntax is invalid")
}

private func invalidTrailer(message: String): Nothing {
    throw Http1ChunkException(Http1ChunkErrorCode.InvalidTrailer, message)
}

private func trailerTooLarge(): Nothing {
    throw Http1ChunkException(Http1ChunkErrorCode.TrailerTooLarge, "HTTP trailer exceeds configured limits")
}
