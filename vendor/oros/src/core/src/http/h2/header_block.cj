/*
 * Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea,
 * src/internal/http2/header_block.cj, under Apache-2.0. Modified for Oros:
 * final package `oros.http.h2` and no other behavioural change.
 *
 * The assembler is connection-level: a HEADERS or PUSH_PROMISE that does not
 * end its block suspends every other frame on the connection until matching
 * CONTINUATION frames on the same stream arrive.
 */
internal package oros.http.h2

import oros.binary.getU32BE
import oros.bytes.ByteView
import std.collection.ArrayList

/**
 * 区分普通首部和推送承诺两种首部块来源。
 */
public enum Http2HeaderBlockKind {
    /**
     * 由 HEADERS 开始的普通首部块。
     */
    | Headers
    /**
     * 由 PUSH_PROMISE 开始的推送首部块。
     */
    | PushPromise
}

/**
 * 已去除帧附加字段的独立压缩首部块。
 */
public class Http2HeaderBlock {
    /**
     * 指明首部块起始帧的类型。
     *
     * @return 普通首部或推送承诺。
     */
    public let kind: Http2HeaderBlockKind
    /**
     * 标明承载整个首部块的流。
     *
     * @return 起始帧和续帧共用的流编号。
     */
    public let streamId: Http2StreamId
    /**
     * 区分承载流和承诺的推送流。
     *
     * @return 承诺的编号，普通首部为 None。
     */
    public let promisedStreamId: ?Http2StreamId
    /**
     * 保留起始 HEADERS 的结束方向标记。
     *
     * @return 该块同时结束流方向时为 true。
     */
    public let endStream: Bool
    private let ownedBytes: Array<Byte>

    /**
     * 隔离压缩首部内容的外部修改。
     *
     * @return 拼接后的 HPACK 字节副本。
     */
    public prop bytes: Array<Byte> { get() { ownedBytes.clone() } }

    /**
     * 保存首部元信息并复制压缩块。
     *
     * @param kind 首部块的起始类型。
     * @param streamId 操作对应的流编号。
     * @param promisedStreamId 推送承诺的目标流，无则为 None。
     * @param endStream 是否同时结束流方向。
     * @param bytes 去掉帧开销后的压缩字节。
     */
    public init(
        kind: Http2HeaderBlockKind,
        streamId: Http2StreamId,
        promisedStreamId: ?Http2StreamId,
        endStream: Bool,
        bytes: Array<Byte>
    ) {
        this.kind = kind
        this.streamId = streamId
        this.promisedStreamId = promisedStreamId
        this.endStream = endStream
        ownedBytes = bytes.clone()
    }
}

/**
 * 连接级首部组装器，严格校验 HEADERS 或 PUSH_PROMISE 后的续帧序列。
 */
public class Http2HeaderBlockAssembler {
    private let limits: Http2Limits
    private let fragments = ArrayList<Byte>()
    private var pending: ?PendingHeaderBlock = None<PendingHeaderBlock>

    /**
     * 配置累计压缩块的资源限制。
     *
     * @param limits HTTP/2 资源限额，默认 Http2Limits()。
     */
    public init(limits!: Http2Limits = Http2Limits()) { this.limits = limits }

    /**
     * 逐帧输入，开放的块只能紧跟同流 CONTINUATION。
     *
     * @param frame 待解析的完整 HTTP/2 帧。
     * @return 遇 END_HEADERS 时交付完整块，未完成或无关帧返回 None。
     * @throws Http2ProtocolException 续帧顺序、填充、优先级或承诺编号无效，或压缩块超限。
     */
    public func accept(frame: Http2Frame): ?Http2HeaderBlock {
        if (let Some(active) <- pending) {
            if (!isContinuationFrame(frame.header.frameType) ||
                frame.header.streamId.value != active.streamId.value) {
                headerProtocolError("HTTP/2 header block was interleaved or continued on another stream")
            }
            appendFragment(frame.payload)
            if (frame.header.flags.isEndHeaders()) { return Some(finish(active)) }
            return None<Http2HeaderBlock>
        }

        if (isContinuationFrame(frame.header.frameType)) {
            headerProtocolError("HTTP/2 CONTINUATION has no open header block")
        }
        let started = match (frame.header.frameType) {
            case Http2FrameType.Headers => Some(startHeaders(frame))
            case Http2FrameType.PushPromise => Some(startPushPromise(frame))
            case _ => None<StartedHeaderBlock>
        }
        if (let Some(value) <- started) {
            appendFragment(value.fragment)
            let active = PendingHeaderBlock(
                value.kind, frame.header.streamId, value.promisedStreamId, value.endStream
            )
            if (frame.header.flags.isEndHeaders()) { return Some(finish(active)) }
            pending = Some(active)
        }
        None<Http2HeaderBlock>
    }

    /**
     * 检查是否仍在等待续帧。
     *
     * @return 已有未闭合的首部块时为 true。
     */
    public func hasOpenBlock(): Bool { pending.isSome() }

