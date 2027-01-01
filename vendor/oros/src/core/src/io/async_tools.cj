package oros.io

import oros.bytes.{ByteBuffer, ByteView}
import oros.time.Clock

/*
 * Whole-transfer tools (async interfaces §4). Each public tool owns one
 * composition: the participating direction stays held for the whole call, every
 * child request inherits the same stop context, and the accounting loop is
 * written once. Async passes a closure that awaits the real child inside the
 * scoped continuation; Direct passes the inline call.
 */

/* A child count is either a short success or a program error, never negative. */
func requireToolCount(count: Int64, requested: Int64, side: String): Unit {
    if (count < 0 || count > requested) {
        throw IllegalStateException("${side} returned an invalid byte count")
    }
}

/* A failure's attached prefix must fit the request that produced it. */
func requireToolPrefix(transferred: Int64, requested: Int64, side: String): Unit {
    if (transferred < 0 || transferred > requested) {
        throw IllegalStateException("${side} reported an invalid byte count")
    }
}

/* Success is committed under the call gate; a latched stop keeps exact progress. */
func commitToolResult<T>(call: CompositeCall, transferred: Int64, value: T): T {
    try {
        return call.commit({ => value })
    } catch (error: IOException) {
        throw call.failure(error, transferred)
    }
}

func commitToolUnit(call: CompositeCall, transferred: Int64): Unit {
    try {
        call.commit({ => () })
    } catch (error: IOException) {
        throw call.failure(error, transferred)
    }
}

/*
 * Deadlines reach both endpoints, so a deadline needs one clock domain. This is
 * the composition preflight mirrored by the reader wrappers: it runs before any
 * composition state, so a foreign deadline changes no endpoint.
 */
func requireToolDomains(first: Clock, second: Clock, options: IOOptions): Unit {
    options.checkClock(first)
    options.checkClock(second)
}

/* ---- readExact ---- */

func runToolReadExact(call: CompositeCall, destination: Array<Byte>, read: (Array<Byte>) -> Int64): Unit {
    var done: Int64 = 0
    while (done < destination.size) {
        call.check(transferred: done)
        let target = destination[done..]
        let count = try {
            read(target)
        } catch (error: IOException) {
            requireToolPrefix(error.transferred, target.size, "Reader")
            throw call.settledChildFailure(error, done + error.transferred)
        }
        requireToolCount(count, target.size, "Reader")
        done += count
        if (count == 0) {
            throw call.failure(IOException(IOErrorKind.UnexpectedEof,
                "Source ended before the destination filled", transferred: done), done)
        }
    }
    commitToolUnit(call, done)
}

/**
 * 连续短读直至填满目标；目标为空时直接成功，不访问下层也不检查停止或截止时间。
 *
 * @param from 从当前位置继续读取的来源，调用方仍负责关闭。
 * @param destination 从下标零开始接收数据的可写数组，操作完成前不可复用或修改关联存储。
 * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
 * @return 成功时确认目标已填满的操作。
 * @throws IOException 等待操作时报告：提前遇到 EOF 报 UnexpectedEof；读取失败时 transferred 为累计填入字节数；请求取消或超时也会失败。
 * @throws IllegalArgumentException 非空请求的截止时间与端点时钟不同域。
 * @throws IllegalStateException 非空请求未处于已注册的任务作用域；下层返回无效的传输计数或失败进度。
 */
public func readExactAsync(from: AsyncReader, destination: Array<Byte>,
    options!: IOOptions = IOOptions()): Operation<Unit> {
    /* §4.2: an empty target is unconditional no-work success, no lower query. */
    if (destination.size == 0) { return Operation<Unit>.completed(()) }
    composeAsync(from.clock, options, { call =>
        runToolReadExact(call, destination, { target => from.read(target, options: call.options).await() })
    })
}

