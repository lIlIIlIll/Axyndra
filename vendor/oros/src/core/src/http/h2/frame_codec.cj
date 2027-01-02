/*
 * Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea,
 * src/internal/http2/frame_codec.cj, under Apache-2.0. Modified for Oros:
 * final package `oros.http.h2`; the transport-carrying write helper is gone —
 * this slice never touches a duplex; DATA payload admission is an explicit,
 * non-blocking hook (`Http2ReceiveAdmission`) for the parent connection
 * assembly instead of a per-stream resource budget read out of another
 * package's write scheduler.
 */
internal package oros.http.h2

import oros.binary.{u24BE, u32BE}
import oros.bytes.ByteView
import std.collection.ArrayList
import std.sync.AtomicBool

/**
 * 标识每个 HTTP/2 帧的固定首部开销。
 *
 * @return 不含载荷的九个字节。
 */
public let Http2FrameEnvelopeBytes: Int64 = 9

/**
 * 由连接资源管理方实现的 DATA 存储准入，分配载荷前逐帧调用。
 */
public interface Http2ReceiveAdmission {
    /**
     * 尝试为整个 DATA 载荷预留空间，不阻塞，普通容量不足不应抛错。
     *
     * @param streamId 操作对应的流编号。
     * @param flowControlledBytes 包含填充的完整 DATA 载荷字节数。
     * @return 成功时返回由正文所有者或丢帧方释放的凭据，None 表示省略载荷。
     */
    func tryAdmitData(streamId: Http2StreamId, flowControlledBytes: UInt64): Option<Http2DataClaim>
}

/**
 * 单个 DATA 载荷占用的接收预算凭据。
 */
public interface Http2DataClaim {
    /**
     * 归还接收预留，须幂等且不得抛出异常。
     */
    func release(): Unit
}

/**
 * 含已验证首部和独立载荷的帧。DATA 可只记录拒收结果，也可将存储移交给正文。
 */
public class Http2Frame {
    /**
     * 保留帧的线协议元信息。
     *
     * @return 已解析的帧首部。
     */
    public let header: Http2FrameHeader
    private var ownedPayload: ?Array<Byte>
    private let receivedClaim: ?Http2DataClaim
    private let omittedLead: ?Byte
    private let claimTransferred = AtomicBool(false)

    /**
     * 隔离载荷的外部修改。
     *
     * @return 载荷副本，拒收 DATA 时为空数组。
     * @throws IllegalStateException 载荷已被移交。
     */
    public prop payload: Array<Byte> { get() { payloadView().clone() } }

    /**
     * 区分存储拒绝和真实空载荷。
     *
     * @return 准入拒绝该 DATA 时为 true。
     */
    public prop wasReceiveRejected: Bool { get() { omittedLead.isSome() } }

    /**
     * 校验长度并复制载荷，不持有接收预算凭据。
     *
     * @param header 已通过结构校验的帧首部。
     * @param payload 不含帧首部的载荷字节。
     * @throws IllegalArgumentException 载荷长度与首部声明不符。
     */
    public init(header: Http2FrameHeader, payload: Array<Byte>) {
        if (payload.size != Int64(header.length)) {
            throw IllegalArgumentException("HTTP/2 frame header length must equal its payload length")
        }
        this.header = header
        ownedPayload = Some(payload.clone())
        receivedClaim = None<Http2DataClaim>
        omittedLead = None
    }

    init(
        header: Http2FrameHeader,
        payload: Array<Byte>,
        claim: ?Http2DataClaim,
        omittedLead: ?Byte,
        adoptPayload: Bool
    ) {
        if (omittedLead.isSome()) {
            if (!payload.isEmpty() || !isDataFrameType(header.frameType)) {
                throw IllegalArgumentException("only refused DATA frames may omit their payload")
            }
        } else if (payload.size != Int64(header.length)) {
            throw IllegalArgumentException("HTTP/2 frame header length must equal its payload length")
        }
        if (claim.isSome() && (!isDataFrameType(header.frameType) || omittedLead.isSome())) {
            throw IllegalArgumentException("DATA admission requires admitted DATA")
        }
        this.header = header
        ownedPayload = Some(if (adoptPayload) { payload } else { payload.clone() })
        receivedClaim = claim
        this.omittedLead = omittedLead
    }

