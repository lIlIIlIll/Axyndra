package oros.io

import oros.bytes.ByteView
import oros.time.Clock
import std.sync.{AtomicBool, Monitor}

/*
 * Text-layer failure state shared by the reader and writer (§6.10).
 *
 * `taken` is this public call's logical source consumption or accepted output.
 * A stop that arrives before any byte moved is retryable with a fresh token, so
 * it neither faults the layer nor keeps a hidden half result; once a byte moved
 * the category is reported with that exact progress and the layer is faulted.
 * Busy is refused admission, not a failure of a running text call.
 */
class TextFault {
    var taken: Int64 = 0
    /* The first real failure; later Faulted calls carry it as a cause. */
    private let gate = Monitor()
    private var original: Option<IOException> = None

    /* Checked after the resource's own lifecycle, before any slot is taken. */
    func admit(): Unit {
        if (let Some(error) <- synchronized(gate) { original }) {
            throw IOException(IOErrorKind.Faulted, "Text layer already failed", causes: [error])
        }
    }

    func reset(): Unit { taken = 0 }

    func failed(error: IOException, call: CompositeCall): IOException {
        let result = call.failure(error, taken)
        /* Classify the winner, not a later lower failure carried as a cause. */
        let retryable = result.transferred == 0 && (result.kind == IOErrorKind.Cancelled ||
            result.kind == IOErrorKind.TimedOut || result.kind == IOErrorKind.Busy)
        if (!retryable) {
            synchronized(gate) { if (original.isNone()) { original = Some(result) } }
        }
        result
    }
}

/* One code point encoded into the caller's four-byte scratch area. */
func encodeRuneInto(value: Rune, into: Array<Byte>): Int64 {
    let code = UInt32(value)
    if (code < 0x80) {
        into[0] = UInt8(code)
        return 1
    }
    if (code < 0x800) {
        into[0] = UInt8(0xc0 | (code >> 6))
        into[1] = UInt8(0x80 | (code & 0x3f))
        return 2
    }
    if (code < 0x10000) {
        into[0] = UInt8(0xe0 | (code >> 12))
        into[1] = UInt8(0x80 | ((code >> 6) & 0x3f))
        into[2] = UInt8(0x80 | (code & 0x3f))
        return 3
    }
    into[0] = UInt8(0xf0 | (code >> 18))
    into[1] = UInt8(0x80 | ((code >> 12) & 0x3f))
    into[2] = UInt8(0x80 | ((code >> 6) & 0x3f))
    into[3] = UInt8(0x80 | (code & 0x3f))
    4
}

/*
 * Text output over one Writer. The body writes the string's existing UTF-8
 * view, so nothing is copied first; a single rune uses four bytes of scratch.
 * There is no cross-call pending: every accepted byte belongs to the lower
 * layer when the call returns.
 *
 * Progress is this call's accepted bytes, so `writeLine` counts a body that
 * was accepted before the LF stopped. Faulted keeps `flush`/`close`/`abort`
 * available and never replays failed text.
 */
/**
 * 异步UTF-8 整写器，以目标已接受的字节计进度，不跨调用暂存文本。零进度的取消、超时或 Busy 可重试，其他文本传输失败使本层进入 Faulted，后续错误保留首次失败作为原因。同一包装器只允许一个普通操作在途。
 */
public class AsyncUtf8Writer<W> <: AsyncFlusher & AsyncResource where W <: AsyncWriter {
    let output: W
    let leaveOpen: Bool
    let clockValue: Clock
    let slot: CompositeResource
    let fault = TextFault()
    let scratch = Array<Byte>(4, repeat: 0)
    /* Set once the write direction ends; later writes are Closed(0). */
    let finished = AtomicBool(false)
    /* Set by accepted output, cleared by a successful lower flush. */
    var dirty = false

    /**
     * 把文本编码到指定字节输出，自动续写下层接受后的剩余部分。
     *
     * @param output 接收 UTF-8 编码字节的下层输出。
     * @param leaveOpen 是否在本层终结后保留下层，默认为 true；为 false 时向具备对应能力的下层传播终结。
     */
    public init(output: W, leaveOpen!: Bool = true) {
        this.output = output
        this.leaveOpen = leaveOpen
        this.clockValue = output.clock
        this.slot = CompositeResource(output.clock)
    }

