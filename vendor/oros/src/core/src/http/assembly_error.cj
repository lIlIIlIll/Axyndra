package oros.http

/* ---- assembly errors ---- */

/**
 * 区分 HTTP 目标、传输、消息及协议交接失败。
 */
public enum HttpAssemblyErrorCode {
    /**
     * 目标 URL 或请求目标不合法。
     */
    | InvalidOrigin
    /**
     * 缺少该安全方案所需的装配。
     */
    | SecureRouteUnavailable
    /**
     * 缺少所需的读写或半关闭能力。
     */
    | DuplexUnavailable
    /**
     * 一次性正文已交给先前尝试。
     */
    | OneShotBodyReused
    /**
     * 调用方指定了由协议管理的保留字段。
     */
    | ReservedHeader
    /**
     * 不能按请求建立 CONNECT 隧道。
     */
    | TunnelNotSupported
    /**
     * 请求的协议切换不受支持或不合法。
     */
    | UnsupportedUpgrade
    /**
     * 当前消息不允许携带正文。
     */
    | BodyNotAllowed
    /**
     * 消息处理或装配无法完成。
     */
    | MessageFailed

    /**
     * 比较装配错误类别。
     * @param other 另一错误类别。
     * @return 表示同类失败时为真。
     */
    public operator func ==(other: HttpAssemblyErrorCode): Bool {
        match ((this, other)) {
            case (HttpAssemblyErrorCode.InvalidOrigin, HttpAssemblyErrorCode.InvalidOrigin) => true
            case (HttpAssemblyErrorCode.SecureRouteUnavailable, HttpAssemblyErrorCode.SecureRouteUnavailable) => true
            case (HttpAssemblyErrorCode.DuplexUnavailable, HttpAssemblyErrorCode.DuplexUnavailable) => true
            case (HttpAssemblyErrorCode.OneShotBodyReused, HttpAssemblyErrorCode.OneShotBodyReused) => true
            case (HttpAssemblyErrorCode.ReservedHeader, HttpAssemblyErrorCode.ReservedHeader) => true
            case (HttpAssemblyErrorCode.TunnelNotSupported, HttpAssemblyErrorCode.TunnelNotSupported) => true
            case (HttpAssemblyErrorCode.UnsupportedUpgrade, HttpAssemblyErrorCode.UnsupportedUpgrade) => true
            case (HttpAssemblyErrorCode.BodyNotAllowed, HttpAssemblyErrorCode.BodyNotAllowed) => true
            case (HttpAssemblyErrorCode.MessageFailed, HttpAssemblyErrorCode.MessageFailed) => true
            case _ => false
        }
    }
}

/**
 * 装配请求、连接或协议切换失败的诊断。
 */
public class HttpAssemblyException <: Exception {
    /**
     * 记录可用于区分失败原因的装配错误码。
     * @return 可用于区分失败原因的装配错误码。
     */
    public let code: HttpAssemblyErrorCode

    /**
     * 构造装配异常。
     * @param code 失败类别。
     * @param message 具体诊断信息。
     */
    public init(code: HttpAssemblyErrorCode, message: String) {
        super(message)
        this.code = code
    }
}
