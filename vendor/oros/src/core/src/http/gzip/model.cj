/*
 * Optional gzip (RFC 1952) response-content decoding contract.
 *
 * Adapted from Wirestack `src/gzip/model.cj` at commit
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; see
 * THIRD_PARTY_NOTICES.md and docs/oros/wirestack-content.md).
 *
 * Changed for Oros: the package is `oros.http.gzip`; Wirestack's
 * `NetworkPhase`/`Retryability` annotations are gone because this slice has no
 * network error taxonomy. The decoder is a bounded pure-format core plus a
 * `DirectReader` adapter over `oros.io`, never an HTTP body stream. No zlib and
 * no native provider is linked: the DEFLATE tables and the bit reader are the
 * upstream Apache-2.0 implementation.
 *
 * The counting contract, fixed here before the adapter exists, keeps three
 * quantities apart on purpose:
 *   - `encodedBytesRead` — compressed bytes the reader actually pulled from the
 *     source, including bounded read-ahead that no DEFLATE symbol consumed yet;
 *   - `decodedBytes` — cumulative plaintext the codec produced, including bytes
 *     a later integrity failure invalidates as a statement about the message;
 *   - `deliveredBytes` — plaintext accepted into the caller's destination
 *     buffers. Only this number describes a caller-visible prefix, and it is
 *     what a failed `read` reports as `IOException.transferred`.
 * A failure never reports the source's compressed `transferred` as the outer
 * count; the underlying `IOException` is kept as a cause with `nativeStatus`.
 *
 * Ratio policy: absolute input/output limits always apply and a ratio never
 * replaces them. When `maximumExpansionRatio` is set, it is checked once per
 * member at that member's DEFLATE end using the member's own consumed
 * compressed bytes and produced plaintext — never the read-ahead that already
 * holds the next member or trailing garbage. The comparison multiplies
 * bounded values: `decoded <= 1 GiB` and `denominator <= 1_000_000` give a
 * product below 2^50, and `encoded <= 1 GiB` with `numerator <= 1_000_000`
 * below 2^50, so no checked multiplication can overflow.
 */

package oros.http.gzip

import oros.io.{IOErrorKind, IOException}

/* Stable gzip decoding failure categories. */
/**
 * 区分 gzip 格式、限额、完整性与生命周期失败。
 */
public enum GzipErrorCode <: Equatable<GzipErrorCode> {
    /* Compressed bytes exceed the absolute input bound. */
    /**
     * 压缩输入越过绝对字节上限。
     */
    | InputLimit
    /* Decoded bytes exceed the absolute output bound. */
    /**
     * 解码输出越过绝对字节上限。
     */
    | OutputLimit
    /* A gzip header exceeds its scan bound. */
    /**
     * 单个成员头部扫描超限。
     */
    | HeaderLimit
    /* Concatenated members exceed the configured count. */
    /**
     * 串联成员数量超限。
     */
    | MemberLimit
    /* DEFLATE blocks exceed the configured count. */
    /**
     * 累计 DEFLATE 块数超限。
     */
    | BlockLimit
    /* Per-member expansion exceeds the configured ratio. */
    /**
     * 成员在 DEFLATE 结束时的膨胀比超限。
     */
    | RatioLimit
    /* The gzip identifier, method or reserved flags are invalid. */
    /**
     * 魔数、压缩方法或保留标志无效。
     */
    | InvalidHeader
    /* An invalid block, Huffman table or history reference was found. */
    /**
     * 块结构、哈夫曼表或历史引用无效。
     */
    | InvalidDeflate
    /* Header or payload CRC does not match. */
    /**
     * 头部或正文的 CRC 校验不符。
     */
    | ChecksumMismatch
    /* Member ISIZE does not match decoded bytes. */
    /**
     * 成员尾部 ISIZE 与明文长度不符。
     */
    | SizeMismatch
    /* Gzip framing or DEFLATE ends prematurely. */
    /**
     * 尚未读完整个成员就遇到 EOF。
     */
    | UnexpectedEof
    /* Non-member bytes follow a completed gzip member. */
    /**
     * 完整成员之后出现非成员字节。
     */
    | TrailingData
    /* The response coding is unknown or layered. */
    /**
     * 无法处理未知或多层的内容编码。
     */
    | UnsupportedCoding
    /* The decoded body was closed locally. */
    /**
     * 本地关闭已中断解码。
     */
    | Closed
    /* A single-owner read or close overlapped another call. */
    /**
     * 发生重叠的独占操作。
     */
    | ConcurrentOperation

