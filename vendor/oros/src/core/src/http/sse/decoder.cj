/*
 * Incremental WHATWG Server-Sent Events decoder.
 *
 * Adapted from Wirestack `src/sse/decoder.cj` at commit
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; see
 * THIRD_PARTY_NOTICES.md and docs/oros/wirestack-content.md).
 *
 * Changed for Oros: the package is `oros.http.sse`; the decoder owns no
 * connection and no session. The decode body, `close()` and `finish()` are
 * serialized on one mutex, so a concurrent close cannot release storage out
 * from under an in-flight call; a second overlapping `decode` is rejected with
 * `ConcurrentOperation` instead of corrupting the incremental state.
 *
 * Unchanged: the byte grammar (BOM, CRLF as one terminator, failed-BOM
 * replay), the three independent budgets,
 * the digit-only clamped `retry` parse and the Encoding Standard replacement of
 * malformed UTF-8 (an incomplete valid prefix produces exactly one U+FFFD).
 *
 * Axyndra: grow buffers on demand and allow a strict UTF-8, bounded
 * decoded data profile for MCP without changing the wire framing budget.
 *
 * The lead-byte widths and first-continuation ranges come from the module-only
 * `oros.text.utf8` rule rather than a second copy here. Replacement policy is
 * still this package's: a rejected sequence becomes one U+FFFD and the caller's
 * byte window is reprocessed exactly as before.
 */

package oros.http.sse

import oros.text.utf8.{Utf8ContinuationLower, Utf8ContinuationUpper, utf8LeadShape}
import std.sync.Monitor

/*
 * One owner at a time. A `decode` call is bounded work with no I/O, so an
 * overlapping call is an owner bug, not a wait: it is refused rather than
 * queued. `close()`/`finish()` do wait for an active call to leave, because
 * releasing the arrays under a running decode would tear the incremental state.
 */
/**
 * 增量解析 UTF-8 事件流，替换无效字节序列，不缓存已派发事件。
 */
public class SseDecoder {
    private let limits: SseLimits
    private let strictUtf8: Bool
    private let dataLimit: Int64

    /* Guards every buffer, counter and string below. */
    private let gate = Monitor()
    /* Overlap claim kept separate so `close()` never waits on a second caller. */
    private let claim = Monitor()
    private var active = false

    private var line = Array<Byte>()
    private var scratch = Array<Byte>()
    private var data = Array<Byte>()
    private var lineSize: Int64 = 0
    private var dataSize: Int64 = 0
    private var fields: Int64 = 0
    private var blockBytes: Int64 = 0
    private var withoutEvent: Int64 = 0
    private var eventName = ""
    private var pendingId: String
    private var cursor: String
    private var retry: ?UInt64 = None<UInt64>
    private var freshRetry = false
    private var initial = true
    private var bomSize: Int64 = 0
    private var bom = Array<Byte>(3, repeat: 0u8)
    private var skipLf = false
    private var ended = false
    private var closed = false

    /* Last cursor committed at a blank line, including for an id-only block. */
    /**
     * 事件块结束空行提交最后一个有效 id，纯 id 块也生效；EOF 丢弃未提交值。
     *
     * @return 当前事件标识，空串表示没有续传位置。
     */
    public prop lastEventId: String {
        get() { synchronized(gate) { cursor } }
    }

    /* Last valid digit-only retry, applied at its line end and clamped. */
    /**
     * 记录纯数字 retry 行给出的重试提示。
     *
     * @return 经上限截断的毫秒数，未收到有效提示时为 None。
     */
    public prop retryMilliseconds: ?UInt64 {
        get() { synchronized(gate) { retry } }
    }

    /* Retained arrays and UTF-8 strings, excluding returned events and input. */
    /**
     * 统计解码器保留的数组和字符串。
     *
     * @return 占用字节数，不含输入与已交付事件。
     */
    public prop retainedBytes: UInt64 {
        get() {
            synchronized(gate) {
                UInt64(line.size + scratch.size + data.size + bom.size +
                    eventName.size + pendingId.size + cursor.size)
            }
        }
    }

