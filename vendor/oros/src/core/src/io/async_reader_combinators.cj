package oros.io

import oros.time.{Clock, MonotonicInstant, SystemClock, WakeToken}
import std.sync.AtomicInt64

/*
 * Async/Direct chain and limit readers (async interfaces §6.6). Both carry one
 * composition slot: the constructor copies the input references only, the
 * first normal empty read from a member advances the chain permanently, and
 * the limited view caps every lower request to the remaining allowance.
 * Neither wrapper closes its members.
 */

/* The first clock drives wakeups. Its internal view also carries the complete
 * deadline footprint through single-input wrappers without a new public API. */
class ChainClock <: Clock {
    private let first: Clock
    let size: Int64
    let memberAt: (Int64) -> Clock

    init(first: Clock, size: Int64, memberAt: (Int64) -> Clock) {
        this.first = first
        this.size = size
        this.memberAt = memberAt
    }

    public func now(): MonotonicInstant { first.now() }
    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken { first.scheduleWake(at, onDue) }
    func checkMembers(options: IOOptions): Unit {
        for (i in 0..size) { options.checkClock(memberAt(i)) }
    }
}

private func chainClockOf<R>(inputs: Array<R>): Clock where R <: ClockedIO {
    if (inputs.size == 0) { return SystemClock() }
    let first = inputs[0].clock
    if (inputs.size == 1) { return first }
    ChainClock(first, inputs.size, { i => inputs[i].clock })
}

/*
 * Sequential read shared by both facades: `read` awaits or calls the current
 * member, `advance` stores the new index under the call gate. A normal empty
 * read advances and continues; a failure leaves the index where it was.
 */
func runChainRead<R>(call: CompositeCall, inputs: Array<R>, current: Int64, destination: Array<Byte>,
    read: (R, Array<Byte>) -> Int64, advance: (Int64) -> Unit): Int64 {
    var index = current
    while (index < inputs.size) {
        call.check()
        let count = try {
            read(inputs[index], destination)
        } catch (error: IOException) {
            /* Child order still matters: the index never advances on failure. */
            throw call.failure(error, error.transferred)
        }
        requireToolCount(count, destination.size, "Reader")
        if (count != 0) { return commitToolResult(call, count, count) }
        /*
         * Only a normal request that observed an empty member advances, and it
         * advances even if a stop latched meanwhile: the child EOF already
         * happened while the slot was held, so never revisiting it is not a
         * post-stop data action. Failures above never reach here.
         */
        advance(index + 1)
        index++
    }
    commitToolResult(call, 0, Int64(0))
}

/**
 * 异步串接输入，遇到正常 EOF 永久跳到下一成员。仅借用成员，不负责关闭。同一包装器只允许一个普通操作在途。
 */
public class AsyncChainReader<R> <: AsyncReader where R <: AsyncReader {
    private let inputs: Array<R>
    private let clockValue: Clock
    private let slot: CompositeResource
    private var next: Int64 = 0

    /**
     * 按数组顺序保存一份成员引用快照，不复制各输入的读取状态。
     *
     * @param inputs 依次读取的来源；空数组直接表示 EOF。
     */
    public init(inputs: Array<R>) {
        this.inputs = inputs.clone()
        this.clockValue = chainClockOf(this.inputs)
        this.slot = CompositeResource(clockValue, ownsTerminal: false)
    }

    /**
     * 为本资源的绝对截止时间选择时钟域。
     *
     * @return 由首个成员驱动的时钟，空链使用系统时钟；截止时间须与全部成员同域。
     */
    public prop clock: Clock {
        get() { clockValue }
    }

    /**
     * 对非空目标逐个跳过正常返回零的成员，遇到首个非空结果就返回。空请求和成员失败不推进该成员。
     *
     * @param destination 从下标零开始接收数据的可写数组，操作完成前不可复用或修改关联存储。
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 已启动的操作，等待成功后得到实际交付的字节数；非空请求返回零表示本次遇到 EOF，空请求的零不能判断 EOF。
     * @throws IOException 等待操作时报告：成员读取失败，保留本次交付的前缀，不自动重试；方向忙、取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域；下层返回无效的传输计数。
     */
    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Operation<Int64> {
        let empty: Option<Int64> = if (destination.size == 0) { Some(0) } else { None }
        slot.start(options, empty, { call =>
            runChainRead(call, inputs, next, destination,
                { input, target => input.read(target, options: call.options).await() },
                { index => this.next = index })
        })
    }
}