    /**
     * 比较两项是否相等。
     *
     * @param other 参与比较的另一项。
     * @return 两项相等时为 true。
     */
    public operator func ==(other: GzipErrorCode): Bool {
        match ((this, other)) {
            case (GzipErrorCode.InputLimit, GzipErrorCode.InputLimit) => true
            case (GzipErrorCode.OutputLimit, GzipErrorCode.OutputLimit) => true
            case (GzipErrorCode.HeaderLimit, GzipErrorCode.HeaderLimit) => true
            case (GzipErrorCode.MemberLimit, GzipErrorCode.MemberLimit) => true
            case (GzipErrorCode.BlockLimit, GzipErrorCode.BlockLimit) => true
            case (GzipErrorCode.RatioLimit, GzipErrorCode.RatioLimit) => true
            case (GzipErrorCode.InvalidHeader, GzipErrorCode.InvalidHeader) => true
            case (GzipErrorCode.InvalidDeflate, GzipErrorCode.InvalidDeflate) => true
            case (GzipErrorCode.ChecksumMismatch, GzipErrorCode.ChecksumMismatch) => true
            case (GzipErrorCode.SizeMismatch, GzipErrorCode.SizeMismatch) => true
            case (GzipErrorCode.UnexpectedEof, GzipErrorCode.UnexpectedEof) => true
            case (GzipErrorCode.TrailingData, GzipErrorCode.TrailingData) => true
            case (GzipErrorCode.UnsupportedCoding, GzipErrorCode.UnsupportedCoding) => true
            case (GzipErrorCode.Closed, GzipErrorCode.Closed) => true
            case (GzipErrorCode.ConcurrentOperation, GzipErrorCode.ConcurrentOperation) => true
            case _ => false
        }
    }

    /**
     * 比较两项是否有别。
     *
     * @param other 参与比较的另一项。
     * @return 两项不等时为 true。
     */
    public operator func !=(other: GzipErrorCode): Bool { !(this == other) }
}

/*
 * A format, integrity or configured-limit failure.
 *
 * It is an `oros.io.IOException` so a `DirectReader` caller sees the same
 * progress contract as every other Oros reader: `transferred` is the plaintext
 * this failing call wrote into the caller's buffer, never the compressed
 * `transferred` of an inner source read. That inner failure, when there is one,
 * is retained verbatim in `causes`, which keeps its own `nativeStatus` and
 * progress. Message text is diagnostic and never a control-flow contract.
 */
/**
 * 描述 gzip 解码失败。继承的 transferred 统计本次交付的明文字节，不是底层压缩进度。
 */
public class GzipException <: IOException {
    /**
     * 区分可供程序判断的失败类别。
     *
     * @return 具体 gzip 错误码。
     */
    public let code: GzipErrorCode

    /**
     * 记录失败类别、原始异常和本次交付进度。
     *
     * @param code gzip 失败类别。
     * @param message 供诊断使用的错误说明。
     * @param cause 原始异常，默认无。
     * @param delivered 本次写入目标的明文字节数，默认零。
     */
    public init(code: GzipErrorCode, message: String, cause!: ?Exception = None<Exception>,
        delivered!: Int64 = 0) {
        super(gzipErrorKind(code), message, transferred: delivered, causes: gzipCauses(cause))
        this.code = code
    }

    /* The first retained inner failure, if any. */
    /**
     * 保留原始异常及其自身的进度与原生状态。
     *
     * @return 首个内层异常，无则为 None。
     */
    public prop cause: ?Exception {
        get() {
            let retained = causes
            if (retained.isEmpty()) { None<Exception> } else { Some(retained[0]) }
        }
    }

    /**
     * 标识异常的诊断类型。
     *
     * @return 类名 GzipException。
     */
    protected override func getClassName(): String { "GzipException" }
}

/* The retained inner failure list for one decode verdict. */
func gzipCauses(cause: ?Exception): Array<Exception> {
    match (cause) {
        case Some(error) => [error]
        case None => []
    }
}

/* Maps a format category onto the shared I/O kind; the code stays authoritative. */
func gzipErrorKind(code: GzipErrorCode): IOErrorKind {
    match (code) {
        case GzipErrorCode.InputLimit | GzipErrorCode.OutputLimit | GzipErrorCode.HeaderLimit |
            GzipErrorCode.MemberLimit | GzipErrorCode.BlockLimit | GzipErrorCode.RatioLimit =>
            IOErrorKind.LimitExceeded
        case GzipErrorCode.InvalidHeader | GzipErrorCode.InvalidDeflate |
            GzipErrorCode.ChecksumMismatch | GzipErrorCode.SizeMismatch |
            GzipErrorCode.TrailingData | GzipErrorCode.UnsupportedCoding =>
            IOErrorKind.InvalidData
        case GzipErrorCode.UnexpectedEof => IOErrorKind.UnexpectedEof
        case GzipErrorCode.Closed | GzipErrorCode.ConcurrentOperation => IOErrorKind.Closed
    }
}