/**
 * 连续短读直至填满目标；目标为空时直接成功，不访问下层也不检查停止或截止时间。
 *
 * @param from 从当前位置继续读取的来源，调用方仍负责关闭。
 * @param destination 从下标零开始接收数据的可写数组，调用结束前不可并发复用。
 * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
 * @throws IOException 提前遇到 EOF 报 UnexpectedEof；读取失败时 transferred 为累计填入字节数；请求取消或超时也会失败。
 * @throws IllegalArgumentException 非空请求的截止时间与端点时钟不同域。
 * @throws IllegalStateException 非空请求未处于已注册的任务作用域；下层返回无效的传输计数或失败进度。
 */
public func readExactDirect(from: DirectReader, destination: Array<Byte>,
    options!: IOOptions = IOOptions()): Unit {
    /* §4.2: an empty target is unconditional no-work success, no lower query. */
    if (destination.size == 0) { return }
    composeDirect(from.clock, options, { call =>
        runToolReadExact(call, destination, { target => from.read(target, options: call.options) })
    })
}

/* ---- writeAll ---- */

func runToolWriteAll(call: CompositeCall, source: ByteView, write: (ByteView) -> Int64): Unit {
    var done: Int64 = 0
    while (done < source.size) {
        call.check(transferred: done)
        let remaining = source.slice(done, source.size - done)
        let count = try {
            write(remaining)
        } catch (error: IOException) {
            requireToolPrefix(error.transferred, remaining.size, "Writer")
            throw call.settledChildFailure(error, done + error.transferred)
        }
        requireToolCount(count, remaining.size, "Writer")
        if (count == 0) {
            throw call.failure(IOException(IOErrorKind.WriteZero, "Target accepted no bytes",
                transferred: done), done)
        }
        done += count
    }
    commitToolUnit(call, done)
}

/**
 * 从每次短写留下的后缀继续写到全部接受，不自动刷新。空源直接成功，不检查截止时间。
 *
 * @param to 接收字节的目标，调用方仍负责刷新和关闭。
 * @param source 要按顺序写入的只读字节视图，操作完成前不可复用或修改关联存储。
 * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
 * @return 成功时确认源字节已全部接受的操作。
 * @throws IOException 等待操作时报告：非空写零进展报 WriteZero；写入失败时 transferred 为累计接受量；请求取消或超时也会失败。
 * @throws IllegalArgumentException 非空请求的截止时间与端点时钟不同域。
 * @throws IllegalStateException 非空请求未处于已注册的任务作用域；下层返回无效的传输计数或失败进度。
 */
public func writeAllAsync(to: AsyncWriter, source: ByteView,
    options!: IOOptions = IOOptions()): Operation<Unit> {
    /* §4.3: an empty source is unconditional no-work success, no lower query. */
    if (source.size == 0) { return Operation<Unit>.completed(()) }
    composeAsync(to.clock, options, { call =>
        runToolWriteAll(call, source, { chunk => to.write(chunk, options: call.options).await() })
    })
}

/**
 * 从每次短写留下的后缀继续写到全部接受，不自动刷新。空源直接成功，不检查截止时间。
 *
 * @param to 接收字节的目标，调用方仍负责刷新和关闭。
 * @param source 要按顺序写入的只读字节视图，调用结束前不可并发复用。
 * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
 * @throws IOException 非空写零进展报 WriteZero；写入失败时 transferred 为累计接受量；请求取消或超时也会失败。
 * @throws IllegalArgumentException 非空请求的截止时间与端点时钟不同域。
 * @throws IllegalStateException 非空请求未处于已注册的任务作用域；下层返回无效的传输计数或失败进度。
 */
public func writeAllDirect(to: DirectWriter, source: ByteView,
    options!: IOOptions = IOOptions()): Unit {
    /* §4.3: an empty source is unconditional no-work success, no lower query. */
    if (source.size == 0) { return }
    composeDirect(to.clock, options, { call =>
        runToolWriteAll(call, source, { chunk => to.write(chunk, options: call.options) })
    })
}

