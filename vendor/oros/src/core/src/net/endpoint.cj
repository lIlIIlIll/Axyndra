package oros.net

import oros.bytes.ByteView
import oros.io.{ClockedIO, IOException, IOOptions, StreamViews}
import std.net.{IPAddress, IPSocketAddress}

/**
 * 按调用方显式选择的策略解析端点；导入网络包不会触发 DNS。
 */
public interface Resolver <: ClockedIO {
    /**
     * 按照解析器的地址选择策略将主机映射到服务端点。
     *
     * @param host 目标主机名或数字 IP 地址。
     * @param port 目标服务端口。
     * @param options 本次调用的取消和绝对截止选项。
     * @return 按解析策略排列并带指定端口的地址数组。
     * @throws IOException 解析失败或操作停止。
     */
    func resolve(host: String, port: UInt16, options!: IOOptions): Array<IPSocketAddress>
}

/**
 * 数字地址直接构造单个端点，不查询解析器或检查 DNS 预算。主机名使用显式解析器；后续拨号仍须检查停止状态。
 *
 * @param host 目标主机名或数字 IP 地址。
 * @param port 目标服务端口。
 * @param resolver 主机名解析器，数字地址可传 None。
 * @param options 调用方的取消和截止选项，默认使用 IOOptions()。
 * @return 单个数字地址端点或解析器给出的端点数组。
 * @throws IllegalArgumentException 主机为空或含 NUL。
 * @throws IllegalStateException 主机不是数字地址且未指定解析器。
 * @throws IOException 查询失败或操作停止。
 */
public func resolveEndpoints(host: String, port: UInt16, resolver: Option<Resolver>,
    options!: IOOptions = IOOptions()): Array<IPSocketAddress> {
    resolveEndpoints(host, port, resolver, NetworkTimeoutPolicy(), options: options)
}

/**
 * 数字地址直接构造单个端点，不查询解析器或检查 DNS 预算。主机名使用显式解析器及其时钟上的 DNS 阶段限额；后续拨号仍须检查停止状态。
 *
 * @param host 目标主机名或数字 IP 地址。
 * @param port 目标服务端口。
 * @param resolver 主机名解析器，数字地址可传 None。
 * @param timeouts 仅在实际解析时应用的阶段策略。
 * @param options 调用方的取消和截止选项，默认使用 IOOptions()。
 * @param observer 可选的网络观察器，默认不记录。
 * @return 单个数字地址端点或解析器给出的端点数组。
 * @throws IllegalArgumentException 主机为空或含 NUL。
 * @throws IllegalStateException 主机不是数字地址且未指定解析器。
 * @throws IOException 查询失败或操作停止。
 */
public func resolveEndpoints(host: String, port: UInt16, resolver: Option<Resolver>,
    timeouts: NetworkTimeoutPolicy, options!: IOOptions = IOOptions(), observer!: ?NetworkObserver = None): Array<IPSocketAddress> {
    if (host.isEmpty() || host.contains("\u{0}")) {
        throw IllegalArgumentException("An endpoint requires a nonempty host without NUL")
    }
    if (let Some(address) <- IPAddress.tryParse(host)) {
        // Numeric projection neither queries the resolver nor enters a DNS budget.
        if (let Some(sink) <- observer) { sink.literalWithoutQuery(resolver) }
        return [IPSocketAddress(address, port)]
    }
    if (let Some(policy) <- resolver) {
        let clock = policy.clock
        let dns = NetworkBudget(clock, options: options, policy: timeouts).forStage(NetworkStage.Dns)
        dns.options.checkActive(clock)
        if (let Some(sink) <- observer) {
            let (addresses, _) = observeNetworkCall(sink, None, clock, dns, { => policy.resolve(host, port, options: dns.options) })
            return addresses
        }
        return policy.resolve(host, port, options: dns.options)
    }
    throw IllegalStateException("Resolving a hostname requires an explicit resolver")
}

/**
 * TCP 连接交付时的两端地址和共享同一双向绑定的流视图。
 */
public struct TcpConnection {
    /**
     * 连接交付时记录的本地端点。
     *
     * @return 本地TCP 地址。
     */
    public let localAddress: IPSocketAddress
    /**
     * 连接交付时记录的对端。
     *
     * @return 远端TCP 地址。
     */
    public let remoteAddress: IPSocketAddress
    /**
     * 访问同一条已移交流。
     *
     * @return 共享关闭和退役状态的双向流视图。
     */
    public let views: StreamViews

