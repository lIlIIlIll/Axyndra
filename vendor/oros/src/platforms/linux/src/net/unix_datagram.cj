package oros_linux.net

import oros.bytes.ByteView
import oros.io.{ClockedIO, IOErrorKind, IOOptions}
import oros.net.{NetworkErrorCode, NetworkIOException, NetworkPhase, UnixDatagram, UnixDatagramReceiveResult, UnixEndpoint}
import oros.time.Clock

/**
 * 持有一个已绑定的 Unix 报文套接字。收发各有一个操作槽，变更对端时独占两者。
 */
public class LinuxUnixDatagramSocket <: ClockedIO {
    private let endpoint: DatagramEndpoint<UnixEndpoint>
    /**
     * 查看绑定时选定的 Unix 地址。
     *
     * @return 此端点绑定的路径或抽象名称。
     */
    public let localAddress: UnixEndpoint

    init(engine: LinuxNetworkEngine, id: Int64, address: UnixEndpoint) {
        endpoint = DatagramEndpoint<UnixEndpoint>(engine, id)
        localAddress = address
    }

    /**
     * 确定操作截止时间所属的时钟域。
     *
     * @return 创建引擎时选定的时钟。
     */
    public prop clock: Clock { get() { endpoint.clock } }
    /**
     * 查看最近成功交付的内核默认对端。
     *
     * @return 已选对端；未连接或端点已退役时为 `None`。
     */
    public prop remoteAddress: ?UnixEndpoint { get() { endpoint.remoteAddress() } }

    /**
     * 选择默认发送对端并启用内核接收过滤。若内核已更改选择但无法交付结果，套接字会退役。
     *
     * @param peer 已命名的目标路径或抽象地址。
     * @param options 取消与截止时间；默认不指定，期限须与引擎时钟同域。
     * @throws IllegalArgumentException 地址未命名或期限时钟域不匹配。
     * @throws IllegalStateException 当前没有已注册的 Oros 任务作用域。
     * @throws IOException 控制与收发冲突、端点关闭、操作停止或内核调用失败。
     */
    public func connect(peer: UnixEndpoint, options!: IOOptions = IOOptions()): Unit {
        let kind = namedUnixKind(peer)
        endpoint.borrow(DatagramLane.Peer, options, { => endpoint.engine.connectUnixDatagram(endpoint, peer, kind, options) })
    }

    /**
     * 向内核选定的默认对端发送一条报文。
     *
     * @param source 本次借用的报文，允许为空。
     * @param options 取消与截止时间；默认不指定，期限须与引擎时钟同域。
     * @return 成功发送的字节数，等于载荷长度。
     * @throws NetworkIOException 尚未连接默认对端。
     * @throws IllegalArgumentException 截止时间与引擎时钟域不匹配。
     * @throws IllegalStateException 当前没有已注册的 Oros 任务作用域。
     * @throws IOException 已关闭、操作冲突、超出预算、停止或未能发送整条报文。
     */
    public func send(source: ByteView, options!: IOOptions = IOOptions()): Int64 {
        endpoint.borrow(DatagramLane.Send, options, { =>
            if (endpoint.activePeer().isNone()) {
                throw NetworkIOException(NetworkPhase.DatagramSend, NetworkErrorCode.NotConnected, IOErrorKind.Other, 0)
            }
            endpoint.engine.sendUnixDatagram(endpoint.id, None, source, options)
        })
    }

    /**
     * 向指定地址发送一条报文，不切换默认对端。
     *
     * @param peer 已命名的目标路径或抽象地址。
     * @param source 本次借用的报文，允许为空。
     * @param options 取消与截止时间；默认不指定，期限须与引擎时钟同域。
     * @return 成功发送的字节数，等于载荷长度。
     * @throws IllegalStateException 当前没有已注册的 Oros 任务作用域。
     * @throws IOException 已关闭、操作冲突、超出预算、停止或未能发送整条报文。
     * @throws IllegalArgumentException 地址未命名或期限时钟域不匹配。
     */
    public func sendTo(peer: UnixEndpoint, source: ByteView, options!: IOOptions = IOOptions()): Int64 {
        let kind = namedUnixKind(peer)
        endpoint.borrow(DatagramLane.Send, options,
            { => endpoint.engine.sendUnixDatagram(endpoint.id, Some((peer, kind)), source, options) })
    }

    /**
     * 消费一条报文，缓冲区不足时只复制前缀；空报文不是 EOF。
     *
     * @param destination 本次独占借用的目标数组，长度为零仍会消费报文。
     * @param options 取消与截止时间；默认不指定，期限须与引擎时钟同域。
     * @return 发送方地址（可能未命名）、复制字节数及原报文长度，可据此判断截断。
     * @throws IllegalArgumentException 截止时间与引擎时钟域不匹配。
     * @throws IllegalStateException 当前没有已注册的 Oros 任务作用域。
     * @throws IOException 端点关闭、收取冲突、容量不足、操作停止或接收失败。若已有进度，`transferred` 对应已写入的前缀。
     */
    public func receiveFrom(destination: Array<Byte>, options!: IOOptions = IOOptions()): UnixDatagram {
        endpoint.borrow(DatagramLane.Receive, options,
            { => endpoint.engine.receiveUnixDatagram(endpoint.id, destination, options) })
    }

    /**
     * 消费一条报文，按指定容量保存独立的只读前缀，超出的尾部丢弃。
     *
     * @param capacity 最多保留的非负字节数，受网络引擎载荷预算约束；零容量也消费一条报文。
     * @param options 取消与截止时间；默认不指定，期限须与引擎时钟同域。
     * @return 报文元数据和独立保存的有效前缀。
     * @throws IllegalArgumentException 容量越界或期限时钟域不匹配。
     * @throws IllegalStateException 当前没有已注册的 Oros 任务作用域。
     * @throws IOException 已关闭、收取冲突、容量超过引擎预算、操作停止或接收失败。
     */
    public func receive(capacity: Int64, options!: IOOptions = IOOptions()): UnixDatagramReceiveResult {
        if (capacity < 0) { throw IllegalArgumentException("Unix datagram receive capacity cannot be negative") }
        endpoint.borrow(DatagramLane.Receive, options, { =>
            endpoint.engine.checkDatagramReceiveCapacity(capacity)
            let storage = Array<Byte>(capacity, repeat: 0)
            let message = endpoint.engine.receiveUnixDatagram(endpoint.id, storage, options)
            UnixDatagramReceiveResult(message, ByteView(storage).slice(0, message.transferred))
        })
    }

    /**
     * 停止接纳新操作，等待该端点及在途请求退役，不关闭引擎，也不删除路径节点。
     *
     * @throws IllegalStateException 时钟回调试图等待自身操作。
     * @throws IOException 原生端点释放失败。
     */
    public func close(): Unit { endpoint.close() }
}
