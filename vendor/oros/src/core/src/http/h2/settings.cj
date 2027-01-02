/*
 * Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea,
 * src/internal/http2/settings.cj, under Apache-2.0. Modified for Oros: final
 * package `oros.http.h2`. The three observable points are explicit here rather
 * than implied: `advertisedLocal` is what was written and not yet confirmed,
 * `peer` takes effect on receipt, and `acknowledgedLocal` only advances when an
 * ACK resolves the oldest pending local batch. Returning a snapshot and an ACK
 * frame is not evidence that either was sent.
 */
internal package oros.http.h2

import oros.binary.{getU16BE, getU32BE, putU16BE, putU32BE}
import oros.bytes.ByteView
import std.collection.ArrayList

/**
 * 连接一侧的生效设置快照，协商时结合本地资源上限计算。
 */
public class Http2SettingsSnapshot {
    /**
     * 规定 HPACK 动态表的大小。
     *
     * @return 表容量字节数。
     */
    public let headerTableSize: UInt32
    /**
     * 指示是否允许服务器推送。
     *
     * @return 允许推送时为 true。
     */
    public let enablePush: Bool
    /**
     * 限制另一端的并发流。
     *
     * @return 允许同时打开的流数。
     */
    public let maxConcurrentStreams: UInt32
    /**
     * 指定单流的初始窗口。
     *
     * @return 初始流控字节数。
     */
    public let initialWindowSize: UInt32
    /**
     * 约束单帧载荷。
     *
     * @return 最大载荷字节数。
     */
    public let maxFrameSize: UInt32
    /**
     * 通告可接受的解压首部列表规模。
     *
     * @return 列表的计费字节上限。
     */
    public let maxHeaderListSize: UInt32
    /**
     * 指明扩展 CONNECT 能力。
     *
     * @return 已启用时为 true。
     */
    public let enableConnectProtocol: Bool

    /**
     * 保存设置快照，检查初始窗口和最大帧大小的协议范围。
     *
     * @param headerTableSize 动态表容量字节数。
     * @param enablePush 是否允许推送。
     * @param maxConcurrentStreams 允许的并发流数。
     * @param initialWindowSize 31 位初始流窗口字节数。
     * @param maxFrameSize 单帧上限，16384 至 16777215 字节。
     * @param maxHeaderListSize 首部列表字节上限。
     * @param enableConnectProtocol 是否支持扩展 CONNECT，默认 false。
     * @throws Http2ProtocolException 初始窗口或最大帧大小越界。
     */
    public init(
        headerTableSize: UInt32,
        enablePush: Bool,
        maxConcurrentStreams: UInt32,
        initialWindowSize: UInt32,
        maxFrameSize: UInt32,
        maxHeaderListSize: UInt32,
        enableConnectProtocol!: Bool = false
    ) {
        let _ = Http2Setting(Http2SettingId.InitialWindowSize, initialWindowSize)
        let _ = Http2Setting(Http2SettingId.MaxFrameSize, maxFrameSize)
        this.headerTableSize = headerTableSize
        this.enablePush = enablePush
        this.maxConcurrentStreams = maxConcurrentStreams
        this.initialWindowSize = initialWindowSize
        this.maxFrameSize = maxFrameSize
        this.maxHeaderListSize = maxHeaderListSize
        this.enableConnectProtocol = enableConnectProtocol
    }
}

/**
 * 对端 SETTINGS 一次生效后的变更，调用方须将 ack 入队。
 */
public class Http2SettingsUpdate {
    /**
     * 反映整批更新后的限制。
     *
     * @return 新的对端设置快照。
     */
    public let peer: Http2SettingsSnapshot
    /**
     * 指示所有活动流发送窗口应采用的调整量。
     *
     * @return 带符号字节差值，缩窗时为负。
     */
    public let initialWindowDelta: Int64
    /**
     * 提供对应的确认帧。
     *
     * @return 待发送的 SETTINGS ACK。
     */
    public let ack: Http2Frame

    /**
     * 记录更新快照、窗口增量与回写帧。
     *
     * @param peer 生效的对端快照。
     * @param initialWindowDelta 每个活动流发送窗口的字节增量。
     * @param ack 交由调用方发送的确认帧。
     */
    public init(peer: Http2SettingsSnapshot, initialWindowDelta: Int64, ack: Http2Frame) {
        this.peer = peer
        this.initialWindowDelta = initialWindowDelta
        this.ack = ack
    }
}

/**
 * 区分应用对端设置和确认本地批次。
 */
public enum Http2SettingsReceiveResult {
    /**
     * 携带原子生效的对端设置变更，调用方须调整窗口并发送确认。
     */
    | Applied(Http2SettingsUpdate)
    /**
     * 携带最早待确认的本地批次获确认后的设置快照。
     */
    | Acknowledged(Http2SettingsSnapshot)
}

