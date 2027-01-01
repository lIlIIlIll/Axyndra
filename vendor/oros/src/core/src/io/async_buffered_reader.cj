package oros.io

import oros.bytes.ByteView
import oros.time.Clock
import std.sync.Monitor

/*
 * The read-ahead state machine of interfaces §3.16/§6.4, shared verbatim by
 * both front ends. It owns the only copy of the n/E rules: data first, a
 * deferred failure reported once, a zero-progress failure reported at once,
 * and a stop that won the fill reported at once while the bytes it already
 * obtained stay cached for the next token.
 *
 * Every mutation happens while the owning call holds this wrapper's slot, so
 * `gate` only serialises the instant queries against them. It is never held
 * across a wait.
 */
class BufferedReadCache {
    let capacity: Int64
    private let gate = Monitor()
    private var storage: Array<Byte>
    private var begin: Int64 = 0
    private var end: Int64 = 0
    private var pending: Option<IOException> = None

    init(capacity: Int64) {
        if (capacity <= 0) { throw IllegalArgumentException("Invalid buffer capacity") }
        this.capacity = capacity
        this.storage = Array<Byte>(capacity, repeat: 0)
    }

    /* Instant query: no slot, no I/O, and 0 once the wrapper has no cache. */
    prop buffered: Int64 {
        get() { synchronized(gate) { end - begin } }
    }

    /* Close/abort: neither a byte nor a deferred failure outlives the wrapper. */
    func discard(): Unit {
        synchronized(gate) {
            begin = 0
            end = 0
            pending = None
            storage = Array<Byte>()
        }
    }

    /* A success inside the cache moves the cursor and clears the deferred failure. */
    func skip(delta: Int64): Unit {
        synchronized(gate) {
            begin += delta
            if (begin == end) { begin = 0; end = 0 }
            pending = None
        }
    }

    /* A delegated seek success owns the whole cache: bytes and failure go. */
    func clear(): Unit {
        synchronized(gate) {
            begin = 0
            end = 0
            pending = None
        }
    }

    /* Positive consume shares the read slot; the static range is all-or-nothing. */
    func consume(count: Int64): Unit {
        if (count == 0) { return }
        synchronized(gate) {
            if (count > end - begin) { throw IllegalArgumentException("Consume past the exposed interval") }
            begin += count
            if (begin == end) { begin = 0; end = 0 }
        }
    }

    /*
     * Non-empty read. The cache is delivered first and its delivery commits in
     * one short critical section; only an empty cache reaches the deferred
     * failure, the direct path, or a batch fill, in that order.
     */
    func read(call: CompositeCall, destination: Array<Byte>, fill: (Array<Byte>) -> Int64): Int64 {
        if (buffered > 0) { return deliver(call, destination) }
        if (pending.isSome()) { throw deferredError(call) }
        if (destination.size >= capacity) { return direct(call, destination, fill) }
        if (batch(call, fill) == 0) { return call.commit { 0 } }
        deliver(call, destination)
    }

    func peek(call: CompositeCall, fill: (Array<Byte>) -> Int64): ByteView {
        if (buffered > 0) { return call.commit { view() } }
        if (pending.isSome()) { throw deferredError(call) }
        if (batch(call, fill) == 0) { return call.commit { ByteView.empty } }
        call.commit { view() }
    }

    func readByte(call: CompositeCall, fill: (Array<Byte>) -> Int64): Option<Byte> {
        if (buffered == 0) {
            if (pending.isSome()) { throw deferredError(call) }
            if (batch(call, fill) == 0) {
                call.commit { () }
                return None
            }
        }
        call.commit {
            synchronized(gate) {
                let value = storage[begin]
                begin += 1
                if (begin == end) { begin = 0; end = 0 }
                Some(value)
            }
        }
    }

    private func view(): ByteView {
        synchronized(gate) { ByteView(storage).slice(begin, end - begin) }
    }

    private func deliver(call: CompositeCall, destination: Array<Byte>): Int64 {
        call.commit {
            synchronized(gate) {
                let available = end - begin
                let count = if (destination.size < available) { destination.size } else { available }
                ByteView(storage).slice(begin, count).copyTo(destination)
                begin += count
                if (begin == end) { begin = 0; end = 0 }
                count
            }
        }
    }

    /*
     * Cache-empty read straight into the caller's array. The child's own result
     * is the only transfer of this call, so its committed success stands and its
     * failure keeps the exact prefix it reported.
     */
    private func direct(call: CompositeCall, destination: Array<Byte>, fill: (Array<Byte>) -> Int64): Int64 {
        let count = try {
            fill(destination)
        } catch (error: IOException) {
            if (error.transferred < 0 || error.transferred > destination.size) {
                throw IllegalStateException("Reader reported an invalid transferred count")
            }
            throw call.failure(error, error.transferred)
        }
        let written = validate(count, destination.size)
        call.seal()
        written
    }

