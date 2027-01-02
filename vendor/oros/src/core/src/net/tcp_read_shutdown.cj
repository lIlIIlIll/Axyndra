package oros.net

import oros.io.{ClockedIO, IOOptions, StreamViews, TcpReadShutdownControl, tcpReadShutdownControl}
import oros.time.Clock

/**
 * 从独占的裸 Internet TCP 连接借用读半关闭能力。不得绕过已接管连接的 HTTP、TLS 或缓冲读取器。
 */
public struct TcpReadShutdown <: ClockedIO {
    private let control: TcpReadShutdownControl

    init(control: TcpReadShutdownControl) { this.control = control }

    /**
     * 沿用原 TCP 连接的计时基准。
     *
     * @return 该流绑定用于检查截止时间的时钟。
     */
    public prop clock: Clock { get() { control.clock } }

    /**
     * 在活跃任务作用域中丢弃未来输入，不发送 FIN 或关闭写向。成功后连空读取也报 Closed 而不是 EOF，连接开放时可重复调用。内核认领前停止不改变读向，之后报告停止仍可能已关闭读向。最终仍须关闭或中止整条连接。
     *
     * @param options 调用方的取消和截止选项，默认使用 IOOptions()。
     * @throws IOException 与在途读取、首次读半关闭或选项操作冲突，额度不足、连接已关闭、操作停止或系统调用失败。
     */
    public func shutdownRead(options!: IOOptions = IOOptions()): Unit {
        control.shutdownRead(options: options)
    }
}

/**
 * 不执行 I/O 地查询 TCP 读半关闭能力。
 *
 * @param views 同一双向绑定的已交付视图。
 * @return 从连接绑定借用的能力；普通流或未装配对应能力时为 None。
 */
public func tcpReadShutdown(views: StreamViews): Option<TcpReadShutdown> {
    tcpReadShutdownControl(views).map { control => TcpReadShutdown(control) }
}