/**
 * 按连接跟踪双方 SETTINGS。收到对端批次即生效，ACK 按先进先出确认本地批次。
 */
public class Http2SettingsState {
    private let role: Http2ConnectionRole
    private let limits: Http2Limits
    private let pendingLocal = ArrayList<Http2SettingsSnapshot>()
    private var peerState: Http2SettingsSnapshot
    private var advertisedLocalState: Http2SettingsSnapshot
    private var acknowledgedLocalState: Http2SettingsSnapshot

    /**
     * 查看收到且已应用的限制。
     *
     * @return 当前对端设置快照。
     */
    public prop peer: Http2SettingsSnapshot { get() { peerState } }
    /**
     * 查看最近通告的本地限制。
     *
     * @return 包含未确认变更的快照。
     */
    public prop advertisedLocal: Http2SettingsSnapshot { get() { advertisedLocalState } }
    /**
     * 查看已被对端确认的限制。
     *
     * @return 最后确认的本地快照。
     */
    public prop acknowledgedLocal: Http2SettingsSnapshot { get() { acknowledgedLocalState } }
    /**
     * 统计尚未收到 ACK 的发送批次。
     *
     * @return 当前等待确认的批次数。
     */
    public prop pendingLocalCount: Int64 { get() { pendingLocal.size } }

    /**
     * 按角色和本地限额建立协商状态。
     *
     * @param role 当前端点的客户端或服务端角色。
     * @param limits HTTP/2 资源限额，默认 Http2Limits()。
     */
    public init(role: Http2ConnectionRole, limits!: Http2Limits = Http2Limits()) {
        this.role = role
        this.limits = limits
        peerState = effectivePeerDefaults(limits)
        advertisedLocalState = rfcHttp2Defaults()
        acknowledgedLocalState = rfcHttp2Defaults()
    }

    /**
     * 编码并登记一批本地设置，供后续 ACK 按序确认。
     *
     * @param settings 按发送或接收顺序排列的设置条目。
     * @return 应发送的非 ACK 设置帧。
     * @throws IllegalStateException 等待确认的批次已达上限。
     * @throws IllegalArgumentException 服务端尝试启用推送。
     * @throws Http2ProtocolException 撤销扩展 CONNECT 能力或设置帧过大。
     */
    public func sendLocal(settings: Array<Http2Setting>): Http2Frame {
        if (pendingLocal.size >= Int64(limits.maxPendingSettings)) {
            throw IllegalStateException("HTTP/2 pending SETTINGS batches reached the configured limit")
        }
        if (isServerSettingsRole(role)) {
            for (setting in settings) {
                match (setting.identifier) {
                    case Http2SettingId.EnablePush =>
                        if (setting.value != 0u32) {
                            throw IllegalArgumentException("HTTP/2 servers cannot enable push")
                        }
                    case _ => ()
                }
            }
        }
        rejectConnectProtocolWithdrawal(advertisedLocalState, settings)
        let next = applyHttp2Settings(advertisedLocalState, settings, limits)
        let frame = encodeHttp2Settings(settings)
        advertisedLocalState = next
        pendingLocal.add(next)
        frame
    }

    /**
     * 原子应用对端设置，或确认最早本地批次。无效批次不部分生效。
     *
     * @param frame 待解析的完整 HTTP/2 帧。
     * @return 带回写 ACK 的更新，或已确认的本地快照。
     * @throws IllegalArgumentException 输入不是 SETTINGS 帧。
     * @throws Http2ProtocolException 非法设置、非预期确认或协议角色冲突。
     */
    public func receive(frame: Http2Frame): Http2SettingsReceiveResult {
        let decoded = decodeHttp2Settings(frame)
        if (decoded.acknowledgement) {
            if (pendingLocal.isEmpty()) {
                throw Http2ProtocolException(
                    Http2ErrorCode.ProtocolError,
                    Http2ErrorScope.Connection,
                    "HTTP/2 received an unexpected SETTINGS acknowledgement"
                )
            }
            let acknowledged = pendingLocal.remove(at: 0)
            acknowledgedLocalState = acknowledged
            return Http2SettingsReceiveResult.Acknowledged(acknowledged)
        }

        // Build the entire next snapshot before mutating state. A malformed
        // entry therefore leaves all previously effective settings unchanged.
        if (!isServerSettingsRole(role)) {
            for (setting in decoded.settings) {
                match (setting.identifier) {
                    case Http2SettingId.EnablePush =>
                        if (setting.value != 0u32) {
                            throw Http2ProtocolException(Http2ErrorCode.ProtocolError, Http2ErrorScope.Connection,
                                "HTTP/2 server enabled push")
                        }
                    case _ => ()
                }
            }
        }
        rejectConnectProtocolWithdrawal(peerState, decoded.settings)
        let next = applyHttp2Settings(peerState, decoded.settings, limits)
        let delta = Int64(next.initialWindowSize) - Int64(peerState.initialWindowSize)
        peerState = next
        Http2SettingsReceiveResult.Applied(Http2SettingsUpdate(next, delta, http2SettingsAck()))
    }
}

