package oros.io

import oros.bytes.{ByteBuffer, ByteView}
import oros.time.Clock

/*
 * Iteration over one shared text position. `next` performs the read and may
 * wait; these are not the synchronous `Iterator` types. A first normal `None`
 * ends the iterator permanently.
 */
/**
 * 异步迭代接口；按需取下一项，首次正常返回 None 后不再向底层取值。调用即启动，借用持续到操作完成。
 */
public interface AsyncIterator<T> <: ClockedIO {
    /**
     * 按指定停止条件从共享输入推进一步；一次正常结束后不再读取。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间。
     * @return 已启动的操作，等待成功后得到下一项；序列结束时为 None。
     * @throws IOException 等待操作时报告：读取或解码失败，或所属资源不再可用；请求取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     */
    func next(options!: IOOptions): Operation<Option<T>>
    /**
     * 使用默认选项从共享输入推进一步；一次正常结束后不再读取。
     *
     * @return 已启动的操作，等待成功后得到下一项；序列结束时为 None。
     * @throws IOException 等待操作时报告：读取或解码失败，或所属资源不再可用。
     */
    func next(): Operation<Option<T>> { next(options: IOOptions()) }
}

/**
 * 直接调用的迭代接口；按需取下一项，首次正常返回 None 后不再向底层取值。需要等待时挂起当前任务，返回或抛出后才可复用参数。
 */
public interface DirectIterator<T> <: ClockedIO {
    /**
     * 按指定停止条件从共享输入推进一步；一次正常结束后不再读取。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间。
     * @return 下一项；序列结束时为 None。
     * @throws IOException 读取或解码失败，或所属资源不再可用；请求取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     */
    func next(options!: IOOptions): Option<T>
    /**
     * 使用默认选项从共享输入推进一步；一次正常结束后不再读取。
     *
     * @return 下一项；序列结束时为 None。
     * @throws IOException 读取或解码失败，或所属资源不再可用。
     */
    func next(): Option<T> { next(options: IOOptions()) }
}

/*
 * The bytes currently contiguous behind the text layer, together with the
 * immediate consume that gives up exactly a consumed prefix. The two facades
 * implement this separately so each keeps its own waiting discipline; the
 * decode algorithm itself is shared and never builds a second byte buffer.
 */
interface TextBlocks {
    func peekBlock(call: CompositeCall): ByteView
    func consumeBlock(count: Int64): Unit
}

class AsyncTextBlocks<R> <: TextBlocks where R <: AsyncBufferedRead {
    private let input: R

    init(input: R) { this.input = input }

    public func peekBlock(call: CompositeCall): ByteView { input.peek(options: call.options).await() }

    public func consumeBlock(count: Int64): Unit { input.consume(count) }
}

class DirectTextBlocks<R> <: TextBlocks where R <: DirectBufferedRead {
    private let input: R

    init(input: R) { this.input = input }

    public func peekBlock(call: CompositeCall): ByteView { input.peek(options: call.options) }

    public func consumeBlock(count: Int64): Unit { input.consume(count) }
}

/*
 * Both text entry points reject the same limits before any source access.
 * A limit must also fit the SDK's String ceiling: this baseline refuses to build
 * a String larger than UInt32.Max bytes, so a bigger limit could never be met.
 */
func requireTextLimit(maxBytes: Int64): Unit {
    if (maxBytes < 0) { throw IllegalArgumentException("Negative text limit") }
    /* String raw data is UInt32-addressed in the pinned SDK baseline. */
    if (maxBytes > Int64(UInt32.Max)) {
        throw IllegalArgumentException("Text limit exceeds the string maximum")
    }
}

func utf8LeadWidth(byte: Byte): Int64 {
    if (byte < 0x80) { return 1 }
    if (byte >= 0xc2 && byte <= 0xdf) { return 2 }
    if (byte >= 0xe0 && byte <= 0xef) { return 3 }
    if (byte >= 0xf0 && byte <= 0xf4) { return 4 }
    0
}

/* Strict continuation ranges also exclude overlongs, surrogates and >U+10FFFF. */
func isValidContinuation(lead: Byte, index: Int64, byte: Byte): Bool {
    if (index == 1) {
        if (lead == 0xe0) { return byte >= 0xa0 && byte <= 0xbf }
        if (lead == 0xed) { return byte >= 0x80 && byte <= 0x9f }
        if (lead == 0xf0) { return byte >= 0x90 && byte <= 0xbf }
        if (lead == 0xf4) { return byte >= 0x80 && byte <= 0x8f }
    }
    byte >= 0x80 && byte <= 0xbf
}

