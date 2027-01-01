package oros.io

import oros.bytes.ByteView
import oros.time.Clock
import std.sync.{AtomicBool, Monitor}

/*
 * The write-ahead state machine of interfaces §6.5, shared by both front ends.
 * `pending` is exactly the accepted prefix not yet handed to the output; a
 * partial lower acceptance removes only that prefix, so a retry never replays
 * the bytes the output already took.
 *
 * `gate` only guards instant queries against the slot holder's mutations; it is
 * never held across a wait.
 */
class BufferedWriteCache {
    let capacity: Int64
    private let gate = Monitor()
    private var storage: Array<Byte>
    private var begin: Int64 = 0
    private var end: Int64 = 0

    init(capacity: Int64) {
        if (capacity <= 0) { throw IllegalArgumentException("Invalid buffer capacity") }
        this.capacity = capacity
        this.storage = Array<Byte>(capacity, repeat: 0)
    }

    /* Instant query: no slot and no I/O. */
    prop pending: Int64 {
        get() { synchronized(gate) { end - begin } }
    }

    /* Close, abort, and a finished write direction keep nothing back. */
    func discard(): Unit {
        synchronized(gate) {
            begin = 0
            end = 0
            storage = Array<Byte>()
        }
    }

    /* Only the submitted prefix leaves the buffer; the rest must be retried. */
    func skip(count: Int64): Unit {
        synchronized(gate) {
            begin += count
            if (begin == end) { begin = 0; end = 0 }
        }
    }

    /* A seek success drops the submitted prefix but keeps the allocated cache. */
    func reset(): Unit {
        synchronized(gate) {
            begin = 0
            end = 0
        }
    }

    func pendingView(): ByteView {
        synchronized(gate) { ByteView(storage).slice(begin, end - begin) }
    }

    /*
     * Space for at least one more byte, compacting an already-drained head once
     * instead of waiting for the whole buffer to empty. False means the caller
     * must drain before appending.
     */
    func prepareRoom(): Bool {
        synchronized(gate) {
            if (end < capacity) {
                if (begin > 0) {
                    storage.copyTo(storage, begin, 0, end - begin)
                    end -= begin
                    begin = 0
                }
                return true
            }
            false
        }
    }

    func append(source: ByteView, offset: Int64, count: Int64): Unit {
        synchronized(gate) {
            source.slice(offset, count).copyTo(storage, destinationOffset: end)
            end += count
        }
    }

    func appendByte(value: Byte): Unit {
        synchronized(gate) {
            storage[end] = value
            end += 1
        }
    }
}

func validateTransfer(count: Int64, limit: Int64, message: String): Int64 {
    if (count < 0 || count > limit) { throw IllegalStateException(message) }
    count
}

/*
 * Hands pending bytes to the output until the buffer is empty or a lower call
 * fails. The returned count is this call's own submission progress; a lower
 * failure keeps its original cause and adds the already submitted prefix.
 * Sealing is the caller's decision: a public write/flush seals, a close drain
 * leaves its classification to the terminal policy.
 */
func bufferedDrain(call: CompositeCall, cache: BufferedWriteCache, write: (ByteView) -> Int64): Int64 {
    var sent: Int64 = 0
    var pending = cache.pendingView()
    while (pending.size > 0) {
        call.check(transferred: sent)
        var accepted: Int64 = 0
        try {
            accepted = write(pending)
        } catch (error: IOException) {
            let local = validateTransfer(error.transferred, pending.size,
                "Writer reported an invalid transferred count")
            sent += local
            cache.skip(local)
            throw IOException(error.kind, error.message, transferred: sent, causes: [error])
        }
        validateTransfer(accepted, pending.size, "Writer returned an invalid byte count")
        if (accepted == 0) {
            throw IOException(IOErrorKind.WriteZero, "Writer made no progress", transferred: sent)
        }
        sent += accepted
        cache.skip(accepted)
        pending = cache.pendingView()
    }
    sent
}

/*
 * One buffered append that arbitrates with a latched stop before touching the
 * buffer: a stop that won leaves the cache unchanged and is reported with the
 * bytes this call already accepted, so a retry never duplicates a byte.
 */
func bufferedAppend(call: CompositeCall, cache: BufferedWriteCache, source: ByteView, offset: Int64, count: Int64,
    accepted: Int64): Unit {
    try {
        call.step { cache.append(source, offset, count) }
    } catch (error: IOException) {
        throw call.failure(error, accepted)
    }
}