    /**
     * 为本资源的绝对截止时间选择时钟域。
     *
     * @return 下层输出的时钟。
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
     * 按 UTF-8 整写字符串，不追加换行。
     *
     * @param text 按原样编码的正文，允许空串。
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 成功时确认整段文本已接受的操作。
     * @throws IOException 等待操作时报告：已关闭、文本层已故障、下层写入失败或零进展；transferred 为本次累计接受的 UTF-8 字节数；方向忙、取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域；下层返回无效的传输计数或失败进度。
     */
    public func write(text: String, options!: IOOptions = IOOptions()): Operation<Unit> {
        slot.start(options, Option<Unit>.None, { call => writeBody(call, text) }, admit: { => admitWrite() })
    }

    /**
     * 把单个码点编码为一至四个 UTF-8 字节并整写。
     *
     * @param value 待编码的 Unicode 码点。
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 成功时确认完整码点编码已接受的操作。
     * @throws IOException 等待操作时报告：已关闭、文本层已故障、下层写入失败或零进展；transferred 为本次累计接受的 UTF-8 字节数；方向忙、取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域；下层返回无效的传输计数或失败进度。
     */
    public func writeRune(value: Rune, options!: IOOptions = IOOptions()): Operation<Unit> {
        slot.start(options, Option<Unit>.None, { call =>
            /* The scratch stays alive because this instance does. */
            let size = encodeRuneInto(value, scratch)
            writeBytes(call, ByteView(scratch).slice(0, size))
        }, admit: { => admitWrite() })
    }

    /* Body and LF are submitted separately under one call and one progress. */
    /**
     * 先整写正文，再追加一个 LF；换行写入失败时进度仍包含已接受的正文。
     *
     * @param text 按原样编码的正文，允许空串。
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 成功时确认正文与 LF 均已接受的操作。
     * @throws IOException 等待操作时报告：已关闭、文本层已故障、下层写入失败或零进展；transferred 为本次累计接受的 UTF-8 字节数；方向忙、取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域；下层返回无效的传输计数或失败进度。
     */
    public func writeLine(text: String, options!: IOOptions = IOOptions()): Operation<Unit> {
        slot.start(options, Option<Unit>.None, { call => lineBody(call, text) }, admit: { => admitWrite() })
    }

