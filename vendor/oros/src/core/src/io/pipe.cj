package oros.io

import oros.bytes.ByteView
import oros.time.{Clock, SystemClock}

/*
 * Fixed-capacity in-memory pipe endpoints. Each factory creates one shared
 * state and returns thin endpoints over it. Capacity is exact: a full pipe
 * makes a non-empty write wait, and an open empty pipe makes a read wait.
 * Normal write shutdown lets readers drain then observe EOF; an abnormal
 * writer end makes pending and future reads BrokenPipe.
 */
/**
 * 异步管道读端，空管道等待写入，正常写端结束后排尽再报告 EOF；写端异常结束报 BrokenPipe。
 */
public class AsyncPipeReader <: AsyncBufferedRead & AsyncResource {
    private let state: PipeState

    /**
     * 为本资源的绝对截止时间选择时钟域。
     *
     * @return 读写两端共享的管道时钟。
     */
    public prop clock: Clock { get() { state.clockSource() } }

    init(state: PipeState) { this.state = state }

    /**
     * 从管道取走当前可用前缀；非空读在管道为空且写端未结束时等待。
     *
     * @param destination 从下标零开始接收数据的可写数组，操作完成前不可复用或修改关联存储。
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 已启动的操作，等待成功后得到实际取走的字节数；空请求返回零，非空请求仅在正常排尽时返回零。
     * @throws IOException 等待操作时报告：读端已关闭、读槽忙或写端异常终结，后者报 BrokenPipe；请求取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Operation<Int64> {
        state.submitRead(destination, options)
    }

    /**
     * 等待管道出现数据或正常 EOF，借用环尾之前的连续前缀。对端异常本身不撤销已交付视图。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 已启动的操作，等待成功后得到临时只读视图，当前 EOF 时为空；须在再次读取、预览、正数消费、定位、存储变更或关闭前使用或复制。
     * @throws IOException 等待操作时报告：读端关闭、读槽忙或写端异常结束；请求取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func peek(options!: IOOptions = IOOptions()): Operation<ByteView> { state.submitPeek(options) }

    /**
     * 等待并取走一个管道字节，正常排尽后结束。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 已启动的操作，等待成功后得到读到的字节，当前 EOF 时为 None。
     * @throws IOException 等待操作时报告：读端关闭、读槽忙或写端异常结束；请求取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func readByte(options!: IOOptions = IOOptions()): Operation<Option<Byte>> {
        state.submitReadByte(options)
    }

    /**
     * 立即消费当前连续可读区的前缀，不向下层补读。零字节消费不使视图失效，正数消费不能跨越环尾。
     *
     * @param count 从可读区起点跳过的字节数。
     * @throws IllegalArgumentException 数量为负或超过当前连续可读字节数。
     * @throws IOException 读端关闭，或正数消费时读槽忙、写端异常结束。
     */
    public func consume(count: Int64): Unit { state.consume(count) }

    /**
     * 关闭读端并放弃消费，丢弃未读数据，等待中及后续非空写将收到 BrokenPipe。终结须等待在途借用退役。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 直到资源终结并完成清理才结算的操作。
     * @throws IOException 等待操作时报告：关闭期间停止或下层释放失败，已完成的释放不会回滚。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func close(options!: IOOptions = IOOptions()): Operation<Unit> { state.closeReader(options) }

    /**
     * 中止读端并放弃消费，丢弃未读数据，等待中及后续非空写将收到 BrokenPipe。终结须等待在途借用退役。
     *
     * @return 等待中止清理和借用退役的操作，不能用 requestCancel 放弃释放。
     * @throws IOException 等待操作时报告：终结清理失败。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func abort(): Operation<Unit> { state.abortReader() }

    /**
     * 立即查询本资源的终结状态，不等待清理。
     *
     * @return 仅进入已关闭状态后为真；正在终结或仅半关闭时仍为假。
     */
    public func isClosed(): Bool { state.readerIsClosed() }
}

