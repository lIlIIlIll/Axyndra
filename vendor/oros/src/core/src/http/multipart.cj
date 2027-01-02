/*
 * bounded multipart/form-data encoding and incremental decoding.
 *
 * Adapted from Wirestack `src/http/multipart.cj` at commit
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; see
 * THIRD_PARTY_NOTICES.md and docs/oros/wirestack-http1.md).
 *
 * Changed for Oros:
 *   - the package is `oros.http`; a part body is the existing
 *     `Http1MessageBody` and a multipart source is any `oros.io` `DirectReader`,
 *     so there is no second body or stream abstraction;
 *   - the streamed encoder is a `DirectReader` over the caller's `IOOptions`,
 *     and the decoder applies the caller's `IOOptions` to every source read
 *     instead of Wirestack's `OperationContext` (the same absolute deadline and
 *     cancellation token, never restarted);
 *   - the source length is supplied by the caller because a decoder reads an
 *     already-open reader, not a body object that owns its length.
 *
 * Unchanged: the boundary/metadata grammar, the incremental encoder size
 * arithmetic, KMP boundary search with a one-byte roll-back window, single
 * active part ownership (reading the next part before the current one ends is
 * `ActivePart`), close-discards-only-this-part, per-part and aggregate byte
 * bounds checked while streaming, and owned-source closing on failure. Nothing
 * here accumulates a part or a whole body.
 */

package oros.http

import oros.bytes.ByteView
import oros.io.{DirectReader, DirectResource, IOOptions}
import oros.time.{Clock, SystemClock}
import std.collection.ArrayList

/**
 * 区分 multipart 编解码的语法、额度、状态和传输失败。
 */
public enum MultipartErrorCode <: Equatable<MultipartErrorCode> {
    /**
     * 边界缺失、重复、为空、超长或含非法字节。
     */
    | InvalidBoundary
    /**
     * 部件名、文件名、类型或字段值非法。
     */
    | InvalidMetadata
    /**
     * 分隔符、行尾或边界终止符格式错误或截断。
     */
    | Malformed
    /**
     * 部件数量超限。
     */
    | PartLimitExceeded
    /**
     * 单个部件的头部字节数或字段数超限。
     */
    | HeaderLimitExceeded
    /**
     * 单个部件的有效载荷超限。
     */
    | PartBytesLimitExceeded
    /**
     * 输入或编码正文总字节数超限。
     */
    | BodyBytesLimitExceeded
    /**
     * 尝试使用已关闭的读取器、解码器或部件流。
     */
    | Closed
    /**
     * 当前部件尚未读完或关闭就请求下一部件。
     */
    | ActivePart
    /**
     * 操作已取消或绝对期限已到。
     */
    | ContextStopped
    /**
     * 底层流失败或报告的读进度无效。
     */
    | StreamFailure

    /**
     * 比较 multipart 错误类别。
     * @param other 另一错误码。
     * @return 两者表示同类失败时为真。
     */
    public operator func ==(other: MultipartErrorCode): Bool {
        match ((this, other)) {
            case (MultipartErrorCode.InvalidBoundary, MultipartErrorCode.InvalidBoundary) |
                (MultipartErrorCode.InvalidMetadata, MultipartErrorCode.InvalidMetadata) |
                (MultipartErrorCode.Malformed, MultipartErrorCode.Malformed) |
                (MultipartErrorCode.PartLimitExceeded, MultipartErrorCode.PartLimitExceeded) |
                (MultipartErrorCode.HeaderLimitExceeded, MultipartErrorCode.HeaderLimitExceeded) |
                (MultipartErrorCode.PartBytesLimitExceeded, MultipartErrorCode.PartBytesLimitExceeded) |
                (MultipartErrorCode.BodyBytesLimitExceeded, MultipartErrorCode.BodyBytesLimitExceeded) |
                (MultipartErrorCode.Closed, MultipartErrorCode.Closed) |
                (MultipartErrorCode.ActivePart, MultipartErrorCode.ActivePart) |
                (MultipartErrorCode.ContextStopped, MultipartErrorCode.ContextStopped) |
                (MultipartErrorCode.StreamFailure, MultipartErrorCode.StreamFailure) => true
            case _ => false
        }
    }

    /**
     * 检查 multipart 错误是否不同。
     * @param other 另一错误码。
     * @return 两者失败类别不同时为真。
     */
    public operator func !=(other: MultipartErrorCode): Bool { !(this == other) }
}

/**
 * 携带稳定错误类别的 multipart 编码或解析异常。
 */
public class MultipartException <: Exception {
    /**
     * 记录本次失败的错误类别。
     * @return 本次失败的错误类别。
     */
    public let code: MultipartErrorCode
    /**
     * 记录保留的底层流异常，无关联异常时为 None。
     * @return 保留的底层流异常，无关联异常时为 None。
     */
    public let cause: ?Exception

    /**
     * 保存 multipart 处理失败的诊断。
     * @param code 失败类别。
     * @param message 具体说明。
     * @param cause 可选的原始异常，默认无。
     */
    public init(code: MultipartErrorCode, message: String, cause!: ?Exception = None<Exception>) {
        super(message)
        this.code = code
        this.cause = cause
    }

    /**
     * 提供异常显示名称。
     * @return multipart 异常类名。
     */
    protected override func getClassName(): String { "MultipartException" }
}

/**
 * 限制增量解析的元数据、有效载荷和读取缓冲区。
 */
public class MultipartLimits {
    /**
     * 记录允许解析的部件总数。
     * @return 允许解析的部件总数。
     */
    public let maximumParts: Int64
    /**
     * 记录单个部件头行及终止符的总字节上限。
     * @return 单个部件头行及终止符的总字节上限。
     */
    public let maximumHeaderBytes: Int64
    /**
     * 记录单个部件的字段条数上限。
     * @return 单个部件的字段条数上限。
     */
    public let maximumHeaderCount: Int64
    /**
     * 记录单个部件的有效载荷字节上限。
     * @return 单个部件的有效载荷字节上限。
     */
    public let maximumPartBytes: Int64
    /**
     * 记录输入总字节上限，含头部和边界。
     * @return 输入总字节上限，含头部和边界。
     */
    public let maximumBodyBytes: Int64
    /**
     * 记录读取输入和丢弃部件时的缓冲区字节数。
     * @return 读取输入和丢弃部件时的缓冲区字节数。
     */
    public let readBufferBytes: Int64