/*
 * Strict UTF-8 decoding over contiguous peek blocks. At most one code point
 * (four bytes) is held in `scratch` while a sequence crosses blocks; the text
 * result is assembled once and converted once.
 *
 * `taken` is this call's logical source consumption: bytes consumed here are
 * counted even when the call later fails, while bytes merely peeked are not.
 */
class Utf8Decoder {
    private let source: TextBlocks
    private let scratch = Array<Byte>(4, repeat: 0)
    private var unitWidth: Int64 = 0
    /* The same text-failure state the writers use; one policy, no copy. */
    private let fault = TextFault()

    init(source: TextBlocks) { this.source = source }

    /* Faulted is a text state, checked after the resource's own lifecycle. */
    func admit(): Unit { fault.admit() }

    private prop taken: Int64 {
        get() { fault.taken }
    }

    func readRune(call: CompositeCall): Option<Rune> {
        fault.reset()
        let value = try {
            readUnit(call)
        } catch (error: IOException) {
            throw fail(error, call)
        }
        seal(call)
        value
    }

    func readLine(call: CompositeCall, maxBytes: Int64): Option<String> {
        fault.reset()
        let value = try {
            lineLoop(call, maxBytes)
        } catch (error: IOException) {
            throw fail(error, call)
        }
        seal(call)
        value
    }

    func readUntil(call: CompositeCall, delimiter: Rune, maxBytes: Int64, includeDelimiter: Bool): Option<String> {
        fault.reset()
        let value = try {
            untilLoop(call, delimiter, maxBytes, includeDelimiter)
        } catch (error: IOException) {
            throw fail(error, call)
        }
        seal(call)
        value
    }

    func readToEnd(call: CompositeCall, maxBytes: Int64): String {
        fault.reset()
        let value = try {
            endLoop(call, maxBytes)
        } catch (error: IOException) {
            throw fail(error, call)
        }
        seal(call)
        value
    }

    /* Success seals under the call's gate; a latched stop still wins first. */
    private func seal(call: CompositeCall): Unit {
        try {
            call.commit({ => () })
        } catch (error: IOException) {
            throw fail(error, call)
        }
    }

    /* Argument and admission errors never reach here: they precede the slot. */
    private func fail(error: IOException, call: CompositeCall): IOException {
        fault.failed(error, call)
    }

    /*
     * One code point, assembled across peek blocks. A block that ends inside a
     * sequence is consumed and the next block continues it; a true EOF there
     * is a truncated sequence, reported with the bytes already consumed.
     */
    private func readUnit(call: CompositeCall): Option<Rune> {
        var have: Int64 = 0
        var width: Int64 = 0
        while (true) {
            let block = source.peekBlock(call)
            if (block.size == 0) {
                if (have == 0) { return None }
                throw IOException(IOErrorKind.InvalidData, "Truncated UTF-8 sequence", transferred: taken)
            }
            var index: Int64 = 0
            while (index < block.size) {
                let byte = block[index]
                if (have == 0) {
                    width = leadWidth(byte)
                    if (width == 0) {
                        consume(call, index + 1)
                        throw IOException(IOErrorKind.InvalidData, "Invalid UTF-8 lead byte", transferred: taken)
                    }
                } else if (!validContinuation(scratch[0], have, byte)) {
                    consume(call, index + 1)
                    throw IOException(IOErrorKind.InvalidData, "Invalid UTF-8 continuation",
                        transferred: taken)
                }
                scratch[have] = byte
                have++
                index++
                if (have == width) {
                    consume(call, index)
                    unitWidth = width
                    return Some(decodeUnit(width))
                }
            }
            consume(call, block.size)
        }
        None
    }

    private func lineLoop(call: CompositeCall, maxBytes: Int64): Option<String> {
        let out = ByteBuffer()
        while (true) {
            let unit = match (readUnit(call)) {
                case Some(value) => value
                case None =>
                    return if (out.length > 0) { Some(textOf(out)) } else { Option<String>.None }
            }
            let width = unitWidth
            let code = UInt32(unit)
            if (code == 0x0a) { return Some(textOf(out)) }
            if (code == 0x0d) {
                /* Only a following LF is consumed; anything else stays readable. */
                let following = source.peekBlock(call)
                if (following.size > 0 && following[0] == 0x0a) { consume(call, 1) }
                return Some(textOf(out))
            }
            if (out.length + width > maxBytes) {
                throw IOException(IOErrorKind.LimitExceeded, "Line exceeds the requested limit",
                    transferred: taken)
            }
            out.append(ByteView(scratch).slice(0, width))
        }
        Option<String>.None
    }