/*
 * One byte appended and the success sealed in the same gate: a stop that
 * latched first leaves the cache untouched at progress 0, and a byte that was
 * copied in cannot be turned into a cancellation afterwards.
 */
func bufferedCommitByte(call: CompositeCall, cache: BufferedWriteCache, value: Byte): Unit {
    try {
        call.commit { cache.appendByte(value) }
    } catch (error: IOException) {
        throw call.failure(error, 0)
    }
}

/* Success and a stop that latched first are arbitrated here, with progress. */
func bufferedCommit(call: CompositeCall, transferred: Int64): Unit {
    try {
        call.commit { () }
    } catch (error: IOException) {
        throw call.failure(error, transferred)
    }
}

/* §6.5: position is the lower cursor plus pending, without flushing. */
func bufferedWritePosition(call: CompositeCall, cache: BufferedWriteCache, physical: () -> Int64): Int64 {
    let base = physical()
    let pending = cache.pending
    call.commit { bufferedLogicalPosition(base, pending) }
}

private func bufferedLogicalPosition(base: Int64, pending: Int64): Int64 {
    if (base < 0 || pending > Int64.Max - base) { throw IOException(IOErrorKind.LimitExceeded, 0) }
    base + pending
}

/*
 * The seek order of §6.5: static checks, then a flush, then delegation. Only
 * statically decidable parameter errors promise no state change; the target of
 * Current is derived from the logical position before the flush, and an End
 * offset that turns out negative is reported after the flush already happened.
 */
func bufferedWriteSeek(call: CompositeCall, cache: BufferedWriteCache, from: SeekFrom, flushNow: () -> Int64,
    positionNow: () -> Int64, delegate: (SeekFrom) -> Int64): Int64 {
    match (from) {
        case Begin(_) =>
            flushNow()
            call.check()
            let result = delegate(from)
            cache.reset()
            call.seal()
            result
        case Current(offset) =>
            let base = positionNow()
            let pending = cache.pending
            if (base < 0 || pending > Int64.Max - base) { throw IOException(IOErrorKind.LimitExceeded, 0) }
            let logical = base + pending
            if (offset > 0 && logical > Int64.Max - offset) {
                throw IllegalArgumentException("Seek target exceeds the representable range")
            }
            if (offset < 0 && offset < -logical) {
                throw IllegalArgumentException("Negative seek target")
            }
            let target = logical + offset
            flushNow()
            call.check()
            let result = delegate(SeekFrom.Begin(target))
            cache.reset()
            call.seal()
            result
        case End(_) =>
            flushNow()
            call.check()
            let result = delegate(from)
            cache.reset()
            call.seal()
            result
    }
}

/**
 * 异步缓冲输出。小写入先复制到本层；达到容量的大块写入先提交旧数据再直写。刷新失败只保留尚未提交的后缀。同一包装器只允许一个普通操作在途。
 */
public class AsyncBufferedWriter<W> <: AsyncByteWriter & AsyncFlusher & AsyncResource where W <: AsyncWriter {
    let output: W
    let leaveOpen: Bool
    let cache: BufferedWriteCache
    let slot: CompositeResource
    /* Admission reads this before checking whether the finishing call still owns the slot. */
    private let finished = AtomicBool(false)
    /*
     * True once bytes were accepted below this layer and no later lower flush
     * confirmed them: submitted pending, or a large write passed straight
     * through. §8.3 drains "output this layer can still submit", which is
     * local pending or a lower layer holding unflushed bytes.
     */
    var lowerDirty = false

    /**
     * 为下层输出建立待提交缓冲区，接收数据不等于已向下层提交。
     *
     * @param output 接收待提交字节的下层输出。
     * @param capacity 缓冲区容量，单位为字节，默认为 8192。
     * @param leaveOpen 是否在本层终结后保留下层，默认为 true；为 false 时向具备对应能力的下层传播终结。
     * @throws IllegalArgumentException 容量不是正数。
     */
    public init(output: W, capacity!: Int64 = 8192, leaveOpen!: Bool = true) {
        this.output = output
        this.leaveOpen = leaveOpen
        this.cache = BufferedWriteCache(capacity)
        this.slot = CompositeResource(output.clock)
    }

