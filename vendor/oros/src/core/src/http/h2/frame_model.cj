/*
 * Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea,
 * src/internal/http2/frame_model.cj, under Apache-2.0. Modified for Oros:
 * final package `oros.http.h2`; the connection-layer write, push and
 * pending-write limits are not part of this protocol slice, so `Http2Limits`
 * carries only the values the wire format, SETTINGS, HPACK and stream
 * admission consume here.
 */
internal package oros.http.h2

/**
 * 定义 HTTP/2 帧、首部压缩、并发流和窗口资源限制。
 */
public class Http2Limits {
    /**
     * 限制帧的载荷大小。
     *
     * @return 单帧最大字节数，不含九字节首部。
     */
    public let maxFrameSize: UInt32
    /**
     * 约束 HPACK 动态表。
     *
     * @return 动态表最大计费字节数。
     */
    public let maxHeaderTableBytes: UInt32
    /**
     * 约束解压后的首部列表。
     *
     * @return 解压列表的字节预算。
     */
    public let maxHeaderListBytes: UInt32
    /**
     * 约束压缩首部片段的累计大小。
     *
     * @return 单块允许的压缩字节数。
     */
    public let maxHeaderBlockBytes: UInt32
    /**
     * 限制首部字段数量。
     *
     * @return 每个首部块的最大字段数。
     */
    public let maxHeaderFields: UInt32
    /**
     * 约束并发准入。
     *
     * @return 本地配置的并发流上限。
     */
    public let maxConcurrentStreams: UInt32
    /**
     * 规定各流初始接收窗口。
     *
     * @return 初始窗口字节数，可为零。
     */
    public let initialWindowSize: UInt32
    /**
     * 限制未获确认的设置批次。
     *
     * @return 等待 SETTINGS ACK 的最大批数。
     */
    public let maxPendingSettings: UInt32

    /**
     * 校验协议范围与本地硬限额，动态表和初始窗口允许为零。
     *
     * @param maxFrameSize 帧载荷上限，16384 至 16777215 字节，默认 16384。
     * @param maxHeaderTableBytes 动态表字节上限，默认 4096。
     * @param maxHeaderListBytes 首部列表字节上限，默认 65536。
     * @param maxHeaderBlockBytes 压缩块字节上限，默认 65536。
     * @param maxHeaderFields 字段数量上限，默认 128。
     * @param maxConcurrentStreams 并发流上限，默认 100。
     * @param initialWindowSize 31 位流初始窗口字节数，默认 65535。
     * @param maxPendingSettings 待确认批次上限，默认 16。
     * @throws IllegalArgumentException 帧或窗口超出协议范围，或列表、块、字段、并发流、待确认批次的上限为零。
     */
    public init(
        maxFrameSize!: UInt32 = 16384u32,
        maxHeaderTableBytes!: UInt32 = 4096u32,
        maxHeaderListBytes!: UInt32 = 65536u32,
        maxHeaderBlockBytes!: UInt32 = 65536u32,
        maxHeaderFields!: UInt32 = 128u32,
        maxConcurrentStreams!: UInt32 = 100u32,
        initialWindowSize!: UInt32 = 65535u32,
        maxPendingSettings!: UInt32 = 16u32
    ) {
        if (maxFrameSize < 16384u32 || maxFrameSize > 16777215u32) {
            throw IllegalArgumentException("HTTP/2 max frame size must be in [16384, 16777215]")
        }
        requirePositive(maxHeaderListBytes, "header list bytes")
        requirePositive(maxHeaderBlockBytes, "header block bytes")
        requirePositive(maxHeaderFields, "header fields")
        requirePositive(maxConcurrentStreams, "concurrent streams")
        requirePositive(maxPendingSettings, "pending settings")
        if (initialWindowSize > 2147483647u32) {
            throw IllegalArgumentException("HTTP/2 initial window must fit 31 bits")
        }
        this.maxFrameSize = maxFrameSize
        this.maxHeaderTableBytes = maxHeaderTableBytes
        this.maxHeaderListBytes = maxHeaderListBytes
        this.maxHeaderBlockBytes = maxHeaderBlockBytes
        this.maxHeaderFields = maxHeaderFields
        this.maxConcurrentStreams = maxConcurrentStreams
        this.initialWindowSize = initialWindowSize
        this.maxPendingSettings = maxPendingSettings
    }
}