    private func untilLoop(call: CompositeCall, delimiter: Rune, maxBytes: Int64,
        includeDelimiter: Bool): Option<String> {
        let out = ByteBuffer()
        while (true) {
            let unit = match (readUnit(call)) {
                case Some(value) => value
                case None =>
                    return if (out.length > 0) { Some(textOf(out)) } else { Option<String>.None }
            }
            let width = unitWidth
            if (unit == delimiter) {
                if (includeDelimiter) {
                    if (out.length + width > maxBytes) {
                        throw IOException(IOErrorKind.LimitExceeded, "Delimited text exceeds the requested limit",
                            transferred: taken)
                    }
                    out.append(ByteView(scratch).slice(0, width))
                }
                return Some(textOf(out))
            }
            if (out.length + width > maxBytes) {
                throw IOException(IOErrorKind.LimitExceeded, "Delimited text exceeds the requested limit",
                    transferred: taken)
            }
            out.append(ByteView(scratch).slice(0, width))
        }
        Option<String>.None
    }

    /*
     * The limit counts returned content, so the first whole code point that
     * would cross it is consumed and reported exactly; a zero limit still
     * peeks once, so an empty source returns "" rather than a limit failure.
     */
    private func endLoop(call: CompositeCall, maxBytes: Int64): String {
        let out = ByteBuffer()
        while (true) {
            let unit = match (readUnit(call)) {
                case Some(value) => value
                case None => return textOf(out)
            }
            let width = unitWidth
            if (out.length + width > maxBytes) {
                throw IOException(IOErrorKind.LimitExceeded, "Text exceeds the requested limit",
                    transferred: taken)
            }
            out.append(ByteView(scratch).slice(0, width))
        }
        textOf(out)
    }

    /*
     * Local consumption is arbitrated with any stop before it takes effect,
     * and a stop that latched after earlier bytes were consumed is reported
     * with exactly those bytes rather than a fresh zero.
     */
    private func consume(call: CompositeCall, count: Int64): Unit {
        if (count == 0) { return }
        call.check(transferred: taken)
        call.step({ => source.consumeBlock(count) })
        fault.taken += count
    }

    private func validContinuation(lead: Byte, index: Int64, byte: Byte): Bool {
        isValidContinuation(lead, index, byte)
    }

    private func leadWidth(byte: Byte): Int64 { utf8LeadWidth(byte) }

    private func decodeUnit(width: Int64): Rune {
        let first = scratch[0]
        let code = match (width) {
            case 1 => UInt32(first)
            case 2 => (UInt32(first & 0x1f) << 6) | UInt32(scratch[1] & 0x3f)
            case 3 =>
                (UInt32(first & 0x0f) << 12) | (UInt32(scratch[1] & 0x3f) << 6) | UInt32(scratch[2] & 0x3f)
            case _ =>
                (UInt32(first & 0x07) << 18) | (UInt32(scratch[1] & 0x3f) << 12) |
                    (UInt32(scratch[2] & 0x3f) << 6) | UInt32(scratch[3] & 0x3f)
        }
        Rune(code)
    }

    private func textOf(bytes: ByteBuffer): String { String.fromUtf8(bytes.toArray()) }
}

/*
 * A strict text reader over one BufferedRead. It neither seeks nor reports a
 * position, and it adds no byte cache: the input's peek block is consumed
 * before the next peek.
 */
/**
 * 异步严格 UTF-8 解码器，按已消费的输入字节报告进度。零进度的取消、超时或 Busy 可重试，其他文本传输失败使本层进入 Faulted，后续错误保留首次失败作为原因。同一包装器只允许一个普通操作在途。
 */
public class AsyncUtf8Reader<R> <: AsyncResource where R <: AsyncBufferedRead {
    private let input: R
    private let leaveOpen: Bool
    private let clockValue: Clock
    private let slot: CompositeResource
    private let decoder: Utf8Decoder

