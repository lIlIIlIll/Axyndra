package oros.net

import oros.io.{IOErrorKind, IOException, IOOptions}
import std.collection.ArrayList
import std.net.IPSocketAddress

/**
 * 在同一 TCP 期限内尝试已解析目标。顺序拨号遇取消、超时或关闭即停止；单错原样抛出，多错先列末错，再按尝试顺序列此前错误。竞速时等待所有落选任务退役。
 *
 * @param dialer 使用其时钟并向其提交目标的拨号器。
 * @param endpoints 非空的已解析目标序列。
 * @param options 调用方的取消和截止选项，默认使用 IOOptions()。
 * @param timeouts 阶段时长上限，默认不另设上限。
 * @param observer 可选的网络观察器，默认不记录。
 * @param race 可选的交错竞速策略，默认按输入顺序逐个尝试。
 * @return 由调用方负责关闭的已移交连接。
 * @throws IOException 目标为空、操作停止或顺序拨号失败。
 * @throws ConnectRaceFailure 竞速耗尽候选或在协调中停止、清理失败。
 * @throws IllegalStateException 启用竞速但没有活跃的任务作用域。
 */
public func connectResolved(dialer: TcpDialer, endpoints: Array<IPSocketAddress>,
    options!: IOOptions = IOOptions(), timeouts!: NetworkTimeoutPolicy = NetworkTimeoutPolicy(),
    observer!: ?NetworkObserver = None, race!: ?TcpRacePolicy = None): TcpConnection {
    requireTcpCandidates(endpoints)
    connectTcpCandidates(dialer, endpoints, NetworkBudget(dialer.clock, options: options, policy: timeouts),
        observer, race, None)
}

func requireTcpCandidates(endpoints: Array<IPSocketAddress>): Unit {
    if (endpoints.isEmpty()) { throw IOException(IOErrorKind.Other, "No address to connect", transferred: 0) }
}

func connectTcpCandidates(dialer: TcpDialer, endpoints: Array<IPSocketAddress>, parent: NetworkBudget,
    observer: ?NetworkObserver, race: ?TcpRacePolicy, retirement: ?TcpDialRetirement): TcpConnection {
    if (let Some(policy) <- race) {
        let plan = buildAttemptPlan(endpoints, limit: policy.maximumAttempts, attemptDelay: policy.attemptDelay)
        return raceResolved(dialer, plan, parent, observer, retirement).connection
    }
    let clock = dialer.clock
    let budget = parent.forStage(NetworkStage.TcpConnect)
    let tcp = budget.options
    var earlier: ?ArrayList<Exception> = None
    var index: Int64 = 0
    while (true) {
        try {
            tcp.checkActive(clock)
            if (let Some(sink) <- observer) {
                let endpoint = endpoints[index]
                let (connection, attempt) = observeNetworkCall(sink, Some(index + 1), clock, budget,
                    { => dialer.connect(endpoint, options: tcp) })
                sink.report(NetworkEventKind.TcpConnected, NetworkEventOutcome.Succeeded, attempt, clock)
                return connection
            }
            return dialer.connect(endpoints[index], options: tcp)
        } catch (error: IOException) {
            index++
            if (index == endpoints.size || error.kind == IOErrorKind.Cancelled ||
                error.kind == IOErrorKind.TimedOut || error.kind == IOErrorKind.Closed) {
                if (let Some(failures) <- earlier) {
                    let causes = Array<Exception>(failures.size + 1, { i => if (i == 0) { error } else { failures[i - 1] } })
                    if (let Some(classified) <- (error as NetworkIOException)) {
                        throw NetworkIOException(classified, causes)
                    }
                    throw IOException(error.kind, error.transferred, nativeStatus: error.nativeStatus, causes: causes)
                }
                throw error
            }
            if (earlier.isNone()) { earlier = Some(ArrayList<Exception>()) }
            earlier.getOrThrow().add(error)
        }
    }
    throw IllegalStateException("Unreachable address selection state")
}