    /**
     * 配置 multipart 输入边界。
     * @param maximumParts 1 至 4096，默认 128。
     * @param maximumHeaderBytes 每部件头部 1 至 1048576 字节，默认 64 KiB。
     * @param maximumHeaderCount 每部件 1 至 1024 条，默认 32。
     * @param maximumPartBytes 非负载荷字节数，默认 64 MiB，不得超过总上限。
     * @param maximumBodyBytes 非负输入字节数，默认 128 MiB。
     * @param readBufferBytes 1 至 1048576 字节，默认 16 KiB。
     * @throws IllegalArgumentException 限额越界或单部件上限大于总上限。
     */
    public init(
        maximumParts!: Int64 = 128,
        maximumHeaderBytes!: Int64 = 64 * 1024,
        maximumHeaderCount!: Int64 = 32,
        maximumPartBytes!: Int64 = 64 * 1024 * 1024,
        maximumBodyBytes!: Int64 = 128 * 1024 * 1024,
        readBufferBytes!: Int64 = 16 * 1024
    ) {
        if (maximumParts <= 0 || maximumParts > 4096 || maximumHeaderBytes <= 0 ||
            maximumHeaderBytes > 1024 * 1024 || maximumHeaderCount <= 0 ||
            maximumHeaderCount > 1024 || maximumPartBytes < 0 || maximumBodyBytes < 0 ||
            maximumPartBytes > maximumBodyBytes || readBufferBytes <= 0 ||
            readBufferBytes > 1024 * 1024) {
            throw IllegalArgumentException("multipart limits are invalid")
        }
        this.maximumParts = maximumParts
        this.maximumHeaderBytes = maximumHeaderBytes
        this.maximumHeaderCount = maximumHeaderCount
        this.maximumPartBytes = maximumPartBytes
        this.maximumBodyBytes = maximumBodyBytes
        this.readBufferBytes = readBufferBytes
    }
}

/**
 * 由一次性或可重放正文支持的待发送表单部件。
 */
public class MultipartPart {
    /**
     * 记录表单字段名，1 至 256 字节可打印 ASCII，排除双引号和反斜杠。
     * @return 表单字段名，1 至 256 字节可打印 ASCII，排除双引号和反斜杠。
     */
    public let name: String
    /**
     * 记录可选文件名，1 至 1024 字节可打印 ASCII，排除双引号和反斜杠。
     * @return 可选文件名，1 至 1024 字节可打印 ASCII，排除双引号和反斜杠。
     */
    public let filename: ?String
    /**
     * 记录部件的 Content-Type，1 至 256 字节可打印 ASCII。
     * @return 部件的 Content-Type，1 至 256 字节可打印 ASCII。
     */
    public let contentType: String
    /**
     * 记录按引用保留的正文，编码到该部件时才打开。
     * @return 按引用保留的正文，编码到该部件时才打开。
     */
    public let body: Http1MessageBody

    /**
     * 校验元数据并引用现有正文。
     * @param name 表单字段名。
     * @param body 一次性或可重放正文。
     * @param filename 可选文件名，默认无。
     * @param contentType 默认 application/octet-stream。
     * @throws MultipartException 元数据不合法。
     */
    public init(name: String, body: Http1MessageBody,
        filename!: ?String = None<String>,
        contentType!: String = "application/octet-stream") {
        validatePartMetadata(name, filename, contentType)
        this.name = name
        this.filename = filename
        this.contentType = contentType
        this.body = body
    }

    /**
     * 复制内存字节构造可重放部件。
     * @param name 表单字段名。
     * @param bytes 待复制的有效载荷，后续修改不影响部件。
     * @param filename 文件名，默认无。
     * @param contentType 默认 application/octet-stream。
     * @throws MultipartException 元数据不合法。
     */
    public init(name: String, bytes: Array<Byte>,
        filename!: ?String = None<String>,
        contentType!: String = "application/octet-stream") {
        validatePartMetadata(name, filename, contentType)
        this.name = name
        this.filename = filename
        this.contentType = contentType
        this.body = Http1MessageBody.snapshot(ByteView(bytes))
    }
}

private func validatePartMetadata(name: String, filename: ?String, contentType: String): Unit {
    validateMultipartMetadata(name, "multipart field name", 256)
    if (let Some(value) <- filename) { validateMultipartMetadata(value, "multipart filename", 1024) }
    validateMultipartContentType(contentType)
}

/**
 * 按加入顺序流式编码有界 multipart/form-data，保留部件的重放约束。
 */
public class MultipartWriter {
    /**
     * 记录写入每个分隔符及 Content-Type 参数的已校验边界。
     * @return 写入每个分隔符及 Content-Type 参数的已校验边界。
     */
    public let boundary: String
    private let maximumParts: Int64
    private let maximumPartBytes: Int64
    private let parts = ArrayList<MultipartPart>()

    /**
     * 创建空编码器。
     * @param boundary 1 至 70 个 ASCII 字节，仅允许字母、数字、单引号、圆括号、加号、下划线、逗号、连字符、点、斜杠、冒号、等号和问号。
     * @param maximumParts 1 至 4096，默认 128。
     * @param maximumPartBytes 单部件净字节上限，默认 64 MiB。
     * @throws MultipartException 边界非法。
     * @throws IllegalArgumentException 部件数上限越界或字节上限为负。
     */
    public init(boundary: String, maximumParts!: Int64 = 128,
        maximumPartBytes!: Int64 = 64 * 1024 * 1024) {
        validateMultipartBoundary(boundary)
        if (maximumParts <= 0 || maximumParts > 4096 || maximumPartBytes < 0) {
            throw IllegalArgumentException("multipart writer limits are invalid")
        }
        this.boundary = boundary
        this.maximumParts = maximumParts
        this.maximumPartBytes = maximumPartBytes
    }

    /**
     * 追加部件但不读正文；未知长度在实际编码时检查。
     * @param part 待追加的表单部件。
     * @return 当前编码器，可继续追加。
     * @throws MultipartException 部件数或已声明的载荷长度超限。
     */
    public func add(part: MultipartPart): MultipartWriter {
        if (parts.size >= maximumParts) {
            throw MultipartException(MultipartErrorCode.PartLimitExceeded,
                "multipart writer part limit exceeded")
        }
        if (let Some(length) <- part.body.length) {
            if (length > maximumPartBytes) {
                throw MultipartException(MultipartErrorCode.PartBytesLimitExceeded,
                    "multipart writer part exceeds configured byte limit")
            }
        }
        parts.add(part)
        this
    }

    /**
     * 固定当前部件顺序，不复制正文。
     * @return 包含现有部件引用的新数组，不受之后追加影响。
     */
    public func snapshot(): Array<MultipartPart> { parts.toArray() }

    /**
     * 构造匹配该编码器的媒体类型。
     * @return 附带带引号边界参数的 multipart/form-data 字段值。
     */
    public func contentType(): String { "multipart/form-data; boundary=\"${boundary}\"" }

