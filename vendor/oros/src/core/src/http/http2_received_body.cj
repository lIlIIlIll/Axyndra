package oros.http

import oros.bytes.ByteView
import oros.http.h2.{Http2DataClaim, Http2ErrorCode, Http2ErrorScope, Http2FlowController, Http2Frame,
    Http2ProtocolException, Http2StreamId}
import oros.io.{IOErrorKind, IOException}

// Only an overdrawn stream may recover by reset. A connection overrun must
// reach the reader's GOAWAY path, including when both windows are exhausted.
func chargeHttp2Data(flow: Http2FlowController, id: Http2StreamId, length: Int64): Bool {
    try {
        flow.receiveData(id, length)
        true
    } catch (error: Http2ProtocolException) {
        match ((error.scope, error.code)) {
            case (Http2ErrorScope.Stream(_), Http2ErrorCode.FlowControlError) => false
            case _ => throw error
        }
    }
}

// The parser owns a claim until takeDataBody. Retain it only while the
// application can still read bytes from the transferred frame.
func acceptReceivedBody(stream: Http2Stream, frame: Http2Frame, start: Int64, length: Int64,
    end: Bool): Http2ReceivedDisposition {
    if (length == 0) { return stream.acceptData(Some(ByteView.empty), 0, end, None) }
    if (frame.wasReceiveRejected) { return stream.acceptData(None, length, end, None) }
    let (data, claim) = frame.takeDataBody(start, length)
    var retained = false
    try {
        let outcome = stream.acceptData(Some(data), length, end, claim)
        if (let Http2ReceivedDisposition.Retained <- outcome) { retained = true }
        outcome
    } finally {
        if (!retained && let Some(discarded) <- claim) { discarded.release() }
    }
}

private class Http2ReceivedChunk {
    Http2ReceivedChunk(let bytes: ByteView, let claim: ?Http2DataClaim) {}
    var next: ?Http2ReceivedChunk = None
    var offset: Int64 = 0
}

/** One stream's unread body, owned under that stream's gate. Network flow
 * credit may return a prefix immediately; each allocated frame is retained
 * until its last unread byte is delivered or discarded. No payload is copied
 * from the decoder into this queue. */
class Http2ReceivedBody {
    private static let SegmentLimit: Int64 = 256
    private var first: ?Http2ReceivedChunk = None
    private var last: ?Http2ReceivedChunk = None
    private var segments: Int64 = 0
    private var unread: Int64 = 0

    prop length: Int64 { get() { unread } }
    prop isEmpty: Bool { get() { unread == 0 } }

    // Ownership moves only on success. A padding-only frame owns no segment.
    func append(bytes: ByteView, claim: ?Http2DataClaim): Unit {
        if (bytes.size == 0) {
            if (let Some(lease) <- claim) { lease.release() }
            return
        }
        if (segments == SegmentLimit) { throw IOException(IOErrorKind.LimitExceeded, "HTTP/2 body segment limit") }
        let chunk = Http2ReceivedChunk(bytes, claim)
        if (let Some(tail) <- last) { tail.next = Some(chunk) } else { first = Some(chunk) }
        last = Some(chunk)
        segments++
        unread += bytes.size
    }

    func consume(destination: Array<Byte>, count: Int64): Unit {
        var delivered: Int64 = 0
        while (delivered < count) {
            let chunk = first.getOrThrow()
            let take = min(count - delivered, chunk.bytes.size - chunk.offset)
            chunk.bytes.slice(chunk.offset, take).copyTo(destination, destinationOffset: delivered)
            chunk.offset += take
            delivered += take
            unread -= take
            if (chunk.offset == chunk.bytes.size) { releaseFirst(chunk) }
        }
    }

    func clear(): Unit {
        unread = 0
        while (let Some(chunk) <- first) { releaseFirst(chunk) }
    }

    private func releaseFirst(chunk: Http2ReceivedChunk): Unit {
        first = chunk.next
        if (first.isNone()) { last = None }
        segments--
        if (let Some(lease) <- chunk.claim) { lease.release() }
    }
}
