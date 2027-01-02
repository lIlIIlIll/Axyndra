/* Adapted from Wirestack d496a242 src/internal/http2/client_connection.cj (Apache-2.0).
 * HEADERS, PUSH_PROMISE and CONTINUATION share a single frame-size decision. */
package oros.http

import std.collection.ArrayList
import oros.bytes.ByteView
import oros.http.h2.{Http2ConnectionStateMachine, Http2Flags, Http2Frame, Http2FrameHeader, Http2FrameType,
    Http2Limits, Http2StreamId}

func http2HeaderFrames(limits: Http2Limits, machine: Http2ConnectionStateMachine,
    streamId: Http2StreamId,
    encodedBlock: ByteView,
    endStream: Bool, promised!: ?Http2StreamId = None
): Array<Http2Frame> {
    let frames = ArrayList<Http2Frame>()
    let chunk = Int64(min(limits.maxFrameSize, machine.peerSettings.maxFrameSize))
    var offset: Int64 = 0
    var first = true
    while (first || offset < encodedBlock.size) {
        let prefix = if (first && promised.isSome()) { 4 } else { 0 }
        let take = min(encodedBlock.size - offset, chunk - prefix)
        let payload = Array<Byte>(prefix + take, repeat: 0u8)
        if (prefix != 0) {
            let id = promised.getOrThrow().value
            payload[0] = UInt8(id >> 24)
            payload[1] = UInt8((id >> 16) & 0xffu32)
            payload[2] = UInt8((id >> 8) & 0xffu32)
            payload[3] = UInt8(id & 0xffu32)
        }
        for (index in 0..take) { payload[prefix + index] = encodedBlock[offset + index] }
        offset += take
        var flags: Byte = if (offset == encodedBlock.size) { 0x04u8 } else { 0u8 }
        if (first && endStream) { flags = flags | 0x01u8 }
        let kind = if (!first) { Http2FrameType.Continuation }
            else if (prefix == 0) { Http2FrameType.Headers } else { Http2FrameType.PushPromise }
        frames.add(Http2Frame(Http2FrameHeader(UInt32(payload.size), kind, Http2Flags(raw: flags), streamId,
            limits: limits), payload))
        first = false
    }
    frames.toArray()
}
