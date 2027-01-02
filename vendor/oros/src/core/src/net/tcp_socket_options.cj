package oros.net

import oros.io.{ClockedIO, IOOptions, ProviderTcpOption, ProviderTcpSetting, StreamViews,
    TcpStreamSocketOptions, tcpStreamSocketOptions}
import oros.time.Clock

/**
 * 新建 TCP 连接时使用的选项，独立于取消和期限。Linux 启用保活后空闲 45 秒开始探测，间隔 5 秒，探测 5 次。
 */
public struct TcpSocketOptions {
    /**
     * 是否禁用 Nagle 算法。
     *
     * @return 为真时启用 TCP_NODELAY。
     */
    public let noDelay: Bool
    /**
     * 是否请求保活探测。
     *
     * @return 为真时启用 TCP 保活。
     */
    public let keepAlive: Bool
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
     * 配置连接建立前的传输选项和缓冲区请求。
     *
     * @param noDelay 是否禁用 Nagle 算法，默认 true。
     * @param keepAlive 是否启用保活，默认 false。
     * @param receiveBufferBytes 请求的接收缓冲区大小，默认不指定，单位字节。
     * @param sendBufferBytes 请求的发送缓冲区大小，默认不指定，单位字节。
     * @throws IllegalArgumentException 指定的缓冲区大小不在 1 至 Int32.Max 字节之间。
     */
    public init(noDelay!: Bool = true, keepAlive!: Bool = false, receiveBufferBytes!: ?Int64 = None,
        sendBufferBytes!: ?Int64 = None) {
        this.noDelay = noDelay
        this.keepAlive = keepAlive
        this.receiveBufferBytes = checkedSocketBufferSize(receiveBufferBytes)
        this.sendBufferBytes = checkedSocketBufferSize(sendBufferBytes)
    }
}

func checkedSocketBufferSize(bytes: ?Int64): ?Int32 {
    if (let Some(value) <- bytes) {
        if (value <= 0 || value > Int64(Int32.Max)) {
            throw IllegalArgumentException("Socket buffer sizes must fit a positive Int32")
        }
        return Some(Int32(value))
    }
    None<Int32>
}

/**
 * 在TCP 监听器绑定前应用的配置，缓冲区大小是请求值而非内核保证值。
 */
public struct TcpListenOptions {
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
     * 新接收连接移交前独立应用的选项，未指定时为 None。
     *
     * @return 可选的 TCP 连接配置。
     */
    public let accepted: ?TcpSocketOptions

    /**
     * 指定TCP 监听器的绑定选项。
     *
     * @param reuseAddress 是否复用地址，默认 true。
     * @param reusePort 是否复用端口，默认 false。
     * @param ipv6Only 仅限 IPv6 的开关，默认不设置。
     * @param receiveBufferBytes 请求的接收缓冲区大小，默认不指定，单位字节。
     * @param sendBufferBytes 请求的发送缓冲区大小，默认不指定，单位字节。
     * @param accepted 交付前对新接收的连接应用的配置，默认不另设。
     * @throws IllegalArgumentException 指定的缓冲区大小不在 1 至 Int32.Max 字节之间。
     */
    public init(reuseAddress!: Bool = true, reusePort!: Bool = false, ipv6Only!: ?Bool = None,
        receiveBufferBytes!: ?Int64 = None, sendBufferBytes!: ?Int64 = None, accepted!: ?TcpSocketOptions = None) {
        this.reuseAddress = reuseAddress
        this.reusePort = reusePort
        this.ipv6Only = ipv6Only
        this.receiveBufferBytes = checkedSocketBufferSize(receiveBufferBytes)
        this.sendBufferBytes = checkedSocketBufferSize(sendBufferBytes)
        this.accepted = accepted
    }
}

/**
 * 已连接 TCP 流可查询的运行时选项，不暴露描述符或原生选项号。
 */
public enum TcpStreamOptionName {
    /**
     * 查询是否禁用 Nagle 算法。
     */
    | NoDelay
    /**
     * 查询是否启用 TCP 保活。
     */
    | KeepAlive
    /**
     * 查询内核有效接收缓冲字节数。
     */
    | ReceiveBuffer
    /**
     * 查询内核有效发送缓冲字节数。
     */
    | SendBuffer
}

/**
 * 已连接 TCP 流的单项更新，缓冲区请求可能被内核调整。
 */
public enum TcpStreamSetting {
    /**
     * 为真时禁用 Nagle 算法。
     */
    | NoDelay(Bool)
    /**
     * 为真时启用 TCP 保活探测。
     */
    | KeepAlive(Bool)
    /**
     * 请求以正字节数设置接收缓冲区。
     */
    | ReceiveBuffer(Int32)
    /**
     * 请求以正字节数设置发送缓冲区。
     */
    | SendBuffer(Int32)
}