    /*
     * Creates a bounded decoder. Malformed UTF-8 is replaced unless strictUtf8 is set.
     * @param limits Validated decoder resource limits.
     * @param lastEventId Initial committed cursor, without CR, LF or NUL.
     */
    /**
     * 以初始游标和资源限额创建空解码器。
     *
     * @param limits 编解码限额，默认使用 SseLimits()。
     * @param lastEventId 事件游标，默认空串。
     * @throws SseException 游标含禁用字符或超出适用的标识限制。
     */
    public init(limits!: SseLimits = SseLimits(), lastEventId!: String = "", strictUtf8!: Bool = false,
        maximumDataBytes!: ?Int64 = None<Int64>) {
        this.strictUtf8 = strictUtf8
        // The final LF is appended internally and stripped before dispatch.
        let expanded = limits.maximumEventBytes * (if (strictUtf8) { 1 } else { 3 })
        let maximum = maximumDataBytes ?? expanded
        if (maximum < 0) { throw IllegalArgumentException("Negative SSE data limit") }
        this.dataLimit = min(maximum, expanded - 1) + 1
        if (lastEventId.size > limits.maximumIdBytes) {
            throw SseException(SseErrorCode.IdLimit, "initial SSE cursor exceeds limit")
        }
        for (i in 0..lastEventId.size) {
            let byte = lastEventId[i]
            if (byte == 0u8 || byte == 10u8 || byte == 13u8) {
                throw SseException(SseErrorCode.InvalidMetadata, "invalid initial SSE cursor")
            }
        }
        this.limits = limits
        this.cursor = lastEventId
        this.pendingId = lastEventId
    }

    /*
     * Consumes a window and stops immediately after its first dispatched event.
     * A resource failure closes the decoder and releases storage before
     * throwing, so a caller sees either a result or a closed codec.
     * @param bytes Caller-owned input, never retained.
     * @param offset Start of the input window.
     * @param length Window length, defaulting to the remaining array.
     * @return Relative consumed-byte count and at most one event.
     */
    /**
     * 解析到首个完整事件即停止，调用方须保存未消费后缀。超出资源限制时关闭并释放存储。
     *
     * @param bytes 调用方持有的输入数组，不保留引用。
     * @param offset 窗口起始字节偏移，默认零。
     * @param length 窗口字节数，默认取至数组末尾。
     * @return 相对输入窗口的消耗量和至多一个事件。
     * @throws IllegalArgumentException 输入窗口越界或长度为负。
     * @throws SseException 解码已结束、发生并发调用或资源超限。
     */
    public func decode(bytes: Array<Byte>, offset!: Int64 = 0,
        length!: ?Int64 = None<Int64>): SseDecodeResult {
        claimCall()
        try {
            if (offset < 0 || offset > bytes.size) {
                throw IllegalArgumentException("invalid SSE input offset")
            }
            let count = length.getOrDefault({ => bytes.size - offset })
            if (count < 0 || count > bytes.size - offset) {
                throw IllegalArgumentException("invalid SSE input length")
            }
            synchronized(gate) {
                if (closed || ended) { throw SseException(SseErrorCode.Closed, "SSE decoder is closed") }
                var consumed: Int64 = 0
                try {
                    while (consumed < count) {
                        if (withoutEvent >= limits.maximumBytesWithoutEvent) {
                            throw SseException(SseErrorCode.NoProgress, "SSE stream made no event progress")
                        }
                        withoutEvent++
                        let byte = bytes[offset + consumed]
                        consumed++
                        let event = accept(byte)
                        if (event.isSome()) { return SseDecodeResult(consumed, event) }
                    }
                } catch (error: SseException) {
                    closeLocked()
                    throw error
                }
                SseDecodeResult(consumed, None<SseEvent>)
            }
        } finally {
            releaseCall()
        }
    }

    /*
     * Discard the unfinished block, including its pending ID. The decoder
     * cannot be reused afterwards.
     */
    /**
     * 通知物理 EOF，丢弃不完整的末尾事件并保留已提交的游标与重试提示。
     */
    public func finish(): Unit {
        synchronized(gate) {
            if (closed || ended) { return }
            ended = true
            releaseBuffersLocked()
        }
    }