    func payloadView(): Array<Byte> {
        ownedPayload.getOrThrow({ => IllegalStateException("HTTP/2 frame payload has already retired") })
    }

    /**
     * 验证 DATA 的填充并定位正文，未保留载荷时也可计算。
     *
     * @return 去除填充长度字段及填充后的起始偏移和字节数。
     * @throws Http2ProtocolException 填充长度字段缺失或填充越界。
     */
    public func dataRange(): (Int64, Int64) {
        let length = Int64(header.length)
        if (!header.flags.isPadded()) { return (0, length) }
        if (length != 0) {
            let padding = Int64(omittedLead.getOrDefault({ => payloadView()[0] }))
            if (padding < length) { return (1, length - 1 - padding) }
        }
        throw Http2ProtocolException(Http2ErrorCode.ProtocolError, Http2ErrorScope.Connection,
            "invalid HTTP/2 DATA padding")
    }

    /**
     * 独占移交 DATA 存储与预算，之后不能再从帧读取载荷。
     *
     * @param start 正文相对载荷的起始字节偏移。
     * @param length 正文长度，单位为字节。
     * @return 共享原存储的正文视图及需由接收方释放的可选凭据。
     * @throws IllegalStateException 不是已获准的 DATA 或载荷已移交。
     */
    public func takeDataBody(start: Int64, length: Int64): (ByteView, ?Http2DataClaim) {
        if (wasReceiveRejected || !isDataFrameType(header.frameType)) {
            throw IllegalStateException("HTTP/2 frame has no admitted DATA body")
        }
        let bytes = ByteView(payloadView()).slice(start, length)
        let claim = takeDataClaim()
        if (claim.isNone()) { ownedPayload = None }
        (bytes, claim)
    }

    /**
     * 独占取走接收凭据并使载荷失效；无凭据时不修改帧。
     *
     * @return 移交的接收凭据，无则为 None。
     * @throws IllegalStateException 同一预留已转交。
     */
    public func takeDataClaim(): ?Http2DataClaim {
        match (receivedClaim) {
            case Some(value) =>
                if (!claimTransferred.compareAndSwap(false, true)) {
                    throw IllegalStateException("HTTP/2 DATA claim was already transferred")
                }
                ownedPayload = None
                Some(value)
            case None => None<Http2DataClaim>
        }
    }

    /**
     * 释放尚未移交的接收预留，已成功取走凭据后调用也安全。
     */
    public func releaseUnclaimedDataClaim(): Unit {
        if (let Some(value) <- receivedClaim) {
            if (claimTransferred.compareAndSwap(false, true)) {
                ownedPayload = None
                value.release()
            }
        }
    }
}

/**
 * 增量解析帧，输入可在首部或载荷任意字节中断。分配 DATA 存储前先判定准入。
 */
public class Http2FrameParser {
    private let limits: Http2Limits
    private let admission: ?Http2ReceiveAdmission
    private let headerBytes = ArrayList<Byte>()
    private var payloadBytes: Array<Byte> = []
    private var payloadOffset: Int64 = 0
    private var currentHeader: ?Http2FrameHeader = None<Http2FrameHeader>
    private var currentClaim: ?Http2DataClaim = None<Http2DataClaim>
    private var omittedLead: Byte = 0u8
    private var rejectingDataPayload = false
    private var failed = false

    /**
     * 以给定限制解析帧，不设置额外接收预算。
     *
     * @param limits HTTP/2 资源限额，默认 Http2Limits()。
     */
    public init(limits!: Http2Limits = Http2Limits()) {
        this.limits = limits
        admission = None<Http2ReceiveAdmission>
    }