/* ---- readToEnd ---- */

func readToEndRequestSize(call: CompositeCall, accumulated: Int64, remaining: Int64, chunkSize: Int64): Int64 {
    let want = boundedReadToEndSize(accumulated, remaining, chunkSize)
    if (want != 0) { return want }
    throw call.failure(IOException(IOErrorKind.LimitExceeded, "Source exceeds the requested limit",
        transferred: accumulated), accumulated)
}

func runToolReadToEnd(call: CompositeCall, maxBytes: Int64, read: (Array<Byte>) -> Int64): Array<Byte> {
    let out = ByteBuffer()
    let chunk = Array<Byte>(8192, repeat: 0)
    while (true) {
        let remaining = maxBytes - out.length
        let want = readToEndRequestSize(call, out.length, remaining, chunk.size)
        call.check(transferred: out.length)
        let target = chunk.slice(0, want)
        let count = try {
            read(target)
        } catch (error: IOException) {
            requireToolPrefix(error.transferred, want, "Reader")
            throw call.settledChildFailure(error, out.length + error.transferred)
        }
        requireToolCount(count, want, "Reader")
        if (count == 0) {
            return commitToolResult(call, out.length, out.takeArray())
        }
        if (count > remaining) {
            throw call.failure(IOException(IOErrorKind.LimitExceeded, "Source exceeds the requested limit",
                transferred: out.length + count), out.length + count)
        }
        out.append(ByteView(chunk).slice(0, count))
    }
    throw IllegalStateException("Unreachable readToEnd loop exit")
}

/**
 * 连续短读直到 EOF。恰到上限时最多再消费一个可表示的探测字节，超限不返回截断结果。下层失败时保留累计读取的字节数。
 *
 * @param from 从当前位置继续读取的来源，调用方仍负责关闭。
 * @param maxBytes 可接受的最大字节数，含边界；零仅允许空输入。
 * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
 * @return 已启动的操作，等待成功后得到调用方持有的完整字节数组，空输入得到空数组。
 * @throws IllegalArgumentException 字节上限为负；截止时间与所用时钟不在同一时间域。
 * @throws IOException 等待操作时报告：输入超限或读取进度无法继续表示时为 LimitExceeded，进度包含已取走的探测字节；下层 I/O 失败按累计读取量报告；请求取消或超时也会失败。
 * @throws IllegalStateException 调用未处于已注册的任务作用域；下层返回无效的传输计数或失败进度。
 */
public func readToEndAsync(from: AsyncReader, maxBytes: Int64,
    options!: IOOptions = IOOptions()): Operation<Array<Byte>> {
    if (maxBytes < 0) { throw IllegalArgumentException("Negative limit") }
    composeAsync(from.clock, options, { call =>
        runToolReadToEnd(call, maxBytes, { target => from.read(target, options: call.options).await() })
    })
}

/**
 * 连续短读直到 EOF。恰到上限时最多再消费一个可表示的探测字节，超限不返回截断结果。下层失败时保留累计读取的字节数。
 *
 * @param from 从当前位置继续读取的来源，调用方仍负责关闭。
 * @param maxBytes 可接受的最大字节数，含边界；零仅允许空输入。
 * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
 * @return 调用方持有的完整字节数组，空输入得到空数组。
 * @throws IllegalArgumentException 字节上限为负；截止时间与所用时钟不在同一时间域。
 * @throws IOException 输入超限或读取进度无法继续表示时为 LimitExceeded，进度包含已取走的探测字节；下层 I/O 失败按累计读取量报告；请求取消或超时也会失败。
 * @throws IllegalStateException 调用未处于已注册的任务作用域；下层返回无效的传输计数或失败进度。
 */
public func readToEndDirect(from: DirectReader, maxBytes: Int64,
    options!: IOOptions = IOOptions()): Array<Byte> {
    if (maxBytes < 0) { throw IllegalArgumentException("Negative limit") }
    composeDirect(from.clock, options, { call =>
        runToolReadToEnd(call, maxBytes, { target => from.read(target, options: call.options) })
    })
}

