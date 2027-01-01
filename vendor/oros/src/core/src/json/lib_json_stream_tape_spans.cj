package oros.json

import oros.binary.{getU32LE, putU32LE}
import oros.bytes.ByteView
import std.collection.ArrayList

struct JsonTapeSpanSegment {
    JsonTapeSpanSegment(let spans: Range<Int64>, let payload: Range<Int64>) {}
}

// YJT3 keeps the YJT1 payload unchanged. Its prefix table contains a little-endian
// count followed by (source offset, source length) uint32 pairs in value preorder.
class JsonStreamTapeSpanCursor {
    private static let headerBytes: Int64 = 8
    private static let spanBytes: Int64 = 8
    private let bytes: Array<Byte>
    let payloadStart: Int64
    private var offset: Int64 = headerBytes

    init(bytes: Array<Byte>) {
        this.bytes = bytes
        if (bytes.size <= headerBytes) { throw malformedSpanTape() }
        let count = Int64(getU32LE(ByteView(bytes), 4))
        if (count == 0 || count > (bytes.size - headerBytes - 1) / spanBytes) {
            throw malformedSpanTape()
        }
        payloadStart = headerBytes + count * spanBytes
    }

    func claim(): Unit {
        if (offset == payloadStart) { throw malformedSpanTape() }
        offset += spanBytes
    }

    func complete(): Bool { offset == payloadStart }
    func mark(): Int64 { offset }
    func currentMark(): Int64 { offset - spanBytes }

    func sourceLength(): Int64 {
        let length = Int64(getU32LE(ByteView(bytes), offset - 4))
        if (length == 0) { throw malformedSpanTape() }
        length
    }

    func captureSpans(from: Int64): Range<Int64> { from..offset }

    func capture(spanStart: Int64, payload: Range<Int64>): Array<Byte> {
        let spans = captureSpans(spanStart)
        let spanSize = spans.end - spans.start
        let output = makeTape(spanSize, payload.end - payload.start)
        bytes.copyTo(output, spans.start, headerBytes, spanSize)
        bytes.copyTo(output, payload.start, headerBytes + spanSize, payload.end - payload.start)
        output
    }

    func filteredObject(segments: ArrayList<JsonTapeSpanSegment>): Array<Byte> {
        var spanSize: Int64 = 0
        var payloadSize: Int64 = 0
        for (segment in segments) {
            spanSize += segment.spans.end - segment.spans.start
            payloadSize += segment.payload.end - segment.payload.start
        }
        let output = makeTape(spanSize, payloadSize)
        let objectStart = headerBytes + spanSize
        var spanOffset = headerBytes
        var payloadOffset = objectStart
        for (segment in segments) {
            let spanCount = segment.spans.end - segment.spans.start
            let payloadCount = segment.payload.end - segment.payload.start
            bytes.copyTo(output, segment.spans.start, spanOffset, spanCount)
            bytes.copyTo(output, segment.payload.start, payloadOffset, payloadCount)
            spanOffset += spanCount
            payloadOffset += payloadCount
        }
        // First segment is the original object header, not an object member.
        putU32LE(output, objectStart + 1, UInt32(segments.size - 1))
        output
    }

    private func makeTape(spanSize: Int64, payloadSize: Int64): Array<Byte> {
        let output = Array<Byte>(headerBytes + spanSize + payloadSize, repeat: 0)
        output[0] = b'Y'; output[1] = b'J'; output[2] = b'T'; output[3] = b'3'
        putU32LE(output, 4, UInt32(spanSize / spanBytes))
        output
    }
}

private func malformedSpanTape(): JsonException {
    JsonException("Invalid JSON stream tape source span table", code: "codec_contract")
}