    /**
     * 请求支持刷新的下层刷新，即使文本写入已进入 Faulted 也可调用。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 报告本次刷新是否成功的操作。
     * @throws IOException 等待操作时报告：文本层关闭或下层刷新失败，文本层进度为零；方向忙、取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func flush(options!: IOOptions = IOOptions()): Operation<Unit> {
        slot.start(options, Option<Unit>.None, { call =>
            if (finished.load()) {
                call.commit({ => () })
                return
            }
            call.check()
            fault.reset()
            if (let Some(lower) <- (output as AsyncFlusher)) {
                try {
                    lower.flush(options: call.options).await()
                } catch (error: IOException) {
                    throw fault.failed(error, call)
                }
                dirty = false
                call.commit({ => () })
                return
            }
            call.commit({ => () })
        }, admit: { => () })
    }

    /**
     * 等待在途操作退役，仍允许排空时提交输出，再完成释放；停止不免除清理。仅在 leaveOpen 为 false 且下层具备对应资源能力时关闭下层。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 直到资源终结并完成清理才结算的操作。
     * @throws IOException 等待操作时报告：关闭被停止、排空或下层关闭失败；关闭本身不累计下层传输进度。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func close(options!: IOOptions = IOOptions()): Operation<Unit> {
        slot.closeAsync(options, { call => drain(call) }, { call, aborting => release(call, aborting) })
    }

    /**
     * 停止在途文本操作并等待其退役，不再发起刷新。仅在 leaveOpen 为 false 且下层具备对应资源能力时中止下层。
     *
     * @return 等待中止清理和借用退役的操作，不能用 requestCancel 放弃释放。
     * @throws IOException 等待操作时报告：终结清理失败。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func abort(): Operation<Unit> { slot.abortAsync({ call, aborting => release(call, aborting) }) }

    private func admitWrite(): Unit {
        if (finished.load()) { throw IOException(IOErrorKind.Closed, 0) }
        fault.admit()
    }

    private func writeBody(call: CompositeCall, text: String): Unit {
        writeBytes(call, ByteView(text))
    }

    private func writeBytes(call: CompositeCall, bytes: ByteView): Unit {
        fault.reset()
        try {
            push(call, bytes)
            /* A stop between the last acceptance and this commit is a failure of
             * this call, so it keeps the accepted prefix instead of reporting 0. */
            call.commit({ => () })
        } catch (error: IOException) {
            throw fault.failed(error, call)
        }
    }

    private func lineBody(call: CompositeCall, text: String): Unit {
        fault.reset()
        try {
            push(call, ByteView(text))
            /* A literal's raw data, so no concatenation copy and no allocation. */
            push(call, ByteView("\n"))
            call.commit({ => () })
        } catch (error: IOException) {
            throw fault.failed(error, call)
        }
    }

    /*
     * Whole-view submission. Each iteration takes the unsent suffix, so a
     * short acceptance is continued and a zero acceptance is WriteZero. A
     * failing child already carries its own prefix; adding it once keeps this
     * layer's progress exact without a second count.
     */
    private func push(call: CompositeCall, view: ByteView): Unit {
        var offset: Int64 = 0
        while (offset < view.size) {
            call.check(transferred: fault.taken)
            let piece = view.slice(offset, view.size - offset)
            let accepted = try {
                output.write(piece, options: call.options).await()
            } catch (error: IOException) {
                requireToolPrefix(error.transferred, piece.size, "Writer")
                if (error.transferred > 0) { dirty = true }
                fault.taken += error.transferred
                throw IOException(error.kind, "", transferred: fault.taken, causes: [error])
            }
            if (accepted < 0 || accepted > piece.size) {
                throw IllegalStateException("Writer returned an invalid byte count")
            }
            if (accepted == 0) {
                throw IOException(IOErrorKind.WriteZero, "Writer accepted no bytes", transferred: fault.taken)
            }
            fault.taken += accepted
            dirty = true
            offset += accepted
        }
    }

    private func drain(call: CompositeCall): Unit {
        /* No accepted output means no drain obligation (§8.3 step 3). */
        if (!dirty) { return }
        if (let Some(lower) <- (output as AsyncFlusher)) {
            lower.flush(options: call.options).await()
            dirty = false
        }
    }

    func release(call: CompositeCall, aborting: Bool): Unit {
        if (leaveOpen) { return }
        if (let Some(resource) <- (output as AsyncResource)) {
            if (aborting) {
                /* Abort never becomes a draining close. */
                resource.abort().await()
            } else {
                call.closeChildAsync(resource)
            }
        }
    }
}

/**
 * 直接调用的UTF-8 整写器，以目标已接受的字节计进度，不跨调用暂存文本。零进度的取消、超时或 Busy 可重试，其他文本传输失败使本层进入 Faulted，后续错误保留首次失败作为原因。同一包装器只允许一个普通操作在途。
 */
public class DirectUtf8Writer<W> <: DirectFlusher & DirectResource where W <: DirectWriter {
    let output: W
    let leaveOpen: Bool
    let clockValue: Clock
    let slot: CompositeResource
    let fault = TextFault()
    let scratch = Array<Byte>(4, repeat: 0)
    let finished = AtomicBool(false)
    /* Set by accepted output, cleared by a successful lower flush. */
    var dirty = false

    /**
     * 把文本编码到指定字节输出，自动续写下层接受后的剩余部分。
     *
     * @param output 接收 UTF-8 编码字节的下层输出。
     * @param leaveOpen 是否在本层终结后保留下层，默认为 true；为 false 时向具备对应能力的下层传播终结。
     */
    public init(output: W, leaveOpen!: Bool = true) {
        this.output = output
        this.leaveOpen = leaveOpen
        this.clockValue = output.clock
        this.slot = CompositeResource(output.clock)
    }