    /**
     * 从缓冲输入当前位置开始按码点解码，不复制整段输入。
     *
     * @param input 提供后续字节的下层输入，沿用其当前位置。
     * @param leaveOpen 是否在本层终结后保留下层，默认为 true；为 false 时向具备对应能力的下层传播终结。
     */
    public init(input: R, leaveOpen!: Bool = true) {
        this.input = input
        this.leaveOpen = leaveOpen
        this.clockValue = input.clock
        this.slot = CompositeResource(input.clock)
        this.decoder = Utf8Decoder(AsyncTextBlocks<R>(input))
    }

    /**
     * 为本资源的绝对截止时间选择时钟域。
     *
     * @return 下层输入的时钟。
     */
    public prop clock: Clock {
        get() { clockValue }
    }

    /**
     * 立即查询本资源的终结状态，不等待清理。
     *
     * @return 仅进入已关闭状态后为真；正在终结或仅半关闭时仍为假。
     */
    public func isClosed(): Bool { slot.isClosed() }

    /**
     * 严格解码一个 UTF-8 码点，可跨越多个连续区。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 已启动的操作，等待成功后得到下一码点；未消费任何字节即到达 EOF 时为 None。
     * @throws IOException 等待操作时报告：非法或截断序列报 InvalidData，进度为实际消费字节数；已关闭、已故障或下层读取失败也会报错；方向忙、取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func readRune(options!: IOOptions = IOOptions()): Operation<Option<Rune>> {
        slot.start(options, Option<Option<Rune>>.None, { call => decoder.readRune(call) },
            admit: { => decoder.admit() })
    }

    /**
     * 按 LF、CR 或 CRLF 读取一行，不保留行尾。遇到 CR 时可能等待后续字节以判定 CRLF。
     *
     * @param maxBytes 单行正文的 UTF-8 字节上限，不计换行符。
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 已启动的操作，等待成功后得到行内容，包括空行及末尾未换行的非空文本；起始即 EOF 时为 None。
     * @throws IllegalArgumentException 上限为负或超过 UInt32.Max 字节；截止时间与所用时钟不在同一时间域。
     * @throws IOException 等待操作时报告：非法或截断输入报 InvalidData，超限报 LimitExceeded，进度包含触发超限的完整码点；已关闭、已故障或下层失败也会报错；方向忙、取消或超时也会失败。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func readLine(maxBytes: Int64, options!: IOOptions = IOOptions()): Operation<Option<String>> {
        requireTextLimit(maxBytes)
        slot.start(options, Option<Option<String>>.None, { call => decoder.readLine(call, maxBytes) },
            admit: { => decoder.admit() })
    }

    /**
     * 读取至首个指定码点或 EOF，找到分隔符时总会消费它。
     *
     * @param delimiter 结束此次读取的单个码点。
     * @param maxBytes 返回文本的 UTF-8 字节上限，保留分隔符时包含它。
     * @param includeDelimiter 是否把分隔符纳入结果，默认 true。
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 已启动的操作，等待成功后得到分隔文本；未读到任何码点即遇 EOF 时为 None，排除起始分隔符可得到空串。
     * @throws IllegalArgumentException 上限为负或超过 UInt32.Max 字节；截止时间与所用时钟不在同一时间域。
     * @throws IOException 等待操作时报告：非法或截断输入报 InvalidData，超限报 LimitExceeded，进度包含触发超限的完整码点；已关闭、已故障或下层失败也会报错；方向忙、取消或超时也会失败。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func readUntil(delimiter: Rune, maxBytes: Int64, includeDelimiter!: Bool = true,
        options!: IOOptions = IOOptions()): Operation<Option<String>> {
        requireTextLimit(maxBytes)
        slot.start(options, Option<Option<String>>.None,
            { call => decoder.readUntil(call, delimiter, maxBytes, includeDelimiter) },
            admit: { => decoder.admit() })
    }

    /**
     * 严格解码直到 EOF，逐码点检查输出上限，不返回截断文本。
     *
     * @param maxBytes 结果的 UTF-8 字节上限，允许恰好达到。
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 已启动的操作，等待成功后得到剩余输入的完整文本，空输入得到空串。
     * @throws IllegalArgumentException 上限为负或超过 UInt32.Max 字节；截止时间与所用时钟不在同一时间域。
     * @throws IOException 等待操作时报告：非法或截断输入报 InvalidData，超限报 LimitExceeded，进度包含触发超限的完整码点；已关闭、已故障或下层失败也会报错；方向忙、取消或超时也会失败。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func readToEnd(maxBytes: Int64, options!: IOOptions = IOOptions()): Operation<String> {
        requireTextLimit(maxBytes)
        slot.start(options, Option<String>.None, { call => decoder.readToEnd(call, maxBytes) },
            admit: { => decoder.admit() })
    }

    /**
     * 按需迭代码点，不复制输入，不接管读取器的关闭。
     *
     * @return 与读取器共享同一位置的迭代器，解码错误在取下一项时报告。
     */
    public func runes(): AsyncIterator<Rune> { AsyncRuneIterator<R>(this) }

