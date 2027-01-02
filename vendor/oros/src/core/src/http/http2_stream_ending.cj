/* Stream ending adapted from Wirestack src/internal/http2/duplex_stream.cj at
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; see THIRD_PARTY_NOTICES.md). */
package oros.http

import oros.http.h2.{Http2ErrorCode, Http2Frame}
import oros.io.{IOErrorKind, IOException}

enum Http2ResetOrigin {
    | Local
    | Release(Bool)
    | Peer
    | GoAway

    func isGoAway(): Bool { if (let GoAway <- this) { true } else { false } }

    func sendsReset(): Bool {
        match (this) {
            case Local => true
            case Release(send) => send
            case _ => false
        }
    }

    // Only a released view may discard unsendable credit. A failed RST or
    // an unsettled GOAWAY exclusion must still reach the reset failure path.
    func returnCredit(writer: Http2WriteScheduler, updates: Array<Http2Frame>): Unit {
        for (frame in updates) {
            if (let Release(_) <- this) { let _ = writer.tryEnqueueStreamControl(frame) }
            else { let _ = writer.enqueueStreamControl(frame) }
        }
    }
}

/**
 * 标识 HTTP/2 流方向结束或整条流终止的原因。
 */
public enum Http2StreamEnding {
    /**
     * 收到对端 END_STREAM。
     */
    | PeerEndStream
    /**
     * 本地发送方向已结束。
     */
    | LocalEndStream
    /**
     * 流被重置，携带重置错误码。
     */
    | Reset(Http2ErrorCode)
    /**
     * 所在连接关闭，携带连接错误码。
     */
    | ConnectionClosed(Http2ErrorCode)
    /**
     * 流操作因取消结束。
     */
    | Cancelled
}

/** Maps one retained stream terminal to its shared I/O result. */
func endingFailure(value: Http2StreamEnding): IOException {
    match (value) {
        case Http2StreamEnding.Reset(code) =>
            IOException(IOErrorKind.BrokenPipe, "HTTP/2 stream reset (${http2ErrorLabel(code)})")
        case Http2StreamEnding.ConnectionClosed(code) =>
            IOException(IOErrorKind.Closed, "HTTP/2 connection closed (${http2ErrorLabel(code)})")
        case Http2StreamEnding.Cancelled => IOException(IOErrorKind.Cancelled, "HTTP/2 stream cancelled")
        case _ => IOException(IOErrorKind.UnexpectedEof, "HTTP/2 stream ended")
    }
}

private func http2ErrorLabel(code: Http2ErrorCode): String {
    match (code) {
        case Http2ErrorCode.NoError => "NO_ERROR"
        case Http2ErrorCode.ProtocolError => "PROTOCOL_ERROR"
        case Http2ErrorCode.InternalError => "INTERNAL_ERROR"
        case Http2ErrorCode.FlowControlError => "FLOW_CONTROL_ERROR"
        case Http2ErrorCode.SettingsTimeout => "SETTINGS_TIMEOUT"
        case Http2ErrorCode.StreamClosed => "STREAM_CLOSED"
        case Http2ErrorCode.FrameSizeError => "FRAME_SIZE_ERROR"
        case Http2ErrorCode.RefusedStream => "REFUSED_STREAM"
        case Http2ErrorCode.Cancel => "CANCEL"
        case Http2ErrorCode.CompressionError => "COMPRESSION_ERROR"
        case Http2ErrorCode.ConnectError => "CONNECT_ERROR"
        case Http2ErrorCode.EnhanceYourCalm => "ENHANCE_YOUR_CALM"
        case Http2ErrorCode.InadequateSecurity => "INADEQUATE_SECURITY"
        case Http2ErrorCode.Http11Required => "HTTP_1_1_REQUIRED"
        case Http2ErrorCode.Unknown(_) => "UNKNOWN"
    }
}

// One receipt for the exact stream's orderly upload retirement.
class Http2PeerUploadClosed <: IOException {
    init() { super(IOErrorKind.Closed, 0) }
}