    /**
     * 为本资源的绝对截止时间选择时钟域。
     *
     * @return 下层输出的时钟。
     */
    public prop clock: Clock {
        get() { output.clock }
    }

    /**
     * 查看本层已接受但未交给下层的数据量。
     *
     * @return 仍在本层等待提交的字节数，不含下层自己的缓存。
     */
    public prop bufferedBytes: Int64 {
        get() { cache.pending }
    }

    /**
     * 立即查询本资源的终结状态，不等待清理。
     *
     * @return 仅进入已关闭状态后为真；正在终结或仅半关闭时仍为假。
     */
    public func isClosed(): Bool { slot.isClosed() }

    /**
     * 把小块写入缓存，满时先提交待写数据。达到容量的大块先排空缓存再直接交给下层。
     *
     * @param source 要按顺序写入的只读字节视图，操作完成前不可复用或修改关联存储。
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 已启动的操作，等待成功后得到本层接受的字节数，允许短写；空请求返回零。
     * @throws IOException 等待操作时报告：写方向关闭、位置溢出或下层失败；进度只计本次新接受的字节，不含旧缓存；方向忙、取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域；下层返回无效的传输计数。
     */
    public func write(source: ByteView, options!: IOOptions = IOOptions()): Operation<Int64> {
        slot.start(options, if (source.size == 0) { Option<Int64>.Some(0) } else { Option<Int64>.None },
            { call => accept(call, source) }, admit: { => requireWritable() })
    }

    /**
     * 向缓存追加一个字节，已满时先提交待写数据。
     *
     * @param value 本次要写入的单个字节。
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 成功时确认接受一个字节的操作。
     * @throws IOException 等待操作时报告：写方向关闭、位置溢出或提交失败；排空旧缓存的进度不计为新字节；方向忙、取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func writeByte(value: Byte, options!: IOOptions = IOOptions()): Operation<Unit> {
        slot.start(options, Option<Unit>.None, { call =>
            ensureRange(call, 1)
            while (!cache.prepareRoom()) {
                drainInto(call, 0)
            }
            bufferedCommitByte(call, cache, value)
        }, admit: { => requireWritable() })
    }

    /**
     * 排空待写缓存，再在下层支持刷新时继续刷新；提交失败只保留未提交的后缀。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 报告本次刷新是否成功的操作。
     * @throws IOException 等待操作时报告：已关闭、非空排空零进展或下层失败；进度只计本次从本层提交的字节；方向忙、取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func flush(options!: IOOptions = IOOptions()): Operation<Unit> {
        slot.start(options, Option<Unit>.None, { call => flushInto(call) })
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
        slot.closeAsync(options, { call => drainOnly(call) }, { call, aborting => release(call, aborting) })
    }

    /**
     * 停止在途操作并等待其借用退役，不继续排空，丢弃本层缓存。仅在 leaveOpen 为 false 且下层具备对应资源能力时中止下层。
     *
     * @return 等待中止清理和借用退役的操作，不能用 requestCancel 放弃释放。
     * @throws IOException 等待操作时报告：终结清理失败。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func abort(): Operation<Unit> {
        slot.abortAsync({ call, aborting => release(call, aborting) })
    }

    /*
     * Endpoint of both shutdownWrite and close: only the write direction ends,
     * and any failure — including a program error — still ends it.
     */
    func endWrite(): Unit {
        lowerDirty = false
        cache.discard()
        finished.store(true)
    }

    /* Submit pending, then hand the lower half-close the same inherited context. */
    func shutdownInto(call: CompositeCall): Unit {
        if (finished.load()) {
            call.seal()
            return
        }
        var failure: Option<IOException> = None
        try {
            bufferedDrain(call, cache, { pending => output.write(pending, options: call.options).await() })
            /* A latched stop forbids starting the lower half-close (§2.5). */
            call.check()
            if (let Some(lower) <- (output as AsyncWriteShutdown)) {
                lower.shutdownWrite(options: call.options).await()
            }
        } catch (error: IOException) {
            failure = Some(error)
        } catch (error: Exception) {
            endWrite()
            throw error
        } catch (error: Error) {
            endWrite()
            throw error
        }
        /* Top-level progress is 0; a lower drain count only appears in causes. */
        endWrite()
        if (let Some(error) <- failure) {
            throw call.failure(IOException(error.kind, 0, causes: [error]), 0)
        }
        call.commit({ => () })
    }

