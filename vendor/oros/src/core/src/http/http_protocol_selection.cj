/*
 * Adaptive protocol adoption seam: one authenticated connection, one closed
 * protocol choice.
 *
 * Adapted in shape from Wirestack's "negotiate once, then dispatch" split at
 * commit d496a242fec98cc3271f8f71b5a79a3aba60feea
 * (`src/internal/http1/{tls_client_pipeline,http2_connection_pool}.cj`), where a
 * handshake yields one transport plus one selected protocol an existing pool
 * then adopts.
 *
 * Changed for Oros: the choice is a value, not an exception-driven pool switch,
 * and this file owns no pool, no dialer, no TLS import and no second transport
 * SPI. `oros.http` supplies an already guarded raw or CONNECT duplex and a
 * native-retirement registration; a secure assembly outside this package
 * authenticates it exactly once and returns one of two variants. The caller
 * then transfers the carried duplex to the existing `HttpClientConnection` or
 * `Http2Connection` owner for that variant.
 *
 * The two-variant enum is the whole surface: an associated value per variant
 * means an "adopted but no protocol" or "protocol without a duplex" state is
 * not representable. Nothing here may dial again, so a refused or mismatched
 * selection fails instead of retrying the other protocol.
 */

package oros.http

import oros.io.IOOptions

/**
 * 一次认证只交付一个协议分支及其传输，调用方应按分支分派。
 */
public enum HttpAuthenticatedSelection {
    /**
     * 持有已选择 HTTP/1.1 的传输。
     */
    | Http1(HttpDuplex)
    /**
     * 持有已选择 h2 的传输。
     */
    | Http2(HttpDuplex)

    /**
     * 读取当前协议分支持有的同一双向传输。
     * @return 当前协议分支持有的同一双向传输。
     */
    public prop duplex: HttpDuplex {
        get() {
            match (this) {
                case Http1(value) => value
                case Http2(value) => value
            }
        }
    }
}

/**
 * 在已经取得且受保护的传输上完成一次认证及协议选择。直接拨号或 CONNECT 均由核心完成。须在创建引擎前调用 registerRetirementCheck，不能将该回调带出调用范围。信任、身份或 ALPN 失败时不得另拨或退回明文。
 */
public interface HttpAdaptiveSecuringAssembly {
    /**
     * 不另行拨号，在给定传输上协商协议。
     * @param origin 待认证的 HTTPS 源站。
     * @param wire 已取得的传输。
     * @param registerRetirementCheck 登记安全资源退役检查的回调。
     * @param options 覆盖本次认证的 I/O 预算。
     * @return 拥有已认证传输的协议分支。
     * @throws IOException 认证或传输失败。
     */
    func authenticateAdaptive(origin: HttpOrigin, wire: HttpDuplex,
        registerRetirementCheck: (() -> Unit) -> Unit, options: IOOptions): HttpAuthenticatedSelection
}

/**
 * 协议获取失败且未能确认退役；清理结果不授权重试或再次拨号。
 */
public class HttpProtocolAcquisitionFailure <: Exception {
    /**
     * 记录最先导致协议获取失败的异常。
     * @return 最先导致协议获取失败的异常。
     */
    public let primary: Exception
    private let rawFailure: ?() -> Nothing
    private let securityFailure: ?() -> Nothing

    init(primary: Exception, rawFailure: ?() -> Nothing, securityFailure: ?() -> Nothing) {
        super("HTTP protocol acquisition failed and its retirement could not be confirmed")
        this.primary = primary
        this.rawFailure = rawFailure
        this.securityFailure = securityFailure
    }

    /**
     * 单独检查底层传输的退役结果。
     * @throws Exception 原样重抛已保存的传输退役异常。
     */
    public func checkTransportRetirement(): Unit { if (let Some(raise) <- rawFailure) { raise() } }
    /**
     * 单独检查安全资源的退役结果。
     * @throws Exception 原样重抛已保存的安全退役异常。
     */
    public func checkSecurityRetirement(): Unit { if (let Some(raise) <- securityFailure) { raise() } }
}