    /*
     * One batch fill. `k > 0` keeps the bytes and, for an ordinary failure,
     * defers the failure; a stop class is reported now and sets nothing, so the
     * bytes are delivered under the next token. `k == 0` fails this call.
     */
    private func batch(call: CompositeCall, fill: (Array<Byte>) -> Int64): Int64 {
        let target = synchronized(gate) { storage }
        try {
            let count = fill(target)
            let accepted = validate(count, capacity)
            synchronized(gate) {
                begin = 0
                end = accepted
            }
            accepted
        } catch (error: IOException) {
            let count = error.transferred
            if (count < 0 || count > capacity) {
                throw IllegalStateException("Reader reported an invalid transferred count")
            }
            if (count == 0) { throw call.failure(error, 0) }
            let stopped = error.kind == IOErrorKind.Cancelled || error.kind == IOErrorKind.TimedOut
            synchronized(gate) {
                begin = 0
                end = count
                pending = if (stopped) { None } else { Some(error) }
            }
            if (stopped) { throw call.failure(error, 0) }
            count
        }
    }

    private func validate(count: Int64, limit: Int64): Int64 {
        if (count < 0 || count > limit) { throw IllegalStateException("Reader returned an invalid byte count") }
        count
    }

    /*
     * `E` is reported exactly once, with top-level progress 0 and its original
     * cause. The stop test and the pop share one gate: a stop that latched
     * first must fail this call while leaving `E` for the next token, and a pop
     * that won must not be turned into a cancellation afterwards.
     */
    private func deferredError(call: CompositeCall): IOException {
        try {
            call.commit {
                synchronized(gate) {
                    let error = pending.getOrThrow()
                    let reported = IOException(error.kind, 0, causes: [error])
                    pending = None
                    reported
                }
            }
        } catch (error: IOException) {
            throw call.failure(error, 0)
        }
    }
}

/*
 * §6.4 seek shared by both front ends, including the §3.6 arbitration: the
 * lower seek owns the outcome once issued, so a stop that latched while it was
 * pending cannot turn the child's committed success into a failure. What this
 * layer must change (empty cache, no deferred failure) is then applied without
 * waiting, allocating or failing.
 */
func bufferedSeek(call: CompositeCall, cache: BufferedReadCache, from: SeekFrom,
    physical: () -> Int64, delegate: (SeekFrom) -> Int64): Int64 {
    call.check()
    match (from) {
        case Begin(offset) =>
            let unread = cache.buffered
            let base = physical()
            let logical = base - unread
            if (offset >= logical && offset <= base) {
                return call.commit {
                    cache.skip(offset - logical)
                    offset
                }
            }
            call.check()
            let result = delegate(from)
            cache.clear()
            call.seal()
            result
        case Current(offset) =>
            let unread = cache.buffered
            let base = physical()
            let logical = base - unread
            if (offset >= 0 && offset <= unread) {
                return call.commit {
                    cache.skip(offset)
                    logical + offset
                }
            }
            if (offset < Int64.Min + unread) {
                throw IllegalArgumentException("Seek target beyond the representable range")
            }
            call.check()
            let result = delegate(SeekFrom.Current(offset - unread))
            cache.clear()
            call.seal()
            result
        case End(_) =>
            call.check()
            let result = delegate(from)
            cache.clear()
            call.seal()
            result
    }
}

/* `position` reports the shared cursor without consuming or emptying the cache. */
func bufferedPosition(call: CompositeCall, cache: BufferedReadCache, physical: () -> Int64): Int64 {
    call.check()
    let base = physical()
    call.commit { base - cache.buffered }
}

/**
 * 异步预读包装器。填充缓存时若下层失败并交付了字节，先提供这批数据，再以零进度报告延迟失败；取消或超时立即报告，已预读的前缀保留给下一次调用。同一包装器只允许一个普通操作在途。
 */
public class AsyncBufferedReader<R> <: AsyncBufferedRead & AsyncResource where R <: AsyncReader {
    let input: R
    private let leaveOpen: Bool
    let cache: BufferedReadCache
    let slot: CompositeResource