/**
 * 异步管道写端，满时等待空间，读端放弃后非空写报 BrokenPipe。半关闭结束写入但允许对端排空。
 */
public class AsyncPipeWriter <: AsyncByteWriter & AsyncFlusher & AsyncWriteShutdown & AsyncResource {
    private let state: PipeState

    /**
     * 为本资源的绝对截止时间选择时钟域。
     *
     * @return 读写两端共享的管道时钟。
     */
    public prop clock: Clock { get() { state.clockSource() } }

    init(state: PipeState) { this.state = state }

    /**
     * 有空间时把可容纳的源前缀写入管道；满时非空写等待，不等读端实际消费。
     *
     * @param source 要按顺序写入的只读字节视图，操作完成前不可复用或修改关联存储。
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 已启动的操作，等待成功后得到本层接受的字节数，允许短写；空请求返回零。
     * @throws IOException 等待操作时报告：写方向关闭、写槽忙或读端放弃；非空写遇读端放弃报 BrokenPipe；请求取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func write(source: ByteView, options!: IOOptions = IOOptions()): Operation<Int64> {
        state.submitWrite(source, options)
    }

    /**
     * 等待至少一个空位后把字节放入管道。
     *
     * @param value 本次要写入的单个字节。
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 成功时确认接受一个字节的操作。
     * @throws IOException 等待操作时报告：写方向关闭、写槽忙或读端放弃消费；请求取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func writeByte(value: Byte, options!: IOOptions = IOOptions()): Operation<Unit> {
        state.submitWriteByte(value, options)
    }

    /**
     * 检查写方向并完成刷新，已入队的字节无需另行提交；不等待对端消费。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 报告本次刷新是否成功的操作。
     * @throws IOException 等待操作时报告：写端关闭或写槽正忙；请求取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func flush(options!: IOOptions = IOOptions()): Operation<Unit> { state.submitFlush(options) }

    /**
     * 正常结束写入，保留已排队数据供读端排尽后观察 EOF，不等待对端消费。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 报告写方向终结结果的操作，不代表整个资源已关闭。
     * @throws IOException 等待操作时报告：写端已关闭、方向忙或半关闭失败；请求取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func shutdownWrite(options!: IOOptions = IOOptions()): Operation<Unit> {
        state.shutdownWrite(options)
    }

    /**
     * 关闭写端，正常结束时读端可排尽队列后读到 EOF；未正常结束就中止时读端收到 BrokenPipe。终结须等待在途借用退役。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 直到资源终结并完成清理才结算的操作。
     * @throws IOException 等待操作时报告：关闭期间停止或下层释放失败，已完成的释放不会回滚。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func close(options!: IOOptions = IOOptions()): Operation<Unit> { state.closeWriter(options) }

    /**
     * 中止写端；尚未正常结束的写方向转为异常结束，读端收到 BrokenPipe。终结须等待在途借用退役。
     *
     * @return 等待中止清理和借用退役的操作，不能用 requestCancel 放弃释放。
     * @throws IOException 等待操作时报告：终结清理失败。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func abort(): Operation<Unit> { state.abortWriter() }

    /**
     * 立即查询本资源的终结状态，不等待清理。
     *
     * @return 仅进入已关闭状态后为真；正在终结或仅半关闭时仍为假。
     */
    public func isClosed(): Bool { state.writerIsClosed() }
}

/*
 * Direct endpoints are the same state machine without a public Operation: each
 * call blocks the calling task on the committed result. Options reach the same
 * core, so a Direct caller can cancel or time out a waiting transfer.
 */
/**
 * 直接调用的管道读端，空管道等待写入，正常写端结束后排尽再报告 EOF；写端异常结束报 BrokenPipe。
 */
public class DirectPipeReader <: DirectBufferedRead & DirectResource {
    private let state: PipeState

    /**
     * 为本资源的绝对截止时间选择时钟域。
     *
     * @return 读写两端共享的管道时钟。
     */
    public prop clock: Clock { get() { state.clockSource() } }

