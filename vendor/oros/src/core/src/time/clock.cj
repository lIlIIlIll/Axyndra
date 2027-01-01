package oros.time

import std.core.{Duration, Thread}
import std.sync.{Monitor, Timer}
import std.time.{DateTime, MonoTime}

/**
 * 提供绝对 UTC 日期时间，不用于测量经过时长。供多个调用者共享的实现应支持并发读取。
 */
public interface UtcClock {
    /**
     * 读取当前日历时间。
     *
     * @return 以 UTC 表示的当前日期和时间。
     */
    func nowUTC(): DateTime
}

/**
 * 用引用身份区分单调时钟域。只有使用同一个域对象的时刻才能相互比较或相减。
 */
public class ClockDomain {
    /*
     * The one domain every SystemClock reads. A process-wide token makes two
     * independent SystemClock instances interoperable without a registry.
     */
    private static let systemDomain: ClockDomain = ClockDomain()

    /**
     * 为自定义时钟创建独立的域，同一时钟应复用该实例。
     */
    public init() {}

    /**
     * 访问系统时钟共用的域。
     *
     * @return 进程内所有 SystemClock 实例共享的域对象。
     */
    public static func system(): ClockDomain { systemDomain }
}

/**
 * 带时钟域的单调时刻，适合计算耗时和截止时间，不是日历时间戳。
 */
public struct MonotonicInstant <: Comparable<MonotonicInstant> {
    private let origin: ClockDomain
    private let at: MonoTime

    /**
     * 将原始单调读数与时钟域配对。调用方负责保证来源一致，不会自动换算或校验来源。
     *
     * @param at 来自指定时钟的读数。
     * @param domain 读数所属的域，默认为系统时钟域。
     */
    public init(at: MonoTime, domain!: ClockDomain = ClockDomain.system()) {
        this.origin = domain
        this.at = at
    }

    /**
     * 标识该时刻所属的时钟。
     *
     * @return 比较和相减时按引用判断的域对象。
     */
    public prop domain: ClockDomain {
        get() { origin }
    }

    /**
     * 取出底层单调读数用于互操作，调用方须自行保持时钟域一致。
     *
     * @return 未附带域标识的原始读数。
     */
    public func toMonoTime(): MonoTime { at }

    /**
     * 在原时钟域内加上时长。
     *
     * @param right 要增加的有符号时长。
     * @return 平移后的同域时刻。
     */
    public operator func +(right: Duration): MonotonicInstant { MonotonicInstant(at + right, domain: origin) }

    /**
     * 在原时钟域内减去时长。
     *
     * @param right 要减去的有符号时长。
     * @return 平移后的同域时刻。
     */
    public operator func -(right: Duration): MonotonicInstant { MonotonicInstant(at - right, domain: origin) }

    /**
     * 计算两个同域时刻的有符号时间差。
     *
     * @param right 用作起点的时刻。
     * @return 当前时刻减去起点的时长，早于起点时为负。
     * @throws IllegalArgumentException 两个时刻不属于同一时钟域。
     */
    public operator func -(right: MonotonicInstant): Duration {
        requireSameDomain(right, "subtract")
        at - right.at
    }

    /**
     * 比较同一单调时间轴上的两个时刻。
     *
     * @param other 比较基准时刻。
     * @return 当前时刻相对基准的先后或相等关系。
     * @throws IllegalArgumentException 两个时刻不属于同一时钟域。
     */
    public func compare(other: MonotonicInstant): Ordering {
        requireSameDomain(other, "compare")
        at.compare(other.at)
    }

    private func requireSameDomain(other: MonotonicInstant, operation: String): Unit {
        if (!refEq(origin, other.origin)) {
            throw IllegalArgumentException("Cannot ${operation} instants from different clock domains")
        }
    }
}

/**
 * 用于取消一次定时唤醒的句柄。
 */
public interface WakeToken {
    /**
     * 阻止尚未开始的回调；若回调已在另一线程执行，则等待其退出。
     * 除非时钟实现明确支持，否则不得在回调中取消自身的令牌，以免等待自身退出。
     */
    func cancelWake(): Unit
}

/**
 * 提供单调时间和定时唤醒。读取与调度必须使用同一时钟域，使注入时钟的推进也能触发截止事件。
 */