/* ---- copy ---- */

/*
 * The pending view is independent storage for a caller-owned buffer: the tool
 * copies the unaccepted suffix once and never touches that storage again. With
 * the default workspace the exception holds the tool's own array directly.
 */
func copyPendingView(buffer: Array<Byte>, start: Int64, end: Int64, callerOwned: Bool): ByteView {
    if (start >= end) { return ByteView(Array<Byte>()) }
    let view = ByteView(buffer).slice(start, end - start)
    if (callerOwned) { return ByteView(view.toArray()) }
    view
}

func copyFailureOf(call: CompositeCall, error: IOException, readBytes: Int64, writtenBytes: Int64,
    pending: ByteView): CopyException {
    let resolved = call.failure(error, writtenBytes)
    CopyException(resolved.kind, "Copy failed", readBytes: readBytes, writtenBytes: writtenBytes,
        pending: pending, causes: [resolved])
}

/* A stop seen by the tool itself: nothing is read-and-unwritten at that point. */
func copyStopOf(call: CompositeCall, code: Int32, written: Int64): CopyException {
    let kind = IOErrorKind.fromStatusCode(code)
    call.failure(IOException(kind, written), written)
    CopyException(kind, "Copy stopped", readBytes: written, writtenBytes: written,
        pending: ByteView(Array<Byte>()))
}

/* Reserve only the representable part of the next read, before touching the source. */
func copyReadTarget(call: CompositeCall, buffer: Array<Byte>, written: Int64): Array<Byte> {
    let room = Int64.Max - written
    if (room == 0) {
        throw copyFailureOf(call, IOException(IOErrorKind.LimitExceeded,
            "Copy progress cannot be represented"), Int64.Max, Int64.Max, ByteView.empty)
    }
    let want = if (buffer.size <= room) { buffer.size } else { room }
    buffer.slice(0, want)
}

func runToolCopy(call: CompositeCall, buffer: Array<Byte>, callerOwned: Bool,
    read: (Array<Byte>) -> Int64, write: (ByteView) -> Int64): Int64 {
    var written: Int64 = 0
    while (true) {
        let stopped = call.stopKind()
        if (stopped != 0) { throw copyStopOf(call, stopped, written) }
        let target = copyReadTarget(call, buffer, written)
        let want = target.size
        let count = try {
            read(target)
        } catch (error: IOException) {
            requireToolPrefix(error.transferred, want, "Reader")
            /*
             * A failing source read may still deliver a valid prefix. Those
             * bytes are read but unwritten; copy keeps them as pending and does
             * not write them itself.
             */
            throw copyFailureOf(call, error, written + error.transferred, written,
                copyPendingView(buffer, 0, error.transferred, callerOwned))
        }
        requireToolCount(count, want, "Reader")
        if (count == 0) {
            let completed = written
            try {
                return call.commit({ => completed })
            } catch (error: IOException) {
                throw copyFailureOf(call, error, completed, completed, ByteView(Array<Byte>()))
            }
        }
        var offset: Int64 = 0
        while (offset < count) {
            let stopped = call.stopKind()
            if (stopped != 0) {
                throw copyFailureOf(call, IOException(IOErrorKind.fromStatusCode(stopped), 0), written + count, written + offset,
                    copyPendingView(buffer, offset, count, callerOwned))
            }
            let accepted = try {
                write(ByteView(buffer).slice(offset, count - offset))
            } catch (error: IOException) {
                requireToolPrefix(error.transferred, count - offset, "Writer")
                throw copyFailureOf(call, error, written + count, written + offset + error.transferred,
                    copyPendingView(buffer, offset + error.transferred, count, callerOwned))
            }
            requireToolCount(accepted, count - offset, "Writer")
            if (accepted == 0) {
                throw copyFailureOf(call, IOException(IOErrorKind.WriteZero, "Target accepted no bytes"),
                    written + count, written + offset, copyPendingView(buffer, offset, count, callerOwned))
            }
            offset += accepted
        }
        written += count
    }
    throw IllegalStateException("Unreachable copy loop exit")
}