    /**
     * 捕获当前部件并按需编码，不物化载荷。已知总长度立即检查，未知长度在读取时检查。
     * @param maximumBytes 含头部和边界的总字节上限，默认 128 MiB。
     * @return 只要一个部件是一次性的，整个正文就只能打开一次。
     * @throws IllegalArgumentException 总字节上限为负。
     * @throws MultipartException 编码长度超过上限或无法表示。
     */
    public func body(maximumBytes!: Int64 = 128 * 1024 * 1024): Http1MessageBody {
        if (maximumBytes < 0) {
            throw IllegalArgumentException("multipart body byte limit cannot be negative")
        }
        let captured = parts.toArray()
        let declared = multipartEncodedLength(captured, boundary, maximumBytes)
        var replayable = true
        for (part in captured) {
            match (part.body.ownership) {
                case HttpBodyOwnership.OneShot => replayable = false
                case HttpBodyOwnership.Replayable => ()
            }
        }
        let factory = { =>
            MultipartEncodingStream(captured, boundary, maximumPartBytes, maximumBytes, declared)
        }
        if (replayable) {
            Http1MessageBody(declared, factory, ownership: HttpBodyOwnership.Replayable)
        } else {
            Http1MessageBody(declared, { => factory() })
        }
    }
}

/**
 * 已解析的当前部件；须读到 EOF 或关闭后才能领取下一项。
 */
public class MultipartReadPart {
    /**
     * 记录从 Content-Disposition 解析出的表单字段名。
     * @return 从 Content-Disposition 解析出的表单字段名。
     */
    public let name: String
    /**
     * 记录从 Content-Disposition 解析出的可选文件名。
     * @return 从 Content-Disposition 解析出的可选文件名。
     */
    public let filename: ?String
    /**
     * 记录部件媒体类型，缺省为 application/octet-stream。
     * @return 部件媒体类型，缺省为 application/octet-stream。
     */
    public let contentType: String
    /**
     * 记录解析出的部件字段，含 Content-Disposition 和可选 Content-Type。
     * @return 解析出的部件字段，含 Content-Disposition 和可选 Content-Type。
     */
    public let headers: HttpHeaders
    /**
     * 记录本部件持有的流式载荷读取端。
     * @return 本部件持有的流式载荷读取端。
     */
    public let body: MultipartPartStream

    init(name: String, filename: ?String, contentType: String,
        headers: HttpHeaders, body: MultipartPartStream) {
        this.name = name
        this.filename = filename
        this.contentType = contentType
        this.headers = headers
        this.body = body
    }

    /**
     * 用领取部件时的预算丢弃未读内容至下一边界并释放部件。
     * @throws MultipartException 排空时停止、格式无效或输入失败。
     */
    public func close(): Unit { body.close() }

    /**
     * 检查部件流是否已显式关闭或失败。
     * @return 关闭或失败时为真，仅到达 EOF 不算关闭。
     */
    public func isClosed(): Bool { body.isClosed() }
}

/**
 * 逐项读取 multipart/form-data，每次只允许一个活动部件。
 */
public class MultipartReader {
    private let decoder: MultipartDecoder

    /**
     * 校验边界后接管已打开的源，在最终边界、解析失败或显式关闭时关闭可终止的源；声明长度超限也会关闭。
     * @param source 输入正文读取端。
     * @param boundary 与消息 Content-Type 一致的边界串。
     * @param declaredLength 已知的输入总字节数，默认未知。
     * @param limits 解析限制，默认 MultipartLimits()。
     * @throws MultipartException 边界不合法或已声明的总长度超限。
     */
    public init(source: DirectReader, boundary: String,
        declaredLength!: ?Int64 = None<Int64>,
        limits!: MultipartLimits = MultipartLimits()) {
        validateMultipartBoundary(boundary)
        decoder = MultipartDecoder(source, declaredLength, boundary, limits)
    }

    /**
     * 从请求的唯一 Content-Type 解析边界并接管请求正文。
     * @param request 已解析的服务端请求。
     * @param limits 解析限制，默认 MultipartLimits()。
     * @return 按请求正文边界读取的解析器。
     * @throws MultipartException 字段或边界无效、声明长度超限。
     */
    public static func fromRequest(request: Http1ServerRequest,
        limits!: MultipartLimits = MultipartLimits()): MultipartReader {
        let boundary = boundaryFromContentType(request.head.headers)
        MultipartReader(request.body, boundary, declaredLength: declaredBodyLength(request.head),
            limits: limits)
    }

    /**
     * 读取下一部件头，不预先读完整载荷。最终边界后排空剩余输入并关闭源。
     * @param options 本次解析和关闭部件时排空使用的选项，默认 IOOptions()。
     * @return 带流式正文的部件；最终边界后为 None。
     * @throws MultipartException 仍有活动部件、已关闭、超限、格式非法、操作停止或输入失败。
     */
    public func next(options!: IOOptions = IOOptions()): ?MultipartReadPart {
        decoder.nextPart(options)
    }

    /**
     * 关闭输入而不排空剩余 multipart 数据。
     */
    public func close(): Unit { decoder.close() }

    /**
     * 查看读取器是否已关闭输入。
     * @return 已关闭或处理完最终边界时为真。
     */
    public func isClosed(): Bool { decoder.isClosed() }
}

private enum MultipartWriteStage {
    | Header
    | Payload
    | Separator
    | Closing
    | Done
}

private class MultipartEncodingStream <: DirectReader {
    private let parts: Array<MultipartPart>
    private let boundary: String
    private let maximumPartBytes: Int64
    private let maximumBytes: Int64
    private let declared: ?Int64
    private let clockValue: Clock
    private var partIndex: Int64 = 0
    private var stage: MultipartWriteStage
    private var segment: Array<Byte>
    private var segmentOffset: Int64 = 0
    private var active: ?DirectReader = None<DirectReader>
    private var activePartBytes: Int64 = 0
    private var emitted: Int64 = 0
    private var closed = false

    init(parts: Array<MultipartPart>, boundary: String, maximumPartBytes: Int64,
        maximumBytes: Int64, declared: ?Int64) {
        this.parts = parts
        this.boundary = boundary
        this.maximumPartBytes = maximumPartBytes
        this.maximumBytes = maximumBytes
        this.declared = declared
        /*
         * No part body is opened to learn a clock: opening is the ownership
         * transfer, so probing it here would spend a one-shot payload.
         */
        this.clockValue = SystemClock()
        if (parts.isEmpty()) {
            stage = MultipartWriteStage.Closing
            segment = multipartClosing(boundary)
        } else {
            stage = MultipartWriteStage.Header
            segment = multipartHeader(boundary, parts[0])
        }
    }

    /* Always the system clock; part bodies are not opened to probe a clock. */
    public prop clock: Clock { get() { clockValue } }

    /* Encoded byte length when every captured part declared a length; otherwise None. */
    prop contentLength: ?Int64 { get() { declared } }

