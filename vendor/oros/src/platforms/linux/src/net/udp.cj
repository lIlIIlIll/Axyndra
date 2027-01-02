package oros_linux.net

import oros.bytes.ByteView
import oros.io.{ClockedIO, IOErrorKind, IOException, IOOptions}
import oros.net.{Datagram, NetworkErrorCode, NetworkIOException, NetworkPhase, UdpReceiveResult, UdpSocketOptionName,
    UdpSocketSetting}
import oros.time.Clock
import std.net.{IPAddress, IPSocketAddress}

// The portable send and allocation limit also applies to IPv6; the original
// datagram length reported on truncation can be larger on that family.
private let MaximumUdpPayload = UdpReceiveResult.MaximumIpv4Payload

/**
 * 持有一个 UDP 套接字。发送与接收可以同时进行，同方向冲突或与控制操作竞争时立即报告 `Busy`。
 */
public class LinuxUdpSocket <: ClockedIO {
    private let bound: IPSocketAddress
    private let endpoint: DatagramEndpoint<IPSocketAddress>
    private var memberships: ?UdpMemberships = None

    init(engine: LinuxNetworkEngine, id: Int64, bound: IPSocketAddress) {
        this.bound = bound
        endpoint = DatagramEndpoint<IPSocketAddress>(engine, id)
    }

    /**
     * 确定操作截止时间所属的时钟域。
     *
     * @return 创建引擎时选定的时钟。
     */
    public prop clock: Clock { get() { endpoint.clock } }
    /**
     * 查看绑定时内核实际选定的本地端点。
     *
     * @return 包含实际端口号的 IP 套接字地址。
     */
    public prop localAddress: IPSocketAddress { get() { bound } }
    /**
     * 查看最近成功交付的内核默认对端。
     *
     * @return 已选对端；未连接或端点已退役时为 `None`。
     */
    public prop remoteAddress: ?IPSocketAddress { get() { endpoint.remoteAddress() } }

    /**
     * 选择默认发送对端并过滤新到的报文，不执行握手。控制已发出但结果无法确认时退役套接字。
     *
     * @param destination 与本地地址同族且端口非零的目标地址。
     * @param options 取消与截止时间；默认不指定，期限须与引擎时钟同域。
     * @throws IllegalArgumentException 目标端口为零或期限时钟域不匹配。
     * @throws NetworkIOException 地址族不符或内核拒绝目标。
     * @throws IOException 控制与收发冲突、端点关闭、操作停止或内核调用失败。
     */
    public func connect(destination: IPSocketAddress, options!: IOOptions = IOOptions()): Unit {
        validatePeer(destination)
        setPeer(Some(destination), options)
    }

    /**
     * 清除默认对端与接收过滤，保留本地绑定；未连接时无需更改。控制发出后若无法确认结果则退役套接字。
     *
     * @param options 取消与截止时间；默认不指定，期限须与引擎时钟同域。
     * @throws IllegalArgumentException 截止时间与引擎时钟域不匹配。
     * @throws IOException 控制与收发冲突、端点关闭、操作停止或内核调用失败。
     */
    public func disconnect(options!: IOOptions = IOOptions()): Unit { setPeer(None, options) }

    private func setPeer(next: ?IPSocketAddress, options: IOOptions): Unit {
        endpoint.borrow(DatagramLane.Peer, options, { =>
            if (next.isNone() && endpoint.activePeer().isNone()) {
                endpoint.publishPeer(None)
                return
            }
            let (status, site) = endpoint.engine.withUdpEndpoint(endpoint.id, options,
                { handle => changeNetworkUdpPeer(handle, next) })
            let issued = site != NetSocketStage.Unspecified
            try {
                try { options.checkActive(clock) }
                catch (stop: IOException) {
                    if (status >= 0) { throw stop }
                    throw IOException(stop.kind, 0, nativeStatus: -status, causes: [stop])
                }
                if (status < 0) {
                    throw udpPeerFailure(site, netCallFailure(status, "UDP peer control failed"), bound, next)
                }
                let actual: ?IPSocketAddress = if (next.isSome()) {
                    endpoint.engine.withUdpEndpoint(endpoint.id, options, { handle =>
                        Some(readNetworkAddress(handle, NetAddressSelector.Peer).getOrThrow())
                    })
                } else { None<IPSocketAddress> }
                endpoint.publishPeer(actual)
            } catch (failure: Exception) { retireUncertainPeer(issued); throw failure }
              catch (failure: Error) { retireUncertainPeer(issued); throw failure }
        })
    }

    private func retireUncertainPeer(issued: Bool): Unit {
        if (issued) { try { close() } catch (_: Exception) {} catch (_: Error) {} }
    }

