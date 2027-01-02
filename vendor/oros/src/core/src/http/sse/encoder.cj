/*
 * Server-Sent Events (WHATWG) event/comment encoder.
 *
 * Adapted from Wirestack `src/sse/encoder.cj` at commit
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; see
 * THIRD_PARTY_NOTICES.md and docs/oros/wirestack-content.md).
 *
 * Changed for Oros: the package is `oros.http.sse`. The encoder owns no writer
 * and no queue: it returns the complete UTF-8 block, and the caller decides
 * when and where to publish it. Every produced block is checked against the
 * same three budgets the decoder applies, so an event this encoder accepts is
 * an event the decoder with the same limits accepts, whatever the chunking.
 *
 * Multi-line `data` is emitted as one `data: ` field per LF-separated segment;
 * an empty payload still emits `data: ` plus the terminating blank line, which
 * is exactly an empty-payload dispatch. The cursor is always written, so an
 * empty `lastEventId` is an explicit cursor reset rather than an omission.
 */

package oros.http.sse

/* Encodes representable SSE events without retaining an event queue. */
/**
 * 将事件或心跳编码为以空行结束的 UTF-8 记录。
 */
public class SseEncoder {
    private let limits: SseLimits

    /**
     * 为编码器设置各字段与整块的资源限制。
     *
     * @param limits 编解码限额，默认使用 SseLimits()。
     */
    public init(limits!: SseLimits = SseLimits()) { this.limits = limits }

    /*
     * Encodes one event, including its terminating blank line.
     *
     * Rejected as unrepresentable: CR anywhere in `data` (it would be read back
     * as a line terminator), an empty event type (it would decode as
     * `message`), and CR, LF or NUL in the event type or cursor (they would
     * inject fields or terminate the block early).
     * @param event Event whose data may contain LF-separated lines.
     * @param retryMilliseconds Optional retry delay, clamped to the configured maximum.
     * @return Complete UTF-8 event bytes.
     */
    /**
     * 写出事件名、标识、可选重试提示及逐行 data 字段，按 LF 拆分数据。
     *
     * @param event 待发布事件，数据不得含 CR，事件名非空，名称和标识不得含 CR、LF 或 NUL。
     * @param retryMilliseconds 可选重试间隔，单位为毫秒，超限截断，默认不写。
     * @return 包含终止空行的新字节数组。
     * @throws SseException 文本格式不合法或编码超限。
     */
    public func encode(event: SseEvent, retryMilliseconds!: ?UInt64 = None<UInt64>): Array<Byte> {
        requireSize(event.data, limits.maximumEventBytes, SseErrorCode.EventLimit)
        requireSize(event.eventType, limits.maximumLineBytes, SseErrorCode.LineLimit)
        requireSize(event.lastEventId, limits.maximumIdBytes, SseErrorCode.IdLimit)
        metadata(event.eventType)
        metadata(event.lastEventId)
        if (event.eventType.isEmpty()) {
            throw SseException(SseErrorCode.InvalidMetadata, "empty event type cannot roundtrip")
        }
        let retry = match (retryMilliseconds) {
            case Some(value) => min(value, limits.maximumRetryMilliseconds).toString()
            case None => ""
        }
        line(event.eventType.size + 7)
        line(event.lastEventId.size + 4)
        if (retryMilliseconds.isSome()) { line(retry.size + 7) }
        var fields: Int64 = 3 + if (retryMilliseconds.isSome()) { 1 } else { 0 }
        var total = event.eventType.size + event.lastEventId.size + 14 + event.data.size + 7
        if (retryMilliseconds.isSome()) { total += retry.size + 8 }
        var current: Int64 = 6
        for (i in 0..event.data.size) {
            let byte = event.data[i]
            if (byte == 13u8) { throw SseException(SseErrorCode.InvalidMetadata, "data must not contain CR") }
            if (byte == 10u8) { line(current); current = 6; fields++; total += 6 }
            else { current++; line(current) }
        }
        line(current)
        block(total, fields)
        let result = Array<Byte>(total, repeat: 0u8)
        var offset = copyText(result, 0, "event: ")
        offset = copyText(result, offset, event.eventType)
        result[offset] = 10u8; offset++
        offset = copyText(result, offset, "id: ")
        offset = copyText(result, offset, event.lastEventId)
        result[offset] = 10u8; offset++
        if (retryMilliseconds.isSome()) {
            offset = copyText(result, offset, "retry: ")
            offset = copyText(result, offset, retry)
            result[offset] = 10u8; offset++
        }
        offset = copyText(result, offset, "data: ")
        for (i in 0..event.data.size) {
            result[offset] = event.data[i]; offset++
            if (event.data[i] == 10u8) { offset = copyText(result, offset, "data: ") }
        }
        result[offset] = 10u8; result[offset + 1] = 10u8
        result
    }

    /*
     * Encodes LF-separated comment lines followed by a blank line. Comments are
     * keepalives: they never dispatch an event and never move the cursor.
     * @param value Comment text, without CR or NUL.
     * @return Bounded UTF-8 comment bytes.
     */
    /**
     * 按 LF 拆分注释并附加空行；心跳不派发事件也不移动游标。
     *
     * @param value 注释文本，可含 LF，不得含 CR 或 NUL。
     * @return 编码后的独立字节数组。
     * @throws SseException 文本格式不合法或编码超限。
     */
    public func comment(value: String): Array<Byte> {
        requireSize(value, limits.maximumEventBytes, SseErrorCode.EventLimit)
        var fields: Int64 = 1
        var total = value.size + 4
        var current: Int64 = 2
        for (i in 0..value.size) {
            let byte = value[i]
            if (byte == 13u8 || byte == 0u8) {
                throw SseException(SseErrorCode.InvalidMetadata, "comment must not contain CR or NUL")
            }
            if (byte == 10u8) { line(current); current = 2; fields++; total += 2 }
            else { current++; line(current) }
        }
        line(current); block(total, fields)
        let result = Array<Byte>(total, repeat: 0u8)
        var offset = copyText(result, 0, ": ")
        for (i in 0..value.size) {
            result[offset] = value[i]; offset++
            if (value[i] == 10u8) { offset = copyText(result, offset, ": ") }
        }
        result[offset] = 10u8; result[offset + 1] = 10u8
        result
    }

    private func line(bytes: Int64): Unit {
        requireCount(bytes, limits.maximumLineBytes, SseErrorCode.LineLimit)
    }

    private func block(bytes: Int64, fields: Int64): Unit {
        requireCount(bytes, limits.maximumEventBytes, SseErrorCode.EventLimit)
        requireCount(bytes, limits.maximumBytesWithoutEvent, SseErrorCode.NoProgress)
        requireCount(fields, limits.maximumFieldsPerEvent, SseErrorCode.FieldLimit)
    }
}

private func requireCount(value: Int64, maximum: Int64, code: SseErrorCode): Unit {
    if (value > maximum) { throw SseException(code, "SSE encoding exceeds configured bound") }
}

private func requireSize(value: String, maximum: Int64, code: SseErrorCode): Unit {
    requireCount(value.size, maximum, code)
}

private func metadata(value: String): Unit {
    for (i in 0..value.size) {
        if (value[i] == 0u8 || value[i] == 10u8 || value[i] == 13u8) {
            throw SseException(SseErrorCode.InvalidMetadata, "SSE metadata must not contain CR, LF or NUL")
        }
    }
}

private func copyText(destination: Array<Byte>, offset: Int64, value: String): Int64 {
    for (i in 0..value.size) { destination[offset + i] = value[i] }
    offset + value.size
}