    /*
     * Streams multipart framing and payload bytes into the destination. Returns
     * 0 for an empty destination or at the end of the encoded body.
     */
    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        ensureEncodingOpen()
        if (destination.size == 0) { return 0 }
        var produced: Int64 = 0
        try {
            while (produced < destination.size) {
                if (segmentOffset < segment.size) {
                    let count = min(destination.size - produced, segment.size - segmentOffset)
                    ensureEncodingTotal(count)
                    for (index in 0..count) {
                        destination[produced + index] = segment[segmentOffset + index]
                    }
                    segmentOffset += count
                    produced += count
                    emitted += count
                    if (produced == destination.size) { return produced }
                    continue
                }

                match (stage) {
                    case MultipartWriteStage.Header =>
                        active = Some(parts[partIndex].body.open())
                        activePartBytes = 0
                        stage = MultipartWriteStage.Payload
                    case MultipartWriteStage.Payload =>
                        if (produced > 0) { return produced }
                        let stream = active.getOrThrow({ => MultipartException(
                            MultipartErrorCode.StreamFailure, "multipart part stream is unavailable"
                        ) })
                        let partRemaining = maximumPartBytes - activePartBytes
                        let totalRemaining = maximumBytes - emitted
                        let allowed = min(destination.size, min(partRemaining, totalRemaining))
                        let request = if (allowed < destination.size) { allowed + 1 } else { allowed }
                        if (request <= 0) {
                            let probe = Array<Byte>(1, repeat: 0u8)
                            let count = stream.read(probe, options: options)
                            if (count == 0) {
                                closeOwnedReader(stream)
                                active = None<DirectReader>
                                stage = MultipartWriteStage.Separator
                                segment = "\r\n".toArray()
                                segmentOffset = 0
                                continue
                            }
                            if (partRemaining <= 0) { partEncodingLimit() }
                            bodyEncodingLimit()
                        }
                        let staging = if (request == destination.size) {
                            destination
                        } else {
                            Array<Byte>(request, repeat: 0u8)
                        }
                        let count = stream.read(staging, options: options)
                        if (count < 0 || count > staging.size) {
                            throw MultipartException(MultipartErrorCode.StreamFailure,
                                "multipart part stream returned invalid progress")
                        }
                        if (count == 0) {
                            closeOwnedReader(stream)
                            active = None<DirectReader>
                            stage = MultipartWriteStage.Separator
                            segment = "\r\n".toArray()
                            segmentOffset = 0
                        } else {
                            if (count > partRemaining) { partEncodingLimit() }
                            if (count > totalRemaining) { bodyEncodingLimit() }
                            if (request != destination.size) {
                                for (index in 0..count) { destination[index] = staging[index] }
                            }
                            activePartBytes += count
                            emitted += count
                            return count
                        }
                    case MultipartWriteStage.Separator =>
                        partIndex += 1
                        if (partIndex < parts.size) {
                            stage = MultipartWriteStage.Header
                            segment = multipartHeader(boundary, parts[partIndex])
                        } else {
                            stage = MultipartWriteStage.Closing
                            segment = multipartClosing(boundary)
                        }
                        segmentOffset = 0
                    case MultipartWriteStage.Closing =>
                        stage = MultipartWriteStage.Done
                        segment = Array<Byte>()
                        segmentOffset = 0
                    case MultipartWriteStage.Done => return produced
                }
            }
            produced
        } catch (error: Exception) {
            close()
            throw error
        }
    }

    /* Closes the active part stream, if any, without opening later parts. */
    public func close(): Unit {
        if (!closed) {
            closed = true
            if (let Some(stream) <- active) { closeOwnedReader(stream) }
            active = None<DirectReader>
        }
    }

    /* Reports whether this encoded body stream was closed. */
    public func isClosed(): Bool { closed }

    private func ensureEncodingOpen(): Unit {
        if (closed) {
            throw MultipartException(MultipartErrorCode.Closed, "multipart encoding stream is closed")
        }
    }

    private func ensureEncodingTotal(count: Int64): Unit {
        if (count > maximumBytes - emitted) { bodyEncodingLimit() }
    }

    private func partEncodingLimit(): Nothing {
        throw MultipartException(MultipartErrorCode.PartBytesLimitExceeded,
            "multipart part exceeds configured byte limit while encoding")
    }

    private func bodyEncodingLimit(): Nothing {
        throw MultipartException(MultipartErrorCode.BodyBytesLimitExceeded,
            "multipart body exceeds configured byte limit while encoding")
    }
}

/**
 * 当前部件的有效载荷视图，到达 EOF 或关闭后释放解码器以便继续。
 */
public class MultipartPartStream <: DirectReader {

    private let decoder: MultipartDecoder
    private let generation: Int64
    private var closed = false
    private var finished = false

    internal init(decoder: MultipartDecoder, generation: Int64) {
        this.decoder = decoder
        this.generation = generation
    }

    /**
     * 读取底层 multipart 输入源的时钟。
     * @return 底层 multipart 输入源的时钟。
     */
    public prop clock: Clock { get() { decoder.clock } }

    /* Always None: a decoded part length is not known before its boundary is found. */
    prop contentLength: ?Int64 { get() { None<Int64> } }

    /**
     * 只读取到下一边界之前，不交付分隔符；读取异常后部件流关闭。
     * @param destination 从头填充的目标数组。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @return 交付的有效载荷字节数，空目标或到达部件边界时为零。
     * @throws MultipartException 已关闭、格式无效、超限、输入失败或操作停止。
     */
    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        if (closed) {
            throw MultipartException(MultipartErrorCode.Closed, "multipart part stream is closed")
        }
        if (finished) { return 0 }
        try {
            let count = decoder.readPart(generation, destination, options)
            if (count == 0 && !destination.isEmpty()) { finished = true }
            count
        } catch (error: Exception) {
            closed = true
            throw error
        }
    }

    /**
     * 按领取部件时的选项丢弃未读数据至边界，使读取器可以继续。
     * @throws MultipartException 丢弃过程中停止、超限、格式非法或输入失败。
     */
    public func close(): Unit {
        if (!closed) {
            closed = true
            decoder.discardPart(generation)
        }
    }

    /**
     * 检查流是否显式关闭或读取失败。
     * @return 已关闭或失败时为真，到达边界本身不算关闭。
     */
    public func isClosed(): Bool { closed }
}

class MultipartDecoder {
    private let source: DirectReader
    private let limits: MultipartLimits
    private let firstBoundary: Array<Byte>
    private let delimiter: Array<Byte>
    private let delimiterPrefix: Array<Int64>
    private var pending = ArrayList<Byte>()
    private var pendingOffset: Int64 = 0
    private var sourceBytes: Int64 = 0
    private var sourceEof = false
    private var started = false
    private var finalBoundary = false
    private var activePartOptions: ?IOOptions = None
    private var generation: Int64 = 0
    private var partCount: Int64 = 0
    private var partBytes: Int64 = 0
    private var closed = false