    /**
     * 按需逐行读取，沿用 readLine 的行尾规则，不接管读取器的关闭。
     *
     * @param maxBytes 每行正文的 UTF-8 字节上限，不计行尾。
     * @return 共享当前位置的行迭代器，单行超限在取下一项时报告。
     * @throws IllegalArgumentException 上限为负或超过 UInt32.Max 字节。
     */
    public func lines(maxBytes: Int64): AsyncIterator<String> {
        requireTextLimit(maxBytes)
        AsyncLineIterator<R>(this, maxBytes)
    }

    /* Iteration state lives in the iterator; the slot and lifecycle stay here. */
    func nextRune(options: IOOptions, state: RuneCursor): Operation<Option<Rune>> {
        /* Sticky end and lifecycle are both rechecked under the slot, and an
         * ended iterator performs no source I/O. */
        slot.start(options, Option<Option<Rune>>.None, { call =>
            if (state.finished) { return Option<Rune>.None }
            let value = decoder.readRune(call)
            if (value.isNone()) { state.finished = true }
            value
        }, admit: { => decoder.admit() })
    }

    func nextLine(options: IOOptions, state: LineCursor): Operation<Option<String>> {
        slot.start(options, Option<Option<String>>.None, { call =>
            if (state.finished) { return Option<String>.None }
            let value = decoder.readLine(call, state.maxBytes)
            if (value.isNone()) { state.finished = true }
            value
        }, admit: { => decoder.admit() })
    }

    /**
     * 结束本层读取并等待在途操作退役，不回退下层已消费的字节。仅在 leaveOpen 为 false 且下层具备对应资源能力时关闭下层。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 直到资源终结并完成清理才结算的操作。
     * @throws IOException 等待操作时报告：关闭期间停止或下层释放失败，已完成的释放不会回滚。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func close(options!: IOOptions = IOOptions()): Operation<Unit> {
        slot.closeAsync(options, { _ => () }, { call, aborting => release(call, aborting) })
    }

    /**
     * 停止在途文本操作并等待其退役，不再发起刷新。仅在 leaveOpen 为 false 且下层具备对应资源能力时中止下层。
     *
     * @return 等待中止清理和借用退役的操作，不能用 requestCancel 放弃释放。
     * @throws IOException 等待操作时报告：终结清理失败。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func abort(): Operation<Unit> {
        slot.abortAsync({ call, aborting => release(call, aborting) })
    }

    private func release(call: CompositeCall, aborting: Bool): Unit {
        if (leaveOpen) { return }
        if (let Some(resource) <- (input as AsyncResource)) {
            if (aborting) {
                resource.abort().await()
            } else {
                call.closeChildAsync(resource)
            }
        }
    }
}

/**
 * 直接调用的严格 UTF-8 解码器，按已消费的输入字节报告进度。零进度的取消、超时或 Busy 可重试，其他文本传输失败使本层进入 Faulted，后续错误保留首次失败作为原因。同一包装器只允许一个普通操作在途。
 */
public class DirectUtf8Reader<R> <: DirectResource where R <: DirectBufferedRead {
    private let input: R
    private let leaveOpen: Bool
    private let clockValue: Clock
    private let slot: CompositeResource
    private let decoder: Utf8Decoder

    /**
     * 从缓冲输入当前位置开始按码点解码，不复制整段输入。
     *
     * @param input 提供后续字节的下层输入，沿用其当前位置。
     * @param leaveOpen 是否在本层终结后保留下层，默认为 true；为 false 时向具备对应能力的下层传播终结。
     */
    public init(input: R, leaveOpen!: Bool = true) {
        this.input = input
        this.leaveOpen = leaveOpen
        this.clockValue = input.clock
        this.slot = CompositeResource(input.clock)
        this.decoder = Utf8Decoder(DirectTextBlocks<R>(input))
    }