/**
 * 已解析的 SETTINGS 内容，ACK 不允许包含设置条目。
 */
public class Http2DecodedSettings {
    /**
     * 区分设置批次和确认。
     *
     * @return 收到 ACK 时为 true。
     */
    public let acknowledgement: Bool
    private let ownedSettings: Array<Http2Setting>

    /**
     * 隔离条目序列的外部修改。
     *
     * @return 按线序排列的设置数组副本。
     */
    public prop settings: Array<Http2Setting> { get() { ownedSettings.clone() } }

    /**
     * 复制设置列表并校验 ACK 不能附带条目。
     *
     * @param acknowledgement 是否为不含条目的确认。
     * @param settings 按发送或接收顺序排列的设置条目。
     * @throws IllegalArgumentException 确认消息携带了条目。
     */
    public init(acknowledgement: Bool, settings: Array<Http2Setting>) {
        if (acknowledgement && !settings.isEmpty()) {
            throw IllegalArgumentException("HTTP/2 SETTINGS acknowledgement cannot contain entries")
        }
        this.acknowledgement = acknowledgement
        ownedSettings = settings.clone()
    }
}

/**
 * 解析 SETTINGS 的确认位和六字节条目。
 *
 * @param frame 待解析的完整 HTTP/2 帧。
 * @return 独立保存的解码结果。
 * @throws IllegalArgumentException 输入帧类型与解码目标不符。
 * @throws Http2ProtocolException 载荷长度或设置值违反协议。
 */
public func decodeHttp2Settings(frame: Http2Frame): Http2DecodedSettings {
    if (!isSettingsFrame(frame.header.frameType)) {
        throw IllegalArgumentException("expected an HTTP/2 SETTINGS frame")
    }
    let payload = frame.payloadView()
    if (frame.header.flags.isAck()) {
        if (!payload.isEmpty()) {
            throw Http2ProtocolException(
                Http2ErrorCode.FrameSizeError,
                Http2ErrorScope.Connection,
                "HTTP/2 SETTINGS acknowledgement must be empty"
            )
        }
        return Http2DecodedSettings(true, [])
    }
    let settings = ArrayList<Http2Setting>(payload.size / 6)
    let view = ByteView(payload)
    var offset: Int64 = 0
    while (offset < payload.size) {
        let identifier = getU16BE(view, offset)
        let value = getU32BE(view, offset + 2)
        settings.add(Http2Setting(http2SettingIdFromWire(identifier), value))
        offset += 6
    }
    Http2DecodedSettings(false, settings.toArray())
}

/**
 * 按输入顺序编码六字节条目，空批次也不置 ACK。
 *
 * @param settings 按发送或接收顺序排列的设置条目。
 * @return 连接级 SETTINGS 帧。
 * @throws Http2ProtocolException 批次超过默认帧载荷上限。
 */
public func encodeHttp2Settings(settings: Array<Http2Setting>): Http2Frame {
    let payload = Array<Byte>(settings.size * 6, repeat: 0u8)
    for (index in 0..settings.size) {
        let offset = index * 6
        let identifier = http2SettingIdToWire(settings[index].identifier)
        let value = settings[index].value
        putU16BE(payload, offset, identifier)
        putU32BE(payload, offset + 2, value)
    }
    Http2Frame(
        Http2FrameHeader(
            UInt32(payload.size), Http2FrameType.Settings, Http2Flags(), Http2StreamId(0u32)
        ),
        payload
    )
}

/**
 * 构造空载荷的设置确认。
 *
 * @return 带 ACK 标志的 SETTINGS 帧。
 */
public func http2SettingsAck(): Http2Frame {
    Http2Frame(
        Http2FrameHeader(0u32, Http2FrameType.Settings, Http2Flags(raw: 0x01u8), Http2StreamId(0u32)),
        []
    )
}

private func rfcHttp2Defaults(): Http2SettingsSnapshot {
    Http2SettingsSnapshot(4096u32, true, 4294967295u32, 65535u32, 16384u32, 4294967295u32)
}

private func effectivePeerDefaults(limits: Http2Limits): Http2SettingsSnapshot {
    Http2SettingsSnapshot(
        min(4096u32, limits.maxHeaderTableBytes),
        true,
        limits.maxConcurrentStreams,
        65535u32,
        min(16384u32, limits.maxFrameSize),
        limits.maxHeaderListBytes
    )
}