    init(source: DirectReader, declaredLength: ?Int64, boundary: String, limits: MultipartLimits) {
        this.source = source
        this.limits = limits
        firstBoundary = "--${boundary}".toArray()
        delimiter = "\r\n--${boundary}".toArray()
        delimiterPrefix = multipartPrefixTable(delimiter)
        if (let Some(length) <- declaredLength) {
            if (length > limits.maximumBodyBytes) {
                closeOwnedReader(source)
                throw MultipartException(MultipartErrorCode.BodyBytesLimitExceeded,
                    "multipart body declared length exceeds configured limit")
            }
        }
    }

    prop clock: Clock {
        get() { source.clock }
    }

    func nextPart(options: IOOptions): ?MultipartReadPart {
        ensureDecoderOpen()
        checkOptions(options)
        if (activePartOptions.isSome()) {
            throw MultipartException(MultipartErrorCode.ActivePart,
                "current multipart part must reach EOF or be closed before next")
        }
        try {
            if (!started) { readFirstBoundary(options) }
            if (finalBoundary) {
                closeAtEnd(options)
                return None<MultipartReadPart>
            }
            if (partCount >= limits.maximumParts) {
                fail(MultipartErrorCode.PartLimitExceeded,
                    "multipart part count exceeds configured limit")
            }
            let headers = readPartHeaders(options)
            let dispositions = headers.getAll("content-disposition")
            if (dispositions.size != 1) {
                fail(MultipartErrorCode.InvalidMetadata,
                    "multipart part requires exactly one Content-Disposition field")
            }
            let (name, filename) = parseContentDisposition(dispositions[0])
            let contentTypes = headers.getAll("content-type")
            if (contentTypes.size > 1) {
                fail(MultipartErrorCode.InvalidMetadata,
                    "multipart part has duplicate Content-Type fields")
            }
            let contentType = if (contentTypes.isEmpty()) {
                "application/octet-stream"
            } else {
                validateMultipartContentType(contentTypes[0])
                contentTypes[0]
            }
            partCount += 1
            partBytes = 0
            generation += 1
            activePartOptions = Some(options)
            Some(MultipartReadPart(name, filename, contentType, headers,
                MultipartPartStream(this, generation)))
        } catch (error: MultipartException) {
            close()
            throw error
        } catch (error: Exception) {
            fail(MultipartErrorCode.StreamFailure, "multipart source stream failed", cause: Some(error))
        }
    }

    func readPart(expectedGeneration: Int64, destination: Array<Byte>, options: IOOptions): Int64 {
        ensureActive(expectedGeneration)
        if (destination.isEmpty()) { return 0 }
        checkOptions(options)
        try {
            while (true) {
                let candidate = findDelimiter(destination.size)
                if (candidate >= 0) {
                    let required = candidate - pendingOffset + delimiter.size + 2
                    if (available() < required) {
                        if (sourceEof) {
                            fail(MultipartErrorCode.Malformed, "multipart boundary suffix is truncated")
                        }
                        fill(options)
                        continue
                    }
                    let suffix = candidate + delimiter.size
                    let valid = (pending[suffix] == b'-' && pending[suffix + 1] == b'-') ||
                        (pending[suffix] == b'\r' && pending[suffix + 1] == b'\n')
                    if (valid) {
                        let before = candidate - pendingOffset
                        if (before > 0) { return copyPartBytes(destination, before) }
                        consume(delimiter.size)
                        if (pending[pendingOffset] == b'-') {
                            consume(2)
                            validateFinalBoundaryTerminator(options)
                            finalBoundary = true
                        } else {
                            consume(2)
                        }
                        activePartOptions = None
                        partBytes = 0
                        return 0
                    }
                    let throughCandidate = candidate - pendingOffset + 1
                    return copyPartBytes(destination, throughCandidate)
                }

                let safe = available() - (delimiter.size - 1)
                if (safe > 0) { return copyPartBytes(destination, safe) }
                if (sourceEof) {
                    fail(MultipartErrorCode.Malformed, "multipart body ended before a closing boundary")
                }
                fill(options)
            }
            0
        } catch (error: MultipartException) {
            close()
            throw error
        } catch (error: Exception) {
            fail(MultipartErrorCode.StreamFailure, "multipart source stream failed", cause: Some(error))
        }
    }

    func discardPart(expectedGeneration: Int64): Unit {
        if (expectedGeneration == generation && let Some(options) <- activePartOptions) {
            let buffer = Array<Byte>(limits.readBufferBytes, repeat: 0u8)
            while (readPart(expectedGeneration, buffer, options) != 0) {}
        }
    }

    /* Closes the owned source and invalidates any active part stream without draining it. */
    func close(): Unit {
        if (!closed) {
            closed = true
            activePartOptions = None
            closeOwnedReader(source)
            pending = ArrayList<Byte>()
            pendingOffset = 0
        }
    }

    func isClosed(): Bool { closed }

    private func readFirstBoundary(options: IOOptions): Unit {
        ensureAvailable(firstBoundary.size + 2, options)
        for (index in 0..firstBoundary.size) {
            if (pending[pendingOffset + index] != firstBoundary[index]) {
                fail(MultipartErrorCode.Malformed,
                    "multipart body does not begin with the declared boundary")
            }
        }
        consume(firstBoundary.size)
        if (pending[pendingOffset] == b'-' && pending[pendingOffset + 1] == b'-') {
            consume(2)
            validateFinalBoundaryTerminator(options)
            finalBoundary = true
        } else if (pending[pendingOffset] == b'\r' && pending[pendingOffset + 1] == b'\n') {
            consume(2)
        } else {
            fail(MultipartErrorCode.Malformed, "multipart initial boundary suffix is invalid")
        }
        started = true
    }

    private func validateFinalBoundaryTerminator(options: IOOptions): Unit {
        while (available() < 2 && !sourceEof) { fill(options) }
        if (available() == 0 && sourceEof) { return }
        if (available() < 2 || pending[pendingOffset] != b'\r' ||
            pending[pendingOffset + 1] != b'\n') {
            fail(MultipartErrorCode.Malformed,
                "multipart closing boundary must end with CRLF or end of stream")
        }
    }