    /* Small writes copy in; a full cache is drained first, nothing is replayed. */
    private func accept(call: CompositeCall, source: ByteView): Int64 {
        ensureRange(call, source.size)
        if (source.size >= cache.capacity) {
            if (cache.pending > 0) { drainInto(call, 0) }
            return writeDirect(call, source)
        }
        var accepted: Int64 = 0
        while (accepted < source.size) {
            if (!cache.prepareRoom()) { drainInto(call, accepted) }
            let room = cache.capacity - cache.pending
            let remaining = source.size - accepted
            let count = if (room < remaining) { room } else { remaining }
            bufferedAppend(call, cache, source, accepted, count, accepted)
            accepted += count
        }
        bufferedCommit(call, accepted)
        accepted
    }

    private func writeDirect(call: CompositeCall, source: ByteView): Int64 {
        call.check()
        let count = try {
            output.write(source, options: call.options).await()
        } catch (error: IOException) {
            if (error.transferred > 0 && error.transferred <= source.size) { lowerDirty = true }
            throw call.failure(error, validateTransfer(error.transferred, source.size,
                "Writer reported an invalid transferred count"))
        }
        let written = validateTransfer(count, source.size, "Writer returned an invalid byte count")
        if (written == 0) {
            throw call.failure(IOException(IOErrorKind.WriteZero, "Writer made no progress", transferred: 0), 0)
        }
        lowerDirty = true
        call.seal()
        written
    }

    /* A drain needed to make room reports only the new input as its progress. */
    private func drainInto(call: CompositeCall, accepted: Int64): Unit {
        try {
            bufferedDrain(call, cache, { pending => output.write(pending, options: call.options).await() })
        } catch (error: IOException) {
            if (error.transferred > 0) { lowerDirty = true }
            throw call.failure(error, accepted)
        }
        lowerDirty = true
    }

    private func flushInto(call: CompositeCall): Unit {
        if (finished.load()) {
            call.seal()
            return
        }
        let sent = try {
            bufferedDrain(call, cache, { pending => output.write(pending, options: call.options).await() })
        } catch (error: IOException) {
            if (error.transferred > 0) { lowerDirty = true }
            throw call.failure(error, error.transferred)
        }
        if (sent > 0) { lowerDirty = true }
        try {
            flushLower(call, sent)
        } catch (error: IOException) {
            throw call.failure(error, error.transferred)
        }
        bufferedCommit(call, sent)
    }

    /*
     * Close with drain permission. It submits only what this layer can still
     * hand over — local pending, or bytes a lower layer holds unflushed — so a
     * wrapper whose output is already clean does not flush the same sink twice.
     */
    private func drainOnly(call: CompositeCall): Unit {
        if (finished.load()) { return }
        let sent = if (cache.pending > 0) {
            let accepted = bufferedDrain(call, cache, { pending => output.write(pending, options: call.options).await() })
            lowerDirty = true
            accepted
        } else { Int64(0) }
        if (lowerDirty) { flushLower(call, sent) }
    }

    private func release(call: CompositeCall, aborting: Bool): Unit {
        endWrite()
        if (leaveOpen) { return }
        if (let Some(resource) <- (output as AsyncResource)) {
            if (aborting) {
                resource.abort().await()
            } else {
                call.closeChildAsync(resource)
            }
        }
    }

    private func requireWritable(): Unit {
        if (finished.load()) { throw IOException(IOErrorKind.Closed, 0) }
    }

    /*
     * Physical position plus pending must stay representable before a write is
     * accepted; only a seekable output can tell us the physical part.
     */
    private func ensureRange(call: CompositeCall, count: Int64): Unit {
        if (let Some(lower) <- (output as AsyncSeekable)) {
            call.check()
            let base = lower.position(options: call.options).await()
            let pending = cache.pending
            if (base < 0 || pending > Int64.Max - base || count > Int64.Max - (base + pending)) {
                throw call.failure(IOException(IOErrorKind.LimitExceeded, 0), 0)
            }
        }
    }