/*
 * Per-member expansion policy. A compressed member may expand by at most
 * `numerator / denominator` times; both are plain bounds, not measurements.
 * The check point is the member's DEFLATE end, before its trailer is read.
 */
/**
 * 每个成员在 DEFLATE 结束、读取尾部之前单独检查明文与已消耗压缩字节的比例，排除未消费预读。
 */
public class GzipRatioPolicy <: Equatable<GzipRatioPolicy> & ToString {
    /**
     * 定义允许膨胀倍数的分子。
     *
     * @return 比例中的明文份数。
     */
    public let numerator: UInt64
    /**
     * 定义允许膨胀倍数的分母。
     *
     * @return 比例中的压缩数据份数。
     */
    public let denominator: UInt64

    /**
     * 以分子除以分母设置上限。比较策略是否相等时逐项比较，不作约分。
     *
     * @param numerator 分子，默认 200。
     * @param denominator 分母，默认 1。
     * @throws IllegalArgumentException 分子或分母不在 1 至 1000000 之间。
     */
    public init(numerator!: UInt64 = 200u64, denominator!: UInt64 = 1u64) {
        if (numerator < 1u64 || numerator > 1000000u64) {
            throw IllegalArgumentException("gzip ratio numerator must be from 1 through 1000000")
        }
        if (denominator < 1u64 || denominator > 1000000u64) {
            throw IllegalArgumentException("gzip ratio denominator must be from 1 through 1000000")
        }
        this.numerator = numerator
        this.denominator = denominator
    }

    /* Value equality for configuration comparisons. */
    /**
     * 比较两项是否相等。
     *
     * @param other 参与比较的另一项。
     * @return 两项相等时为 true。
     */
    public operator func ==(other: GzipRatioPolicy): Bool {
        numerator == other.numerator && denominator == other.denominator
    }

    /**
     * 比较两项是否有别。
     *
     * @param other 参与比较的另一项。
     * @return 两项不等时为 true。
     */
    public operator func !=(other: GzipRatioPolicy): Bool { !(this == other) }

    /**
     * 按原分子和分母表示策略。
     *
     * @return 以斜线分隔的比例文本。
     */
    public func toString(): String { "${numerator}/${denominator}" }

    /*
     * Overflow-safe membership test under the fixed ceilings documented above.
     * `decoded * denominator <= encoded * numerator`.
     */
    func allows(encoded: Int64, decoded: Int64): Bool {
        if (encoded <= 0) { return decoded == 0 }
        UInt64(decoded) * denominator <= UInt64(encoded) * numerator
    }
}

/* Absolute per-body bounds; a compression ratio never replaces these limits. */
/**
 * 单个 gzip 正文的绝对资源限制。膨胀比检查不能取代这些限制。
 */
public class GzipLimits {
    /* Compressed bytes actually read, including header, trailer and read-ahead. */
    /**
     * 限定压缩输入。
     *
     * @return 含头尾和预读的最大字节数。
     */
    public let maximumEncodedBytes: Int64
    /* Cumulative decoded bytes across all accepted members. */
    /**
     * 限定累计明文输出。
     *
     * @return 所有成员合计的最大字节数。
     */
    public let maximumDecodedBytes: Int64
    /* Bytes scanned per gzip header, including optional fields. */
    /**
     * 限定每个成员头部的扫描量。
     *
     * @return 含可选字段的最大字节数。
     */
    public let maximumHeaderBytes: Int64
    /* Accepted gzip members; the default rejects concatenation. */
    /**
     * 限定串联成员数量。
     *
     * @return 允许的最大成员数，默认仅一个。
     */
    public let maximumMembers: Int64
    /* Cumulative DEFLATE blocks, including empty blocks. */
    /**
     * 限定所有成员的 DEFLATE 块数。
     *
     * @return 包含空块的最大累计数量。
     */
    public let maximumBlocks: Int64
    /* Maximum retained unread compressed input. */
    /**
     * 限定未消费的输入缓冲。
     *
     * @return 压缩缓冲区字节上限。
     */
    public let inputBufferBytes: Int64
    /* Maximum decoded bytes one `read` call may produce. */
    /**
     * 限定单次读取的明文量。
     *
     * @return 一次调用最多输出的字节数。
     */
    public let maximumReadBytes: Int64
    /* Optional per-member expansion policy checked at DEFLATE end. */
    /**
     * 选择逐成员膨胀比检查。
     *
     * @return 比例策略，None 表示不检查比例。
     */
    public let ratio: ?GzipRatioPolicy

