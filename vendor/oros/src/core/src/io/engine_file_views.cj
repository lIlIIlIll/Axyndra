package oros.io

import oros.bytes.ByteView
import oros.time.Clock

/** 同一文件绑定的两种调用方式；所有普通操作共用一个槽和一个顺序游标。关闭任一视图都会终结整个绑定。 */
public struct FileViews {
    /**
     * 通过热启动操作访问文件绑定。
     *
     * @return 共享底层资源的异步视图。
     */
    public let async: AsyncFile
    /**
     * 在当前任务内等待文件操作完成。
     *
     * @return 共享底层资源的直接调用视图。
     */
    public let direct: DirectFile

    init(state: FileState) {
        this.async = AsyncFile(state)
        this.direct = DirectFile(this.async)
    }
}

/**
 * 热启动文件请求，完成前保留参数借用。单次读写按绑定的载荷上限截短，所有别名共享一个普通槽，须在已注册的任务作用域调用。
 */
public class AsyncFile <: AsyncReader & AsyncWriter & AsyncSeekable & AsyncSized & AsyncReaderAt &
    AsyncWriterAt & AsyncResource & AsyncFlusher {
    private let state: FileState

    /**
     * 为本资源的绝对截止时间选择时钟域。
     *
     * @return 提供方引擎绑定的时钟。
     */
    public prop clock: Clock { get() { state.engine.clockSource() } }

    init(state: FileState) { this.state = state }

    private func run(request: OperationRequest, options: IOOptions, empty!: Bool = false): Operation<Int64> {
        state.engine.start(state, request, options, empty, { n => n })
    }

    private func checkOffset(offset: Int64, size: Int64): Unit {
        if (offset < 0 || size > Int64.Max - offset) { throw IllegalArgumentException("Invalid positioned range") }
    }

    private func bounded(size: Int64): Int64 {
        let capacity = state.capabilities.maxPayloadBytes
        if (size <= capacity) { size } else { capacity }
    }

    /**
     * 从共享文件游标顺序读取，单次不超过绑定载荷上限，允许短读。
     *
     * @param destination 从下标零开始接收数据的可写数组，操作完成前不可复用或修改关联存储。
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 已启动的操作，等待成功后得到实际交付的字节数；非空请求返回零表示本次遇到 EOF，空请求的零不能判断 EOF。
     * @throws IOException 等待操作时报告：文件关闭、配额或槽不足、提供方读取失败；已交付字节计入 transferred；请求被取消或超时。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Operation<Int64> {
        run(OperationRequest.ReadSeq(destination, bounded(destination.size)), options, empty: destination.size == 0)
    }

    /**
     * 从指定位置复制字节到目标数组，不改变顺序游标。单次按绑定载荷上限截短。
     *
     * @param offset 从起点计算的非负绝对字节偏移。
     * @param destination 从下标零开始接收数据的可写数组，操作完成前不可复用或修改关联存储。
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 已启动的操作，等待成功后得到实际读取字节数；空请求或起点不早于末尾时为零。
     * @throws IllegalArgumentException 偏移为负，或完整请求的结束位置超出 Int64 范围；截止时间与所用时钟不在同一时间域。
     * @throws IOException 等待操作时报告：定位传输失败；transferred 报告本次已完成的前缀字节数；方向忙、取消或超时也会失败。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func readAt(offset: Int64, destination: Array<Byte>, options!: IOOptions = IOOptions()): Operation<Int64> {
        checkOffset(offset, destination.size)
        run(OperationRequest.ReadAt(offset, destination, bounded(destination.size)), options, empty: destination.size == 0)
    }

    /**
     * 从共享游标顺序写入不超过载荷上限的前缀，按实际接受量前移。
     *
     * @param source 要按顺序写入的只读字节视图，操作完成前不可复用或修改关联存储。
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 已启动的操作，等待成功后得到本层接受的字节数，允许短写；空请求返回零。
     * @throws IOException 等待操作时报告：文件关闭、配额或槽不足、底层失败；进度为本次已接受字节数；请求被取消或超时。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func write(source: ByteView, options!: IOOptions = IOOptions()): Operation<Int64> {
        run(OperationRequest.WriteSeq(source.slice(0, bounded(source.size))), options, empty: source.size == 0)
    }

    /**
     * 从指定位置写入源字节，空写不扩展数据，不改变顺序游标。单次按绑定载荷上限截短。
     *
     * @param offset 从起点计算的非负绝对字节偏移。
     * @param source 要按顺序写入的只读字节视图，操作完成前不可复用或修改关联存储。
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 已启动的操作，等待成功后得到实际接受的前缀字节数，允许短写，空请求为零。
     * @throws IllegalArgumentException 偏移为负，或完整请求的结束位置超出 Int64 范围；截止时间与所用时钟不在同一时间域。
     * @throws IOException 等待操作时报告：定位传输失败；transferred 报告本次已完成的前缀字节数；方向忙、取消或超时也会失败。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func writeAt(offset: Int64, source: ByteView, options!: IOOptions = IOOptions()): Operation<Int64> {
        checkOffset(offset, source.size)
        run(OperationRequest.WriteAt(offset, source.slice(0, bounded(source.size))), options, empty: source.size == 0)
    }

    /**
     * 按字节调整顺序游标，允许定位到末尾之后；定位本身不扩展数据。
     *
     * @param from 以起点、当前逻辑游标或末尾为基准的字节偏移。
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 已启动的操作，等待成功后得到成功后的绝对字节位置。
     * @throws IllegalArgumentException 目标为负或不可表示，动态越界在等待时报告；截止时间与时钟不同域时在调用点拒绝。
     * @throws IOException 等待操作时报告：资源关闭或下层定位失败；方向忙、取消或超时也会失败。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func seek(from: SeekFrom, options!: IOOptions = IOOptions()): Operation<Int64> {
        if (let SeekFrom.Begin(offset) <- from) {
            if (offset < 0) { throw IllegalArgumentException("Negative absolute position") }
        }
        run(OperationRequest.Seek(from), options)
    }

    /**
     * 查询顺序游标，不移动位置。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 已启动的操作，等待成功后得到从起点算起的逻辑字节偏移，可能超过当前长度。
     * @throws IOException 等待操作时报告：资源关闭或下层查询失败；方向忙、取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func position(options!: IOOptions = IOOptions()): Operation<Int64> { run(OperationRequest.Position, options) }

    /**
     * 查询总长度，不移动顺序游标。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 已启动的操作，等待成功后得到从起点到逻辑末尾的字节数，不是剩余量。
     * @throws IOException 等待操作时报告：资源关闭或下层查询失败；方向忙、取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func length(options!: IOOptions = IOOptions()): Operation<Int64> { run(OperationRequest.Length, options) }

    /**
     * 提交文件刷新请求，不改变顺序位置。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 报告本次刷新是否成功的操作。
     * @throws IOException 等待操作时报告：文件已关闭、普通槽或预算不可用、提供方刷新失败；方向忙、取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func flush(options!: IOOptions = IOOptions()): Operation<Unit> {
        state.engine.start(state, OperationRequest.Flush, options, false, { _ => () })
    }

    /**
     * 停止接收新请求并等待在途借用退役；取消可禁止排空，但不免除必要释放。同一绑定共用终结通道，已关闭时重复调用成功。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 直到资源终结并完成清理才结算的操作。
     * @throws IOException 等待操作时报告：关闭期间停止或下层释放失败，已完成的释放不会回滚。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func close(options!: IOOptions = IOOptions()): Operation<Unit> { state.engine.terminal(state, options, false) }

    /**
     * 跳过排空并等待在途借用退役，必要时把正在进行的关闭升级为中止。同一绑定共用终结通道，已关闭时重复调用成功。
     *
     * @return 等待中止清理和借用退役的操作，不能用 requestCancel 放弃释放。
     * @throws IOException 等待操作时报告：终结清理失败。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func abort(): Operation<Unit> { state.engine.terminal(state, IOOptions(), true) }

    /**
     * 立即查询本资源的终结状态，不等待清理。
     *
     * @return 仅进入已关闭状态后为真；正在终结或仅半关闭时仍为假。
     */
    public func isClosed(): Bool { state.engine.isClosed(state) }
}