/**
 * 按块读取并把每块全部写出后再读下一块，直到 EOF；不刷新或关闭两端。使用私有的 8192 字节工作区，失败时保留未接受的后缀。两端须与所给截止时间同域，停止也按已读、已写分别结算。
 *
 * @param from 从当前位置继续读取的来源，调用方仍负责关闭。
 * @param to 接收字节的目标，调用方仍负责刷新和关闭。
 * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
 * @return 已启动的操作，等待成功后得到目标累计接受的字节数。
 * @throws CopyException 等待操作时报告：读写失败、非空写零进展或累计进度达到可表示上限而无法再探测 EOF；分别报告已读、已写和待写后缀。
 * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
 * @throws IllegalStateException 调用未处于已注册的任务作用域；下层返回无效的传输计数或失败进度。
 */
public func copyAsync(from: AsyncReader, to: AsyncWriter,
    options!: IOOptions = IOOptions()): Operation<Int64> {
    requireToolDomains(from.clock, to.clock, options)
    composeAsync(from.clock, options, { call =>
        let kind = call.stopKind()
        if (kind != 0) { throw copyStopOf(call, kind, 0) }
        runToolCopy(call, Array<Byte>(8192, repeat: 0), false,
            { target => from.read(target, options: call.options).await() },
            { chunk => to.write(chunk, options: call.options).await() })
    }, checkEntry: false)
}

/**
 * 按块读取并把每块全部写出后再读下一块，直到 EOF；不刷新或关闭两端。失败时待写后缀复制到独立存储。两端须与所给截止时间同域，停止也按已读、已写分别结算。
 *
 * @param from 从当前位置继续读取的来源，调用方仍负责关闭。
 * @param to 接收字节的目标，调用方仍负责刷新和关闭。
 * @param buffer 调用方独占提供的非空工作区，复制结束前不得复用。
 * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
 * @return 已启动的操作，等待成功后得到目标累计接受的字节数。
 * @throws CopyException 等待操作时报告：读写失败、非空写零进展或累计进度达到可表示上限而无法再探测 EOF；分别报告已读、已写和待写后缀。
 * @throws IllegalArgumentException 工作区为空；截止时间与所用时钟不在同一时间域。
 * @throws IllegalStateException 调用未处于已注册的任务作用域；下层返回无效的传输计数或失败进度。
 */
public func copyAsync(from: AsyncReader, to: AsyncWriter, buffer!: Array<Byte>,
    options!: IOOptions = IOOptions()): Operation<Int64> {
    if (buffer.size == 0) { throw IllegalArgumentException("Copy buffer must not be empty") }
    requireToolDomains(from.clock, to.clock, options)
    composeAsync(from.clock, options, { call =>
        runToolCopy(call, buffer, true,
            { target => from.read(target, options: call.options).await() },
            { chunk => to.write(chunk, options: call.options).await() })
    }, checkEntry: false)
}

/**
 * 按块读取并把每块全部写出后再读下一块，直到 EOF；不刷新或关闭两端。使用私有的 8192 字节工作区，失败时保留未接受的后缀。两端须与所给截止时间同域，停止也按已读、已写分别结算。
 *
 * @param from 从当前位置继续读取的来源，调用方仍负责关闭。
 * @param to 接收字节的目标，调用方仍负责刷新和关闭。
 * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
 * @return 目标累计接受的字节数。
 * @throws CopyException 读写失败、非空写零进展或累计进度达到可表示上限而无法再探测 EOF；分别报告已读、已写和待写后缀。
 * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
 * @throws IllegalStateException 调用未处于已注册的任务作用域；下层返回无效的传输计数或失败进度。
 */