    /**
     * 为本资源的绝对截止时间选择时钟域。
     *
     * @return 下层输入的时钟。
     */
    public prop clock: Clock {
        get() { clockValue }
    }

    /**
     * 立即查询本资源的终结状态，不等待清理。
     *
     * @return 仅进入已关闭状态后为真；正在终结或仅半关闭时仍为假。
     */
    public func isClosed(): Bool { slot.isClosed() }

    /**
     * 严格解码一个 UTF-8 码点，可跨越多个连续区。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 下一码点；未消费任何字节即到达 EOF 时为 None。
     * @throws IOException 非法或截断序列报 InvalidData，进度为实际消费字节数；已关闭、已故障或下层读取失败也会报错；方向忙、取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func readRune(options!: IOOptions = IOOptions()): Option<Rune> {
        slot.run(options, Option<Option<Rune>>.None, { call => decoder.readRune(call) },
            admit: { => decoder.admit() })
    }

    /**
     * 按 LF、CR 或 CRLF 读取一行，不保留行尾。遇到 CR 时可能等待后续字节以判定 CRLF。
     *
     * @param maxBytes 单行正文的 UTF-8 字节上限，不计换行符。
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 行内容，包括空行及末尾未换行的非空文本；起始即 EOF 时为 None。
     * @throws IllegalArgumentException 上限为负或超过 UInt32.Max 字节；截止时间与所用时钟不在同一时间域。
     * @throws IOException 非法或截断输入报 InvalidData，超限报 LimitExceeded，进度包含触发超限的完整码点；已关闭、已故障或下层失败也会报错；方向忙、取消或超时也会失败。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func readLine(maxBytes: Int64, options!: IOOptions = IOOptions()): Option<String> {
        requireTextLimit(maxBytes)
        slot.run(options, Option<Option<String>>.None, { call => decoder.readLine(call, maxBytes) },
            admit: { => decoder.admit() })
    }

    /**
     * 读取至首个指定码点或 EOF，找到分隔符时总会消费它。
     *
     * @param delimiter 结束此次读取的单个码点。
     * @param maxBytes 返回文本的 UTF-8 字节上限，保留分隔符时包含它。
     * @param includeDelimiter 是否把分隔符纳入结果，默认 true。
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 分隔文本；未读到任何码点即遇 EOF 时为 None，排除起始分隔符可得到空串。
     * @throws IllegalArgumentException 上限为负或超过 UInt32.Max 字节；截止时间与所用时钟不在同一时间域。
     * @throws IOException 非法或截断输入报 InvalidData，超限报 LimitExceeded，进度包含触发超限的完整码点；已关闭、已故障或下层失败也会报错；方向忙、取消或超时也会失败。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func readUntil(delimiter: Rune, maxBytes: Int64, includeDelimiter!: Bool = true,
        options!: IOOptions = IOOptions()): Option<String> {
        requireTextLimit(maxBytes)
        slot.run(options, Option<Option<String>>.None,
            { call => decoder.readUntil(call, delimiter, maxBytes, includeDelimiter) },
            admit: { => decoder.admit() })
    }

    /**
     * 严格解码直到 EOF，逐码点检查输出上限，不返回截断文本。
     *
     * @param maxBytes 结果的 UTF-8 字节上限，允许恰好达到。
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 剩余输入的完整文本，空输入得到空串。
     * @throws IllegalArgumentException 上限为负或超过 UInt32.Max 字节；截止时间与所用时钟不在同一时间域。
     * @throws IOException 非法或截断输入报 InvalidData，超限报 LimitExceeded，进度包含触发超限的完整码点；已关闭、已故障或下层失败也会报错；方向忙、取消或超时也会失败。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func readToEnd(maxBytes: Int64, options!: IOOptions = IOOptions()): String {
        requireTextLimit(maxBytes)
        slot.run(options, Option<String>.None, { call => decoder.readToEnd(call, maxBytes) },
            admit: { => decoder.admit() })
    }

    /**
     * 按需迭代码点，不复制输入，不接管读取器的关闭。
     *
     * @return 与读取器共享同一位置的迭代器，解码错误在取下一项时报告。
     */
    public func runes(): DirectIterator<Rune> { DirectRuneIterator<R>(this) }