    init(state: PipeState) { this.state = state }

    /**
     * 从管道取走当前可用前缀；非空读在管道为空且写端未结束时等待。
     *
     * @param destination 从下标零开始接收数据的可写数组，调用结束前不可并发复用。
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 实际取走的字节数；空请求返回零，非空请求仅在正常排尽时返回零。
     * @throws IOException 读端已关闭、读槽忙或写端异常终结，后者报 BrokenPipe；请求取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        state.submitRead(destination, options).await()
    }

    /**
     * 等待管道出现数据或正常 EOF，借用环尾之前的连续前缀。对端异常本身不撤销已交付视图。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 临时只读视图，当前 EOF 时为空；须在再次读取、预览、正数消费、定位、存储变更或关闭前使用或复制。
     * @throws IOException 读端关闭、读槽忙或写端异常结束；请求取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func peek(options!: IOOptions = IOOptions()): ByteView { state.submitPeek(options).await() }

    /**
     * 等待并取走一个管道字节，正常排尽后结束。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 读到的字节，当前 EOF 时为 None。
     * @throws IOException 读端关闭、读槽忙或写端异常结束；请求取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func readByte(options!: IOOptions = IOOptions()): Option<Byte> { state.submitReadByte(options).await() }

    /**
     * 立即消费当前连续可读区的前缀，不向下层补读。零字节消费不使视图失效，正数消费不能跨越环尾。
     *
     * @param count 从可读区起点跳过的字节数。
     * @throws IllegalArgumentException 数量为负或超过当前连续可读字节数。
     * @throws IOException 读端关闭，或正数消费时读槽忙、写端异常结束。
     */
    public func consume(count: Int64): Unit { state.consume(count) }

    /**
     * 关闭读端并放弃消费，丢弃未读数据，等待中及后续非空写将收到 BrokenPipe。终结须等待在途借用退役。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @throws IOException 关闭期间停止或下层释放失败，已完成的释放不会回滚。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func close(options!: IOOptions = IOOptions()): Unit { state.closeReader(options, waiting: true).await() }

    /**
     * 中止读端并放弃消费，丢弃未读数据，等待中及后续非空写将收到 BrokenPipe。终结须等待在途借用退役。
     *
     * @throws IOException 终结清理失败。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func abort(): Unit { state.abortReader(waiting: true).await() }

    /**
     * 立即查询本资源的终结状态，不等待清理。
     *
     * @return 仅进入已关闭状态后为真；正在终结或仅半关闭时仍为假。
     */
    public func isClosed(): Bool { state.readerIsClosed() }
}

/**
 * 直接调用的管道写端，满时等待空间，读端放弃后非空写报 BrokenPipe。半关闭结束写入但允许对端排空。
 */
public class DirectPipeWriter <: DirectByteWriter & DirectFlusher & DirectWriteShutdown & DirectResource {
    private let state: PipeState

    /**
     * 为本资源的绝对截止时间选择时钟域。
     *
     * @return 读写两端共享的管道时钟。
     */
    public prop clock: Clock { get() { state.clockSource() } }

    init(state: PipeState) { this.state = state }

    /**
     * 采样管道当前尚未读走的字节。
     *
     * @return 排队字节数；零也可能源于数据被丢弃，不能证明已消费。
     */
    public prop queuedBytes: Int64 { get() { state.queuedBytes() } }

