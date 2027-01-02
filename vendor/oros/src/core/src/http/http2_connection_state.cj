package oros.http

import oros.http.h2.{Http2ConnectionRole, Http2ErrorCode, Http2Frame}

func isHttp2ClientRole(role: Http2ConnectionRole): Bool {
    match (role) { case Http2ConnectionRole.Client => true; case _ => false }
}

/**
 * 带有 HTTP/2 错误码及作用范围的连接处理异常。
 */
public class Http2ConnectionException <: Exception {
    /**
     * 记录对应的 HTTP/2 协议错误码。
     * @return 对应的 HTTP/2 协议错误码。
     */
    public let code: Http2ErrorCode
    /**
     * 记录错误影响范围的文字标识。
     * @return 错误影响范围的文字标识。
     */
    public let scope: String

    /**
     * 保留连接处理失败的协议诊断。
     * @param code 协议错误码。
     * @param scope 错误范围。
     * @param message 具体失败说明。
     */
    public init(code: Http2ErrorCode, scope: String, message: String) {
        super(message)
        this.code = code
        this.scope = scope
    }

    /**
     * 提供异常显示名称。
     * @return HTTP/2 连接异常类名。
     */
    protected override func getClassName(): String { "Http2ConnectionException" }
}

enum Http2LocalDrain {
    | Accepting
    | BeforeStart
    | Pending(Http2Frame)
    | Queued

    func sealed(): Bool { if (let Accepting <- this) { false } else { true } }
}

enum Http2ResponseOwnership { | Keep | TakeTunnel | SendBody }