    /**
     * 为下层输入分配预读区，逻辑位置扣除尚未消费的预读量。
     *
     * @param input 提供后续字节的下层输入，沿用其当前位置。
     * @param capacity 缓冲区容量，单位为字节，默认为 8192。
     * @param leaveOpen 是否在本层终结后保留下层，默认为 true；为 false 时向具备对应能力的下层传播终结。
     * @throws IllegalArgumentException 容量不是正数。
     */
    public init(input: R, capacity!: Int64 = 8192, leaveOpen!: Bool = true) {
        this.input = input
        this.leaveOpen = leaveOpen
        this.cache = BufferedReadCache(capacity)
        this.slot = CompositeResource(input.clock)
    }

    /**
     * 为本资源的绝对截止时间选择时钟域。
     *
     * @return 下层输入的时钟。
     */
    public prop clock: Clock {
        get() { input.clock }
    }

    /**
     * 查看无需再次读取下层即可消费的数据量。
     *
     * @return 已预读但尚未消费的字节数。
     */
    public prop bufferedBytes: Int64 {
        get() { cache.buffered }
    }

    /**
     * 立即查询本资源的终结状态，不等待清理。
     *
     * @return 仅进入已关闭状态后为真；正在终结或仅半关闭时仍为假。
     */
    public func isClosed(): Bool { slot.isClosed() }

    /**
     * 先交付现有缓存，不为填满目标而继续等待。缓存为空时，目标达到缓冲容量则直读，否则最多预读一批。
     *
     * @param destination 从下标零开始接收数据的可写数组，操作完成前不可复用或修改关联存储。
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 已启动的操作，等待成功后得到实际交付的字节数；非空请求返回零表示本次遇到 EOF，空请求的零不能判断 EOF。
     * @throws IOException 等待操作时报告：已关闭、下层读取失败或先前预读的延迟错误；直读失败保留已交付前缀；方向忙、取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域；下层返回无效的传输计数。
     */
    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Operation<Int64> {
        slot.start(options, if (destination.size == 0) { Option<Int64>.Some(0) } else { Option<Int64>.None },
            { call => cache.read(call, destination, { target => input.read(target, options: call.options).await() }) })
    }