    /**
     * 指定资源限额和可选 DATA 准入接口。
     *
     * @param limits 帧解析资源限制。
     * @param admission 可选 DATA 接收预算管理方，None 不附加准入限制。
     */
    public init(limits: Http2Limits, admission: ?Http2ReceiveAdmission) {
        this.limits = limits
        this.admission = admission
    }

    /**
     * 消费整段输入并保留末尾未完成部分；出错时释放本次未交付的预留。
     *
     * @param input 待解析的输入字节数组。
     * @return 按线序排列的完整帧数组，接收方须处理各帧的预留。
     * @throws IllegalStateException 解析器此前已失败。
     * @throws Http2ProtocolException 帧长度、作用流或帧结构不符合要求。
     */
    public func feed(input: Array<Byte>): Array<Http2Frame> {
        let frames = ArrayList<Http2Frame>()
        var delivered = false
        try {
            consume(input, 0, input.size, { frame => frames.add(frame) })
            let output = frames.toArray()
            delivered = true
            output
        } finally {
            if (!delivered) {
                for (frame in frames) { frame.releaseUnclaimedDataClaim() }
                failed = true
                releasePartialFrame()
            }
        }
    }

    /**
     * 消费半开区间，先交付完整帧再检查下一个首部。回调正常返回即接管帧；抛错时释放该帧未移交预留并停止，异常原样传播。
     *
     * @param input 待解析的输入字节数组。
     * @param start 包含的起始字节下标。
     * @param end 不包含的结束字节下标。
     * @param accept 按线序接管帧的回调，不得重入解析器或修改输入范围。
     * @throws IllegalStateException 解析器此前已失败。
     * @throws Http2ProtocolException 帧长度、作用流或帧结构不符合要求。
     * @throws IllegalArgumentException 输入范围越界或倒置。
     */
    public func consume(input: Array<Byte>, start: Int64, end: Int64, accept: (Http2Frame) -> Unit): Unit {
        if (start < 0 || end < start || end > input.size) {
            throw IllegalArgumentException("invalid HTTP/2 input range")
        }
        if (failed) { throw IllegalStateException("HTTP/2 frame parser cannot continue after a failure") }
        var completed = false
        try {
            for (index in start..end) {
                let value = input[index]
                match (currentHeader) {
                    case None =>
                        headerBytes.add(value)
                        if (headerBytes.size == Http2FrameEnvelopeBytes) { beginFrame(accept) }
                    case Some(header) =>
                        if (!rejectingDataPayload) { payloadBytes[payloadOffset] = value }
                        else if (payloadOffset == 0) { omittedLead = value }
                        payloadOffset++
                        if (payloadOffset == Int64(header.length)) { finishFrame(header, accept) }
                }
            }
            completed = true
        } finally {
            if (!completed) {
                failed = true
                releasePartialFrame()
            }
        }
    }

    private func beginFrame(accept: (Http2Frame) -> Unit): Unit {
        let header = decodeHttp2FrameHeader(headerBytes.toArray(), limits: limits)
        currentHeader = Some(header)
        headerBytes.clear()
        if (header.length == 0u32) { finishFrame(header, accept); return }
        if (isDataFrameType(header.frameType) && let Some(ledger) <- admission) {
            currentClaim = ledger.tryAdmitData(header.streamId, UInt64(header.length))
            rejectingDataPayload = currentClaim.isNone()
        }
        if (!rejectingDataPayload) { payloadBytes = Array<Byte>(Int64(header.length), repeat: 0u8) }
    }

    /**
     * 检查是否还有等待后续输入的帧。
     *
     * @return 保留部分首部或载荷时为 true。
     */
    public func hasIncompleteFrame(): Bool {
        !headerBytes.isEmpty() || currentHeader.isSome()
    }

    /**
     * 丢弃未完成帧并归还其预留；不消除已有解析失败。
     */
    public func releasePartialFrame(): Unit {
        let release = currentClaim
        currentClaim = None<Http2DataClaim>
        currentHeader = None<Http2FrameHeader>
        payloadBytes = []
        payloadOffset = 0
        rejectingDataPayload = false
        headerBytes.clear()
        if (let Some(value) <- release) { value.release() }
    }