    /* Boundaries between HTTP responses reset the parser, never the committed
     * cursor. Reuse the buffer; do not carry a partial event into another GET. */
    internal func resetResponse(): Unit {
        synchronized(gate) {
            lineSize = 0
            dataSize = 0
            fields = 0
            blockBytes = 0
            eventName = ""
            pendingId = cursor
            initial = true
            bomSize = 0
            skipLf = false
            freshRetry = false
        }
    }

    internal func responseRetry(): ?UInt64 { synchronized(gate) { if (freshRetry) { retry } else { None } } }

    /* Idempotently releases all arrays and strings, including cursor state. */
    /**
     * 幂等释放缓冲并清空游标和重试提示。
     */
    public func close(): Unit {
        synchronized(gate) { closeLocked() }
    }

    private func closeLocked(): Unit {
        if (closed) { return }
        closed = true
        releaseBuffersLocked()
        cursor = ""
        retry = None<UInt64>
    }

    private func claimCall(): Unit {
        synchronized(claim) {
            if (active) {
                throw SseException(SseErrorCode.ConcurrentOperation, "SSE decoder is already decoding")
            }
            active = true
        }
    }

    private func releaseCall(): Unit {
        synchronized(claim) { active = false }
    }

    private func releaseBuffersLocked(): Unit {
        line = Array<Byte>()
        scratch = Array<Byte>()
        data = Array<Byte>()
        bom = Array<Byte>()
        lineSize = 0
        dataSize = 0
        fields = 0
        blockBytes = 0
        bomSize = 0
        eventName = ""
        pendingId = ""
    }

    private func accept(byte: Byte): ?SseEvent {
        if (!initial) { return acceptLineByte(byte) }
        bom[bomSize] = byte
        bomSize++
        let expected = if (bomSize == 1) { 239u8 } else if (bomSize == 2) { 187u8 } else { 191u8 }
        if (byte == expected) {
            if (bomSize == 3) { initial = false; bomSize = 0 }
            return None<SseEvent>
        }
        initial = false
        /* A failed BOM prefix cannot contain a blank line before its last byte. */
        var event: ?SseEvent = None<SseEvent>
        for (index in 0..bomSize) { event = acceptLineByte(bom[index]) }
        bomSize = 0
        event
    }

    private func grow(buffer: Array<Byte>, used: Int64, needed: Int64, limit: Int64): Array<Byte> {
        if (needed <= buffer.size) { return buffer }
        let capacity = min(limit, max(needed, max(256, buffer.size * 2)))
        let next = Array<Byte>(capacity, repeat: 0)
        if (used > 0) { buffer.copyTo(next, 0, 0, used) }
        next
    }

    private func acceptLineByte(byte: Byte): ?SseEvent {
        if (skipLf) {
            skipLf = false
            if (byte == 10u8) { return None<SseEvent> }
        }
        if (blockBytes >= limits.maximumEventBytes) {
            throw SseException(SseErrorCode.EventLimit, "SSE block exceeds byte limit")
        }
        blockBytes++
        if (byte == 10u8 || byte == 13u8) {
            skipLf = byte == 13u8
            let event = processLine()
            lineSize = 0
            return event
        }
        if (lineSize >= limits.maximumLineBytes) {
            throw SseException(SseErrorCode.LineLimit, "SSE line exceeds byte limit")
        }
        if (lineSize == line.size) { line = grow(line, lineSize, lineSize + 1, limits.maximumLineBytes) }
        line[lineSize] = byte
        lineSize++
        None<SseEvent>
    }