/**
 * 借用 TCP 流绑定控制选项。与任一方向非空 I/O 和在途首次半关闭互斥，已完成的写半关闭不影响查询和配置；共享停止和退役状态，无独立终结权。
 */
public class TcpStreamOptions <: ClockedIO {
    private let capability: TcpStreamSocketOptions

    init(capability: TcpStreamSocketOptions) { this.capability = capability }

    /**
     * 沿用原 TCP 连接的计时基准。
     *
     * @return 该流绑定用于检查截止时间的时钟。
     */
    public prop clock: Clock { get() { capability.clock } }

    /**
     * 查询实际生效的内核选项。
     *
     * @param name 要读取的流选项。
     * @param options 调用方的取消和截止选项，默认使用 IOOptions()。
     * @return 布尔开关为 0 或 1，缓冲区为有效字节数。
     * @throws IOException 绑定忙、关闭、操作停止或内核拒绝。
     */
    public func get(name: TcpStreamOptionName, options!: IOOptions = IOOptions()): Int64 {
        capability.query(ioOption(name), options: options)
    }

    /**
     * 首次系统调用前校验并快照整个批次，再按顺序应用。停止或内核拒绝不撤销已生效的前缀，也不因此拆除连接。
     *
     * @param settings 至多四个互不重复的设置，缓冲区请求为正字节数。
     * @param options 调用方的取消和截止选项，默认使用 IOOptions()。
     * @throws IllegalArgumentException 数量超过四项、有重复项或缓冲区大小非正。
     * @throws IOException 绑定忙、关闭、操作停止或内核拒绝。
     */
    public func configure(settings: Array<TcpStreamSetting>, options!: IOOptions = IOOptions()): Unit {
        if (settings.size > 4) { throw IllegalArgumentException("Too many distinct TCP stream settings") }
        /*
         * The application values are translated straight into the provider's
         * closed packet, which materializes and validates them before any
         * admission can register a deadline. There is no second array here, so
         * a custom clock cannot widen the gap between validation and dispatch.
         */
        capability.configureFrom(settings.size, { index => translateSetting(settings[index]) },
            options: options)
    }

    static func ioOption(name: TcpStreamOptionName): ProviderTcpOption {
        match (name) {
            case NoDelay => ProviderTcpOption.NoDelay
            case KeepAlive => ProviderTcpOption.KeepAlive
            case ReceiveBuffer => ProviderTcpOption.ReceiveBuffer
            case SendBuffer => ProviderTcpOption.SendBuffer
        }
    }

    static func translateSetting(setting: TcpStreamSetting): ProviderTcpSetting {
        match (setting) {
            case TcpStreamSetting.NoDelay(on) => ProviderTcpSetting.NoDelay(on)
            case TcpStreamSetting.KeepAlive(on) => ProviderTcpSetting.KeepAlive(on)
            case TcpStreamSetting.ReceiveBuffer(bytes) =>
                if (bytes <= 0) { throw IllegalArgumentException("TCP receive buffer must fit a positive Int32") }
                ProviderTcpSetting.ReceiveBuffer(bytes)
            case TcpStreamSetting.SendBuffer(bytes) =>
                if (bytes <= 0) { throw IllegalArgumentException("TCP send buffer must fit a positive Int32") }
                ProviderTcpSetting.SendBuffer(bytes)
        }
    }

    static func settingTag(setting: TcpStreamSetting): Int64 {
        match (setting) {
            case TcpStreamSetting.NoDelay(_) => 0
            case TcpStreamSetting.KeepAlive(_) => 1
            case TcpStreamSetting.ReceiveBuffer(_) => 2
            case TcpStreamSetting.SendBuffer(_) => 3
        }
    }
}

/**
 * 从现有绑定查询已连接 TCP 流的选项控制能力。
 *
 * @param views 同一双向绑定的已交付视图。
 * @return 从连接绑定借用的能力；普通流或未装配对应能力时为 None。
 */
public func tcpStreamOptions(views: StreamViews): Option<TcpStreamOptions> {
    tcpStreamSocketOptions(views).map { capability => TcpStreamOptions(capability) }
}

/**
 * 监听套接字自身的只读选项，不反映已移交流的配置。
 */
public enum TcpListenerOptionName {
    /**
     * 查询本地地址复用开关。
     */
    | ReuseAddress
    /**
     * 查询端口复用开关。
     */
    | ReusePort
    /**
     * 查询实际接收缓冲字节数。
     */
    | ReceiveBuffer
    /**
     * 查询实际发送缓冲字节数。
     */
    | SendBuffer
    /**
     * 查询是否只接受 IPv6，仅适用于 IPv6 监听器。
     */
    | Ipv6Only
}
