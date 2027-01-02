package oros.net

/**
 * 在UDP 套接字绑定前应用的配置，缓冲区大小是请求值而非内核保证值。
 */
public struct UdpBindOptions {
    /**
     * 是否请求本地地址复用。
     *
     * @return 为真时启用地址复用。
     */
    public let reuseAddress: Bool
    /**
     * 是否请求端口复用。
     *
     * @return 为真时启用端口复用。
     */
    public let reusePort: Bool
    /**
     * 是否限制为 IPv6。
     *
     * @return 未显式设置时为 None。
     */
    public let ipv6Only: ?Bool
    /**
     * 请求的接收缓冲区大小，不保证与内核有效值相同。
     *
     * @return 正字节数，未指定时为 None。
     */
    public let receiveBufferBytes: ?Int32
    /**
     * 请求的发送缓冲区大小，不保证与内核有效值相同。
     *
     * @return 正字节数，未指定时为 None。
     */
    public let sendBufferBytes: ?Int32

    /**
     * 指定UDP 套接字的绑定选项。
     *
     * @param reuseAddress 是否复用地址，默认 false。
     * @param reusePort 是否复用端口，默认 false。
     * @param ipv6Only 仅限 IPv6 的开关，默认不设置。
     * @param receiveBufferBytes 请求的接收缓冲区大小，默认不指定，单位字节。
     * @param sendBufferBytes 请求的发送缓冲区大小，默认不指定，单位字节。
     * @throws IllegalArgumentException 指定的缓冲区大小不在 1 至 Int32.Max 字节之间。
     */
    public init(reuseAddress!: Bool = false, reusePort!: Bool = false, ipv6Only!: ?Bool = None,
        receiveBufferBytes!: ?Int64 = None, sendBufferBytes!: ?Int64 = None) {
        this.reuseAddress = reuseAddress
        this.reusePort = reusePort
        this.ipv6Only = ipv6Only
        this.receiveBufferBytes = checkedSocketBufferSize(receiveBufferBytes)
        this.sendBufferBytes = checkedSocketBufferSize(sendBufferBytes)
    }
}

/**
 * UDP 内核选项名称，绑定专用选项只能查询。
 */
public enum UdpSocketOptionName {
    /**
     * 查询本地地址复用开关。
     */
    | ReuseAddress
    /**
     * 查询端口复用开关。
     */
    | ReusePort
    /**
     * 查询仅限 IPv6 的开关。
     */
    | Ipv6Only
    /**
     * 查询广播发送开关。
     */
    | Broadcast
    /**
     * 查询实际接收缓冲字节数。
     */
    | ReceiveBuffer
    /**
     * 查询实际发送缓冲字节数。
     */
    | SendBuffer
    /**
     * 查询 IPv4 组播生存时间。
     */
    | MulticastTtl
    /**
     * 查询 IPv6 组播跳数上限。
     */
    | MulticastHopLimit
    /**
     * 查询组播报文是否回送本机。
     */
    | MulticastLoopback
    /**
     * 查询组播接口索引，Linux IPv4 仅支持设置。
     */
    | MulticastInterface
}

/**
 * UDP 可变选项。缓冲区请求可能被内核取整或限制，查询时以有效值为准。
 */
public enum UdpSocketSetting {
    /**
     * 为真时允许发送广播报文。
     */
    | Broadcast(Bool)
    /**
     * 请求设置接收缓冲区，单位字节，须为正数。
     */
    | ReceiveBuffer(Int64)
    /**
     * 请求设置发送缓冲区，单位字节，须为正数。
     */
    | SendBuffer(Int64)
    /**
     * 设置 IPv4 组播 TTL。
     */
    | MulticastTtl(UInt8)
    /**
     * 设置 IPv6 组播跳数上限。
     */
    | MulticastHopLimit(UInt8)
    /**
     * 为真时将组播报文回送本机。
     */
    | MulticastLoopback(Bool)
    /**
     * 设置组播出口接口索引，零表示使用默认路由。
     */
    | MulticastInterface(UInt32)
}