/**
 * 已验证的 31 位流标识，零表示连接。
 */
public struct Http2StreamId {
    /**
     * 保留不含保留位的编号。
     *
     * @return 零至 2147483647 的整数。
     */
    public let value: UInt32

    /**
     * 从不带保留位的数值构造标识。
     *
     * @param value 不超过 31 位的无符号编号。
     * @throws IllegalArgumentException 编号超过 31 位。
     */
    public init(value: UInt32) {
        if (value > 2147483647u32) {
            throw IllegalArgumentException("HTTP/2 stream id must fit 31 bits")
        }
        this.value = value
    }

    /**
     * 按协议忽略输入最高保留位。
     *
     * @param raw 包含保留位的线上编号。
     * @return 保留低 31 位的流标识。
     */
    public static func fromWire(raw: UInt32): Http2StreamId {
        // RFC 9113 requires receivers to ignore the reserved bit. The typed
        // value drops it, and serializers therefore always emit it as zero.
        Http2StreamId(raw & 0x7fffffffu32)
    }

    /**
     * 判断是否指向整条连接。
     *
     * @return 编号为零时为 true。
     */
    public func isConnection(): Bool { value == 0u32 }
    /**
     * 判断是否指向逻辑流。
     *
     * @return 编号非零时为 true。
     */
    public func isStream(): Bool { value != 0u32 }
}

/**
 * 已知帧类型及必须忽略的未知扩展码。
 */
public enum Http2FrameType {
    /**
     * 传输受流量控制的正文。
     */
    | Data
    /**
     * 开始一个首部块。
     */
    | Headers
    /**
     * 声明流优先级。
     */
    | Priority
    /**
     * 立即重置指定流。
     */
    | RstStream
    /**
     * 通告或确认连接参数。
     */
    | Settings
    /**
     * 为推送预留一个流。
     */
    | PushPromise
    /**
     * 发送或应答连接探测。
     */
    | Ping
    /**
     * 通知对端停止开流并声明处理边界。
     */
    | GoAway
    /**
     * 增加流或连接的发送窗口。
     */
    | WindowUpdate
    /**
     * 继续同一流的首部块。
     */
    | Continuation
    /**
     * 保留未知扩展帧的原始类型字节。
     */
    | Unknown(Byte)
}

/**
 * 按线码识别帧类型。
 *
 * @param code 帧首部中的类型字节。
 * @return 已知类型或携带原字节的 Unknown。
 */
public func http2FrameTypeFromCode(code: Byte): Http2FrameType {
    match (code) {
        case 0u8 => Http2FrameType.Data
        case 1u8 => Http2FrameType.Headers
        case 2u8 => Http2FrameType.Priority
        case 3u8 => Http2FrameType.RstStream
        case 4u8 => Http2FrameType.Settings
        case 5u8 => Http2FrameType.PushPromise
        case 6u8 => Http2FrameType.Ping
        case 7u8 => Http2FrameType.GoAway
        case 8u8 => Http2FrameType.WindowUpdate
        case 9u8 => Http2FrameType.Continuation
        case value => Http2FrameType.Unknown(value)
    }
}

/**
 * 编码帧类型，不丢弃未知值。
 *
 * @param frameType 指明载荷语义的帧类型。
 * @return 帧首部中的类型字节。
 */