    /**
     * 等待已发布的数据全部被读端消费，占用普通写槽；写半关闭后仍可等待。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @throws IOException 读端丢弃未读数据时为 BrokenPipe；写端关闭、槽忙、取消或到期也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func awaitConsumed(options!: IOOptions = IOOptions()): Unit { state.submitConsumption(options).await() }

    /**
     * 有空间时把可容纳的源前缀写入管道；满时非空写等待，不等读端实际消费。
     *
     * @param source 要按顺序写入的只读字节视图，调用结束前不可并发复用。
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 本层接受的字节数，允许短写；空请求返回零。
     * @throws IOException 写方向关闭、写槽忙或读端放弃；非空写遇读端放弃报 BrokenPipe；请求取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func write(source: ByteView, options!: IOOptions = IOOptions()): Int64 {
        state.submitWrite(source, options).await()
    }

    /**
     * 等待至少一个空位后把字节放入管道。
     *
     * @param value 本次要写入的单个字节。
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @throws IOException 写方向关闭、写槽忙或读端放弃消费；请求取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func writeByte(value: Byte, options!: IOOptions = IOOptions()): Unit {
        state.submitWriteByte(value, options).await()
    }

    /**
     * 检查写方向并完成刷新，已入队的字节无需另行提交；不等待对端消费。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @throws IOException 写端关闭或写槽正忙；请求取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func flush(options!: IOOptions = IOOptions()): Unit { state.submitFlush(options).await() }

    /**
     * 正常结束写入，保留已排队数据供读端排尽后观察 EOF，不等待对端消费。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @throws IOException 写端已关闭、方向忙或半关闭失败；请求取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func shutdownWrite(options!: IOOptions = IOOptions()): Unit { state.shutdownWrite(options).await() }

    /**
     * 关闭写端，正常结束时读端可排尽队列后读到 EOF；未正常结束就中止时读端收到 BrokenPipe。终结须等待在途借用退役。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @throws IOException 关闭期间停止或下层释放失败，已完成的释放不会回滚。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func close(options!: IOOptions = IOOptions()): Unit { state.closeWriter(options, waiting: true).await() }

    /**
     * 中止写端；尚未正常结束的写方向转为异常结束，读端收到 BrokenPipe。终结须等待在途借用退役。
     *
     * @throws IOException 终结清理失败。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func abort(): Unit { state.abortWriter(waiting: true).await() }

    /**
     * 立即查询本资源的终结状态，不等待清理。
     *
     * @return 仅进入已关闭状态后为真；正在终结或仅半关闭时仍为假。
     */
    public func isClosed(): Bool { state.writerIsClosed() }
}

/* Creates one pipe pair; the two endpoints share this state and nothing else. */
/**
 * 创建固定容量的异步内存管道；满时非空写等待，空且未结束时非空读等待。使用系统单调时钟。
 *
 * @param capacity 管道可容纳的精确字节数，运行中不扩容。
 * @return 共享同一环形存储的读端与写端，分别负责终结。
 * @throws IllegalArgumentException 容量不是正数。
 */
public func pipeAsync(capacity: Int64): (AsyncPipeReader, AsyncPipeWriter) {
    let state = PipeState(capacity, SystemClock())
    (AsyncPipeReader(state), AsyncPipeWriter(state))
}

/**
 * 创建固定容量的直接调用内存管道；满时非空写等待，空且未结束时非空读等待。使用系统单调时钟。
 *
 * @param capacity 管道可容纳的精确字节数，运行中不扩容。
 * @return 共享同一环形存储的读端与写端，分别负责终结。
 * @throws IllegalArgumentException 容量不是正数。
 */
public func pipeDirect(capacity: Int64): (DirectPipeReader, DirectPipeWriter) {
    let state = PipeState(capacity, SystemClock())
    (DirectPipeReader(state), DirectPipeWriter(state))
}

/**
 * 创建固定容量的直接调用内存管道；满时非空写等待，空且未结束时非空读等待。调用使用指定的单调时钟域。
 *
 * @param capacity 管道可容纳的精确字节数，运行中不扩容。
 * @param clock 双方检查截止时间和注册唤醒使用的时钟。
 * @return 共享同一环形存储的读端与写端，分别负责终结。
 * @throws IllegalArgumentException 容量不是正数。
 */
public func pipeDirectOnClock(capacity: Int64, clock: Clock): (DirectPipeReader, DirectPipeWriter) {
    let state = PipeState(capacity, clock, bindClock: true)
    (DirectPipeReader(state), DirectPipeWriter(state))
}