    private func processLine(): ?SseEvent {
        if (lineSize == 0) {
            cursor = pendingId
            fields = 0
            blockBytes = 0
            if (dataSize == 0) { eventName = ""; return None<SseEvent> }
            let payload = String.fromUtf8(data.slice(0, dataSize - 1))
            let event = SseEvent(payload,
                eventType: if (eventName.isEmpty()) { "message" } else { eventName }, lastEventId: cursor)
            dataSize = 0
            eventName = ""
            withoutEvent = 0
            return Some(event)
        }
        if (fields >= limits.maximumFieldsPerEvent) {
            throw SseException(SseErrorCode.FieldLimit, "SSE block exceeds field limit")
        }
        fields++
        if (line[0] == 58u8) { return None<SseEvent> }
        var colon: Int64 = 0
        while (colon < lineSize && line[colon] != 58u8) { colon++ }
        var start = if (colon == lineSize) { lineSize } else { colon + 1 }
        if (start < lineSize && line[start] == 32u8) { start++ }
        if (fieldIs(colon, "retry")) {
            parseRetry(start)
        } else if (fieldIs(colon, "data")) {
            let size = replaceUtf8(start)
            if (size + 1 > dataLimit - dataSize) {
                throw SseException(SseErrorCode.EventLimit, "SSE decoded payload exceeds bound")
            }
            data = grow(data, dataSize, dataSize + size + 1, dataLimit)
            scratch.copyTo(data, 0, dataSize, size)
            dataSize += size
            data[dataSize] = 10u8
            dataSize++
        } else if (fieldIs(colon, "event")) {
            let size = replaceUtf8(start)
            eventName = String.fromUtf8(scratch.slice(0, size))
        } else if (fieldIs(colon, "id")) {
            for (index in start..lineSize) {
                if (line[index] == 0u8) { return None<SseEvent> }
            }
            let size = replaceUtf8(start)
            if (size > limits.maximumIdBytes) {
                throw SseException(SseErrorCode.IdLimit, "SSE cursor exceeds byte limit")
            }
            pendingId = String.fromUtf8(scratch.slice(0, size))
        }
        None<SseEvent>
    }

    private func fieldIs(size: Int64, name: String): Bool {
        if (size != name.size) { return false }
        for (index in 0..size) { if (line[index] != name[index]) { return false } }
        true
    }

    private func parseRetry(start: Int64): Unit {
        if (start == lineSize || limits.maximumRetryMilliseconds == 0u64) { return }
        var value = 0u64
        let cap = limits.maximumRetryMilliseconds
        for (index in start..lineSize) {
            let byte = line[index]
            if (byte < 48u8 || byte > 57u8) { return }
            let digit = UInt64(byte - 48u8)
            if (value > cap / 10u64 || (value == cap / 10u64 && digit > cap % 10u64)) {
                value = cap
            } else { value = value * 10u64 + digit }
        }
        retry = Some(value)
        freshRetry = true
    }

    /*
     * Encoding Standard UTF-8 decoder: an invalid continuation is reprocessed
     * by the outer loop, and an incomplete valid prefix produces one
     * replacement for the whole prefix rather than one per byte. Only the
     * lead-byte classification is shared; acceptance, replacement and
     * reprocessing remain local.
     */
    private func replaceUtf8(start: Int64): Int64 {
        let expansion = if (strictUtf8) { 1 } else { 3 }
        scratch = grow(scratch, 0, expansion * (lineSize - start), expansion * limits.maximumLineBytes)
        var input = start
        var output: Int64 = 0
        while (input < lineSize) {
            let first = line[input]
            if (first <= 127u8) { scratch[output] = first; output++; input++; continue }
            let shape = utf8LeadShape(first)
            if (shape.width == 0) { output = replacement(output); input++; continue }
            var accepted: Int64 = 1
            var lower = shape.lower
            var upper = shape.upper
            while (accepted < shape.width && input + accepted < lineSize) {
                let next = line[input + accepted]
                if (next < lower || next > upper) { break }
                accepted++
                lower = Utf8ContinuationLower
                upper = Utf8ContinuationUpper
            }
            if (accepted != shape.width) {
                output = replacement(output)
                input += accepted
            } else {
                line.copyTo(scratch, input, output, shape.width)
                input += shape.width
                output += shape.width
            }
        }
        output
    }

    private func replacement(offset: Int64): Int64 {
        if (strictUtf8) { throw SseException(SseErrorCode.InvalidMetadata, "Invalid UTF-8 in SSE field") }
        scratch[offset] = 239u8
        scratch[offset + 1] = 191u8
        scratch[offset + 2] = 189u8
        offset + 3
    }
}