    /**
     * 不推进逻辑游标；缓存为空时最多预读一批，已有缓存时直接借出。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 已启动的操作，等待成功后得到临时只读视图，当前 EOF 时为空；须在再次读取、预览、正数消费、定位、存储变更或关闭前使用或复制。
     * @throws IOException 等待操作时报告：读端已关闭、预读失败或缓存耗尽后遇到延迟错误；方向忙、取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func peek(options!: IOOptions = IOOptions()): Operation<ByteView> {
        slot.start(options, Option<ByteView>.None,
            { call => cache.peek(call, { target => input.read(target, options: call.options).await() }) })
    }

    /**
     * 从缓存取走一个字节，没有缓存时先尝试填充。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 已启动的操作，等待成功后得到读到的字节，当前 EOF 时为 None。
     * @throws IOException 等待操作时报告：读端关闭、填充失败或遇到缓存后的延迟错误；方向忙、取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func readByte(options!: IOOptions = IOOptions()): Operation<Option<Byte>> {
        slot.start(options, Option<Option<Byte>>.None,
            { call => cache.readByte(call, { target => input.read(target, options: call.options).await() }) })
    }

    /* Closed and the parameter check come first; only a positive count takes the slot. */
    /**
     * 立即消费当前连续可读区的前缀，不向下层补读。零字节消费不使视图失效。
     *
     * @param count 从可读区起点跳过的字节数。
     * @throws IllegalArgumentException 数量为负或超过当前连续可读字节数。
     * @throws IOException 输入已关闭或读槽正忙。
     */
    public func consume(count: Int64): Unit {
        requireNonnegative(count, "consume")
        if (count == 0) {
            slot.immediate(Option<Unit>.Some(()), { => () })
            return
        }
        slot.immediate(Option<Unit>.None, { => cache.consume(count) })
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
     * 停止在途操作并等待其借用退役，不继续排空，丢弃本层缓存。仅在 leaveOpen 为 false 且下层具备对应资源能力时中止下层。
     *
     * @return 等待中止清理和借用退役的操作，不能用 requestCancel 放弃释放。
     * @throws IOException 等待操作时报告：终结清理失败。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func abort(): Operation<Unit> {
        slot.abortAsync({ call, aborting => release(call, aborting) })
    }

    /* An owned input is released once; the cache never outlives the wrapper. */
    private func release(call: CompositeCall, aborting: Bool): Unit {
        try {
            if (!leaveOpen) {
                if (let Some(resource) <- (input as AsyncResource)) {
                    if (aborting) {
                        resource.abort().await()
                    } else {
                        call.closeChildAsync(resource)
                    }
                }
            }
        } finally {
            cache.discard()
        }
    }
}

/** 下层可定位时，允许以扣除未读缓存后的逻辑位置为基准定位。 */
extend<R> AsyncBufferedReader<R> <: AsyncSeekable where R <: AsyncSeekable {
    /**
     * 查询下一字节的逻辑位置，不清空预读缓存。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 已启动的操作，等待成功后得到下层位置减去未消费的预读字节数。
     * @throws IOException 等待操作时报告：资源关闭或下层查询失败；方向忙、取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func position(options!: IOOptions = IOOptions()): Operation<Int64> {
        slot.start(options, Option<Int64>.None, { call =>
            bufferedPosition(call, cache, { => input.position(options: call.options).await() })
        })
    }

    /**
     * 按逻辑位置定位，向前移动可直接消费预读区；成功后清除延迟失败，向下层定位成功后清空旧缓存。
     *
     * @param from 以起点、当前逻辑游标或末尾为基准的字节偏移。
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 已启动的操作，等待成功后得到成功后的绝对字节位置。
     * @throws IllegalArgumentException 目标为负或不可表示，动态越界在等待时报告；截止时间与时钟不同域时在调用点拒绝。
     * @throws IOException 等待操作时报告：资源关闭或下层定位失败；方向忙、取消或超时也会失败。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func seek(from: SeekFrom, options!: IOOptions = IOOptions()): Operation<Int64> {
        validateAbsoluteSeek(from)
        slot.start(options, Option<Int64>.None, { call =>
            bufferedSeek(call, cache, from, { => input.position(options: call.options).await() },
                { target => input.seek(target, options: call.options).await() })
        })
    }
}

/** 下层可查询长度时，直接报告来源总长度，不消费预读字节。 */
extend<R> AsyncBufferedReader<R> <: AsyncSized where R <: AsyncSized {
    /**
     * 查询下层总长度，不消费或丢弃预读数据。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 已启动的操作，等待成功后得到包含已预读部分的下层总字节数。
     * @throws IOException 等待操作时报告：资源关闭或下层查询失败；方向忙、取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func length(options!: IOOptions = IOOptions()): Operation<Int64> {
        slot.start(options, Option<Int64>.None, { call =>
            let value = input.length(options: call.options).await()
            call.commit { value }
        })
    }
}

/**
 * 直接调用的预读包装器。填充缓存时若下层失败并交付了字节，先提供这批数据，再以零进度报告延迟失败；取消或超时立即报告，已预读的前缀保留给下一次调用。同一包装器只允许一个普通操作在途。
 */
public class DirectBufferedReader<R> <: DirectBufferedRead & DirectResource where R <: DirectReader {
    let input: R
    private let leaveOpen: Bool
    let cache: BufferedReadCache
    let slot: CompositeResource

    /**
     * 为下层输入分配预读区，逻辑位置扣除尚未消费的预读量。
     *
     * @param input 提供后续字节的下层输入，沿用其当前位置。
     * @param capacity 缓冲区容量，单位为字节，默认为 8192。
     * @param leaveOpen 是否在本层终结后保留下层，默认为 true；为 false 时向具备对应能力的下层传播终结。
     * @throws IllegalArgumentException 容量不是正数。
     */
    public init(input: R, capacity!: Int64 = 8192, leaveOpen!: Bool = true) {
        this.input = input
        this.leaveOpen = leaveOpen
        this.cache = BufferedReadCache(capacity)
        this.slot = CompositeResource(input.clock)
    }

    /**
     * 为本资源的绝对截止时间选择时钟域。
     *
     * @return 下层输入的时钟。
     */
    public prop clock: Clock {
        get() { input.clock }
    }

    /**
     * 查看无需再次读取下层即可消费的数据量。
     *
     * @return 已预读但尚未消费的字节数。
     */
    public prop bufferedBytes: Int64 {
        get() { cache.buffered }
    }

    /**
     * 立即查询本资源的终结状态，不等待清理。
     *
     * @return 仅进入已关闭状态后为真；正在终结或仅半关闭时仍为假。
     */
    public func isClosed(): Bool { slot.isClosed() }

    /**
     * 先交付现有缓存，不为填满目标而继续等待。缓存为空时，目标达到缓冲容量则直读，否则最多预读一批。
     *
     * @param destination 从下标零开始接收数据的可写数组，调用结束前不可并发复用。
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 实际交付的字节数；非空请求返回零表示本次遇到 EOF，空请求的零不能判断 EOF。
     * @throws IOException 已关闭、下层读取失败或先前预读的延迟错误；直读失败保留已交付前缀；方向忙、取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域；下层返回无效的传输计数。
     */
    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        slot.run(options, if (destination.size == 0) { Option<Int64>.Some(0) } else { Option<Int64>.None },
            { call => cache.read(call, destination, { target => input.read(target, options: call.options) }) })
    }

    /**
     * 不推进逻辑游标；缓存为空时最多预读一批，已有缓存时直接借出。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 临时只读视图，当前 EOF 时为空；须在再次读取、预览、正数消费、定位、存储变更或关闭前使用或复制。
     * @throws IOException 读端已关闭、预读失败或缓存耗尽后遇到延迟错误；方向忙、取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func peek(options!: IOOptions = IOOptions()): ByteView {
        slot.run(options, Option<ByteView>.None,
            { call => cache.peek(call, { target => input.read(target, options: call.options) }) })
    }

    /**
     * 从缓存取走一个字节，没有缓存时先尝试填充。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 读到的字节，当前 EOF 时为 None。
     * @throws IOException 读端关闭、填充失败或遇到缓存后的延迟错误；方向忙、取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func readByte(options!: IOOptions = IOOptions()): Option<Byte> {
        slot.run(options, Option<Option<Byte>>.None,
            { call => cache.readByte(call, { target => input.read(target, options: call.options) }) })
    }

    /**
     * 立即消费当前连续可读区的前缀，不向下层补读。零字节消费不使视图失效。
     *
     * @param count 从可读区起点跳过的字节数。
     * @throws IllegalArgumentException 数量为负或超过当前连续可读字节数。
     * @throws IOException 输入已关闭或读槽正忙。
     */
    public func consume(count: Int64): Unit {
        requireNonnegative(count, "consume")
        if (count == 0) {
            slot.immediate(Option<Unit>.Some(()), { => () })
            return
        }
        slot.immediate(Option<Unit>.None, { => cache.consume(count) })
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
     * 停止在途操作并等待其借用退役，不继续排空，丢弃本层缓存。仅在 leaveOpen 为 false 且下层具备对应资源能力时中止下层。
     *
     * @throws IOException 终结清理失败。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func abort(): Unit {
        slot.abortDirect({ call, aborting => release(call, aborting) })
    }

    private func release(call: CompositeCall, aborting: Bool): Unit {
        try {
            if (!leaveOpen) {
                if (let Some(resource) <- (input as DirectResource)) {
                    if (aborting) {
                        resource.abort()
                    } else {
                        call.closeChildDirect(resource)
                    }
                }
            }
        } finally {
            cache.discard()
        }
    }
}

/** 下层可定位时，允许以扣除未读缓存后的逻辑位置为基准定位。 */
extend<R> DirectBufferedReader<R> <: DirectSeekable where R <: DirectSeekable {
    /**
     * 查询下一字节的逻辑位置，不清空预读缓存。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 下层位置减去未消费的预读字节数。
     * @throws IOException 资源关闭或下层查询失败；方向忙、取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func position(options!: IOOptions = IOOptions()): Int64 {
        slot.run(options, Option<Int64>.None, { call =>
            bufferedPosition(call, cache, { => input.position(options: call.options) })
        })
    }

    /**
     * 按逻辑位置定位，向前移动可直接消费预读区；成功后清除延迟失败，向下层定位成功后清空旧缓存。
     *
     * @param from 以起点、当前逻辑游标或末尾为基准的字节偏移。
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 成功后的绝对字节位置。
     * @throws IllegalArgumentException 目标位置为负或超出可表示范围；截止时间与所用时钟不在同一时间域。
     * @throws IOException 资源关闭或下层定位失败；方向忙、取消或超时也会失败。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func seek(from: SeekFrom, options!: IOOptions = IOOptions()): Int64 {
        validateAbsoluteSeek(from)
        slot.run(options, Option<Int64>.None, { call =>
            bufferedSeek(call, cache, from, { => input.position(options: call.options) },
                { target => input.seek(target, options: call.options) })
        })
    }
}

/** 下层可查询长度时，直接报告来源总长度，不消费预读字节。 */
extend<R> DirectBufferedReader<R> <: DirectSized where R <: DirectSized {
    /**
     * 查询下层总长度，不消费或丢弃预读数据。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 包含已预读部分的下层总字节数。
     * @throws IOException 资源关闭或下层查询失败；方向忙、取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func length(options!: IOOptions = IOOptions()): Int64 {
        slot.run(options, Option<Int64>.None, { call =>
            let value = input.length(options: call.options)
            call.commit { value }
        })
    }
}