    /**
     * 向内核选定的默认对端发送一条报文。
     *
     * @param source 本次借用的报文，允许为空，最多 65507 字节。
     * @param options 取消与截止时间；默认不指定，期限须与引擎时钟同域。
     * @return 成功发送的字节数，等于载荷长度。
     * @throws NetworkIOException 尚未连接默认对端或报文超过 65507 字节。
     * @throws IllegalArgumentException 截止时间与引擎时钟域不匹配。
     * @throws IllegalStateException 当前没有已注册的 Oros 任务作用域。
     * @throws IOException 已关闭、操作冲突、超出预算、停止或未能发送整条报文。
     */
    public func send(source: ByteView, options!: IOOptions = IOOptions()): Int64 {
        sendOne(None, source, options)
    }

    /**
     * 发送一条报文，不更改默认对端或接收过滤。
     *
     * @param destination 与本地地址同族且端口非零的目标地址。
     * @param source 本次借用的报文，允许为空，最多 65507 字节。
     * @param options 取消与截止时间；默认不指定，期限须与引擎时钟同域。
     * @return 成功发送的字节数，等于载荷长度。
     * @throws IllegalStateException 当前没有已注册的 Oros 任务作用域。
     * @throws IOException 已关闭、操作冲突、超出预算、停止或未能发送整条报文。
     * @throws IllegalArgumentException 目标端口为零或期限时钟域不匹配。
     * @throws NetworkIOException 地址族不符或报文过大或内核拒绝目标。
     */
    public func sendTo(destination: IPSocketAddress, source: ByteView, options!: IOOptions = IOOptions()): Int64 {
        validatePeer(destination)
        sendOne(Some(destination), source, options)
    }

    private func sendOne(destination: ?IPSocketAddress, source: ByteView, options: IOOptions): Int64 {
        if (source.size > MaximumUdpPayload) {
            throw NetworkIOException(NetworkPhase.DatagramSend, NetworkErrorCode.MessageTooLarge,
                IOErrorKind.LimitExceeded, 0)
        }
        endpoint.borrow(DatagramLane.Send, options, { =>
            if (destination.isNone() && endpoint.activePeer().isNone()) {
                throw NetworkIOException(NetworkPhase.DatagramSend, NetworkErrorCode.NotConnected, IOErrorKind.Other, 0)
            }
            endpoint.engine.sendDatagram(endpoint.id, destination, source, options)
            source.size
        })
    }

    /**
     * 消费一条报文，缓冲区不足时只复制前缀；空报文不是 EOF。
     *
     * @param destination 本次独占借用的目标数组，长度为零仍会消费报文。
     * @param options 取消与截止时间；默认不指定，期限须与引擎时钟同域。
     * @return 发送方地址、复制字节数及原报文长度，可据此判断截断。
     * @throws IllegalArgumentException 截止时间与引擎时钟域不匹配。
     * @throws IllegalStateException 当前没有已注册的 Oros 任务作用域。
     * @throws IOException 端点关闭、收取冲突、容量不足、操作停止或接收失败。若已有进度，`transferred` 对应已写入的前缀。
     */
    public func receiveFrom(destination: Array<Byte>, options!: IOOptions = IOOptions()): Datagram {
        endpoint.borrow(DatagramLane.Receive, options,
            { => endpoint.engine.receiveDatagram(endpoint.id, destination, options) })
    }

    /**
     * 消费一条报文，按指定容量保存独立的只读前缀，超出的尾部丢弃。
     *
     * @param capacity 最多保留的字节数，范围为 0 至 65507；零容量也消费一条报文。
     * @param options 取消与截止时间；默认不指定，期限须与引擎时钟同域。
     * @return 报文元数据和独立保存的有效前缀。
     * @throws IllegalArgumentException 容量越界或期限时钟域不匹配。
     * @throws IllegalStateException 当前没有已注册的 Oros 任务作用域。
     * @throws IOException 已关闭、收取冲突、容量超过引擎预算、操作停止或接收失败。
     */
    public func receive(capacity: Int64, options!: IOOptions = IOOptions()): UdpReceiveResult {
        if (capacity < 0 || capacity > MaximumUdpPayload) {
            throw IllegalArgumentException("UDP receive capacity must be within 0..65507")
        }
        endpoint.borrow(DatagramLane.Receive, options, { =>
            endpoint.engine.checkDatagramReceiveCapacity(capacity)
            let storage = Array<Byte>(capacity, repeat: 0)
            let message = endpoint.engine.receiveDatagram(endpoint.id, storage, options)
            // The request has retired and no other caller has seen storage.
            UdpReceiveResult.takeOwnership(message, storage)
        })
    }