public func http2FrameTypeCode(frameType: Http2FrameType): Byte {
    match (frameType) {
        case Http2FrameType.Data => 0u8
        case Http2FrameType.Headers => 1u8
        case Http2FrameType.Priority => 2u8
        case Http2FrameType.RstStream => 3u8
        case Http2FrameType.Settings => 4u8
        case Http2FrameType.PushPromise => 5u8
        case Http2FrameType.Ping => 6u8
        case Http2FrameType.GoAway => 7u8
        case Http2FrameType.WindowUpdate => 8u8
        case Http2FrameType.Continuation => 9u8
        case Http2FrameType.Unknown(value) => value
    }
}

/**
 * 保留全部标志位，位的含义由帧类型决定，未知位应忽略。
 */
public struct Http2Flags {
    /**
     * 保留线上标志。
     *
     * @return 含未知位的原始字节。
     */
    public let raw: Byte

    /**
     * 用原始标志位构造，不过滤未知位。
     *
     * @param raw 标志位字节，默认零。
     */
    public init(raw!: Byte = 0u8) { this.raw = raw }

    /**
     * 检查掩码内的所有位。
     *
     * @param mask 要求全部置位的掩码。
     * @return 全部置位时为 true，空掩码也为 true。
     */
    public func contains(mask: Byte): Bool { (raw & mask) == mask }
    /**
     * 按 SETTINGS 或 PING 的 ACK 语义检查最低位。
     *
     * @return 已置 0x01 时为 true。
     */
    public func isAck(): Bool { contains(0x01u8) }
    /**
     * 按 DATA 或 HEADERS 的 END_STREAM 语义检查最低位。
     *
     * @return 已置 0x01 时为 true。
     */
    public func isEndStream(): Bool { contains(0x01u8) }
    /**
     * 判断首部块是否结束。
     *
     * @return 已置 0x04 时为 true。
     */
    public func isEndHeaders(): Bool { contains(0x04u8) }
    /**
     * 判断载荷是否含填充长度字段。
     *
     * @return 已置 0x08 时为 true。
     */
    public func isPadded(): Bool { contains(0x08u8) }
    /**
     * 判断 HEADERS 是否带优先级区段。
     *
     * @return 已置 0x20 时为 true。
     */
    public func hasPriority(): Bool { contains(0x20u8) }
}

/**
 * RST_STREAM 与 GOAWAY 等帧携带的协议错误分类。
 */
public enum Http2ErrorCode {
    /**
     * 正常关闭，无协议错误。
     */
    | NoError
    /**
     * 违反协议规则。
     */
    | ProtocolError
    /**
     * 端点内部处理失败。
     */
    | InternalError
    /**
     * 违反流量控制规则。
     */
    | FlowControlError
    /**
     * 未在时限内确认设置。
     */
    | SettingsTimeout
    /**
     * 在已关闭的流上进行无效操作。
     */
    | StreamClosed
    /**
     * 帧长度不满足协议约束。
     */
    | FrameSizeError
    /**
     * 在应用处理前拒绝流。
     */
    | RefusedStream
    /**
     * 请求取消该流。
     */
    | Cancel
    /**
     * 首部压缩上下文错误。
     */
    | CompressionError
    /**
     * CONNECT 建立的隧道异常结束。
     */
    | ConnectError
    /**
     * 要求对端降低负载。
     */
    | EnhanceYourCalm
    /**
     * 传输安全性不满足要求。
     */
    | InadequateSecurity
    /**
     * 要求使用 HTTP/1.1。
     */
    | Http11Required
    /**
     * 保留未识别的 32 位线上错误编号。
     */
    | Unknown(UInt32)
}

/**
 * 将线上的错误编号映射到协议类别。
 *
 * @param code 线上 32 位错误编号。
 * @return 已知类别或保留原编号的 Unknown。
 */
