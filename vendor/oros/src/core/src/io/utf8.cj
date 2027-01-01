package oros.io

import oros.bytes.{ByteBuffer, ByteView}

/* Strict UTF-8 over BufferedRead; keep at most one rune in scratch. */
/**
 * 同步严格 UTF-8 解码器，按已消费的输入字节报告进度。文本传输发生 I/O 失败后，后续文本操作报 Faulted。
 */
public class Utf8Reader <: Resource {
    private let input: BufferedRead
    private let leaveOpen: Bool
    private var closed = false
    private var failure: Option<IOException> = None
    private let scratch = Array<Byte>(4, repeat: 0)
    private var width: Int64 = 0
    private var taken: Int64 = 0

    /**
     * 从缓冲输入当前位置开始按码点解码，不复制整段输入。
     *
     * @param input 提供后续字节的下层输入，沿用其当前位置。
     * @param leaveOpen 是否在本层终结后保留下层，默认为 true；为 false 时向具备对应能力的下层传播终结。
     */
    public init(input: BufferedRead, leaveOpen!: Bool = true) {
        this.input = input
        this.leaveOpen = leaveOpen
    }

    /**
     * 检查本层是否已关闭，不查询下层状态。
     *
     * @return 本层已标记关闭时为真，不能据此判定下层是否也已关闭。
     */
    public func isClosed(): Bool { closed }

    /* Close is valid in every state; it does not reset Faulted. */
    /**
     * 关闭本层，不再接受读取。重复关闭无操作。仅在 leaveOpen 为 false 且下层具备对应资源能力时关闭下层。
     *
     * @throws IOException 需要关闭的下层资源报告失败。
     */
    public func close(): Unit {
        if (closed) { return }
        closed = true
        if (!leaveOpen) {
            /* `as` yields Option here; `as?` would nest a second one. */
            match (input as Resource) {
                case Some(resource) => resource.close()
                case None => ()
            }
        }
    }

    private func readText<T>(body: () -> T): T {
        if (closed) { throw IOException(IOErrorKind.Closed, "Text reader is closed") }
        if (let Some(error) <- failure) {
            throw IOException(IOErrorKind.Faulted, 0, causes: [error])
        }
        taken = 0
        try { body() }
        catch (error: IOException) {
            failure = Some(error)
            throw error
        }
    }

    private func take(): Option<Byte> {
        let byte = try { input.readByte() } catch (error: IOException) {
            throw IOException(error.kind, taken + error.transferred, nativeStatus: error.nativeStatus, causes: [error])
        }
        if (byte.isSome()) { taken++ }
        byte
    }

    private func readUnit(): Option<Rune> {
        let first = match (take()) {
            case Some(byte) => byte
            case None => return None
        }
        width = utf8LeadWidth(first)
        if (width == 0) {
            throw IOException(IOErrorKind.InvalidData, "Invalid UTF-8 lead byte", transferred: taken)
        }
        scratch[0] = first
        for (index in 1..width) {
            let next = match (take()) {
                case Some(byte) => byte
                case None => throw IOException(IOErrorKind.InvalidData, "Truncated UTF-8 sequence", transferred: taken)
            }
            if (!isValidContinuation(first, index, next)) {
                throw IOException(IOErrorKind.InvalidData, "Invalid UTF-8 continuation", transferred: taken)
            }
            scratch[index] = next
        }
        let code: UInt32 = match (width) {
            case 1 => UInt32(first)
            case 2 => (UInt32(first & 0x1f) << 6) | UInt32(scratch[1] & 0x3f)
            case 3 => (UInt32(first & 0x0f) << 12) | (UInt32(scratch[1] & 0x3f) << 6) | UInt32(scratch[2] & 0x3f)
            case _ => (UInt32(first & 0x07) << 18) | (UInt32(scratch[1] & 0x3f) << 12) |
                (UInt32(scratch[2] & 0x3f) << 6) | UInt32(scratch[3] & 0x3f)
        }
        Some(Rune(code))
    }

    private func skipOptionalLineFeed(): Unit {
        try {
            let following = input.peek()
            if (following.size > 0 && following[0] == 0x0a) {
                input.consume(1)
                taken++
            }
        } catch (error: IOException) {
            throw IOException(error.kind, taken, nativeStatus: error.nativeStatus, causes: [error])
        }
    }

    /**
     * 严格解码一个 UTF-8 码点，可跨越多个连续区。
     *
     * @return 下一码点；未消费任何字节即到达 EOF 时为 None。
     * @throws IOException 非法或截断序列报 InvalidData，进度为实际消费字节数；已关闭、已故障或下层读取失败也会报错。
     */
    public func readRune(): Option<Rune> { readText({ => readUnit() }) }

    /* LF, CRLF and a lone CR all end one line; the terminator is removed once. */
    /**
     * 按 LF、CR 或 CRLF 读取一行，不保留行尾。遇到 CR 时可能等待后续字节以判定 CRLF。
     *
     * @param maxBytes 单行正文的 UTF-8 字节上限，不计换行符。
     * @return 行内容，包括空行及末尾未换行的非空文本；起始即 EOF 时为 None。
     * @throws IllegalArgumentException 上限为负或超过 UInt32.Max 字节。
     * @throws IOException 非法或截断输入报 InvalidData，超限报 LimitExceeded，进度包含触发超限的完整码点；已关闭、已故障或下层失败也会报错。
     */
    public func readLine(maxBytes!: Int64): Option<String> {
        requireTextLimit(maxBytes)
        readText({ => lineBody(maxBytes) })
    }