    private func readPartHeaders(options: IOOptions): HttpHeaders {
        let builder = HttpHeaders.builder(limits: HttpLimits(
            maxHeaderLineBytes: limits.maximumHeaderBytes,
            maxHeaderBytes: limits.maximumHeaderBytes,
            maxHeaderCount: limits.maximumHeaderCount,
            maxBodyBytes: limits.maximumBodyBytes
        ))
        var total: Int64 = 0
        var count: Int64 = 0
        while (true) {
            let line = readHeaderLine(options)
            total = checkedMultipartAdd(total, line.size + 2,
                MultipartErrorCode.HeaderLimitExceeded,
                "multipart part headers exceed configured byte limit")
            if (total > limits.maximumHeaderBytes) {
                fail(MultipartErrorCode.HeaderLimitExceeded,
                    "multipart part headers exceed configured byte limit")
            }
            if (line.isEmpty()) { return builder.build() }
            count += 1
            if (count > limits.maximumHeaderCount) {
                fail(MultipartErrorCode.HeaderLimitExceeded,
                    "multipart part header count exceeds configured limit")
            }
            var colon: Int64 = -1
            for (index in 0..line.size) {
                let value = line[index]
                if (value >= 128u8 || value == 0u8) {
                    fail(MultipartErrorCode.InvalidMetadata,
                        "multipart headers must use unambiguous ASCII metadata")
                }
                if (colon < 0 && value == b':') { colon = index }
            }
            if (colon <= 0) {
                fail(MultipartErrorCode.Malformed, "multipart header line has no field separator")
            }
            var valueStart = colon + 1
            while (valueStart < line.size &&
                (line[valueStart] == b' ' || line[valueStart] == b'\t')) {
                valueStart += 1
            }
            var valueEnd = line.size
            while (valueEnd > valueStart &&
                (line[valueEnd - 1] == b' ' || line[valueEnd - 1] == b'\t')) {
                valueEnd -= 1
            }
            try {
                let _ = builder.add(
                    String.fromUtf8(copyMultipartRange(line, 0, colon)),
                    String.fromUtf8(copyMultipartRange(line, valueStart, valueEnd))
                )
            } catch (_: IllegalArgumentException) {
                fail(MultipartErrorCode.InvalidMetadata, "multipart header metadata is invalid")
            }
        }
        builder.build()
    }

    private func readHeaderLine(options: IOOptions): Array<Byte> {
        var scanned: Int64 = 0
        while (true) {
            var index = pendingOffset + scanned
            while (index < pending.size) {
                if (pending[index] == b'\n') {
                    if (index == pendingOffset || pending[index - 1] != b'\r') {
                        fail(MultipartErrorCode.Malformed, "multipart headers require CRLF line endings")
                    }
                    let length = index - 1 - pendingOffset
                    if (length + 2 > limits.maximumHeaderBytes) {
                        fail(MultipartErrorCode.HeaderLimitExceeded,
                            "multipart header line exceeds configured byte limit")
                    }
                    let result = copyPending(length)
                    consume(length + 2)
                    return result
                }
                index += 1
            }
            scanned = available()
            if (scanned > limits.maximumHeaderBytes) {
                fail(MultipartErrorCode.HeaderLimitExceeded,
                    "multipart header line exceeds configured byte limit")
            }
            if (sourceEof) {
                fail(MultipartErrorCode.Malformed, "multipart headers are truncated")
            }
            fill(options)
        }
        Array<Byte>()
    }

    private func copyPartBytes(destination: Array<Byte>, availablePayload: Int64): Int64 {
        let count = min(destination.size, availablePayload)
        if (count > limits.maximumPartBytes - partBytes) {
            fail(MultipartErrorCode.PartBytesLimitExceeded,
                "multipart part exceeds configured byte limit")
        }
        for (index in 0..count) { destination[index] = pending[pendingOffset + index] }
        consume(count)
        partBytes += count
        count
    }

    private func findDelimiter(maximumStartDistance: Int64): Int64 {
        if (available() < delimiter.size) { return -1 }
        let lastPossible = pending.size - delimiter.size
        let requestedEnd = if (maximumStartDistance > Int64.Max - pendingOffset) {
            Int64.Max
        } else {
            pendingOffset + maximumStartDistance
        }
        let maximumStart = min(lastPossible, requestedEnd)
        let scanEnd = if (maximumStart > pending.size - delimiter.size) {
            pending.size
        } else {
            maximumStart + delimiter.size
        }
        var matched: Int64 = 0
        var index = pendingOffset
        while (index < scanEnd) {
            while (matched > 0 && pending[index] != delimiter[matched]) {
                matched = delimiterPrefix[matched - 1]
            }
            if (pending[index] == delimiter[matched]) { matched += 1 }
            if (matched == delimiter.size) { return index + 1 - delimiter.size }
            index += 1
        }
        -1
    }

    private func ensureAvailable(count: Int64, options: IOOptions): Unit {
        while (available() < count) {
            if (sourceEof) {
                fail(MultipartErrorCode.Malformed, "multipart body is truncated")
            }
            fill(options)
        }
    }

    private func fill(options: IOOptions): Unit {
        checkOptions(options)
        let remaining = limits.maximumBodyBytes - sourceBytes
        let capacity = if (remaining >= limits.readBufferBytes) {
            limits.readBufferBytes
        } else {
            remaining + 1
        }
        if (capacity <= 0) {
            fail(MultipartErrorCode.BodyBytesLimitExceeded,
                "multipart body exceeds configured byte limit")
        }
        let buffer = Array<Byte>(capacity, repeat: 0u8)
        let count = source.read(buffer, options: options)
        if (count < 0 || count > buffer.size) {
            fail(MultipartErrorCode.StreamFailure,
                "multipart source stream returned invalid progress")
        }
        if (count == 0) {
            sourceEof = true
            return
        }
        if (count > limits.maximumBodyBytes - sourceBytes) {
            fail(MultipartErrorCode.BodyBytesLimitExceeded,
                "multipart body exceeds configured byte limit")
        }
        sourceBytes += count
        compactPending()
        for (index in 0..count) { pending.add(buffer[index]) }
        checkOptions(options)
    }

    private func compactPending(): Unit {
        if (pendingOffset == 0) { return }
        if (pendingOffset < limits.readBufferBytes && pendingOffset * 2 < pending.size) { return }
        let compacted = ArrayList<Byte>()
        for (index in pendingOffset..pending.size) { compacted.add(pending[index]) }
        pending = compacted
        pendingOffset = 0
    }

    private func available(): Int64 { pending.size - pendingOffset }

    private func consume(count: Int64): Unit {
        pendingOffset += count
        compactPending()
    }

    private func copyPending(count: Int64): Array<Byte> {
        let result = Array<Byte>(count, repeat: 0u8)
        for (index in 0..count) { result[index] = pending[pendingOffset + index] }
        result
    }

    private func ensureDecoderOpen(): Unit {
        if (closed) {
            throw MultipartException(MultipartErrorCode.Closed, "multipart reader is closed")
        }
    }

    private func ensureActive(expectedGeneration: Int64): Unit {
        ensureDecoderOpen()
        if (activePartOptions.isNone() || generation != expectedGeneration) {
            throw MultipartException(MultipartErrorCode.Closed,
                "multipart part stream is no longer active")
        }
    }