    private func startHeaders(frame: Http2Frame): StartedHeaderBlock {
        let payload = frame.payloadView()
        let layout = payloadLayout(payload, frame.header.flags)
        var offset = layout.contentOffset
        if (frame.header.flags.hasPriority()) {
            if (offset > layout.contentEnd || 5 > layout.contentEnd - offset) {
                headerFrameSizeError("HTTP/2 HEADERS priority section is truncated")
            }
            let rawDependency = getU32BE(ByteView(payload), offset)
            let dependency = Http2StreamId.fromWire(rawDependency)
            if (dependency.value == frame.header.streamId.value) {
                headerProtocolError("HTTP/2 stream cannot depend on itself")
            }
            offset += 5
        }
        StartedHeaderBlock(
            Http2HeaderBlockKind.Headers,
            None<Http2StreamId>,
            frame.header.flags.isEndStream(),
            copyHeaderFragment(payload, offset, layout.contentEnd)
        )
    }

    private func startPushPromise(frame: Http2Frame): StartedHeaderBlock {
        let payload = frame.payloadView()
        let layout = payloadLayout(payload, frame.header.flags)
        let offset = layout.contentOffset
        if (offset > layout.contentEnd || 4 > layout.contentEnd - offset) {
            headerFrameSizeError("HTTP/2 PUSH_PROMISE promised stream id is truncated")
        }
        let rawPromised = getU32BE(ByteView(payload), offset)
        let promised = Http2StreamId.fromWire(rawPromised)
        if (!promised.isStream()) {
            headerProtocolError("HTTP/2 PUSH_PROMISE requires a non-zero promised stream")
        }
        StartedHeaderBlock(
            Http2HeaderBlockKind.PushPromise,
            Some(promised),
            false,
            copyHeaderFragment(payload, offset + 4, layout.contentEnd)
        )
    }

    private func appendFragment(fragment: Array<Byte>): Unit {
        if (UInt64(fragment.size) > UInt64(limits.maxHeaderBlockBytes) -
            min(UInt64(fragments.size), UInt64(limits.maxHeaderBlockBytes))) {
            throw Http2ProtocolException(
                Http2ErrorCode.EnhanceYourCalm,
                Http2ErrorScope.Connection,
                "HTTP/2 compressed header block exceeds the configured limit"
            )
        }
        for (octet in fragment) { fragments.add(octet) }
    }

    private func finish(active: PendingHeaderBlock): Http2HeaderBlock {
        let block = Http2HeaderBlock(
            active.kind, active.streamId, active.promisedStreamId, active.endStream, fragments.toArray()
        )
        fragments.clear()
        pending = None<PendingHeaderBlock>
        block
    }
}

private class PendingHeaderBlock {
    let kind: Http2HeaderBlockKind
    let streamId: Http2StreamId
    let promisedStreamId: ?Http2StreamId
    let endStream: Bool
    init(
        kind: Http2HeaderBlockKind,
        streamId: Http2StreamId,
        promisedStreamId: ?Http2StreamId,
        endStream: Bool
    ) {
        this.kind = kind
        this.streamId = streamId
        this.promisedStreamId = promisedStreamId
        this.endStream = endStream
    }
}

private class StartedHeaderBlock {
    let kind: Http2HeaderBlockKind
    let promisedStreamId: ?Http2StreamId
    let endStream: Bool
    let fragment: Array<Byte>
    init(kind: Http2HeaderBlockKind, promisedStreamId: ?Http2StreamId, endStream: Bool, fragment: Array<Byte>) {
        this.kind = kind
        this.promisedStreamId = promisedStreamId
        this.endStream = endStream
        this.fragment = fragment
    }
}

private struct HeaderPayloadLayout {
    let contentOffset: Int64
    let contentEnd: Int64
    init(contentOffset: Int64, contentEnd: Int64) {
        this.contentOffset = contentOffset; this.contentEnd = contentEnd
    }
}

private func payloadLayout(payload: Array<Byte>, flags: Http2Flags): HeaderPayloadLayout {
    if (!flags.isPadded()) { return HeaderPayloadLayout(0, payload.size) }
    if (payload.isEmpty()) { headerFrameSizeError("HTTP/2 padded header frame has no pad length") }
    let padding = Int64(payload[0])
    if (padding >= payload.size) {
        headerProtocolError("HTTP/2 header padding consumes the complete payload")
    }
    HeaderPayloadLayout(1, payload.size - padding)
}

private func copyHeaderFragment(payload: Array<Byte>, start: Int64, end: Int64): Array<Byte> {
    if (start < 0 || end < start || end > payload.size) {
        headerFrameSizeError("HTTP/2 header fragment layout is invalid")
    }
    let output = Array<Byte>(end - start, repeat: 0u8)
    for (index in 0..output.size) { output[index] = payload[start + index] }
    output
}

private func isContinuationFrame(frameType: Http2FrameType): Bool {
    match (frameType) { case Http2FrameType.Continuation => true; case _ => false }
}

private func headerProtocolError(message: String): Nothing {
    throw Http2ProtocolException(Http2ErrorCode.ProtocolError, Http2ErrorScope.Connection, message)
}

private func headerFrameSizeError(message: String): Nothing {
    throw Http2ProtocolException(Http2ErrorCode.FrameSizeError, Http2ErrorScope.Connection, message)
}