    /**
     * 将端点记录和现有流组合成连接，不执行拨号。
     *
     * @param localAddress 交付时的本地地址。
     * @param remoteAddress 交付时的远端地址。
     * @param views 引用同一双向绑定的流视图。
     */
    public init(localAddress: IPSocketAddress, remoteAddress: IPSocketAddress, views: StreamViews) {
        this.localAddress = localAddress
        this.remoteAddress = remoteAddress
        this.views = views
    }

    /**
     * 用交付时的两端地址标注已建连流的原始失败，关闭后也可用。不执行 I/O，不从 errno 推断操作或决定能否重试。
     *
     * @param operation 调用方确认的收、发、查询、配置、半关闭或关闭操作。
     * @param cause 该操作抛出的原始异常。
     * @return 关闭归入 Closing，其余支持的操作归入 Active 的失败记录。
     * @throws IllegalArgumentException 操作不适用于已建立的 TCP 流。
     */
    public func failure(operation: SocketOperation, cause: IOException): SocketFailure {
        let stage = match (operation) {
            case Close => SocketFailureStage.Closing
            case GetOption | SetOption | Receive | Send | Shutdown => SocketFailureStage.Active
            case _ => throw IllegalArgumentException("Not an established TCP stream operation")
        }
        let facts = SocketEndpointEvidence(observedLocal: Some(SocketEndpoint.Internet(localAddress)),
            observedRemote: Some(SocketEndpoint.Internet(remoteAddress)))
        SocketFailure(stage, operation, cause, endpoints: Some(facts))
    }

    /**
     * 查询已连接 TCP 流的运行时选项能力。
     *
     * @return 从连接绑定借用的能力；普通流或未装配对应能力时为 None。
     */
    public prop socketOptions: Option<TcpStreamOptions> {
        get() { tcpStreamOptions(views) }
    }

    /**
     * 借用读半关闭能力，不转移任何流视图的终结权。
     *
     * @return 从连接绑定借用的能力；普通流或未装配对应能力时为 None。
     */
    public prop readShutdown: Option<TcpReadShutdown> {
        get() { tcpReadShutdown(views) }
    }
}

/**
 * 按指定 IP 端点打开 TCP 流的拨号接口。
 */
public interface TcpDialer <: ClockedIO {
    /**
     * 连接一个已解析的目标，不进行主机名选择。
     *
     * @param peer 目标 IP 地址和端口。
     * @param options 本次调用的取消和绝对截止选项。
     * @return 由调用方负责关闭的已移交连接。
     * @throws IOException 无法建立连接或操作停止。
     */
    func connect(peer: IPSocketAddress, options!: IOOptions): TcpConnection
}

/**
 * 接受 TCP 连接，关闭监听器不影响已移交的流。
 */
public interface TcpListener <: ClockedIO {
    /**
     * 报告监听器绑定的端点。
     *
     * @return 实际监听的本地地址和端口。
     */
    prop localAddress: IPSocketAddress
    /**
     * 等待并移交一条新连接。
     *
     * @param options 本次调用的取消和绝对截止选项。
     * @return 由调用方负责关闭的已移交连接。
     * @throws IOException 监听器已关闭、接收失败或操作停止。
     */
    func accept(options!: IOOptions): TcpConnection
    /**
     * 停止接受新连接，已移交的连接仍由各自所有者关闭。
     */
    func close(): Unit
}

/**
 * 记录单条数据报的来源和截断前后的长度；空报文不表示 EOF。
 */
public struct Datagram {
    /**
     * 数据报的实际来源。
     *
     * @return 发送方的 IP 地址和端口。
     */
    public let source: IPSocketAddress
    /**
     * 本次保留的正文长度。
     *
     * @return 已复制的字节数，可能为零。
     */
    public let transferred: Int64
    /**
     * 截断前的数据报长度。
     *
     * @return 原始正文的总字节数。
     */
    public let datagramBytes: Int64

    /**
     * 核对已保留的前缀与原始报文的长度关系。
     *
     * @param source 发送方的 IP 地址和端口。
     * @param transferred 实际保留的非负字节数。
     * @param datagramBytes 截断前的报文字节数。
     * @throws IllegalArgumentException 前缀长度为负或超过原始长度。
     */
    public init(source: IPSocketAddress, transferred: Int64, datagramBytes: Int64) {
        if (transferred < 0 || datagramBytes < transferred) {
            throw IllegalArgumentException("Datagram prefix must fit the datagram")
        }
        this.source = source
        this.transferred = transferred
        this.datagramBytes = datagramBytes
    }

