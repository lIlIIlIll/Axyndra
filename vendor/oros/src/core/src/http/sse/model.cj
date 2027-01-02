/*
 * Server-Sent Events (WHATWG) codec model.
 * Axyndra: permit single-line MCP payloads up to the existing block ceiling.
 *
 * Adapted from Wirestack `src/sse/model.cj` at commit
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; see
 * THIRD_PARTY_NOTICES.md and docs/oros/wirestack-content.md).
 *
 * Changed for Oros: the package is `oros.http.sse`; values and codec limits
 * are independent of HTTP transport or session ownership.
 *
 * The three byte budgets are deliberately not interchangeable:
 *   - `maximumLineBytes` counts one line's raw bytes, excluding its terminator
 *     and excluding an initial byte-order mark;
 *   - `maximumEventBytes` counts one blank-line-delimited block, including its
 *     terminators, with CRLF counted as one terminator;
 *   - `maximumBytesWithoutEvent` counts every accepted wire byte since the
 *     last dispatched event, including BOM bytes, terminators, comment lines
 *     and cursor-only blocks.
 */

package oros.http.sse

/* Stable SSE codec failure categories. */
/**
 * 区分事件流编解码、生命周期和 HTTP 会话错误。
 */
public enum SseErrorCode <: Equatable<SseErrorCode> {
    /* A raw input or encoded line exceeds its configured bound. */
    /**
     * 单行超过字节上限。
     */
    | LineLimit
    /* A blank-delimited block exceeds its configured byte bound. */
    /**
     * 事件块或解码内容超出上限。
     */
    | EventLimit
    /* A block contains too many nonempty fields, including comments. */
    /**
     * 单个事件的字段过多。
     */
    | FieldLimit
    /* Too many wire bytes arrived without a dispatched data event. */
    /**
     * 连续消耗输入却没有派发事件，已达限额。
     */
    | NoProgress
    /* A decoded or encoded cursor exceeds its UTF-8 byte bound. */
    /**
     * 事件标识超出字节上限。
     */
    | IdLimit
    /* A value cannot be represented safely by the encoder. */
    /**
     * 字段包含禁用字符或不能表示为合法元数据。
     */
    | InvalidMetadata
    /* The decoder is closed or finished. */
    /**
     * 操作目标已关闭或结束。
     */
    | Closed
    /* A single-owner call overlaps another call. */
    /**
     * 发生冲突的并发或重入操作。
     */
    | ConcurrentOperation
    /* A response has no usable SSE representation. */
    /**
     * 响应状态或媒体类型不符合事件流要求。
     */
    | InvalidResponse
    /* A retryable end could not be followed by another GET within policy. */
    /**
     * 已用尽允许的重新连接次数。
     */
    | ReconnectLimit

    /* Compares stable failure categories. */
    /**
     * 比较两项是否相等。
     *
     * @param other 参与比较的另一项。
     * @return 两项相等时为 true。
     */
    public operator func ==(other: SseErrorCode): Bool {
        match ((this, other)) {
            case (SseErrorCode.LineLimit, SseErrorCode.LineLimit) => true
            case (SseErrorCode.EventLimit, SseErrorCode.EventLimit) => true
            case (SseErrorCode.FieldLimit, SseErrorCode.FieldLimit) => true
            case (SseErrorCode.NoProgress, SseErrorCode.NoProgress) => true
            case (SseErrorCode.IdLimit, SseErrorCode.IdLimit) => true
            case (SseErrorCode.InvalidMetadata, SseErrorCode.InvalidMetadata) => true
            case (SseErrorCode.Closed, SseErrorCode.Closed) => true
            case (SseErrorCode.ConcurrentOperation, SseErrorCode.ConcurrentOperation) => true
            case (SseErrorCode.InvalidResponse, SseErrorCode.InvalidResponse) => true
            case (SseErrorCode.ReconnectLimit, SseErrorCode.ReconnectLimit) => true
            case _ => false
        }
    }

    /* Compares whether stable failure categories differ. */
    /**
     * 比较两项是否有别。
     *
     * @param other 参与比较的另一项。
     * @return 两项不等时为 true。
     */
    public operator func !=(other: SseErrorCode): Bool { !(this == other) }
}