public func http2ErrorCodeFromWire(code: UInt32): Http2ErrorCode {
    match (code) {
        case 0u32 => Http2ErrorCode.NoError
        case 1u32 => Http2ErrorCode.ProtocolError
        case 2u32 => Http2ErrorCode.InternalError
        case 3u32 => Http2ErrorCode.FlowControlError
        case 4u32 => Http2ErrorCode.SettingsTimeout
        case 5u32 => Http2ErrorCode.StreamClosed
        case 6u32 => Http2ErrorCode.FrameSizeError
        case 7u32 => Http2ErrorCode.RefusedStream
        case 8u32 => Http2ErrorCode.Cancel
        case 9u32 => Http2ErrorCode.CompressionError
        case 10u32 => Http2ErrorCode.ConnectError
        case 11u32 => Http2ErrorCode.EnhanceYourCalm
        case 12u32 => Http2ErrorCode.InadequateSecurity
        case 13u32 => Http2ErrorCode.Http11Required
        case value => Http2ErrorCode.Unknown(value)
    }
}

/**
 * 将错误类别还原为线码。
 *
 * @param code 操作对应的 HTTP/2 错误码。
 * @return 包含未知值在内的 32 位编号。
 */
public func http2ErrorCodeToWire(code: Http2ErrorCode): UInt32 {
    match (code) {
        case Http2ErrorCode.NoError => 0u32
        case Http2ErrorCode.ProtocolError => 1u32
        case Http2ErrorCode.InternalError => 2u32
        case Http2ErrorCode.FlowControlError => 3u32
        case Http2ErrorCode.SettingsTimeout => 4u32
        case Http2ErrorCode.StreamClosed => 5u32
        case Http2ErrorCode.FrameSizeError => 6u32
        case Http2ErrorCode.RefusedStream => 7u32
        case Http2ErrorCode.Cancel => 8u32
        case Http2ErrorCode.CompressionError => 9u32
        case Http2ErrorCode.ConnectError => 10u32
        case Http2ErrorCode.EnhanceYourCalm => 11u32
        case Http2ErrorCode.InadequateSecurity => 12u32
        case Http2ErrorCode.Http11Required => 13u32
        case Http2ErrorCode.Unknown(value) => value
    }
}

/**
 * 指出协议失败需终结整条连接还是单个流。
 */
public enum Http2ErrorScope {
    /**
     * 错误影响整条连接。
     */
    | Connection
    /**
     * 错误限定于载荷中流编号指定的逻辑流。
     */
    | Stream(Http2StreamId)
}

/**
 * 携带 HTTP/2 错误码和故障范围的协议异常。
 */
public class Http2ProtocolException <: Exception {
    /**
     * 标识违反的协议约束。
     *
     * @return HTTP/2 错误类别。
     */
    public let code: Http2ErrorCode
    /**
     * 确定失败影响范围。
     *
     * @return 连接或特定流的错误范围。
     */
    public let scope: Http2ErrorScope

    /**
     * 保留协议类别、范围和诊断信息。
     *
     * @param code 操作对应的 HTTP/2 错误码。
     * @param scope 协议错误的影响范围。
     * @param message 供诊断使用的错误说明。
     */
    public init(code: Http2ErrorCode, scope: Http2ErrorScope, message: String) {
        super(message)
        this.code = code
        this.scope = scope
    }

    /**
     * 标识异常的诊断类型。
     *
     * @return 类名 Http2ProtocolException。
     */
    protected override func getClassName(): String { "Http2ProtocolException" }
}

/**
 * SETTINGS 条目标识，可保留未知扩展。
 */
public enum Http2SettingId {
    /**
     * 指定 HPACK 动态表容量。
     */
    | HeaderTableSize
    /**
     * 控制对端服务器推送。
     */
    | EnablePush
    /**
     * 限制对端并发发起的流。
     */
    | MaxConcurrentStreams
    /**
     * 设置各流初始窗口。
     */
    | InitialWindowSize
    /**
     * 设置可接收的最大帧载荷。
     */
    | MaxFrameSize
    /**
     * 通告可接受的首部列表上限。
     */
    | MaxHeaderListSize
    /**
     * 指示是否支持扩展 CONNECT。
     */
    | EnableConnectProtocol
    /**
     * 保留未识别的 16 位线上设置编号。
     */
    | Unknown(UInt16)
}

/**
 * 从线上编号识别设置项。
 *
 * @param identifier 线上 16 位设置编号。
 * @return 已知设置标识或保留原编号的 Unknown。
 */