/**
 * 直接调用的串接输入，遇到正常 EOF 永久跳到下一成员。仅借用成员，不负责关闭。同一包装器只允许一个普通操作在途。
 */
public class DirectChainReader<R> <: DirectReader where R <: DirectReader {
    private let inputs: Array<R>
    private let clockValue: Clock
    private let slot: CompositeResource
    private var next: Int64 = 0

    /**
     * 按数组顺序保存一份成员引用快照，不复制各输入的读取状态。
     *
     * @param inputs 依次读取的来源；空数组直接表示 EOF。
     */
    public init(inputs: Array<R>) {
        this.inputs = inputs.clone()
        this.clockValue = chainClockOf(this.inputs)
        this.slot = CompositeResource(clockValue, ownsTerminal: false)
    }

    /**
     * 为本资源的绝对截止时间选择时钟域。
     *
     * @return 由首个成员驱动的时钟，空链使用系统时钟；截止时间须与全部成员同域。
     */
    public prop clock: Clock {
        get() { clockValue }
    }

    /**
     * 对非空目标逐个跳过正常返回零的成员，遇到首个非空结果就返回。空请求和成员失败不推进该成员。
     *
     * @param destination 从下标零开始接收数据的可写数组，调用结束前不可并发复用。
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 实际交付的字节数；非空请求返回零表示本次遇到 EOF，空请求的零不能判断 EOF。
     * @throws IOException 成员读取失败，保留本次交付的前缀，不自动重试；方向忙、取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域；下层返回无效的传输计数。
     */
    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        let empty: Option<Int64> = if (destination.size == 0) { Some(0) } else { None }
        slot.run(options, empty, { call =>
            runChainRead(call, inputs, next, destination,
                { input, target => input.read(target, options: call.options) },
                { index => this.next = index })
        })
    }
}

/*
 * One bounded read shared by both facades. The lower request never exceeds the
 * remaining allowance; the allowance is reduced by the logically delivered
 * amount on both success and progress-bearing failure. Consuming a probe byte
 * past the limit is impossible because the request is capped, not merely
 * checked afterwards.
 */
func runLimitedRead(call: CompositeCall, destination: Array<Byte>, remaining: Int64,
    read: (Array<Byte>) -> Int64, deduct: (Int64) -> Unit): Int64 {
    /*
     * §5.1 entry order: the stop check precedes the current EOF, so an
     * exhausted limit still reports Cancelled/TimedOut for a non-empty legal
     * request rather than a healthy 0. Only a genuinely empty request bypassed
     * the slot above.
     */
    call.check()
    if (remaining == 0) { return commitToolResult(call, 0, Int64(0)) }
    let want = if (destination.size <= remaining) { destination.size } else { remaining }
    /* Array.slice shares storage, so the bounded view writes the caller prefix. */
    let target = if (want == destination.size) { destination } else { destination.slice(0, want) }
    let count = try {
        read(target)
    } catch (error: IOException) {
        requireToolPrefix(error.transferred, want, "Reader")
        deduct(error.transferred)
        throw call.failure(error, error.transferred)
    }
    requireToolCount(count, want, "Reader")
    deduct(count)
    commitToolResult(call, count, count)
}

/**
 * 异步限长视图，把每次下层请求限制在剩余额度内。要约束预读，应先限长再包缓冲层。同一包装器只允许一个普通操作在途。
 */
public class AsyncLimitedReader<R> <: AsyncReader where R <: AsyncReader {
    private let input: R
    private let clockValue: Clock
    private let slot: CompositeResource
    private let remaining: AtomicInt64