    /**
     * 为本资源的绝对截止时间选择时钟域。
     *
     * @return 下层输出的时钟。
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
     * 按 UTF-8 整写字符串，不追加换行。
     *
     * @param text 按原样编码的正文，允许空串。
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @throws IOException 已关闭、文本层已故障、下层写入失败或零进展；transferred 为本次累计接受的 UTF-8 字节数；方向忙、取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域；下层返回无效的传输计数或失败进度。
     */
    public func write(text: String, options!: IOOptions = IOOptions()): Unit {
        slot.run(options, Option<Unit>.None, { call => writeBody(call, text) }, admit: { => admitWrite() })
    }

    /**
     * 把单个码点编码为一至四个 UTF-8 字节并整写。
     *
     * @param value 待编码的 Unicode 码点。
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @throws IOException 已关闭、文本层已故障、下层写入失败或零进展；transferred 为本次累计接受的 UTF-8 字节数；方向忙、取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域；下层返回无效的传输计数或失败进度。
     */
    public func writeRune(value: Rune, options!: IOOptions = IOOptions()): Unit {
        slot.run(options, Option<Unit>.None, { call =>
            let size = encodeRuneInto(value, scratch)
            writeBytes(call, ByteView(scratch).slice(0, size))
        }, admit: { => admitWrite() })
    }

    /**
     * 先整写正文，再追加一个 LF；换行写入失败时进度仍包含已接受的正文。
     *
     * @param text 按原样编码的正文，允许空串。
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @throws IOException 已关闭、文本层已故障、下层写入失败或零进展；transferred 为本次累计接受的 UTF-8 字节数；方向忙、取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域；下层返回无效的传输计数或失败进度。
     */
    public func writeLine(text: String, options!: IOOptions = IOOptions()): Unit {
        slot.run(options, Option<Unit>.None, { call => lineBody(call, text) }, admit: { => admitWrite() })
    }

    /**
     * 请求支持刷新的下层刷新，即使文本写入已进入 Faulted 也可调用。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @throws IOException 文本层关闭或下层刷新失败，文本层进度为零；方向忙、取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func flush(options!: IOOptions = IOOptions()): Unit {
        slot.run(options, Option<Unit>.None, { call =>
            if (finished.load()) {
                call.commit({ => () })
                return
            }
            call.check()
            fault.reset()
            if (let Some(lower) <- (output as DirectFlusher)) {
                try {
                    lower.flush(options: call.options)
                } catch (error: IOException) {
                    throw fault.failed(error, call)
                }
                dirty = false
            }
            call.commit({ => () })
        }, admit: { => () })
    }

    /**
     * 等待在途操作退役，仍允许排空时提交输出，再完成释放；停止不免除清理。仅在 leaveOpen 为 false 且下层具备对应资源能力时关闭下层。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @throws IOException 关闭被停止、排空或下层关闭失败；关闭本身不累计下层传输进度。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func close(options!: IOOptions = IOOptions()): Unit {
        slot.closeDirect(options, { call => drain(call) }, { call, aborting => release(call, aborting) })
    }

    /**
     * 停止在途文本操作并等待其退役，不再发起刷新。仅在 leaveOpen 为 false 且下层具备对应资源能力时中止下层。
     *
     * @throws IOException 终结清理失败。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func abort(): Unit { slot.abortDirect({ call, aborting => release(call, aborting) }) }

    private func admitWrite(): Unit {
        if (finished.load()) { throw IOException(IOErrorKind.Closed, 0) }
        fault.admit()
    }

    private func writeBody(call: CompositeCall, text: String): Unit {
        writeBytes(call, ByteView(text))
    }

    private func writeBytes(call: CompositeCall, bytes: ByteView): Unit {
        fault.reset()
        try {
            push(call, bytes)
            /* A stop between the last acceptance and this commit is a failure of
             * this call, so it keeps the accepted prefix instead of reporting 0. */
            call.commit({ => () })
        } catch (error: IOException) {
            throw fault.failed(error, call)
        }
    }

    private func lineBody(call: CompositeCall, text: String): Unit {
        fault.reset()
        try {
            push(call, ByteView(text))
            push(call, ByteView("\n"))
            /* Sealing inside this try keeps an accepted body's count on failure. */
            call.commit({ => () })
        } catch (error: IOException) {
            throw fault.failed(error, call)
        }
    }

    private func push(call: CompositeCall, view: ByteView): Unit {
        var offset: Int64 = 0
        while (offset < view.size) {
            call.check(transferred: fault.taken)
            let piece = view.slice(offset, view.size - offset)
            let accepted = try {
                output.write(piece, options: call.options)
            } catch (error: IOException) {
                requireToolPrefix(error.transferred, piece.size, "Writer")
                if (error.transferred > 0) { dirty = true }
                fault.taken += error.transferred
                throw IOException(error.kind, "", transferred: fault.taken, causes: [error])
            }
            if (accepted < 0 || accepted > piece.size) {
                throw IllegalStateException("Writer returned an invalid byte count")
            }
            if (accepted == 0) {
                throw IOException(IOErrorKind.WriteZero, "Writer accepted no bytes", transferred: fault.taken)
            }
            fault.taken += accepted
            dirty = true
            offset += accepted
        }
    }

    private func drain(call: CompositeCall): Unit {
        if (!dirty) { return }
        if (let Some(lower) <- (output as DirectFlusher)) {
            lower.flush(options: call.options)
            dirty = false
        }
    }

    func release(call: CompositeCall, aborting: Bool): Unit {
        if (leaveOpen) { return }
        if (let Some(resource) <- (output as DirectResource)) {
            if (aborting) {
                resource.abort()
            } else {
                call.closeChildDirect(resource)
            }
        }
    }
}

