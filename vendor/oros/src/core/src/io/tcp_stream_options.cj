package oros.io

import oros.time.Clock

/*
 * Closed provider protocol for socket options on an already connected TCP
 * stream. The application-facing names, units and batch policy belong to
 * `oros.net`; this package carries only what a provider must execute, so
 * `oros.io` never depends on `oros.net`.
 *
 * A binding opts in through `ProviderEngine.bindTcpStream`; the adapter it
 * returns must implement `AttachedTcpStreamOptions`. A plain duplex binding has
 * no option capability, and the host exposes none for it.
 */
/** 已连接 TCP 流可查询的套接字选项。 */
public enum ProviderTcpOption {
    /** 查询是否禁用 Nagle 合并。 */
    | NoDelay
    /** 查询是否启用 TCP 保活。 */
    | KeepAlive
    /** 查询内核实际接收缓冲区字节数。 */
    | ReceiveBuffer
    /** 查询内核实际发送缓冲区字节数。 */
    | SendBuffer
}

/** 按类型指定套接字设置，缓冲区请求不保证等于内核最终值。 */
public enum ProviderTcpSetting {
    /** 布尔值为真时禁用 Nagle 合并。 */
    | NoDelay(Bool)
    /** 布尔值为真时启用 TCP 保活。 */
    | KeepAlive(Bool)
    /** 按正整数字节数请求接收缓冲区。 */
    | ReceiveBuffer(Int32)
    /** 按正整数字节数请求发送缓冲区。 */
    | SendBuffer(Int32)
}

/**
 * 连接的 TCP 选项适配器。每次调用占用专用控制槽，每个系统调用单独竞争许可；请求中的 Flush 仅作载体，委托后须先发布再报告裁决权退役。
 */
public interface AttachedTcpStreamOptions <: AttachedProvider {
    /**
     * 查询内核有效值并写入完成记录的 value；布尔值用零或一，缓冲区用字节数，传输进度为零。
     *
     * @param admitted 宿主本次派发的准入对象、上下文、请求及预算。
     * @param option 要查询有效值的 TCP 套接字选项。
     */
    func invokeTcpOptionQuery(admitted: AdmittedRequest, option: ProviderTcpOption): Unit

    /**
     * 顺序应用设置；失败保留已生效的前缀，传输进度仍为零。
     *
     * @param admitted 宿主本次派发的准入对象、上下文、请求及预算。
     * @param settings 仅在本同步调用中借用的有序设置；跨返回保留工作时须先自行编码。
     */
    func invokeTcpOptionBatch(admitted: AdmittedRequest, settings: Array<ProviderTcpSetting>): Unit
}

/* Which closed control call an admission dispatches. Host-internal. */
enum TcpControlCall {
    | Query(ProviderTcpOption)
    | Batch(Array<ProviderTcpSetting>)
}

/**
 * 与已连接 TCP 流共享停止、时钟和退役的选项控制。与非空数据请求及首次半关闭互斥，不另占普通完成数和原生字节配额。
 */
public struct TcpStreamSocketOptions {
    private let state: FileState

    init(state: FileState) { this.state = state }

    /**
     * 为本资源的绝对截止时间选择时钟域。
     *
     * @return 提供方引擎绑定的时钟。
     */
    public prop clock: Clock { get() { state.engine.clockSource() } }

    /**
     * 在专用控制槽上等待一次内核选项查询。
     *
     * @param option 要查询有效值的 TCP 套接字选项。
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @return 布尔开关为零或一，缓冲区为内核实际字节数。
     * @throws IOException 绑定已关闭、控制槽或数据方向正忙、请求被停止或提供方操作失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func query(option: ProviderTcpOption, options!: IOOptions = IOOptions()): Int64 {
        state.engine.tcpOptionQuery(state, option, options)
    }

    /**
     * 按顺序应用设置快照；停止或原生失败不回滚已生效的前缀。
     *
     * @param settings 最多四项、种类不重复的设置，缓冲区请求须为正字节数。
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @throws IOException 绑定已关闭、控制槽或数据方向正忙、请求被停止或提供方操作失败。
     * @throws IllegalArgumentException 数量不在零至四项之间、选项重复或缓冲区大小非正；截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func configure(settings: Array<ProviderTcpSetting>, options!: IOOptions = IOOptions()): Unit {
        configureFrom(settings.size, { index => settings[index] }, options: options)
    }

    /**
     * 在准入和安装截止时间前逐项取值一次，校验并派发同一快照。数量过多也先取值再拒绝，回调异常直接传播；执行中失败保留已生效前缀。
     *
     * @param count 设置项数，允许零至四项。
     * @param at 按从零开始的下标生成设置，不得重复选项；缓冲区请求须为正字节数。
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @throws IOException 绑定已关闭、控制槽或数据方向正忙、请求被停止或提供方操作失败。
     * @throws IllegalArgumentException 数量不在零至四项之间、选项重复或缓冲区大小非正；截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func configureFrom(count: Int64, at: (Int64) -> ProviderTcpSetting,
        options!: IOOptions = IOOptions()): Unit {
        state.engine.tcpOptionBatchFrom(state, count, at, options)
    }
}

/**
 * 从流视图投影套接字选项控制，不另外持有资源。
 *
 * @param views 待查询能力的同一绑定的流视图。
 * @return 通过 bindTcpStream 装配时返回控制对象，普通流为 None。
 */
public func tcpStreamSocketOptions(views: StreamViews): Option<TcpStreamSocketOptions> {
    match (views.direct.tcpOptionState()) {
        case Some(state) => Some(TcpStreamSocketOptions(state))
        case None => None<TcpStreamSocketOptions>
    }
}