    /**
     * 查询内核实际生效的 UDP 选项；Linux 不支持按索引读回 IPv4 组播接口。
     *
     * @param name 查询的套接字选项。
     * @param options 取消与截止时间；默认不指定，期限须与引擎时钟同域。
     * @return 布尔值为 0 或 1，缓冲区大小以字节计，其余为选项对应的整数值。
     * @throws IllegalArgumentException 截止时间与引擎时钟域不匹配。
     * @throws IOException 控制与收发冲突、端点关闭、操作停止或内核调用失败。
     */
    public func getOption(name: UdpSocketOptionName, options!: IOOptions = IOOptions()): Int64 {
        endpoint.borrow(DatagramLane.Peer, options, { =>
            endpoint.engine.withUdpEndpoint(endpoint.id, options,
                { handle => networkUdpOption(handle, udpOptionNumber(name), None, bound) })
        })
    }

    /**
     * 先检查整批参数再依次设置；中途停止或内核拒绝时，已生效的前缀不回滚。
     *
     * @param settings 最多七个互不重复且适用于当前地址族的设置；缓冲区字节数须为正且不超过 `Int32.Max`。
     * @param options 取消与截止时间；默认不指定，期限须与引擎时钟同域。
     * @throws IllegalArgumentException 设置重复、数量或取值越界，或期限时钟域不匹配。
     * @throws NetworkIOException 地址族不支持该选项。
     * @throws IOException 控制与收发冲突、端点关闭、操作停止或内核调用失败。
     */
    public func configure(settings: Array<UdpSocketSetting>, options!: IOOptions = IOOptions()): Unit {
        let prepared = prepareUdpSettings(settings, bound.isIPv6())
        endpoint.borrow(DatagramLane.Peer, options, { =>
            for ((name, value) in prepared) {
                let _ = endpoint.engine.withUdpEndpoint(endpoint.id, options,
                    { handle => networkUdpOption(handle, name, Some(value), bound) })
            }
        })
    }

    /**
     * 在指定接口加入组播组；每个套接字最多持有 16 个组和接口组合。
     *
     * @param group 与套接字同族且不带区域标识的组播地址。
     * @param interfaceIndex 接口索引，须能表示为非负 `Int32`；默认 0 代表默认接口，同组不能混用默认与显式接口。
     * @param options 取消与截止时间；默认不指定，期限须与引擎时钟同域。
     * @throws IllegalArgumentException 不是合法组播地址、接口索引越界或期限时钟域不匹配。
     * @throws NetworkIOException 地址族不符、成员关系重复或冲突、名额已满。
     * @throws IOException 控制与收发冲突、端点关闭、操作停止或内核调用失败。
     */
    public func joinMulticastGroup(group: IPAddress, interfaceIndex!: UInt32 = 0, options!: IOOptions = IOOptions()): Unit {
        changeMembership(UdpMembership(group, interfaceIndex, bound.isIPv6()), true, options)
    }

    /**
     * 退出与加入时地址及接口完全相同的组播成员关系。
     *
     * @param group 与套接字同族且不带区域标识的组播地址。
     * @param interfaceIndex 接口索引，须能表示为非负 `Int32`；默认 0 代表默认接口，同组不能混用默认与显式接口。
     * @param options 取消与截止时间；默认不指定，期限须与引擎时钟同域。
     * @throws IllegalArgumentException 不是合法组播地址、接口索引越界或期限时钟域不匹配。
     * @throws NetworkIOException 地址族不符或未加入指定组合。
     * @throws IOException 控制与收发冲突、端点关闭、操作停止或内核调用失败。
     */
    public func leaveMulticastGroup(group: IPAddress, interfaceIndex!: UInt32 = 0, options!: IOOptions = IOOptions()): Unit {
        changeMembership(UdpMembership(group, interfaceIndex, bound.isIPv6()), false, options)
    }

    private func changeMembership(request: UdpMembership, join: Bool, options: IOOptions): Unit {
        endpoint.borrow(DatagramLane.Peer, options, { =>
            if (memberships.isNone()) { memberships = Some(UdpMemberships()) }
            memberships.getOrThrow().apply(request, join, { =>
                endpoint.engine.withUdpEndpoint(endpoint.id, options, { handle =>
                    networkUdpMembership(handle, request.parts, request.index, join, bound)
                })
            })
        })
    }

    /**
     * 停止接纳新操作，等待该端点及在途请求退役，不关闭引擎。
     *
     * @throws IllegalStateException 时钟回调试图等待自身操作。
     * @throws IOException 原生端点释放失败。
     */
    public func close(): Unit { endpoint.close() }

    private func validatePeer(destination: IPSocketAddress): Unit {
        if (destination.port == 0) { throw IllegalArgumentException("UDP peer port must be nonzero") }
        if (bound.isIPv6() != destination.isIPv6()) {
            throw NetworkIOException(NetworkPhase.AddressSelection, NetworkErrorCode.UnsupportedFamily, IOErrorKind.Other, 0)
        }
    }
}