public func http2SettingIdFromWire(identifier: UInt16): Http2SettingId {
    match (identifier) {
        case 1u16 => Http2SettingId.HeaderTableSize
        case 2u16 => Http2SettingId.EnablePush
        case 3u16 => Http2SettingId.MaxConcurrentStreams
        case 4u16 => Http2SettingId.InitialWindowSize
        case 5u16 => Http2SettingId.MaxFrameSize
        case 6u16 => Http2SettingId.MaxHeaderListSize
        case 8u16 => Http2SettingId.EnableConnectProtocol
        case value => Http2SettingId.Unknown(value)
    }
}

/**
 * 还原 SETTINGS 条目标识。
 *
 * @param identifier SETTINGS 条目标识。
 * @return 原始 16 位编号，含未知扩展。
 */
public func http2SettingIdToWire(identifier: Http2SettingId): UInt16 {
    match (identifier) {
        case Http2SettingId.HeaderTableSize => 1u16
        case Http2SettingId.EnablePush => 2u16
        case Http2SettingId.MaxConcurrentStreams => 3u16
        case Http2SettingId.InitialWindowSize => 4u16
        case Http2SettingId.MaxFrameSize => 5u16
        case Http2SettingId.MaxHeaderListSize => 6u16
        case Http2SettingId.EnableConnectProtocol => 8u16
        case Http2SettingId.Unknown(value) => value
    }
}

/**
 * 单个经值域校验的 SETTINGS 条目。
 */
public struct Http2Setting {
    /**
     * 标识受影响的设置。
     *
     * @return 协议设置标识。
     */
    public let identifier: Http2SettingId
    /**
     * 保留线上参数值。
     *
     * @return 未经单位转换的 32 位数值。
     */
    public let value: UInt32

    /**
     * 验证已知设置的取值范围，保留未知设置。
     *
     * @param identifier SETTINGS 条目标识。
     * @param value 该项的无符号协议值。
     * @throws Http2ProtocolException 布尔开关、初始窗口或帧大小取值非法。
     */
    public init(identifier: Http2SettingId, value: UInt32) {
        validateHttp2Setting(identifier, value)
        this.identifier = identifier
        this.value = value
    }
}

/**
 * 长度和帧类型约束均已校验的 HTTP/2 帧首部。
 */
public struct Http2FrameHeader {
    /**
     * 指明首部之后的数据量。
     *
     * @return 载荷字节数，不含九字节首部。
     */
    public let length: UInt32
    /**
     * 决定载荷解释方式。
     *
     * @return 已知帧种类或未知扩展类型。
     */
    public let frameType: Http2FrameType
    /**
     * 保留首部的标志位。
     *
     * @return 带有原始标志字节的值。
     */
    public let flags: Http2Flags
    /**
     * 确定帧作用对象。
     *
     * @return 连接级为零，流级为对应流编号。
     */
    public let streamId: Http2StreamId

    /**
     * 校验长度上限、流作用域及类型相关帧形状。
     *
     * @param length 载荷字节数，不含首部。
     * @param frameType 指明载荷语义的帧类型。
     * @param flags 原始帧标志位。
     * @param streamId 操作对应的流编号。
     * @param limits HTTP/2 资源限额，默认 Http2Limits()。
     * @throws Http2ProtocolException 帧长度、作用流或帧结构不符合要求。
     */
    public init(
        length: UInt32,
        frameType: Http2FrameType,
        flags: Http2Flags,
        streamId: Http2StreamId,
        limits!: Http2Limits = Http2Limits()
    ) {
        if (length > 16777215u32 || length > limits.maxFrameSize) {
            throw Http2ProtocolException(
                Http2ErrorCode.FrameSizeError,
                Http2ErrorScope.Connection,
                "HTTP/2 frame payload exceeds the configured maximum"
            )
        }
        validateHttp2FrameShape(length, frameType, flags, streamId)
        this.length = length
        this.frameType = frameType
        this.flags = flags
        this.streamId = streamId
    }
}

