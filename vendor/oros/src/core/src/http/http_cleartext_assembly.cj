package oros.http

import oros.concurrent.CancellationToken
import oros.io.IOOptions
import oros.net.{NetworkObserver, NetworkTimeoutPolicy, Resolver, TcpConnector, TcpDialer, TcpDialRetirement, TcpRacePolicy}
import oros.time.Clock

/**
 * 使用 TCP 连接器装配明文 HTTP，拒绝 HTTPS。
 */
public class HttpCleartextAssembly <: HttpConnectionAssembly {
    private let connector: TcpConnector

    /**
     * 复用已配置的连接器。
     * @param connector 负责解析和拨号的 TCP 连接器。
     */
    public init(connector: TcpConnector) { this.connector = connector }

    /**
     * 从拨号器配置 TCP 路径。
     * @param dialer TCP 拨号器。
     * @param resolver 可选地址解析器，默认无。
     * @param race 并发拨号策略，默认不指定。
     */
    public init(dialer: TcpDialer, resolver!: Option<Resolver> = None, race!: ?TcpRacePolicy = None) {
        this(dialer, NetworkTimeoutPolicy(), resolver: resolver, race: race)
    }

    /**
     * 指定 TCP 连接阶段的时间预算与观察方式。
     * @param dialer TCP 拨号器。
     * @param timeouts 解析和连接超时策略。
     * @param resolver 地址解析器，默认无。
     * @param observer 非阻塞观察者，默认无。
     * @param race 并发拨号策略，默认不指定。
     */
    public init(dialer: TcpDialer, timeouts: NetworkTimeoutPolicy, resolver!: Option<Resolver> = None,
        observer!: ?NetworkObserver = None, race!: ?TcpRacePolicy = None) {
        this(TcpConnector(dialer, resolver: resolver, timeouts: timeouts, observer: observer, race: race))
    }

    /**
     * 读取底层连接器使用的时钟。
     * @return 底层连接器使用的时钟。
     */
    public prop clock: Clock {
        get() { connector.clock }
    }

    func replacingResolver(resolver: Resolver): HttpCleartextAssembly {
        if (!refEq(clock.now().domain, resolver.clock.now().domain)) {
            throw IllegalArgumentException("HTTP route resolver belongs to another clock domain")
        }
        HttpCleartextAssembly(connector.withResolver(resolver))
    }

    func guardDial(stop: CancellationToken): HttpCleartextAssembly {
        HttpCleartextAssembly(connector.withDialCancellation(stop))
    }

    /**
     * 按有效主机和端口打开明文传输。
     * @param origin HTTP 源站。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @return 由调用方负责关闭的 TCP 双向传输。
     * @throws HttpAssemblyException 源站为 HTTPS 或流缺少读写能力。
     * @throws IllegalArgumentException 期限与时钟域不符。
     * @throws IOException 操作被停止、超时或传输失败。
     */
    public func assemble(origin: HttpOrigin, options!: IOOptions = IOOptions()): HttpDuplex {
        openWire(origin, options, None)
    }

    func openWire(origin: HttpOrigin, options: IOOptions, retirement: ?TcpDialRetirement): HttpDuplex {
        match (origin.scheme) {
            case HttpScheme.Https => throw HttpAssemblyException(
                HttpAssemblyErrorCode.SecureRouteUnavailable,
                "https cannot be assembled by the cleartext adapter")
            case HttpScheme.Http => ()
        }
        let port = UInt16(origin.port)
        let connection = if (let Some(witness) <- retirement) {
            connector.connect(origin.endpointHost, port, witness, options: options)
        } else { connector.connect(origin.endpointHost, port, options: options) }
        HttpDuplex.of(connection.views.direct)
    }
}