    private func finishFrame(header: Http2FrameHeader, accept: (Http2Frame) -> Unit): Unit {
        let omitted = if (rejectingDataPayload) { Some(omittedLead) } else { None<Byte> }
        let frame = Http2Frame(header, payloadBytes, currentClaim, omitted, true)
        payloadBytes = []
        payloadOffset = 0
        currentClaim = None<Http2DataClaim>
        rejectingDataPayload = false
        currentHeader = None<Http2FrameHeader>
        var delivered = false
        try { accept(frame); delivered = true }
        finally { if (!delivered) { frame.releaseUnclaimedDataClaim() } }
    }
}

private func isDataFrameType(frameType: Http2FrameType): Bool {
    match (frameType) { case Http2FrameType.Data => true; case _ => false }
}

/**
 * 解码固定九字节帧首部并忽略流编号保留位。
 *
 * @param bytes 恰好九字节的帧首部。
 * @param limits HTTP/2 资源限额，默认 Http2Limits()。
 * @return 已校验帧形状和长度的首部。
 * @throws Http2ProtocolException 帧长度、作用流或帧结构不符合要求。
 * @throws IllegalArgumentException 输入不是九字节。
 */
public func decodeHttp2FrameHeader(
    bytes: Array<Byte>,
    limits!: Http2Limits = Http2Limits()
): Http2FrameHeader {
    if (bytes.size != Http2FrameEnvelopeBytes) {
        throw IllegalArgumentException("HTTP/2 frame header must contain exactly nine bytes")
    }
    let length = u24BE(bytes[0], bytes[1], bytes[2])
    let rawStreamId = u32BE(bytes[5], bytes[6], bytes[7], bytes[8])
    Http2FrameHeader(
        length,
        http2FrameTypeFromCode(bytes[3]),
        Http2Flags(raw: bytes[4]),
        Http2StreamId.fromWire(rawStreamId),
        limits: limits
    )
}

/**
 * 序列化整个帧并将流编号保留位置零。
 *
 * @param frame 待解析的完整 HTTP/2 帧。
 * @return 包含首部与全部载荷的新字节数组。
 * @throws IllegalArgumentException 未保留与首部长度匹配的完整载荷。
 * @throws IllegalStateException 载荷已移交。
 */
public func serializeHttp2Frame(frame: Http2Frame): Array<Byte> {
    let payload = frame.payloadView()
    if (payload.size != Int64(frame.header.length)) {
        throw IllegalArgumentException("HTTP/2 frame payload changed after construction")
    }
    let output = allocateHttp2Frame(frame.header)
    payload.copyTo(output, 0, Http2FrameEnvelopeBytes, payload.size)
    output
}

/**
 * 分配并写好首部，调用方须在发布前填满载荷区域。
 *
 * @param header 已通过结构校验的帧首部。
 * @return 独立的整帧缓冲区。
 */
public func allocateHttp2Frame(header: Http2FrameHeader): Array<Byte> {
    let output = Array<Byte>(Http2FrameEnvelopeBytes + Int64(header.length), repeat: 0u8)
    // The validated envelope owns these nine bytes. Keep fixed-offset stores
    // here: per-field checked writes materially slow the frame hot path.
    let length = header.length
    output[0] = UInt8((length >> 16) & 0xffu32)
    output[1] = UInt8((length >> 8) & 0xffu32)
    output[2] = UInt8(length & 0xffu32)
    output[3] = http2FrameTypeCode(header.frameType)
    output[4] = header.flags.raw
    let streamId = header.streamId.value
    output[5] = UInt8((streamId >> 24) & 0x7fu32)
    output[6] = UInt8((streamId >> 16) & 0xffu32)
    output[7] = UInt8((streamId >> 8) & 0xffu32)
    output[8] = UInt8(streamId & 0xffu32)
    output
}
