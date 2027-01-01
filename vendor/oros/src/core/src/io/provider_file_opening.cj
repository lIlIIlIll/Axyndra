package oros.io

import oros.time.Clock

/** 允许适配器在已装配但尚未持有文件的绑定上执行一次获取。 */
public interface AttachedOpeningFile <: AttachedProvider {
    /**
     * 按普通准入协议打开文件。成功记录的 value 为非负文件长度，传输字节数严格为零。
     *
     * @param admission 与当前请求对应的原始准入凭据。
     * @param context 宿主捕获的调用方、停止源与互斥槽信息。
     * @param nativeBytes 该次准入可用的原生字节预算。
     */
    func invokeOpen(admission: Admission, context: CallContext, nativeBytes: Int64): Unit
}

/** 宿主已接管绑定后发放的一次性文件获取凭据，本身不能用于读取。 */
public class ProviderFileOpening {
    private let state: FileState
    private let file: ProviderReadOnlyFile

    init(state: FileState) {
        this.state = state
        file = ProviderReadOnlyFile(state)
    }

    /**
     * 校验时钟和作用域后认领打开机会并等待结果。认领后失败会等待绑定释放，保留原打开失败。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 顺序只读文件及打开时的字节长度，调用方负责终结文件。
     * @throws IllegalStateException 没有注册任务作用域、重复认领或提供方报告负长度。
     * @throws IOException 准入被拒绝、操作被停止或提供方获取文件失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     */
    public func open(options!: IOOptions = IOOptions()): (ProviderReadOnlyFile, Int64) {
        let length = state.engine.openBoundFile(state, options)
        (file, length)
    }
}

/** 已打开文件的顺序只读视图，按绑定载荷上限读取，不提供定位和写入能力。 */
public class ProviderReadOnlyFile <: DirectReader & DirectResource {
    private let state: FileState

    init(state: FileState) { this.state = state }
    /**
     * 为本资源的绝对截止时间选择时钟域。
     *
     * @return 提供方引擎绑定的时钟。
     */
    public prop clock: Clock { get() { state.engine.clockSource() } }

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
        let capacity = min(destination.size, state.capabilities.maxPayloadBytes)
        state.engine.start(state, OperationRequest.ReadSeq(destination, capacity), options, capacity == 0, { n => n }).await()
    }

    /**
     * 停止接收新请求并等待在途借用退役；取消可禁止排空，但不免除必要释放。同一绑定共用终结通道，已关闭时重复调用成功。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @throws IOException 关闭期间停止或下层释放失败，已完成的释放不会回滚。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func close(options!: IOOptions = IOOptions()): Unit { state.engine.terminal(state, options, false).await() }
    /**
     * 跳过排空并等待在途借用退役，必要时把正在进行的关闭升级为中止。同一绑定共用终结通道，已关闭时重复调用成功。
     *
     * @throws IOException 终结清理失败。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func abort(): Unit { state.engine.terminal(state, IOOptions(), true).await() }
    /**
     * 立即查询本资源的终结状态，不等待清理。
     *
     * @return 仅进入已关闭状态后为真；正在终结或仅半关闭时仍为假。
     */
    public func isClosed(): Bool { state.engine.isClosed(state) }
}

/** 为提供方拥有且不公开数据操作的文件型资源管理终结。 */
public class ProviderFileTerminal <: DirectResource {
    private let state: FileState

    init(state: FileState) { this.state = state }
    /**
     * 为本资源的绝对截止时间选择时钟域。
     *
     * @return 提供方引擎绑定的时钟。
     */
    public prop clock: Clock { get() { state.engine.clockSource() } }
    /**
     * 检查宿主是否仍允许获取依赖租约。调用者须一直持有与关闭封存句柄相同的锁，直至取得租约。
     *
     * @return 当前允许准入时为真；不能据此判断原生句柄已释放。
     */
    public func admitsDependents(): Bool { state.engine.admitsDependentAcquisitions(state) }
    /**
     * 停止接收新请求并等待在途借用退役；取消可禁止排空，但不免除必要释放。同一绑定共用终结通道，已关闭时重复调用成功。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间。
     * @throws IOException 关闭期间停止或下层释放失败，已完成的释放不会回滚。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func close(options!: IOOptions): Unit { state.engine.terminal(state, options, false).await() }
    /**
     * 跳过排空并等待在途借用退役，必要时把正在进行的关闭升级为中止。同一绑定共用终结通道，已关闭时重复调用成功。
     *
     * @throws IOException 终结清理失败。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func abort(): Unit { state.engine.terminal(state, IOOptions(), true).await() }
    /**
     * 立即查询本资源的终结状态，不等待清理。
     *
     * @return 仅进入已关闭状态后为真；正在终结或仅半关闭时仍为假。
     */
    public func isClosed(): Bool { state.engine.isClosed(state) }
}