/* A codec failure with a stable code and an optional original cause. */
/**
 * 携带稳定错误码和可选原始异常的事件流异常。
 */
public class SseException <: Exception {
    /* Stable machine-readable category. */
    /**
     * 分类事件流失败。
     *
     * @return 适合程序判断的错误类别。
     */
    public let code: SseErrorCode
    /* Original failure, when present. */
    /**
     * 保留底层失败。
     *
     * @return 原始异常，未提供时为 None。
     */
    public let cause: ?Exception

    /**
     * 按错误类别构造事件流异常。
     *
     * @param code 事件流失败类别。
     * @param message 供诊断使用的错误说明。
     * @param cause 原始异常，默认无。
     */
    public init(code: SseErrorCode, message: String, cause!: ?Exception = None<Exception>) {
        super(message)
        this.code = code
        this.cause = cause
    }

    /**
     * 标识异常的诊断类型。
     *
     * @return 类名 SseException。
     */
    protected override func getClassName(): String { "SseException" }
}

/*
 * One immutable decoded event. Decoding never interprets the application
 * payload; it only removes SSE framing and replaces malformed UTF-8.
 */
/**
 * 不可变的事件记录；应用自行解释数据内容，游标不代表处理确认。
 */
public class SseEvent {
    /* Payload: data lines joined by LF. An empty payload is still a dispatch. */
    /**
     * 保留事件数据。
     *
     * @return 用 LF 连接的 data 各行，允许为空。
     */
    public let data: String
    /* Event name; the decoder substitutes `message` for an empty wire value. */
    /**
     * 区分应用事件类型。
     *
     * @return 事件名，解码时空名替换为 message。
     */
    public let eventType: String
    /* Parsed cursor, not an application processing acknowledgement. */
    /**
     * 标识事件对应的解析位置。
     *
     * @return 提交的游标，空串表示不携带续传位置。
     */
    public let lastEventId: String

    /**
     * 保存事件内容、名称及游标，编码时再检查格式。
     *
     * @param data 事件数据，可为空。
     * @param eventType 事件名，默认 message。
     * @param lastEventId 事件游标，默认空串。
     */
    public init(data: String, eventType!: String = "message", lastEventId!: String = "") {
        this.data = data
        this.eventType = eventType
        this.lastEventId = lastEventId
    }
}

/* Immutable codec bounds. Byte limits are UTF-8 bytes, never character counts. */
/**
 * 以 UTF-8 字节而非字符数约束编解码器。
 */
public class SseLimits {
    /* Maximum raw line bytes, excluding the terminator and an initial BOM. */
    /**
     * 限定原始行长度。
     *
     * @return 不含行尾和初始 BOM 的最大字节数。
     */
    public let maximumLineBytes: Int64
    /* Maximum raw block bytes, including terminators; CRLF counts as one. */
    /**
     * 限定单个事件块的长度。
     *
     * @return 每块最大字节数。
     */
    public let maximumEventBytes: Int64
    /* Maximum nonempty lines per block, including comments and unknown fields. */
    /**
     * 限定事件块字段数量。
     *
     * @return 每块允许的最大字段数。
     */
    public let maximumFieldsPerEvent: Int64
    /* Maximum wire bytes since the last dispatched event, BOM and CRLF included. */
    /**
     * 限定无事件进展时的输入量。
     *
     * @return 连续未派发事件时允许的最大字节数。
     */
    public let maximumBytesWithoutEvent: Int64
    /* Maximum decoded or encoded cursor UTF-8 bytes. */
    /**
     * 限定事件游标大小。
     *
     * @return 标识的最大 UTF-8 字节数。
     */
    public let maximumIdBytes: Int64
    /* Maximum accepted retry value; longer digit-only values are clamped. */
    /**
     * 限定重试提示。
     *
     * @return 最大毫秒数，零表示解码时忽略提示。
     */
    public let maximumRetryMilliseconds: UInt64

