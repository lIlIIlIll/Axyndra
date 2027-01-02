package oros_linux.net

import oros.io.IOOptions
import oros.net.{UnixConnection, UnixEndpoint}
import oros.time.Clock

/**
 * 持有一个已绑定的 Unix 流监听器，已交付连接与监听器独立关闭。
 */
public class LinuxUnixListener {
    private let engine: LinuxNetworkEngine
    private let id: Int64
    private let local: UnixEndpoint

    init(engine: LinuxNetworkEngine, id: Int64, local: UnixEndpoint) {
        this.engine = engine
        this.id = id
        this.local = local
    }

    /**
     * 确定操作截止时间所属的时钟域。
     *
     * @return 创建引擎时选定的时钟。
     */
    public prop clock: Clock { get() { engine.clock } }
    /**
     * 查看绑定时选定的 Unix 地址。
     *
     * @return 此端点绑定的路径或抽象名称。
     */
    public prop localAddress: UnixEndpoint { get() { local } }

    /**
     * 在当前任务作用域等待并接管一条连接。
     *
     * @param options 调用方的取消与截止时间，期限须与引擎时钟同域。
     * @return 带有内核报告地址的双工连接；调用方独立关闭，关闭监听器不会撤回它。
     * @throws IllegalArgumentException 截止时间与引擎时钟域不匹配。
     * @throws IllegalStateException 当前没有已注册的 Oros 任务作用域。
     * @throws IOException 获取被取消、超时、容量不足、端点关闭或系统调用失败。
     */
    public func accept(options!: IOOptions): UnixConnection { engine.acceptUnixFrom(id, options) }

    /**
     * 停止接纳新操作，等待该端点及在途请求退役，不关闭引擎，也不删除路径节点。
     *
     * @throws IllegalStateException 时钟回调试图等待自身操作。
     * @throws IOException 原生端点释放失败。
     */
    public func close(): Unit { engine.closeEndpoint(id) }
}