private func validateHttp2Setting(identifier: Http2SettingId, value: UInt32): Unit {
    match (identifier) {
        case Http2SettingId.EnablePush =>
            if (value > 1u32) { protocolError("HTTP/2 ENABLE_PUSH must be zero or one") }
        case Http2SettingId.EnableConnectProtocol =>
            if (value > 1u32) {
                protocolError("HTTP/2 ENABLE_CONNECT_PROTOCOL must be zero or one")
            }
        case Http2SettingId.InitialWindowSize =>
            if (value > 2147483647u32) {
                throw Http2ProtocolException(
                    Http2ErrorCode.FlowControlError,
                    Http2ErrorScope.Connection,
                    "HTTP/2 initial window must fit 31 bits"
                )
            }
        case Http2SettingId.MaxFrameSize =>
            if (value < 16384u32 || value > 16777215u32) {
                protocolError("HTTP/2 maximum frame size is outside the protocol range")
            }
        case _ => ()
    }
}

private func validateHttp2FrameShape(
    length: UInt32,
    frameType: Http2FrameType,
    flags: Http2Flags,
    streamId: Http2StreamId
): Unit {
    match (frameType) {
        case Http2FrameType.Settings =>
            requireConnectionFrame(streamId, "SETTINGS")
            if (flags.isAck() && length != 0u32) { frameSizeError("SETTINGS ACK must have an empty payload") }
            if (length % 6u32 != 0u32) { frameSizeError("SETTINGS payload must contain six-byte entries") }
        case Http2FrameType.Ping =>
            requireConnectionFrame(streamId, "PING")
            if (length != 8u32) { frameSizeError("PING payload must contain eight bytes") }
        case Http2FrameType.GoAway =>
            requireConnectionFrame(streamId, "GOAWAY")
            if (length < 8u32) { frameSizeError("GOAWAY payload must contain at least eight bytes") }
        case Http2FrameType.RstStream =>
            requireStreamFrame(streamId, "RST_STREAM")
            if (length != 4u32) { frameSizeError("RST_STREAM payload must contain four bytes") }
        case Http2FrameType.WindowUpdate =>
            if (length != 4u32) { frameSizeError("WINDOW_UPDATE payload must contain four bytes") }
        // A bad PRIORITY length is stream-local. Consume its bounded payload
        // before reporting it so the parser can continue at the next envelope.
        case Http2FrameType.Priority => requireStreamFrame(streamId, "PRIORITY")
        case Http2FrameType.Data => requireStreamFrame(streamId, "DATA")
        case Http2FrameType.Headers => requireStreamFrame(streamId, "HEADERS")
        case Http2FrameType.PushPromise =>
            requireStreamFrame(streamId, "PUSH_PROMISE")
            if (length < 4u32) { frameSizeError("PUSH_PROMISE payload is too short") }
        case Http2FrameType.Continuation => requireStreamFrame(streamId, "CONTINUATION")
        case Http2FrameType.Unknown(_) => ()
    }
}

private func requireConnectionFrame(streamId: Http2StreamId, name: String): Unit {
    if (!streamId.isConnection()) { protocolError("HTTP/2 ${name} frame requires stream zero") }
}

private func requireStreamFrame(streamId: Http2StreamId, name: String): Unit {
    if (!streamId.isStream()) { protocolError("HTTP/2 ${name} frame requires a non-zero stream") }
}

private func frameSizeError(message: String): Nothing {
    throw Http2ProtocolException(Http2ErrorCode.FrameSizeError, Http2ErrorScope.Connection, message)
}

private func protocolError(message: String): Nothing {
    throw Http2ProtocolException(Http2ErrorCode.ProtocolError, Http2ErrorScope.Connection, message)
}

private func requirePositive(value: UInt32, name: String): Unit {
    if (value == 0u32) { throw IllegalArgumentException("HTTP/2 ${name} limit must be positive") }
}