public func copyDirect(from: DirectReader, to: DirectWriter,
    options!: IOOptions = IOOptions()): Int64 {
    requireToolDomains(from.clock, to.clock, options)
    composeDirect(from.clock, options, { call =>
        let kind = call.stopKind()
        if (kind != 0) { throw copyStopOf(call, kind, 0) }
        runToolCopy(call, Array<Byte>(8192, repeat: 0), false,
            { target => from.read(target, options: call.options) },
            { chunk => to.write(chunk, options: call.options) })
    }, checkEntry: false)
}

/**
 * 按块读取并把每块全部写出后再读下一块，直到 EOF；不刷新或关闭两端。失败时待写后缀复制到独立存储。两端须与所给截止时间同域，停止也按已读、已写分别结算。
 *
 * @param from 从当前位置继续读取的来源，调用方仍负责关闭。
 * @param to 接收字节的目标，调用方仍负责刷新和关闭。
 * @param buffer 调用方独占提供的非空工作区，复制结束前不得复用。
 * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
 * @return 目标累计接受的字节数。
 * @throws CopyException 读写失败、非空写零进展或累计进度达到可表示上限而无法再探测 EOF；分别报告已读、已写和待写后缀。
 * @throws IllegalArgumentException 工作区为空；截止时间与所用时钟不在同一时间域。
 * @throws IllegalStateException 调用未处于已注册的任务作用域；下层返回无效的传输计数或失败进度。
 */
public func copyDirect(from: DirectReader, to: DirectWriter, buffer!: Array<Byte>,
    options!: IOOptions = IOOptions()): Int64 {
    if (buffer.size == 0) { throw IllegalArgumentException("Copy buffer must not be empty") }
    requireToolDomains(from.clock, to.clock, options)
    composeDirect(from.clock, options, { call =>
        runToolCopy(call, buffer, true,
            { target => from.read(target, options: call.options) },
            { chunk => to.write(chunk, options: call.options) })
    }, checkEntry: false)
}

/* ---- remaining ---- */

func runToolRemaining(call: CompositeCall, length: () -> Int64, position: () -> Int64): Int64 {
    call.check()
    let total = try {
        length()
    } catch (error: IOException) {
        throw call.failure(error, 0)
    }
    call.check()
    let current = try {
        position()
    } catch (error: IOException) {
        throw call.failure(error, 0)
    }
    let value = if (total > current) { total - current } else { Int64(0) }
    commitToolResult(call, 0, value)
}

/**
 * 分别查询长度和位置，不定位也不读取内容。
 *
 * @param from 同时支持查询位置和长度的输入源。
 * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
 * @return 已启动的操作，等待成功后得到总长度减去逻辑位置，越尾时为零。
 * @throws IOException 等待操作时报告：下层长度或位置查询失败；请求取消或超时也会失败。
 * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
 * @throws IllegalStateException 调用未处于已注册的任务作用域。
 */
public func remainingAsync<R>(from: R, options!: IOOptions = IOOptions()): Operation<Int64>
    where R <: AsyncReader & AsyncSeekable & AsyncSized {
    composeAsync(from.clock, options, { call =>
        runToolRemaining(call,
            { => from.length(options: call.options).await() },
            { => from.position(options: call.options).await() })
    })
}

/**
 * 分别查询长度和位置，不定位也不读取内容。
 *
 * @param from 同时支持查询位置和长度的输入源。
 * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
 * @return 总长度减去逻辑位置，越尾时为零。
 * @throws IOException 下层长度或位置查询失败；请求取消或超时也会失败。
 * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
 * @throws IllegalStateException 调用未处于已注册的任务作用域。
 */
public func remainingDirect<R>(from: R, options!: IOOptions = IOOptions()): Int64
    where R <: DirectReader & DirectSeekable & DirectSized {
    composeDirect(from.clock, options, { call =>
        runToolRemaining(call,
            { => from.length(options: call.options) },
            { => from.position(options: call.options) })
    })
}
