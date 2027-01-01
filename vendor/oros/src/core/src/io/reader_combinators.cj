package oros.io

/* Reads each source to its observed EOF before permanently advancing. */
/** 同步串接输入，遇到正常 EOF 永久跳到下一成员。仅借用成员，不负责关闭。 */
public class ChainReader<R> <: Reader where R <: Reader {
    private let inputs: Array<R>
    private var currentIndex: Int64 = 0

    /**
     * 按数组顺序保存一份成员引用快照，不复制各输入的读取状态。
     *
     * @param inputs 依次读取的来源；空数组直接表示 EOF。
     */
    public init(inputs: Array<R>) {
        this.inputs = inputs.clone()
    }

    /**
     * 对非空目标逐个跳过正常返回零的成员，遇到首个非空结果就返回。空请求和成员失败不推进该成员。
     *
     * @param destination 从下标零开始接收数据的可写数组，调用结束前不可并发复用。
     * @return 实际交付的字节数；非空请求返回零表示本次遇到 EOF，空请求的零不能判断 EOF。
     * @throws IOException 成员读取失败，保留本次交付的前缀，不自动重试。
     * @throws IllegalStateException 下层返回无效的传输计数。
     */
    public func read(destination: Array<Byte>): Int64 {
        if (destination.size == 0) { return 0 }
        while (currentIndex < inputs.size) {
            let count = inputs[currentIndex].read(destination)
            if (count < 0 || count > destination.size) {
                throw IllegalStateException("Reader returned an invalid byte count")
            }
            if (count == 0) {
                currentIndex++
                continue
            }
            return count
        }
        0
    }
}

/* Caps a borrowed reader without exposing its position or ownership. */
/** 同步限长视图，把每次下层请求限制在剩余额度内。要约束预读，应先限长再包缓冲层。 */
public class LimitedReader<R> <: Reader where R <: Reader {
    private let input: R
    private var remaining: Int64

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
        this.remaining = limit
    }

    /**
     * 跟踪尚可消费的额度，失败前已读的前缀同样扣减。
     *
     * @return 剩余字节额度，不保证来源实际还有这么多数据。
     */
    public prop remainingLimit: Int64 {
        get() { remaining }
    }

    /**
     * 最多读取剩余额度，耗尽后不再调用下层。失败也按已交付前缀扣减额度。
     *
     * @param destination 从下标零接收数据的数组，本次最多写入剩余额度与容量中的较小值。
     * @return 实际读取的字节数；空请求、额度耗尽或下层 EOF 均返回零。
     * @throws IOException 下层读取失败，已交付的前缀仍计入额度。
     * @throws IllegalStateException 下层返回无效的传输计数。
     */
    public func read(destination: Array<Byte>): Int64 {
        if (destination.size == 0 || remaining == 0) { return 0 }
        if (destination.size <= remaining) {
            return readDirect(destination)
        }
        readLimited(destination, remaining)
    }

    private func readDirect(destination: Array<Byte>): Int64 {
        try {
            let count = input.read(destination)
            validateCount(count, destination.size)
            remaining -= count
            count
        } catch (e: IOException) {
            validateCount(e.transferred, destination.size)
            remaining -= e.transferred
            throw e
        }
    }

    private func readLimited(destination: Array<Byte>, requested: Int64): Int64 {
        /* Array.slice shares storage, so the bounded view writes into the caller's prefix. */
        let target = destination.slice(0, requested)
        try {
            let count = input.read(target)
            validateCount(count, requested)
            remaining -= count
            count
        } catch (e: IOException) {
            validateCount(e.transferred, requested)
            remaining -= e.transferred
            throw e
        }
    }
    private func validateCount(count: Int64, requested: Int64): Unit {
        if (count < 0 || count > requested) {
            throw IllegalStateException("Reader returned an invalid byte count")
        }
    }

}