    /*
     * §6.5 flush order: submit this layer's pending, then propagate to a lower
     * flusher. A lower failure reports this layer's submission as progress and
     * keeps the lower cause; the caller decides whether that seals.
     */
    func flushLower(call: CompositeCall, sent: Int64): Unit {
        if (let Some(lower) <- (output as AsyncFlusher)) {
            call.check(transferred: sent)
            try {
                lower.flush(options: call.options).await()
            } catch (error: IOException) {
                /* Terminal drains still have to arbitrate a later abort. */
                throw IOException(error.kind, sent, nativeStatus: error.nativeStatus, causes: [error])
            }
        }
        lowerDirty = false
    }

    /* §6.5 seek: a flush failure leaves the cursor alone and reports 0 progress. */
    func drainForSeek(call: CompositeCall): Int64 {
        let sent = try {
            bufferedDrain(call, cache, { pending => output.write(pending, options: call.options).await() })
        } catch (error: IOException) {
            if (error.transferred > 0) { lowerDirty = true }
            throw call.failure(error, 0)
        }
        if (sent > 0) { lowerDirty = true }
        try {
            flushLower(call, sent)
        } catch (error: IOException) {
            throw call.failure(error, 0)
        }
        sent
    }
}

/** 下层可定位时，允许查询含待提交字节的位置并在刷新后定位。 */
extend<W> AsyncBufferedWriter<W> <: AsyncSeekable where W <: AsyncSeekable {
    /**
     * 查询已接受数据后的逻辑位置，不触发刷新。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 已启动的操作，等待成功后得到下层位置与待提交字节数之和。
     * @throws IOException 等待操作时报告：资源关闭或下层查询失败，或逻辑位置溢出；方向忙、取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func position(options!: IOOptions = IOOptions()): Operation<Int64> {
        slot.start(options, Option<Int64>.None, { call =>
            bufferedWritePosition(call, cache, { => output.position(options: call.options).await() })
        })
    }

    /**
     * 刷新后向下层定位，相对当前位置的偏移按刷新前逻辑位置计算。定位失败不回滚已完成的刷新。
     *
     * @param from 以起点、当前逻辑游标或末尾为基准的字节偏移。
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 已启动的操作，等待成功后得到成功后的绝对字节位置。
     * @throws IllegalArgumentException 目标为负或不可表示，动态越界在等待时报告；截止时间与时钟不同域时在调用点拒绝。
     * @throws IOException 等待操作时报告：资源关闭或下层定位失败，或定位前刷新失败；方向忙、取消或超时也会失败。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func seek(from: SeekFrom, options!: IOOptions = IOOptions()): Operation<Int64> {
        validateAbsoluteSeek(from)
        slot.start(options, Option<Int64>.None, { call =>
            bufferedWriteSeek(call, cache, from,
                { => drainForSeek(call) },
                { =>
                    let base = output.position(options: call.options).await()
                    call.check()
                    base
                },
                { target => output.seek(target, options: call.options).await() })
        })
    }
}

/** 下层同时支持定位与长度时，把缓冲输出对文件末尾的扩展计入逻辑长度。 */
extend<W> AsyncBufferedWriter<W> <: AsyncSized where W <: AsyncSeekable & AsyncSized {
    /**
     * 在不刷新的情况下计算待写数据对长度的影响。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 已启动的操作，等待成功后得到有待写数据时取下层长度和逻辑位置的较大值；仅越尾定位不扩展长度。
     * @throws IOException 等待操作时报告：资源关闭或下层查询失败，或逻辑位置溢出；方向忙、取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func length(options!: IOOptions = IOOptions()): Operation<Int64> {
        slot.start(options, Option<Int64>.None, { call =>
            let physical = output.length(options: call.options).await()
            if (cache.pending == 0) {
                call.commit { physical }
            } else {
                let base = output.position(options: call.options).await()
                call.commit {
                    let logical = bufferedLogicalPosition(base, cache.pending)
                    if (logical > physical) { logical } else { physical }
                }
            }
        })
    }
}

/* Half-close exists only when the lower writer can end its own direction. */
/** 下层支持写半关闭时，允许先提交缓存再结束写方向。 */
extend<W> AsyncBufferedWriter<W> <: AsyncWriteShutdown where W <: AsyncWriteShutdown {
    /**
     * 先提交待写数据再向下层半关闭。开始排空后即使失败也结束本层写方向并丢弃余量，不保证对端已见 EOF。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 报告写方向终结结果的操作，不代表整个资源已关闭。
     * @throws IOException 等待操作时报告：写槽忙、已关闭、排空或下层半关闭失败；本层进度为零，下层进度保留在原因中；请求被取消或超时。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func shutdownWrite(options!: IOOptions = IOOptions()): Operation<Unit> {
        slot.start(options, Option<Unit>.None, { call => shutdownInto(call) }, admit: { => () })
    }
}

/**
 * 直接调用的缓冲输出。小写入先复制到本层；达到容量的大块写入先提交旧数据再直写。刷新失败只保留尚未提交的后缀。同一包装器只允许一个普通操作在途。
 */
public class DirectBufferedWriter<W> <: DirectByteWriter & DirectFlusher & DirectResource where W <: DirectWriter {
    let output: W
    let leaveOpen: Bool
    let cache: BufferedWriteCache
    let slot: CompositeResource
    private let finished = AtomicBool(false)
    /* Same meaning as the async model: accepted below, not yet flushed below. */
    var lowerDirty = false

    /**
     * 为下层输出建立待提交缓冲区，接收数据不等于已向下层提交。
     *
     * @param output 接收待提交字节的下层输出。
     * @param capacity 缓冲区容量，单位为字节，默认为 8192。
     * @param leaveOpen 是否在本层终结后保留下层，默认为 true；为 false 时向具备对应能力的下层传播终结。
     * @throws IllegalArgumentException 容量不是正数。
     */
    public init(output: W, capacity!: Int64 = 8192, leaveOpen!: Bool = true) {
        this.output = output
        this.leaveOpen = leaveOpen
        this.cache = BufferedWriteCache(capacity)
        this.slot = CompositeResource(output.clock)
    }

    /**
     * 为本资源的绝对截止时间选择时钟域。
     *
     * @return 下层输出的时钟。
     */
    public prop clock: Clock {
        get() { output.clock }
    }

    /**
     * 查看本层已接受但未交给下层的数据量。
     *
     * @return 仍在本层等待提交的字节数，不含下层自己的缓存。
     */
    public prop bufferedBytes: Int64 {
        get() { cache.pending }
    }

    /**
     * 立即查询本资源的终结状态，不等待清理。
     *
     * @return 仅进入已关闭状态后为真；正在终结或仅半关闭时仍为假。
     */
    public func isClosed(): Bool { slot.isClosed() }

    /**
     * 把小块写入缓存，满时先提交待写数据。达到容量的大块先排空缓存再直接交给下层。
     *
     * @param source 要按顺序写入的只读字节视图，调用结束前不可并发复用。
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 本层接受的字节数，允许短写；空请求返回零。
     * @throws IOException 写方向关闭、位置溢出或下层失败；进度只计本次新接受的字节，不含旧缓存；方向忙、取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域；下层返回无效的传输计数。
     */
    public func write(source: ByteView, options!: IOOptions = IOOptions()): Int64 {
        slot.run(options, if (source.size == 0) { Option<Int64>.Some(0) } else { Option<Int64>.None },
            { call => accept(call, source) }, admit: { => requireWritable() })
    }

    /**
     * 向缓存追加一个字节，已满时先提交待写数据。
     *
     * @param value 本次要写入的单个字节。
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @throws IOException 写方向关闭、位置溢出或提交失败；排空旧缓存的进度不计为新字节；方向忙、取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func writeByte(value: Byte, options!: IOOptions = IOOptions()): Unit {
        slot.run(options, Option<Unit>.None, { call =>
            ensureRange(call, 1)
            while (!cache.prepareRoom()) {
                drainInto(call, 0)
            }
            bufferedCommitByte(call, cache, value)
        }, admit: { => requireWritable() })
    }

    /**
     * 排空待写缓存，再在下层支持刷新时继续刷新；提交失败只保留未提交的后缀。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @throws IOException 已关闭、非空排空零进展或下层失败；进度只计本次从本层提交的字节；方向忙、取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func flush(options!: IOOptions = IOOptions()): Unit {
        slot.run(options, Option<Unit>.None, { call => flushInto(call) })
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
        slot.closeDirect(options, { call => drainOnly(call) }, { call, aborting => release(call, aborting) })
    }

    /**
     * 停止在途操作并等待其借用退役，不继续排空，丢弃本层缓存。仅在 leaveOpen 为 false 且下层具备对应资源能力时中止下层。
     *
     * @throws IOException 终结清理失败。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func abort(): Unit {
        slot.abortDirect({ call, aborting => release(call, aborting) })
    }

    func endWrite(): Unit {
        lowerDirty = false
        cache.discard()
        finished.store(true)
    }

    func shutdownInto(call: CompositeCall): Unit {
        if (finished.load()) {
            call.seal()
            return
        }
        var failure: Option<IOException> = None
        try {
            bufferedDrain(call, cache, { pending => output.write(pending, options: call.options) })
            call.check()
            if (let Some(lower) <- (output as DirectWriteShutdown)) {
                lower.shutdownWrite(options: call.options)
            }
        } catch (error: IOException) {
            failure = Some(error)
        } catch (error: Exception) {
            endWrite()
            throw error
        } catch (error: Error) {
            endWrite()
            throw error
        }
        endWrite()
        if (let Some(error) <- failure) {
            throw call.failure(IOException(error.kind, 0, causes: [error]), 0)
        }
        call.commit({ => () })
    }

    private func accept(call: CompositeCall, source: ByteView): Int64 {
        ensureRange(call, source.size)
        if (source.size >= cache.capacity) {
            if (cache.pending > 0) { drainInto(call, 0) }
            return writeDirect(call, source)
        }
        var accepted: Int64 = 0
        while (accepted < source.size) {
            if (!cache.prepareRoom()) { drainInto(call, accepted) }
            let room = cache.capacity - cache.pending
            let remaining = source.size - accepted
            let count = if (room < remaining) { room } else { remaining }
            bufferedAppend(call, cache, source, accepted, count, accepted)
            accepted += count
        }
        bufferedCommit(call, accepted)
        accepted
    }

    private func writeDirect(call: CompositeCall, source: ByteView): Int64 {
        call.check()
        let count = try {
            output.write(source, options: call.options)
        } catch (error: IOException) {
            if (error.transferred > 0 && error.transferred <= source.size) { lowerDirty = true }
            throw call.failure(error, validateTransfer(error.transferred, source.size,
                "Writer reported an invalid transferred count"))
        }
        let written = validateTransfer(count, source.size, "Writer returned an invalid byte count")
        if (written == 0) {
            throw call.failure(IOException(IOErrorKind.WriteZero, "Writer made no progress", transferred: 0), 0)
        }
        lowerDirty = true
        call.seal()
        written
    }

    private func drainInto(call: CompositeCall, accepted: Int64): Unit {
        try {
            bufferedDrain(call, cache, { pending => output.write(pending, options: call.options) })
        } catch (error: IOException) {
            if (error.transferred > 0) { lowerDirty = true }
            throw call.failure(error, accepted)
        }
        lowerDirty = true
    }

    func flushLower(call: CompositeCall, sent: Int64): Unit {
        if (let Some(lower) <- (output as DirectFlusher)) {
            call.check(transferred: sent)
            try {
                lower.flush(options: call.options)
            } catch (error: IOException) {
                /* Terminal drains still have to arbitrate a later abort. */
                throw IOException(error.kind, sent, nativeStatus: error.nativeStatus, causes: [error])
            }
        }
        lowerDirty = false
    }

    private func flushInto(call: CompositeCall): Unit {
        if (finished.load()) {
            call.seal()
            return
        }
        let sent = try {
            bufferedDrain(call, cache, { pending => output.write(pending, options: call.options) })
        } catch (error: IOException) {
            if (error.transferred > 0) { lowerDirty = true }
            throw call.failure(error, error.transferred)
        }
        if (sent > 0) { lowerDirty = true }
        try {
            flushLower(call, sent)
        } catch (error: IOException) {
            throw call.failure(error, error.transferred)
        }
        bufferedCommit(call, sent)
    }

    private func drainOnly(call: CompositeCall): Unit {
        if (finished.load()) { return }
        let sent = if (cache.pending > 0) {
            let accepted = bufferedDrain(call, cache, { pending => output.write(pending, options: call.options) })
            lowerDirty = true
            accepted
        } else { Int64(0) }
        if (lowerDirty) { flushLower(call, sent) }
    }

    private func release(call: CompositeCall, aborting: Bool): Unit {
        endWrite()
        if (leaveOpen) { return }
        if (let Some(resource) <- (output as DirectResource)) {
            if (aborting) {
                resource.abort()
            } else {
                call.closeChildDirect(resource)
            }
        }
    }

    private func requireWritable(): Unit {
        if (finished.load()) { throw IOException(IOErrorKind.Closed, 0) }
    }

    private func ensureRange(call: CompositeCall, count: Int64): Unit {
        if (let Some(lower) <- (output as DirectSeekable)) {
            call.check()
            let base = lower.position(options: call.options)
            let pending = cache.pending
            if (base < 0 || pending > Int64.Max - base || count > Int64.Max - (base + pending)) {
                throw call.failure(IOException(IOErrorKind.LimitExceeded, 0), 0)
            }
        }
    }

    func drainForSeek(call: CompositeCall): Int64 {
        let sent = try {
            bufferedDrain(call, cache, { pending => output.write(pending, options: call.options) })
        } catch (error: IOException) {
            if (error.transferred > 0) { lowerDirty = true }
            throw call.failure(error, 0)
        }
        if (sent > 0) { lowerDirty = true }
        try {
            flushLower(call, sent)
        } catch (error: IOException) {
            throw call.failure(error, 0)
        }
        sent
    }
}