    /*
     * Conservative codec storage: the fixed 32 KiB history window, bounded
     * canonical tables and the retained compressed input buffer. Caller
     * destinations and returned ByteViews are excluded.
     */
    /**
     * 为历史窗口、码表和输入缓冲估算保守占用，不含调用方目标。
     *
     * @return 128 KiB 加输入缓冲上限的字节数。
     */
    public prop maximumRetainedBytes: UInt64 { get() { UInt64(128 * 1024 + inputBufferBytes) } }

    /*
     * Checks positive policy values against fixed hard ceilings.
     * @param maximumEncodedBytes Input cap, at most 1 GiB.
     * @param maximumDecodedBytes Output cap, at most 1 GiB.
     * @param maximumHeaderBytes Header scan cap, at most 64 KiB.
     * @param maximumMembers Member count, at most 128.
     * @param maximumBlocks Block count, at most 65536.
     * @param inputBufferBytes Input buffer, at most 64 KiB.
     * @param maximumReadBytes Per-read output, at most 64 KiB.
     * @param ratio Optional expansion policy; absolute limits still apply.
     */
    /**
     * 按正文设置正数限额，默认不允许串联成员。
     *
     * @param maximumEncodedBytes 压缩输入字节上限，默认 64 MiB，最大 1 GiB。
     * @param maximumDecodedBytes 明文字节上限，默认 64 MiB，最大 1 GiB。
     * @param maximumHeaderBytes 单个头部字节上限，默认 4096，最大 64 KiB。
     * @param maximumMembers 成员数上限，默认 1，最大 128。
     * @param maximumBlocks 累计块数上限，默认 4096，最大 65536。
     * @param inputBufferBytes 输入缓冲字节数，默认 4096，最大 64 KiB。
     * @param maximumReadBytes 单次输出字节上限，默认 16 KiB，最大 64 KiB。
     * @param ratio 逐成员膨胀比策略，默认 None。
     * @throws IllegalArgumentException 任一数值限额非正或超过对应硬上限。
     */
    public init(maximumEncodedBytes!: Int64 = 64 * 1024 * 1024,
        maximumDecodedBytes!: Int64 = 64 * 1024 * 1024, maximumHeaderBytes!: Int64 = 4096,
        maximumMembers!: Int64 = 1, maximumBlocks!: Int64 = 4096,
        inputBufferBytes!: Int64 = 4096, maximumReadBytes!: Int64 = 16 * 1024,
        ratio!: ?GzipRatioPolicy = None<GzipRatioPolicy>) {
        if (maximumEncodedBytes < 1 || maximumEncodedBytes > 1073741824) {
            throw IllegalArgumentException("gzip maximumEncodedBytes is outside its hard bound")
        }
        if (maximumDecodedBytes < 1 || maximumDecodedBytes > 1073741824) {
            throw IllegalArgumentException("gzip maximumDecodedBytes is outside its hard bound")
        }
        if (maximumHeaderBytes < 1 || maximumHeaderBytes > 65536) {
            throw IllegalArgumentException("gzip maximumHeaderBytes is outside its hard bound")
        }
        if (maximumMembers < 1 || maximumMembers > 128) {
            throw IllegalArgumentException("gzip maximumMembers is outside its hard bound")
        }
        if (maximumBlocks < 1 || maximumBlocks > 65536) {
            throw IllegalArgumentException("gzip maximumBlocks is outside its hard bound")
        }
        if (inputBufferBytes < 1 || inputBufferBytes > 65536) {
            throw IllegalArgumentException("gzip inputBufferBytes is outside its hard bound")
        }
        if (maximumReadBytes < 1 || maximumReadBytes > 65536) {
            throw IllegalArgumentException("gzip maximumReadBytes is outside its hard bound")
        }
        this.maximumEncodedBytes = maximumEncodedBytes
        this.maximumDecodedBytes = maximumDecodedBytes
        this.maximumHeaderBytes = maximumHeaderBytes
        this.maximumMembers = maximumMembers
        this.maximumBlocks = maximumBlocks
        this.inputBufferBytes = inputBufferBytes
        this.maximumReadBytes = maximumReadBytes
        this.ratio = ratio
    }
}