public interface Clock {
    /**
     * 读取该时钟的单调时间。
     *
     * @return 带有本时钟域标识的当前时刻。
     */
    func now(): MonotonicInstant
    /**
     * 在本时钟达到指定时刻时安排一次唤醒。
     *
     * @param at 与当前时钟同域的绝对截止时刻。
     * @param onDue 到期且未取消时执行的回调。
     * @return 用于取消此次唤醒的句柄。
     * @throws IllegalArgumentException 截止时刻与当前时钟不同域。
     */
    func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken
}

// Bound the SDK's relative timer arithmetic. The absolute instant remains authoritative.
private func timerDelay(remaining: Duration): Duration {
    if (remaining > Duration.day) { Duration.day } else { remaining }
}

class ClockAlarm <: WakeToken {
    private let gate = Monitor()
    private let deadline: MonoTime
    private var owner: ?Int64 = None
    private var callback: Option<() -> Unit>
    private var timer: Option<Timer> = None

    @When[test]
    private var joining = false

    @When[test]
    func awaitJoinForTest(): Bool {
        let limit = MonoTime.now() + Duration.second
        synchronized(gate) {
            while (!joining) {
                let left = limit - MonoTime.now()
                if (left <= Duration.Zero) { return false }
                gate.wait(timeout: left)
            }
            joining
        }
    }

    @When[test]
    private func waitForOwner(): Unit {
        joining = true
        gate.notifyAll()
        gate.wait()
    }

    @When[!test]
    private func waitForOwner(): Unit { gate.wait() }

    init(at: MonoTime, onDue: () -> Unit) {
        this.deadline = at
        this.callback = Some(onDue)
        let remaining = at - MonoTime.now()
        if (remaining <= Duration.Zero) {
            spawn { let _ = this.onTick() }
        } else {
            // The callback can claim delivery before Timer.after returns.
            let scheduled = Timer.after(timerDelay(remaining), { => this.onTick() })
            synchronized(gate) {
                if (callback.isSome()) { timer = Some(scheduled) }
            }
        }
    }

    private func onTick(): Option<Duration> {
        let action = synchronized(gate) {
            if (callback.isNone()) { return None }
            let remaining = deadline - MonoTime.now()
            if (remaining > Duration.Zero) { return Some(timerDelay(remaining)) }
            let claimed = callback
            callback = None
            timer = None
            owner = Some(Thread.currentThread.id)
            claimed
        }
        try {
            if (let Some(f) <- action) { f() }
        } finally {
            synchronized(gate) { owner = None; gate.notifyAll() }
        }
        None
    }

    /* Suppress unclaimed delivery. Only the callback itself cannot join its own exit. */
    public func cancelWake(): Unit {
        let toCancel = synchronized(gate) {
            callback = None
            let current = timer
            timer = None
            while (let Some(id) <- owner && id != Thread.currentThread.id) { waitForOwner() }
            current
        }
        if (let Some(t) <- toCancel) { t.cancel() }
    }
}

/**
 * 使用系统单调时间进行调度，同时提供独立的 UTC 日历时间读取。
 */
public class SystemClock <: Clock & UtcClock {
    /**
     * 创建使用进程共享系统时钟域的时钟。
     */
    public init() {}

    /**
     * 读取系统当前的 UTC 日历时间。
     *
     * @return 以 UTC 表示的系统日期和时间。
     */
    public func nowUTC(): DateTime { DateTime.nowUTC() }

    /**
     * 读取系统单调时间。
     *
     * @return 可与其他 SystemClock 实例读数比较的时刻。
     */
    public func now(): MonotonicInstant { MonotonicInstant(MonoTime.now()) }

    /**
     * 按系统单调时钟调度一次异步唤醒，已到期时也异步派发。回调可能在本方法返回前开始。
     * `SystemClock` 允许回调调用自身令牌的 `cancelWake()`，此时不等待自己退出。
     *
     * @param at 系统时钟域内的绝对截止时刻。
     * @param onDue 到期后至多执行一次的回调。
     * @return 可阻止未开始的回调或等待其他线程上回调结束的句柄。
     * @throws IllegalArgumentException 截止时刻不属于系统时钟域。
     */
    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken {
        if (!refEq(at.domain, ClockDomain.system())) {
            throw IllegalArgumentException("SystemClock cannot wait on a foreign clock domain")
        }
        ClockAlarm(at.toMonoTime(), onDue)
    }
}
