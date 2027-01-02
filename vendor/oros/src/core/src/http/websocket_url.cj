/*
 * `ws:`/`wss:` URL admission for WebSocket clients.
 *
 * Adapted from Wirestack `src/http/websocket_url.cj` at commit
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; see
 * THIRD_PARTY_NOTICES.md and docs/oros/wirestack-http1.md).
 *
 * Uses the shared HTTP origin validator on the original URL. The handshake
 * keeps an explicit port and canonical host independently of dial and TLS
 * routing. Parsing neither performs I/O nor changes ordinary HTTP admission.
 */

package oros.http

/**
 * 绝对 WebSocket URL 及其对应的 HTTP 握手目标。
 */
public class WebSocketUrl <: ToString {
    /**
     * 记录规范化为小写的 ws 或 wss 方案。
     * @return 规范化为小写的 ws 或 wss 方案。
     */
    public let scheme: String
    /**
     * 记录握手源站，ws 映射到 HTTP，wss 映射到 HTTPS。
     * @return 握手源站，ws 映射到 HTTP，wss 映射到 HTTPS。
     */
    public let origin: HttpOrigin

    private let canonicalHost: String
    private let wireAuthority: String

    /**
     * 读取去掉 IPv6 方括号的小写主机，不执行百分号解码。
     * @return 去掉 IPv6 方括号的小写主机，不执行百分号解码。
     */
    public prop host: String { get() { canonicalHost } }
    /**
     * 读取用于 Host 或 :authority 的主机，保留 IPv6 方括号和显式端口。
     * @return 用于 Host 或 :authority 的主机，保留 IPv6 方括号和显式端口。
     */
    public prop authority: String { get() { wireAuthority } }

    private init(origin: HttpOrigin) {
        this.origin = origin
        scheme = if (origin.isSecure) { "wss" } else { "ws" }
        canonicalHost = origin.endpointHost.toAsciiLower()
        wireAuthority = if (origin.host.startsWith("[")) {
            if (origin.explicitPort) { "[${canonicalHost}]:${origin.port}" } else { "[${canonicalHost}]" }
        } else if (origin.explicitPort) { "${canonicalHost}:${origin.port}" } else { canonicalHost }
    }

    /**
     * 读取有效端口，ws 默认 80，wss 默认 443。
     * @return 有效端口，ws 默认 80，wss 默认 443。
     */
    public prop port: Int64 {
        get() { origin.port }
    }

    /**
     * 读取是否显式提供了端口，包括显式默认端口。
     * @return 是否显式提供了端口，包括显式默认端口。
     */
    public prop explicitPort: Bool {
        get() { origin.explicitPort }
    }

    /**
     * 读取源站形式的路径和可选查询，路径缺失时使用根路径。
     * @return 源站形式的路径和可选查询，路径缺失时使用根路径。
     */
    public prop requestTarget: String {
        get() { origin.requestTarget }
    }

    /**
     * 校验绝对 ws 或 wss URL，拒绝用户信息、片段、反斜杠、非 ASCII 和无效转义。
     * @param value 1 至 8192 个 ASCII 字节，显式端口由一至五位十进制数字组成。
     * @return 保留显式端口信息的握手目标。
     * @throws HttpAssemblyException 地址、方案、主机或端口无效。
     */
    public static func parse(value: String): WebSocketUrl {
        WebSocketUrl(HttpOrigin.parseWebSocket(value))
    }

    /**
     * 转换为连接装配可用的 HTTP 目标。
     * @return 与当前地址对应的明文或安全源站。
     */
    public func toOrigin(): HttpOrigin { origin }

    /**
     * 在解析或拨号之前判断所需路径，wss 不允许退回明文。
     * @param route 候选 HTTP 路由。
     * @return ws 的明文路径或 wss 的安全路径。
     * @throws HttpAssemblyException 没有可用于 wss 的安全装配。
     */
    public func select(route: HttpRoute): HttpRouteSelection {
        let decided = route.selection(origin)
        match (decided) {
            case HttpRouteSelection.Refused =>
                throw HttpAssemblyException(HttpAssemblyErrorCode.SecureRouteUnavailable,
                    "wss requires an explicitly configured secure assembly")
            case _ => decided
        }
    }

    /**
     * 生成规范化地址，输出可能包含应用查询数据。
     * @return 包含路径及查询的 ws 或 wss URL。
     */
    public func toString(): String { "${scheme}://${authority}${requestTarget}" }
}