    private func lineBody(maxBytes: Int64): Option<String> {
        let out = ByteBuffer()
        while (true) {
            let rune = match (readUnit()) {
                case Some(value) => value
                case None => return if (out.length != 0) { Some(textOf(out)) } else { None }
            }
            if (rune == Rune(0x0a)) { return Some(textOf(out)) }
            if (rune == Rune(0x0d)) {
                skipOptionalLineFeed()
                return Some(textOf(out))
            }
            appendWithin(out, maxBytes, "Line exceeds the requested limit")
        }
        None
    }

    /**
     * 读取至首个指定码点或 EOF，找到分隔符时总会消费它。
     *
     * @param delimiter 结束此次读取的单个码点。
     * @param maxBytes 返回文本的 UTF-8 字节上限，保留分隔符时包含它。
     * @param includeDelimiter 是否把分隔符纳入结果，默认 true。
     * @return 分隔文本；未读到任何码点即遇 EOF 时为 None，排除起始分隔符可得到空串。
     * @throws IllegalArgumentException 上限为负或超过 UInt32.Max 字节。
     * @throws IOException 非法或截断输入报 InvalidData，超限报 LimitExceeded，进度包含触发超限的完整码点；已关闭、已故障或下层失败也会报错。
     */
    public func readUntil(delimiter: Rune, maxBytes!: Int64, includeDelimiter!: Bool = true): Option<String> {
        requireTextLimit(maxBytes)
        readText({ => untilBody(delimiter, maxBytes, includeDelimiter) })
    }

    private func untilBody(delimiter: Rune, maxBytes: Int64, includeDelimiter: Bool): Option<String> {
        let out = ByteBuffer()
        while (true) {
            let rune = match (readUnit()) {
                case Some(value) => value
                case None => return if (out.length != 0) { Some(textOf(out)) } else { None }
            }
            if (rune != delimiter || includeDelimiter) {
                appendWithin(out, maxBytes, "Delimited text exceeds the requested limit")
            }
            if (rune == delimiter) { return Some(textOf(out)) }
        }
        None
    }

    /* Invalid data is reported before the limit, so corruption is not masked. */
    /**
     * 严格解码直到 EOF，逐码点检查输出上限，不返回截断文本。
     *
     * @param maxBytes 结果的 UTF-8 字节上限，允许恰好达到。
     * @return 剩余输入的完整文本，空输入得到空串。
     * @throws IllegalArgumentException 上限为负或超过 UInt32.Max 字节。
     * @throws IOException 非法或截断输入报 InvalidData，超限报 LimitExceeded，进度包含触发超限的完整码点；已关闭、已故障或下层失败也会报错。
     */
    public func readToEnd(maxBytes!: Int64): String {
        requireTextLimit(maxBytes)
        readText({ => endBody(maxBytes) })
    }

    private func endBody(maxBytes: Int64): String {
        let out = ByteBuffer()
        while (readUnit().isSome()) {
            appendWithin(out, maxBytes, "Text exceeds the requested limit")
        }
        textOf(out)
    }

    private func appendWithin(out: ByteBuffer, maxBytes: Int64, message: String): Unit {
        if (width > maxBytes - out.length) {
            throw IOException(IOErrorKind.LimitExceeded, message, transferred: taken)
        }
        out.append(ByteView(scratch).slice(0, width))
    }

    /**
     * 按需迭代码点，不复制输入，不接管读取器的关闭。
     *
     * @return 与读取器共享同一位置的迭代器，解码错误在取下一项时报告。
     */
    public func runes(): Iterator<Rune> { RuneIterator(this) }

    /**
     * 按需逐行读取，沿用 readLine 的行尾规则，不接管读取器的关闭。
     *
     * @param maxBytes 每行正文的 UTF-8 字节上限，不计行尾。
     * @return 共享当前位置的行迭代器，单行超限在取下一项时报告。
     * @throws IllegalArgumentException 上限为负或超过 UInt32.Max 字节。
     */
    public func lines(maxBytes!: Int64): Iterator<String> {
        requireTextLimit(maxBytes)
        LineIterator(this, maxBytes)
    }

    private func textOf(bytes: ByteBuffer): String { String.fromUtf8(bytes.takeArray()) }
}

class RuneIterator <: Iterator<Rune> {
    private let reader: Utf8Reader
    private var finished = false

    init(reader: Utf8Reader) { this.reader = reader }

    public func next(): Option<Rune> {
        if (finished) { return None }
        match (reader.readRune()) {
            case Some(rune) => Some(rune)
            case None => finished = true; None
        }
    }
}

class LineIterator <: Iterator<String> {
    private let owner: Utf8Reader
    private let maxBytes: Int64
    private var finished = false

    init(owner: Utf8Reader, maxBytes: Int64) {
        this.owner = owner
        this.maxBytes = maxBytes
    }

    public func next(): Option<String> {
        if (finished) { return None }
        match (owner.readLine(maxBytes: maxBytes)) {
            case Some(text) => Some(text)
            case None => finished = true; None
        }
    }
}