    private func closeAtEnd(options: IOOptions): Unit {
        if (!closed) {
            pending = ArrayList<Byte>()
            pendingOffset = 0
            while (!sourceEof) {
                fill(options)
                pending = ArrayList<Byte>()
                pendingOffset = 0
            }
            closed = true
            closeOwnedReader(source)
        }
    }

    private func checkOptions(options: IOOptions): Unit {
        if (httpStopKind(options, source.clock) != 0) {
            fail(MultipartErrorCode.ContextStopped,
                "multipart operation options are cancelled or expired")
        }
    }

    private func fail(code: MultipartErrorCode, message: String,
        cause!: ?Exception = None<Exception>): Nothing {
        close()
        throw MultipartException(code, message, cause: cause)
    }
}

/* The boundary of a `multipart/form-data` Content-Type field. */
internal func boundaryFromMultipartContentType(value: String): String {
    let bytes = value.toArray()
    var index: Int64 = 0
    index = skipMultipartSpaces(bytes, index)
    let mediaStart = index
    while (index < bytes.size && bytes[index] != b';') { index += 1 }
    let mediaEnd = trimMultipartRight(bytes, mediaStart, index)
    let media = String.fromUtf8(copyMultipartRange(bytes, mediaStart, mediaEnd)).toAsciiLower()
    if (media != "multipart/form-data") {
        throw MultipartException(MultipartErrorCode.InvalidBoundary,
            "Content-Type is not multipart/form-data")
    }
    var boundary: ?String = None<String>
    while (index < bytes.size) {
        if (bytes[index] != b';') {
            throw MultipartException(MultipartErrorCode.InvalidBoundary,
                "multipart Content-Type parameter separator is invalid")
        }
        index += 1
        index = skipMultipartSpaces(bytes, index)
        let nameStart = index
        while (index < bytes.size && isMultipartTokenByte(bytes[index])) { index += 1 }
        let name = String.fromUtf8(copyMultipartRange(bytes, nameStart, index)).toAsciiLower()
        index = skipMultipartSpaces(bytes, index)
        if (name.isEmpty() || index >= bytes.size || bytes[index] != b'=') {
            throw MultipartException(MultipartErrorCode.InvalidBoundary,
                "multipart Content-Type parameter is invalid")
        }
        index += 1
        index = skipMultipartSpaces(bytes, index)
        let (parameter, nextIndex) = readMultipartParameter(bytes, index)
        index = nextIndex
        if (name == "boundary") {
            if (boundary.isSome()) {
                throw MultipartException(MultipartErrorCode.InvalidBoundary,
                    "multipart Content-Type has duplicate boundary parameters")
            }
            boundary = Some(parameter)
        }
        index = skipMultipartSpaces(bytes, index)
    }
    let result = boundary.getOrThrow({ => MultipartException(
        MultipartErrorCode.InvalidBoundary, "multipart Content-Type has no boundary parameter"
    ) })
    validateMultipartBoundary(result)
    result
}

/* The one Content-Type field of a parsed request head, reduced to its boundary. */
private func boundaryFromContentType(headers: HttpHeaders): String {
    let values = headers.getAll("content-type")
    if (values.size != 1) {
        throw MultipartException(MultipartErrorCode.InvalidBoundary,
            "multipart request requires exactly one Content-Type field")
    }
    boundaryFromMultipartContentType(values[0])
}

/* The request's declared body length, when the head carried a usable one. */
private func declaredBodyLength(head: Http1RequestHead): ?Int64 {
    match (head.framing) {
        case Http1BodyFraming.ContentLength(length) => Some(length)
        case _ => None<Int64>
    }
}

private func parseContentDisposition(value: String): (String, ?String) {
    let bytes = value.toArray()
    var index: Int64 = 0
    index = skipMultipartSpaces(bytes, index)
    let kindStart = index
    while (index < bytes.size && bytes[index] != b';') { index += 1 }
    let kindEnd = trimMultipartRight(bytes, kindStart, index)
    if (String.fromUtf8(copyMultipartRange(bytes, kindStart, kindEnd)).toAsciiLower() != "form-data") {
        throw MultipartException(MultipartErrorCode.InvalidMetadata,
            "multipart Content-Disposition must be form-data")
    }
    var fieldName: ?String = None<String>
    var filename: ?String = None<String>
    while (index < bytes.size) {
        if (bytes[index] != b';') {
            throw MultipartException(MultipartErrorCode.InvalidMetadata,
                "multipart Content-Disposition parameter separator is invalid")
        }
        index += 1
        index = skipMultipartSpaces(bytes, index)
        let parameterStart = index
        while (index < bytes.size && isMultipartTokenByte(bytes[index])) { index += 1 }
        let parameterName = String.fromUtf8(
            copyMultipartRange(bytes, parameterStart, index)).toAsciiLower()
        index = skipMultipartSpaces(bytes, index)
        if (parameterName.isEmpty() || index >= bytes.size || bytes[index] != b'=') {
            throw MultipartException(MultipartErrorCode.InvalidMetadata,
                "multipart Content-Disposition parameter is invalid")
        }
        index += 1
        index = skipMultipartSpaces(bytes, index)
        let (parameterValue, nextIndex) = readMultipartParameter(bytes, index)
        index = nextIndex
        if (parameterName == "name") {
            if (fieldName.isSome()) {
                throw MultipartException(MultipartErrorCode.InvalidMetadata,
                    "multipart Content-Disposition has duplicate name parameters")
            }
            fieldName = Some(parameterValue)
        } else if (parameterName == "filename") {
            if (filename.isSome()) {
                throw MultipartException(MultipartErrorCode.InvalidMetadata,
                    "multipart Content-Disposition has duplicate filename parameters")
            }
            filename = Some(parameterValue)
        }
        index = skipMultipartSpaces(bytes, index)
    }
    let name = fieldName.getOrThrow({ => MultipartException(
        MultipartErrorCode.InvalidMetadata,
        "multipart Content-Disposition has no name parameter"
    ) })
    validateMultipartMetadata(name, "multipart field name", 256)
    if (let Some(file) <- filename) {
        validateMultipartMetadata(file, "multipart filename", 1024)
    }
    (name, filename)
}

private func readMultipartParameter(bytes: Array<Byte>, start: Int64): (String, Int64) {
    var index = start
    let output = ArrayList<Byte>()
    if (index < bytes.size && bytes[index] == b'\"') {
        index += 1
        var closed = false
        while (index < bytes.size) {
            let value = bytes[index]
            index += 1
            if (value == b'\"') {
                closed = true
                break
            }
            if (value == b'\\') {
                if (index >= bytes.size) {
                    throw MultipartException(MultipartErrorCode.InvalidMetadata,
                        "multipart quoted parameter escape is truncated")
                }
                output.add(bytes[index])
                index += 1
            } else {
                output.add(value)
            }
        }
        if (!closed) {
            throw MultipartException(MultipartErrorCode.InvalidMetadata,
                "multipart quoted parameter is unterminated")
        }
    } else {
        while (index < bytes.size && bytes[index] != b';' &&
            bytes[index] != b' ' && bytes[index] != b'\t') {
            output.add(bytes[index])
            index += 1
        }
    }
    if (output.isEmpty()) {
        throw MultipartException(MultipartErrorCode.InvalidMetadata,
            "multipart parameter value must not be empty")
    }
    (String.fromUtf8(output.toArray()), index)
}