/**
 * 按端点角色通告本地接收限制，包含有界并发流和列表大小，以及与协议默认值不同的窗口、表和帧限制。
 *
 * @param role 当前端点的客户端或服务端角色。
 * @param limits 本地接收资源上限。
 * @param enablePush 客户端是否允许推送，默认 false。
 * @param enableConnectProtocol 服务端是否通告扩展 CONNECT，默认 false。
 * @param maximumConcurrentStreams 期望通告的并发流上限，默认取本地上限，超出时截断。
 * @return 用于初始 SETTINGS 的有序条目。
 */
public func initialHttp2Settings(
    role: Http2ConnectionRole,
    limits: Http2Limits,
    enablePush!: Bool = false,
    enableConnectProtocol!: Bool = false,
    maximumConcurrentStreams!: UInt32 = limits.maxConcurrentStreams
): Array<Http2Setting> {
    let settings = ArrayList<Http2Setting>()
    if (limits.maxHeaderTableBytes != 4096u32) {
        settings.add(Http2Setting(Http2SettingId.HeaderTableSize, limits.maxHeaderTableBytes))
    }
    if (!isServerSettingsRole(role)) {
        settings.add(Http2Setting(Http2SettingId.EnablePush, if (enablePush) { 1u32 } else { 0u32 }))
    }
    if (enableConnectProtocol && isServerSettingsRole(role)) {
        settings.add(Http2Setting(Http2SettingId.EnableConnectProtocol, 1u32))
    }
    settings.add(Http2Setting(
        Http2SettingId.MaxConcurrentStreams,
        min(maximumConcurrentStreams, limits.maxConcurrentStreams)
    ))
    if (limits.initialWindowSize != 65535u32) {
        settings.add(Http2Setting(Http2SettingId.InitialWindowSize, limits.initialWindowSize))
    }
    if (limits.maxFrameSize != 16384u32) {
        settings.add(Http2Setting(Http2SettingId.MaxFrameSize, limits.maxFrameSize))
    }
    settings.add(Http2Setting(Http2SettingId.MaxHeaderListSize, limits.maxHeaderListBytes))
    settings.toArray()
}

private func isServerSettingsRole(role: Http2ConnectionRole): Bool {
    match (role) { case Http2ConnectionRole.Server => true; case _ => false }
}

private func applyHttp2Settings(
    current: Http2SettingsSnapshot,
    settings: Array<Http2Setting>,
    limits: Http2Limits
): Http2SettingsSnapshot {
    var headerTableSize = current.headerTableSize
    var enablePush = current.enablePush
    var maxConcurrentStreams = current.maxConcurrentStreams
    var initialWindowSize = current.initialWindowSize
    var maxFrameSize = current.maxFrameSize
    var maxHeaderListSize = current.maxHeaderListSize
    var enableConnectProtocol = current.enableConnectProtocol
    for (setting in settings) {
        match (setting.identifier) {
            case Http2SettingId.HeaderTableSize =>
                headerTableSize = min(setting.value, limits.maxHeaderTableBytes)
            case Http2SettingId.EnablePush => enablePush = setting.value == 1u32
            case Http2SettingId.MaxConcurrentStreams =>
                maxConcurrentStreams = min(setting.value, limits.maxConcurrentStreams)
            case Http2SettingId.InitialWindowSize => initialWindowSize = setting.value
            case Http2SettingId.MaxFrameSize => maxFrameSize = min(setting.value, limits.maxFrameSize)
            case Http2SettingId.MaxHeaderListSize =>
                maxHeaderListSize = min(setting.value, limits.maxHeaderListBytes)
            case Http2SettingId.EnableConnectProtocol =>
                enableConnectProtocol = setting.value == 1u32
            case Http2SettingId.Unknown(_) => ()
        }
    }
    Http2SettingsSnapshot(
        headerTableSize, enablePush, maxConcurrentStreams, initialWindowSize, maxFrameSize,
        maxHeaderListSize, enableConnectProtocol: enableConnectProtocol
    )
}

private func rejectConnectProtocolWithdrawal(
    current: Http2SettingsSnapshot,
    settings: Array<Http2Setting>
): Unit {
    var enabled = current.enableConnectProtocol
    for (setting in settings) {
        match (setting.identifier) {
            case Http2SettingId.EnableConnectProtocol =>
                if (enabled && setting.value == 0u32) {
                    throw Http2ProtocolException(
                        Http2ErrorCode.ProtocolError,
                        Http2ErrorScope.Connection,
                        "HTTP/2 ENABLE_CONNECT_PROTOCOL cannot transition from one to zero"
                    )
                }
                enabled = setting.value == 1u32
            case _ => ()
        }
    }
}

private func isSettingsFrame(frameType: Http2FrameType): Bool {
    match (frameType) { case Http2FrameType.Settings => true; case _ => false }
}