    /**
     * 按需逐行读取，沿用 readLine 的行尾规则，不接管读取器的关闭。
     *
     * @param maxBytes 每行正文的 UTF-8 字节上限，不计行尾。
     * @return 共享当前位置的行迭代器，单行超限在取下一项时报告。
     * @throws IllegalArgumentException 上限为负或超过 UInt32.Max 字节。
     */
    public func lines(maxBytes: Int64): DirectIterator<String> {
        requireTextLimit(maxBytes)
        DirectLineIterator<R>(this, maxBytes)
    }

    func nextRune(options: IOOptions, state: RuneCursor): Option<Rune> {
        slot.run(options, Option<Option<Rune>>.None, { call =>
            if (state.finished) { return Option<Rune>.None }
            let value = decoder.readRune(call)
            if (value.isNone()) { state.finished = true }
            value
        }, admit: { => decoder.admit() })
    }

    func nextLine(options: IOOptions, state: LineCursor): Option<String> {
        slot.run(options, Option<Option<String>>.None, { call =>
            if (state.finished) { return Option<String>.None }
            let value = decoder.readLine(call, state.maxBytes)
            if (value.isNone()) { state.finished = true }
            value
        }, admit: { => decoder.admit() })
    }

    /**
     * 结束本层读取并等待在途操作退役，不回退下层已消费的字节。仅在 leaveOpen 为 false 且下层具备对应资源能力时关闭下层。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @throws IOException 关闭期间停止或下层释放失败，已完成的释放不会回滚。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func close(options!: IOOptions = IOOptions()): Unit {
        slot.closeDirect(options, { _ => () }, { call, aborting => release(call, aborting) })
    }

    /**
     * 停止在途文本操作并等待其退役，不再发起刷新。仅在 leaveOpen 为 false 且下层具备对应资源能力时中止下层。
     *
     * @throws IOException 终结清理失败。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func abort(): Unit {
        slot.abortDirect({ call, aborting => release(call, aborting) })
    }

    private func release(call: CompositeCall, aborting: Bool): Unit {
        if (leaveOpen) { return }
        if (let Some(resource) <- (input as DirectResource)) {
            if (aborting) {
                resource.abort()
            } else {
                call.closeChildDirect(resource)
            }
        }
    }
}

/* A normal end is remembered by the iterator, not by the shared text layer. */
class RuneCursor {
    var finished = false
}

class LineCursor {
    let maxBytes: Int64
    var finished = false

    init(maxBytes: Int64) { this.maxBytes = maxBytes }
}

class AsyncRuneIterator<R> <: AsyncIterator<Rune> where R <: AsyncBufferedRead {
    private let owner: AsyncUtf8Reader<R>
    private let state = RuneCursor()

    init(owner: AsyncUtf8Reader<R>) { this.owner = owner }

    public prop clock: Clock {
        get() { owner.clock }
    }

    public func next(options!: IOOptions): Operation<Option<Rune>> {
        owner.nextRune(options, state)
    }
}

class AsyncLineIterator<R> <: AsyncIterator<String> where R <: AsyncBufferedRead {
    private let owner: AsyncUtf8Reader<R>
    private let state: LineCursor

    init(owner: AsyncUtf8Reader<R>, maxBytes: Int64) {
        this.owner = owner
        this.state = LineCursor(maxBytes)
    }

    public prop clock: Clock {
        get() { owner.clock }
    }

    public func next(options!: IOOptions): Operation<Option<String>> {
        owner.nextLine(options, state)
    }
}

class DirectRuneIterator<R> <: DirectIterator<Rune> where R <: DirectBufferedRead {
    private let owner: DirectUtf8Reader<R>
    private let state = RuneCursor()

    init(owner: DirectUtf8Reader<R>) { this.owner = owner }

    public prop clock: Clock {
        get() { owner.clock }
    }

    public func next(options!: IOOptions): Option<Rune> { owner.nextRune(options, state) }
}

class DirectLineIterator<R> <: DirectIterator<String> where R <: DirectBufferedRead {
    private let owner: DirectUtf8Reader<R>
    private let state: LineCursor

    init(owner: DirectUtf8Reader<R>, maxBytes: Int64) {
        this.owner = owner
        this.state = LineCursor(maxBytes)
    }

    public prop clock: Clock {
        get() { owner.clock }
    }

    public func next(options!: IOOptions): Option<String> {
        owner.nextLine(options, state)
    }
}