private func multipartEncodedLength(parts: Array<MultipartPart>, boundary: String,
    maximumBytes: Int64): ?Int64 {
    var total: Int64 = 0
    for (part in parts) {
        total = checkedMultipartAdd(total, multipartHeader(boundary, part).size,
            MultipartErrorCode.BodyBytesLimitExceeded,
            "multipart body framing exceeds configured byte limit")
        if (let Some(length) <- part.body.length) {
            total = checkedMultipartAdd(total, length,
                MultipartErrorCode.BodyBytesLimitExceeded,
                "multipart body exceeds configured byte limit")
        } else {
            return None<Int64>
        }
        total = checkedMultipartAdd(total, 2,
            MultipartErrorCode.BodyBytesLimitExceeded,
            "multipart body framing exceeds configured byte limit")
        if (total > maximumBytes) {
            throw MultipartException(MultipartErrorCode.BodyBytesLimitExceeded,
                "multipart body exceeds configured byte limit")
        }
    }
    total = checkedMultipartAdd(total, multipartClosing(boundary).size,
        MultipartErrorCode.BodyBytesLimitExceeded,
        "multipart closing boundary exceeds configured byte limit")
    if (total > maximumBytes) {
        throw MultipartException(MultipartErrorCode.BodyBytesLimitExceeded,
            "multipart body exceeds configured byte limit")
    }
    Some(total)
}

private func multipartHeader(boundary: String, part: MultipartPart): Array<Byte> {
    var disposition = "Content-Disposition: form-data; name=\"${part.name}\""
    if (let Some(filename) <- part.filename) {
        disposition += "; filename=\"${filename}\""
    }
    ("--${boundary}\r\n${disposition}\r\n" +
        "Content-Type: ${part.contentType}\r\n\r\n").toArray()
}

private func multipartClosing(boundary: String): Array<Byte> {
    "--${boundary}--\r\n".toArray()
}

private func validateMultipartBoundary(value: String): Unit {
    let bytes = value.toArray()
    if (bytes.isEmpty() || bytes.size > 70) {
        throw MultipartException(MultipartErrorCode.InvalidBoundary,
            "multipart boundary length is invalid")
    }
    for (byte in bytes) {
        let valid = (byte >= b'a' && byte <= b'z') || (byte >= b'A' && byte <= b'Z') ||
            (byte >= b'0' && byte <= b'9') || byte == b'\'' || byte == b'(' ||
            byte == b')' || byte == b'+' || byte == b'_' || byte == b',' ||
            byte == b'-' || byte == b'.' || byte == b'/' || byte == b':' ||
            byte == b'=' || byte == b'?'
        if (!valid) {
            throw MultipartException(MultipartErrorCode.InvalidBoundary,
                "multipart boundary contains an unsafe byte")
        }
    }
}

private func validateMultipartMetadata(value: String, kind: String, maximumBytes: Int64): Unit {
    let bytes = value.toArray()
    if (bytes.isEmpty() || bytes.size > maximumBytes) {
        throw MultipartException(MultipartErrorCode.InvalidMetadata, "${kind} length is invalid")
    }
    for (byte in bytes) {
        if (byte < 0x20u8 || byte >= 0x7Fu8 || byte == b'\"' || byte == b'\\') {
            throw MultipartException(MultipartErrorCode.InvalidMetadata,
                "${kind} contains an unsafe byte")
        }
    }
}

private func validateMultipartContentType(value: String): Unit {
    let bytes = value.toArray()
    if (bytes.isEmpty() || bytes.size > 256) {
        throw MultipartException(MultipartErrorCode.InvalidMetadata,
            "multipart content type length is invalid")
    }
    for (byte in bytes) {
        if (byte < 0x20u8 || byte >= 0x7Fu8 || byte == b'\r' || byte == b'\n') {
            throw MultipartException(MultipartErrorCode.InvalidMetadata,
                "multipart content type contains an unsafe byte")
        }
    }
}

private func checkedMultipartAdd(left: Int64, right: Int64,
    code: MultipartErrorCode, message: String): Int64 {
    if (right < 0 || left > Int64.Max - right) {
        throw MultipartException(code, message)
    }
    left + right
}

private func copyMultipartRange(bytes: Array<Byte>, start: Int64, end: Int64): Array<Byte> {
    let result = Array<Byte>(end - start, repeat: 0u8)
    for (index in start..end) { result[index - start] = bytes[index] }
    result
}

private func multipartPrefixTable(value: Array<Byte>): Array<Int64> {
    let result = Array<Int64>(value.size, repeat: 0)
    var matched: Int64 = 0
    var index: Int64 = 1
    while (index < value.size) {
        while (matched > 0 && value[index] != value[matched]) {
            matched = result[matched - 1]
        }
        if (value[index] == value[matched]) { matched += 1 }
        result[index] = matched
        index += 1
    }
    result
}

private func skipMultipartSpaces(bytes: Array<Byte>, start: Int64): Int64 {
    var index = start
    while (index < bytes.size && (bytes[index] == b' ' || bytes[index] == b'\t')) { index += 1 }
    index
}

private func trimMultipartRight(bytes: Array<Byte>, start: Int64, end: Int64): Int64 {
    var result = end
    while (result > start && (bytes[result - 1] == b' ' || bytes[result - 1] == b'\t')) { result -= 1 }
    result
}

/*
 * Ends an owned stream when it exposes the terminal capability. A bare
 * `DirectReader` has no close, so this reports whether it was closed rather
 * than pretending a bare reader can be terminated.
 */
private func closeOwnedReader(reader: DirectReader): Bool {
    match (reader as DirectResource) {
        case Some(resource) =>
            try {
                resource.close(options: IOOptions())
            } catch (_: Exception) {
                ()
            }
            true
        case None => false
    }
}

private func isMultipartTokenByte(value: Byte): Bool {
    (value >= b'a' && value <= b'z') || (value >= b'A' && value <= b'Z') ||
        (value >= b'0' && value <= b'9') || value == b'!' || value == b'#' ||
        value == b'$' || value == b'%' || value == b'&' || value == b'\'' ||
        value == b'*' || value == b'+' || value == b'-' || value == b'.' ||
        value == b'^' || value == b'_' || value == b'`' || value == b'|' || value == b'~'
}
