package oros.net

import oros.concurrent.CancellationToken
import oros.io.{ClockedIO, IOErrorKind, IOException, IOOptions}
import oros.time.Clock
import std.net.IPSocketAddress

/**
 * 通过指定路由解析并拨号；DNS 和 TCP 在调用方总期限内分别限时。竞速和某些拨号器要求活跃的任务作用域。
 */
public class TcpConnector <: ClockedIO {
    private let dialer: TcpDialer
    private let resolver: ?Resolver
    private let timeouts: NetworkTimeoutPolicy
    private let observer: ?NetworkObserver
    private let race: ?TcpRacePolicy

    /**
     * 组合拨号器、名称解析和选址策略，不立即连接。
     *
     * @param dialer 使用其时钟并向其提交目标的拨号器。
     * @param resolver 主机名解析器，默认不配置；数字地址不需要解析器。
     * @param timeouts 阶段时长上限，默认不另设上限。
     * @param observer 可选的网络观察器，默认不记录。
     * @param race 可选的交错竞速策略，默认按输入顺序逐个尝试。
     */
    public init(dialer: TcpDialer, resolver!: ?Resolver = None,
        timeouts!: NetworkTimeoutPolicy = NetworkTimeoutPolicy(), observer!: ?NetworkObserver = None,
        race!: ?TcpRacePolicy = None) {
        this.dialer = dialer
        this.resolver = resolver
        this.timeouts = timeouts
        this.observer = observer
        this.race = race
    }

    /**
     * 为连接操作提供统一计时基准。
     *
     * @return 底层拨号器的时钟。
     */
    public prop clock: Clock { get() { dialer.clock } }

    /**
     * 只替换新路由中的解析器，不改变现有使用方。
     *
     * @param replacement 新路由采用的解析器。
     * @return 保留原拨号器、限额、观察器和竞速策略的新连接器。
     */
    public func withResolver(replacement: Resolver): TcpConnector {
        TcpConnector(dialer, resolver: Some(replacement), timeouts: timeouts, observer: observer, race: race)
    }

    /**
     * 在每次派发拨号前检查所有者令牌，已停止的候选报告 Cancelled(0)。不唤醒解析或中断已派发的连接，这些操作仍由 IOOptions 控制。
     *
     * @param stop 用于拒绝后续派发的原始所有者令牌。
     * @return 保留原解析器和策略、增加派发检查的新连接器。
     */
    public func withDialCancellation(stop: CancellationToken): TcpConnector {
        TcpConnector(DispatchCheckedDialer(dialer, stop), resolver: resolver, timeouts: timeouts,
            observer: observer, race: race)
    }

    /**
     * 直接拨打数字地址，或先解析主机名再按路由策略连接。
     *
     * @param host 目标主机名或数字 IP 地址。
     * @param port 目标服务端口。
     * @param options 调用方的取消和截止选项，默认使用 IOOptions()。
     * @return 由调用方负责关闭的已移交连接。
     * @throws IOException 操作停止、解析或拨号失败，或没有候选。
     * @throws ConnectRaceFailure 竞速耗尽候选或在协调中停止、清理失败。
     * @throws IllegalStateException 启用竞速但没有活跃的任务作用域。
     */
    public func connect(host: String, port: UInt16, options!: IOOptions = IOOptions()): TcpConnection {
        open(host, port, options, None)
    }

    /**
     * 直接拨打数字地址，或先解析主机名再按路由策略连接。本次竞速的处置标记应在调用返回或抛错后读取。
     *
     * @param host 目标主机名或数字 IP 地址。
     * @param port 目标服务端口。
     * @param retirement 仅供本次打开使用的新退役记录。
     * @param options 调用方的取消和截止选项，默认使用 IOOptions()。
     * @return 由调用方负责关闭的已移交连接。
     * @throws IOException 操作停止、解析或拨号失败，或没有候选。
     * @throws ConnectRaceFailure 竞速耗尽候选或在协调中停止、清理失败。
     * @throws IllegalStateException 启用竞速但没有活跃的任务作用域。
     */
    public func connect(host: String, port: UInt16, retirement: TcpDialRetirement,
        options!: IOOptions = IOOptions()): TcpConnection {
        open(host, port, options, Some(retirement))
    }

    private func open(host: String, port: UInt16, options: IOOptions, retirement: ?TcpDialRetirement): TcpConnection {
        let clock = this.clock
        options.checkActive(clock)
        let diagnostics = observer.map { sink => sink.forConnection(clock) }
        let endpoints = resolveEndpoints(host, port, resolver, timeouts, options: options, observer: diagnostics)
        requireTcpCandidates(endpoints)
        connectTcpCandidates(dialer, endpoints, NetworkBudget(clock, options: options, policy: timeouts),
            diagnostics, race, retirement)
    }
}

// Both sequential and raced connect reach this boundary inside their observer call.
private class DispatchCheckedDialer <: TcpDialer {
    DispatchCheckedDialer(private let inner: TcpDialer, private let stop: CancellationToken) {}

    public prop clock: Clock { get() { inner.clock } }
    public func connect(peer: IPSocketAddress, options!: IOOptions): TcpConnection {
        if (stop.isCancellationRequested) { throw IOException(IOErrorKind.Cancelled, 0) }
        inner.connect(peer, options: options)
    }
}