/*
 * Half-closing text output exists only when the lower writer can do it. The
 * text layer has no pending, so the top-level progress is 0 and the lower
 * layer's drain progress stays in `causes`; a failed attempt still ends this
 * direction instead of reopening it.
 */
/** 下层支持写半关闭时，允许单独结束 UTF-8 输出方向。 */
extend<W> AsyncUtf8Writer<W> <: AsyncWriteShutdown where W <: AsyncWriteShutdown {
    /**
     * 向下层请求写半关闭，一旦发起即使失败也不重新开放文本写入。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 报告写方向终结结果的操作，不代表整个资源已关闭。
     * @throws IOException 等待操作时报告：写槽忙、资源关闭或下层半关闭失败；文本层进度为零；请求被取消或超时。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func shutdownWrite(options!: IOOptions = IOOptions()): Operation<Unit> {
        slot.start(options, Option<Unit>.None, { call =>
            if (finished.load()) {
                call.commit({ => () })
                return
            }
            call.check()
            try {
                if (let Some(lower) <- (output as AsyncWriteShutdown)) {
                    /* The lower layer owns the real drain of already accepted bytes. */
                    lower.shutdownWrite(options: call.options).await()
                }
            } catch (error: IOException) {
                /* A stop or child failure still ends this direction, at 0 progress. */
                finished.store(true)
                throw call.failure(error, 0)
            } catch (error: Exception) {
                finished.store(true)
                throw error
            } catch (error: Error) {
                finished.store(true)
                throw error
            }
            finished.store(true)
            call.commit({ => () })
        }, admit: { => () })
    }
}

/** 下层支持写半关闭时，允许单独结束 UTF-8 输出方向。 */
extend<W> DirectUtf8Writer<W> <: DirectWriteShutdown where W <: DirectWriteShutdown {
    /**
     * 向下层请求写半关闭，一旦发起即使失败也不重新开放文本写入。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @throws IOException 写槽忙、资源关闭或下层半关闭失败；文本层进度为零；请求被取消或超时。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func shutdownWrite(options!: IOOptions = IOOptions()): Unit {
        slot.run(options, Option<Unit>.None, { call =>
            if (finished.load()) {
                call.commit({ => () })
                return
            }
            call.check()
            try {
                if (let Some(lower) <- (output as DirectWriteShutdown)) {
                    lower.shutdownWrite(options: call.options)
                }
            } catch (error: IOException) {
                finished.store(true)
                throw call.failure(error, 0)
            } catch (error: Exception) {
                finished.store(true)
                throw error
            } catch (error: Error) {
                finished.store(true)
                throw error
            }
            finished.store(true)
            call.commit({ => () })
        }, admit: { => () })
    }
}