/**
 * 在当前任务内等待文件请求结算后返回或抛出。单次读写按绑定的载荷上限截短，所有别名共享一个普通槽，须在已注册的任务作用域调用。
 */
public class DirectFile <: DirectReader & DirectWriter & DirectSeekable & DirectSized & DirectReaderAt &
    DirectWriterAt & DirectResource & DirectFlusher {
    private let file: AsyncFile

    /**
     * 为本资源的绝对截止时间选择时钟域。
     *
     * @return 提供方引擎绑定的时钟。
     */
    public prop clock: Clock { get() { file.clock } }

    init(file: AsyncFile) { this.file = file }

    /**
     * 从共享文件游标顺序读取，单次不超过绑定载荷上限，允许短读。
     *
     * @param destination 从下标零开始接收数据的可写数组，调用结束前不可并发复用。
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 实际交付的字节数；非空请求返回零表示本次遇到 EOF，空请求的零不能判断 EOF。
     * @throws IOException 文件关闭、配额或槽不足、提供方读取失败；已交付字节计入 transferred；请求被取消或超时。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        file.read(destination, options: options).await()
    }

    /**
     * 从指定位置复制字节到目标数组，不改变顺序游标。单次按绑定载荷上限截短。
     *
     * @param offset 从起点计算的非负绝对字节偏移。
     * @param destination 从下标零开始接收数据的可写数组，调用结束前不可并发复用。
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 实际读取字节数；空请求或起点不早于末尾时为零。
     * @throws IllegalArgumentException 偏移为负，或完整请求的结束位置超出 Int64 范围；截止时间与所用时钟不在同一时间域。
     * @throws IOException 定位传输失败；transferred 报告本次已完成的前缀字节数；方向忙、取消或超时也会失败。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func readAt(offset: Int64, destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        file.readAt(offset, destination, options: options).await()
    }

    /**
     * 从共享游标顺序写入不超过载荷上限的前缀，按实际接受量前移。
     *
     * @param source 要按顺序写入的只读字节视图，调用结束前不可并发复用。
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 本层接受的字节数，允许短写；空请求返回零。
     * @throws IOException 文件关闭、配额或槽不足、底层失败；进度为本次已接受字节数；请求被取消或超时。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func write(source: ByteView, options!: IOOptions = IOOptions()): Int64 { file.write(source, options: options).await() }

    /**
     * 从指定位置写入源字节，空写不扩展数据，不改变顺序游标。单次按绑定载荷上限截短。
     *
     * @param offset 从起点计算的非负绝对字节偏移。
     * @param source 要按顺序写入的只读字节视图，调用结束前不可并发复用。
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 实际接受的前缀字节数，允许短写，空请求为零。
     * @throws IllegalArgumentException 偏移为负，或完整请求的结束位置超出 Int64 范围；截止时间与所用时钟不在同一时间域。
     * @throws IOException 定位传输失败；transferred 报告本次已完成的前缀字节数；方向忙、取消或超时也会失败。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func writeAt(offset: Int64, source: ByteView, options!: IOOptions = IOOptions()): Int64 {
        file.writeAt(offset, source, options: options).await()
    }

    /**
     * 按字节调整顺序游标，允许定位到末尾之后；定位本身不扩展数据。
     *
     * @param from 以起点、当前逻辑游标或末尾为基准的字节偏移。
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 成功后的绝对字节位置。
     * @throws IllegalArgumentException 目标位置为负或超出可表示范围；截止时间与所用时钟不在同一时间域。
     * @throws IOException 资源关闭或下层定位失败；方向忙、取消或超时也会失败。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func seek(from: SeekFrom, options!: IOOptions = IOOptions()): Int64 { file.seek(from, options: options).await() }

    /**
     * 查询顺序游标，不移动位置。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 从起点算起的逻辑字节偏移，可能超过当前长度。
     * @throws IOException 资源关闭或下层查询失败；方向忙、取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func position(options!: IOOptions = IOOptions()): Int64 { file.position(options: options).await() }

    /**
     * 查询总长度，不移动顺序游标。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 从起点到逻辑末尾的字节数，不是剩余量。
     * @throws IOException 资源关闭或下层查询失败；方向忙、取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func length(options!: IOOptions = IOOptions()): Int64 { file.length(options: options).await() }

    /**
     * 提交文件刷新请求，不改变顺序位置。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @throws IOException 文件已关闭、普通槽或预算不可用、提供方刷新失败；方向忙、取消或超时也会失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func flush(options!: IOOptions = IOOptions()): Unit { file.flush(options: options).await() }

    /**
     * 停止接收新请求并等待在途借用退役；取消可禁止排空，但不免除必要释放。同一绑定共用终结通道，已关闭时重复调用成功。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @throws IOException 关闭期间停止或下层释放失败，已完成的释放不会回滚。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func close(options!: IOOptions = IOOptions()): Unit { file.close(options: options).await() }

    /**
     * 跳过排空并等待在途借用退役，必要时把正在进行的关闭升级为中止。同一绑定共用终结通道，已关闭时重复调用成功。
     *
     * @throws IOException 终结清理失败。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func abort(): Unit { file.abort().await() }

    /**
     * 立即查询本资源的终结状态，不等待清理。
     *
     * @return 仅进入已关闭状态后为真；正在终结或仅半关闭时仍为假。
     */
    public func isClosed(): Bool { file.isClosed() }
}