    /**
     * 从输入当前位置起施加累计字节上限，不接管底层关闭。
     *
     * @param input 提供后续字节的下层输入，沿用其当前位置。
     * @param limit 最多可从下层取走的字节数，零表示立即到达边界。
     * @throws IllegalArgumentException 读取限额为负。
     */
    public init(input: R, limit: Int64) {
        if (limit < 0) { throw IllegalArgumentException("Negative read limit") }
        this.input = input
        this.clockValue = input.clock
        this.slot = CompositeResource(clockValue, ownsTerminal: false)
        this.remaining = AtomicInt64(limit)
    }

    /**
     * 为本资源的绝对截止时间选择时钟域。
     *
     * @return 下层输入的时钟。
     */
    public prop clock: Clock {
        get() { clockValue }
    }

    /* Instantaneous count, not a claim about how much the source can deliver. */
    /**
     * 跟踪尚可消费的额度，失败前已读的前缀同样扣减。
     *
     * @return 剩余字节额度，不保证来源实际还有这么多数据。
     */
    public prop remainingLimit: Int64 {
        get() { remaining.load() }
    }

    /**
     * 最多读取剩余额度，耗尽后不再调用下层。失败也按已交付前缀扣减额度。额度耗尽不免除非空请求的停止检查。
     *
     * @param destination 从下标零接收数据的数组，本次最多写入剩余额度与容量中的较小值，完成前不得复用。
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 已启动的操作，等待成功后得到实际读取的字节数；空请求、额度耗尽或下层 EOF 均返回零。
     * @throws IOException 等待操作时报告：下层读取失败，已交付的前缀仍计入额度；方向忙、取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域；下层返回无效的传输计数。
     */
    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Operation<Int64> {
        /*
         * Only a genuinely empty request bypasses the slot. Reaching the limit
         * is not an empty request: a cancelled or closed call still reports
         * its own class before the current EOF (§6.6).
         */
        let empty: Option<Int64> = if (destination.size == 0) { Some(0) } else { None }
        slot.start(options, empty, { call =>
            runLimitedRead(call, destination, remaining.load(),
                { target => input.read(target, options: call.options).await() },
                { amount => this.remaining.fetchAdd(-amount); () })
        })
    }
}

/**
 * 直接调用的限长视图，把每次下层请求限制在剩余额度内。要约束预读，应先限长再包缓冲层。同一包装器只允许一个普通操作在途。
 */
public class DirectLimitedReader<R> <: DirectReader where R <: DirectReader {
    private let input: R
    private let clockValue: Clock
    private let slot: CompositeResource
    private let remaining: AtomicInt64

    /**
     * 从输入当前位置起施加累计字节上限，不接管底层关闭。
     *
     * @param input 提供后续字节的下层输入，沿用其当前位置。
     * @param limit 最多可从下层取走的字节数，零表示立即到达边界。
     * @throws IllegalArgumentException 读取限额为负。
     */
    public init(input: R, limit: Int64) {
        if (limit < 0) { throw IllegalArgumentException("Negative read limit") }
        this.input = input
        this.clockValue = input.clock
        this.slot = CompositeResource(clockValue, ownsTerminal: false)
        this.remaining = AtomicInt64(limit)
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
     * 跟踪尚可消费的额度，失败前已读的前缀同样扣减。
     *
     * @return 剩余字节额度，不保证来源实际还有这么多数据。
     */
    public prop remainingLimit: Int64 {
        get() { remaining.load() }
    }

    /**
     * 最多读取剩余额度，耗尽后不再调用下层。失败也按已交付前缀扣减额度。额度耗尽不免除非空请求的停止检查。
     *
     * @param destination 从下标零接收数据的数组，本次最多写入剩余额度与容量中的较小值。
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 实际读取的字节数；空请求、额度耗尽或下层 EOF 均返回零。
     * @throws IOException 下层读取失败，已交付的前缀仍计入额度；方向忙、取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域；下层返回无效的传输计数。
     */
    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        /* Same entry order as Async: limit zero is not an empty request. */
        let empty: Option<Int64> = if (destination.size == 0) { Some(0) } else { None }
        slot.run(options, empty, { call =>
            runLimitedRead(call, destination, remaining.load(),
                { target => input.read(target, options: call.options) },
                { amount => this.remaining.fetchAdd(-amount); () })
        })
    }
}