/** 下层可定位时，允许查询含待提交字节的位置并在刷新后定位。 */
extend<W> DirectBufferedWriter<W> <: DirectSeekable where W <: DirectSeekable {
    /**
     * 查询已接受数据后的逻辑位置，不触发刷新。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 下层位置与待提交字节数之和。
     * @throws IOException 资源关闭或下层查询失败，或逻辑位置溢出；方向忙、取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func position(options!: IOOptions = IOOptions()): Int64 {
        slot.run(options, Option<Int64>.None, { call =>
            bufferedWritePosition(call, cache, { => output.position(options: call.options) })
        })
    }

    /**
     * 刷新后向下层定位，相对当前位置的偏移按刷新前逻辑位置计算。定位失败不回滚已完成的刷新。
     *
     * @param from 以起点、当前逻辑游标或末尾为基准的字节偏移。
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 成功后的绝对字节位置。
     * @throws IllegalArgumentException 目标位置为负或超出可表示范围；截止时间与所用时钟不在同一时间域。
     * @throws IOException 资源关闭或下层定位失败，或定位前刷新失败；方向忙、取消或超时也会失败。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func seek(from: SeekFrom, options!: IOOptions = IOOptions()): Int64 {
        validateAbsoluteSeek(from)
        slot.run(options, Option<Int64>.None, { call =>
            bufferedWriteSeek(call, cache, from,
                { => drainForSeek(call) },
                { =>
                    let base = output.position(options: call.options)
                    call.check()
                    base
                },
                { target => output.seek(target, options: call.options) })
        })
    }
}

/** 下层同时支持定位与长度时，把缓冲输出对文件末尾的扩展计入逻辑长度。 */
extend<W> DirectBufferedWriter<W> <: DirectSized where W <: DirectSeekable & DirectSized {
    /**
     * 在不刷新的情况下计算待写数据对长度的影响。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 有待写数据时取下层长度和逻辑位置的较大值；仅越尾定位不扩展长度。
     * @throws IOException 资源关闭或下层查询失败，或逻辑位置溢出；方向忙、取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func length(options!: IOOptions = IOOptions()): Int64 {
        slot.run(options, Option<Int64>.None, { call =>
            let physical = output.length(options: call.options)
            if (cache.pending == 0) {
                call.commit { physical }
            } else {
                let base = output.position(options: call.options)
                call.commit {
                    let logical = bufferedLogicalPosition(base, cache.pending)
                    if (logical > physical) { logical } else { physical }
                }
            }
        })
    }
}

/** 下层支持写半关闭时，允许先提交缓存再结束写方向。 */
extend<W> DirectBufferedWriter<W> <: DirectWriteShutdown where W <: DirectWriteShutdown {
    /**
     * 先提交待写数据再向下层半关闭。开始排空后即使失败也结束本层写方向并丢弃余量，不保证对端已见 EOF。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @throws IOException 写槽忙、已关闭、排空或下层半关闭失败；本层进度为零，下层进度保留在原因中；请求被取消或超时。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func shutdownWrite(options!: IOOptions = IOOptions()): Unit {
        slot.run(options, Option<Unit>.None, { call => shutdownInto(call) }, admit: { => () })
    }
}