    /**
     * 区分收到空报文和零容量截断。
     *
     * @return 仅当保留的字节数小于原长时为真。
     */
    public prop truncated: Bool { get() { transferred < datagramBytes } }
}

/**
 * 保留报文边界的收发接口，每次成功操作只处理一条报文，包括空报文。
 */
public interface DatagramSocket <: ClockedIO {
    /**
     * 报告数据报套接字的本地绑定。
     *
     * @return 实际绑定的 IP 地址和端口。
     */
    prop localAddress: IPSocketAddress
    /**
     * 按给定目的地发送一条报文，不改变默认对端。
     *
     * @param peer 本条报文的目的地址和端口。
     * @param source 完整报文的字节视图，允许为空。
     * @param options 本次调用的取消和绝对截止选项。
     * @throws IOException 无法发送该报文或操作停止。
     */
    func sendTo(peer: IPSocketAddress, source: ByteView, options!: IOOptions): Unit
    /**
     * 消费一条数据报，超出目标容量的尾部不留给下一次接收。
     *
     * @param destination 由调用方提供的接收区，零容量也消费一条报文。
     * @param options 本次调用的取消和绝对截止选项。
     * @return 报告来源、已写前缀长度和报文原长的记录。
     * @throws IOException 接收失败或操作停止。
     */
    func receiveFrom(destination: Array<Byte>, options!: IOOptions): Datagram
    /**
     * 关闭此套接字，停止后续报文收发。
     */
    func close(): Unit
}

/**
 * 单条 UDP 数据报的只读前缀和原始长度记录。
 */
public struct UdpReceiveResult {
    /**
     * 保留截断前的报文信息。
     *
     * @return 来源、已复制长度和原长。
     */
    public let datagram: Datagram
    /**
     * 只读的已接收正文。
     *
     * @return 长度恰为 transferred 字节的前缀视图。
     */
    public let payload: ByteView

    /**
     * 限制不含 IPv4 和 UDP 首部的原始载荷。
     *
     * @return 最多 65507 字节，IPv6 原长不受此常量限制。
     */
    public static let MaximumIpv4Payload: Int64 = 65507

    /**
     * 先检查长度，再仅复制指定范围；以后修改原数组不影响结果。
     *
     * @param datagram 记录来源、已传输字节数和报文原长的元数据。
     * @param payload 长度必须等于 transferred 的正文视图。
     * @throws IllegalArgumentException 前缀长度不匹配或 IPv4 原长超过 65507 字节。
     */
    public init(datagram: Datagram, payload: ByteView) {
        checkLength(datagram)
        if (payload.size != datagram.transferred) {
            throw IllegalArgumentException("UDP payload must match the reported datagram prefix")
        }
        this.datagram = datagram
        this.payload = if (payload.size == 0) { ByteView.empty } else { ByteView(payload.toArray()) }
    }

    /**
     * 不复制地接管存储，成功后调用方必须放弃包括切片在内的全部可写别名；失败时所有权不变。
     *
     * @param datagram 记录来源、已传输字节数和报文原长的元数据。
     * @param storage 至少含 transferred 字节的独占数组。
     * @return 只读前缀和元数据，非空前缀保留整个数组。
     * @throws IllegalArgumentException 存储不足或 IPv4 原长超过 65507 字节。
     */
    public static func takeOwnership(datagram: Datagram, storage: Array<Byte>): UdpReceiveResult {
        checkLength(datagram)
        if (datagram.transferred > storage.size) {
            throw IllegalArgumentException("UDP storage is shorter than the reported prefix")
        }
        UdpReceiveResult(storage, datagram)
    }

    private init(storage: Array<Byte>, datagram: Datagram) {
        this.datagram = datagram
        payload = if (datagram.transferred == 0) { ByteView.empty }
            else { ByteView(storage).slice(0, datagram.transferred) }
    }

    private static func checkLength(datagram: Datagram): Unit {
        if (datagram.datagramBytes > MaximumIpv4Payload && !datagram.source.isIPv6()) {
            throw IllegalArgumentException("IPv4 UDP datagram exceeds the payload limit")
        }
    }
}