    /*
     * Conservative peak codec-owned byte-array and string storage reservation,
     * covering replacement expansion, temporary string conversion and pending
     * metadata. Caller input chunks and returned events are excluded; the
     * decoder keeps no event queue.
     */
    /**
     * 估算替换扩展、临时转换和元数据所需的峰值存储。
     *
     * @return 保守字节上限，不含调用方输入与返回事件。
     */
    public prop maximumRetainedBytes: UInt64 {
        get() { UInt64(12 * maximumEventBytes + 18 * maximumLineBytes + 6 * maximumIdBytes + 256) }
    }

    /*
     * Validates positive limits against fixed hard ceilings.
     * @param maximumLineBytes Raw line bound, at most 16 MiB.
     * @param maximumEventBytes Raw block bound, at most 16 MiB.
     * @param maximumFieldsPerEvent Field count bound, at most 65536.
     * @param maximumBytesWithoutEvent No-progress wire bound, at most 64 MiB.
     * @param maximumIdBytes Cursor bound, at most 64 KiB.
     * @param maximumRetryMilliseconds Retry cap, at most one day; zero ignores hints.
     */
    /**
     * 创建事件编解码的资源限制；除重试上限外均须为正。
     *
     * @param maximumLineBytes 单行字节上限，默认 16 KiB，最大 16 MiB。
     * @param maximumEventBytes 事件块字节上限，默认 256 KiB，最大 16 MiB。
     * @param maximumFieldsPerEvent 字段数上限，默认 1024，最大 65536。
     * @param maximumBytesWithoutEvent 无事件输入字节上限，默认 1 MiB，最大 64 MiB。
     * @param maximumIdBytes 游标字节上限，默认 4096，最大 64 KiB。
     * @param maximumRetryMilliseconds 重试提示上限，默认 60000 毫秒，最多一天，零忽略提示。
     * @throws IllegalArgumentException 限额或时长不满足上述约束。
     */
    public init(maximumLineBytes!: Int64 = 16 * 1024,
        maximumEventBytes!: Int64 = 256 * 1024,
        maximumFieldsPerEvent!: Int64 = 1024,
        maximumBytesWithoutEvent!: Int64 = 1024 * 1024,
        maximumIdBytes!: Int64 = 4096,
        maximumRetryMilliseconds!: UInt64 = 60000u64) {
        checkSseLimit(maximumLineBytes, 16 * 1024 * 1024)
        checkSseLimit(maximumEventBytes, 16 * 1024 * 1024)
        checkSseLimit(maximumFieldsPerEvent, 65536)
        checkSseLimit(maximumBytesWithoutEvent, 64 * 1024 * 1024)
        checkSseLimit(maximumIdBytes, 64 * 1024)
        if (maximumRetryMilliseconds > 86400000u64) {
            throw IllegalArgumentException("SSE retry cap exceeds one day")
        }
        this.maximumLineBytes = maximumLineBytes
        this.maximumEventBytes = maximumEventBytes
        this.maximumFieldsPerEvent = maximumFieldsPerEvent
        this.maximumBytesWithoutEvent = maximumBytesWithoutEvent
        this.maximumIdBytes = maximumIdBytes
        this.maximumRetryMilliseconds = maximumRetryMilliseconds
    }
}

private func checkSseLimit(value: Int64, ceiling: Int64): Unit {
    if (value <= 0 || value > ceiling) { throw IllegalArgumentException("invalid SSE resource limit") }
}

/*
 * One incremental decode step. `consumed` is relative to the supplied window,
 * not an absolute stream offset, and the decoder retains no event queue: the
 * caller keeps every unconsumed byte.
 */
/**
 * 一次增量解码结果；未消费的后缀仍归调用方。
 */
public class SseDecodeResult {
    /* Bytes consumed from the supplied window. */
    /**
     * 标明下次输入的起点增量。
     *
     * @return 相对本次窗口的已消费字节数。
     */
    public let consumed: Int64
    /* First complete event in this window, if any. */
    /**
     * 保留本步首个完整事件。
     *
     * @return 可交付事件，尚未形成时为 None。
     */
    public let event: ?SseEvent

    /**
     * 记录窗口内消耗和可选事件。
     *
     * @param consumed 窗口中已解析的字节数。
     * @param event 本步派发的事件，无则为 None。
     */
    public init(consumed: Int64, event: ?SseEvent) {
        this.consumed = consumed
        this.event = event
    }
}
