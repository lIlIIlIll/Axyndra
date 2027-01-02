package oros.net

import oros.binary.{getU32BE, putU16BE, u16BE}
import oros.text.{asciiLower, isAsciiAlphanumeric}
import oros.bytes.ByteView
import std.collection.ArrayList

/*
 * Bounded DNS wire codec adapted from Wirestack `src/net/dns_wire.cj` at commit
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; see
 * THIRD_PARTY_NOTICES.md and docs/oros/wirestack-intake.md).
 *
 * Changed for Oros: the package is `oros.net`; Wirestack's resolver error type
 * is replaced by the local `DnsWireError`, so this codec has no resolution
 * dependency; parsing accepts a `ByteView` or a standard `Array<Byte>` and never
 * copies the message, encoding returns an owned `Array<Byte>`; one scratch
 * buffer expands names instead of joining per-label strings, and each RDATA
 * leaves the message in exactly one copy. The wire format, canonical ASCII name
 * profile, compression rules, section ordering and parser bounds are unchanged.
 *
 * Nothing here resolves or transmits: it is the byte codec a resolver policy
 * will stand on.
 */

private const DnsHeaderBytes: Int64 = 12
private const DnsClassInternet: Int64 = 1

/**
 * 区分 DNS 输入报文损坏与调用方请求无法编码。
 */
public enum DnsWireProblem {
    /**
     * 报文字节不符合格式或超过解析限额。
     */
    | Malformed
    /**
     * 调用方的名称或查询类型无法编码。
     */
    | InvalidName
}

/**
 * 携带 DNS 编解码失败分类的异常。
 */
public class DnsWireError <: Exception {
    /**
     * 区分输入报文问题与名称或类型错误。
     *
     * @return 编解码器给出的失败分类。
     */
    public let problem: DnsWireProblem

    /**
     * 记录编解码失败的类别和描述。
     *
     * @param problem 报文或编码问题的分类。
     * @param message 用于诊断的错误说明。
     */
    public init(problem: DnsWireProblem, message: String) {
        super(message)
        this.problem = problem
    }
}

/**
 * DNS 编解码器识别的资源记录类型。
 */
public enum DnsRecordType {
    /**
     * IPv4 地址记录，类型码 1。
     */
    | A
    /**
     * IPv6 地址记录，类型码 28。
     */
    | AAAA
    /**
     * 规范名称别名记录，类型码 5。
     */
    | CNAME
    /**
     * 服务定位记录，类型码 33。
     */
    | SRV
    /**
     * 长度前缀的二进制文本记录，类型码 16。
     */
    | TXT
    /**
     * 邮件交换记录，类型码 15。
     */
    | MX
    /**
     * 反向名称指针记录，类型码 12。
     */
    | PTR
    /**
     * 区域起始授权记录，类型码 6。
     */
    | SOA
    /**
     * 保留未建模记录的原始数值类型码。
     */
    | Unknown(Int64)
}

/**
 * 经校验并规范化名称的单个 DNS 问题。
 */
public struct DnsQuestion {
    /**
     * 标明查询目标。
     *
     * @return 小写规范名称，根为 `.`。
     */
    public let name: String
    /**
     * 指定问题请求的数据类型。
     *
     * @return DNS 记录类型，含未建模的类型码。
     */
    public let recordType: DnsRecordType
    /**
     * 标明问题所属的 DNS 类。
     *
     * @return 数值类号，通常为 IN（1）。
     */
    public let recordClass: UInt16

    internal init(name: String, recordType: DnsRecordType, recordClass: UInt16) {
        this.name = name
        this.recordType = recordType
        this.recordClass = recordClass
    }
}

/**
 * 持有原始 RDATA 的已验证资源记录，已建模的名称和 SOA 字段可单独读取。
 */
public struct DnsRecord {
    /**
     * 记录所属的域名。
     *
     * @return 小写规范名称，根为 `.`。
     */
    public let name: String
    /**
     * 标明 RDATA 的解释方式。
     *
     * @return 资源记录类型或未建模的数值类型。
     */
    public let recordType: DnsRecordType
    /**
     * 记录所属的 DNS 类。
     *
     * @return 数值类号，通常为 IN（1）。
     */
    public let recordClass: UInt16
    /**
     * 报文声明的生存时间。
     *
     * @return 未应用客户端上限的 TTL 秒数。
     */
    public let ttl: UInt32
    /**
     * 记录指向的域名。
     *
     * @return CNAME、PTR、MX 或 SRV 的规范目标，其他类型为 None。
     */
    public let targetName: ?String
    /**
     * RFC 2308 负缓存计算所用的 SOA 最小值。
     *
     * @return SOA 的 MINIMUM 秒数，其他类型为 None。
     */
    public let soaMinimum: ?UInt32
    private let ownedData: Array<Byte>

    /*
     * `data` is taken over, not copied: the parser passes an array it just
     * built from the message, so RDATA reaches the record in one copy and the
     * record never aliases the parsed message or a caller's buffer.
     */
    internal init(
        name: String,
        recordType: DnsRecordType,
        recordClass: UInt16,
        ttl: UInt32,
        data: Array<Byte>,
        targetName!: ?String = None<String>,
        soaMinimum!: ?UInt32 = None<UInt32>
    ) {
        this.name = name
        this.recordType = recordType
        this.recordClass = recordClass
        this.ttl = ttl
        this.ownedData = data
        this.targetName = targetName
        this.soaMinimum = soaMinimum
    }

    /**
     * 复制报文中原始 RDATA 字节，不将二进制内容转换为文本。
     *
     * @return 与记录存储相互独立的字节数组。
     */
    public func data(): Array<Byte> { ownedData.clone() }
}

/**
 * 保存 DNS 首部和按报文顺序排列的问题与记录。只解析响应外层时保留记录计数但不装入记录。
 */
public struct DnsMessageSummary {
    /**
     * 关联请求和响应。
     *
     * @return 首部中的 16 位事务号。
     */
    public let transactionId: UInt16
    /**
     * 区分响应与查询。
     *
     * @return QR 位置位时为真。
     */
    public let isResponse: Bool
    /**
     * 标明查询操作种类。
     *
     * @return 首部中的四位操作码。
     */
    public let opcode: Int64
    /**
     * 首部声明的回答区规模。
     *
     * @return 回答记录数，不一定等于已装入的记录数。
     */
    public let answerCount: Int64
    /**
     * 标明发送方报告的截断状态。
     *
     * @return TC 位置位时为真。
     */
    public let truncated: Bool
    /**
     * 标明服务器处理结果。
     *
     * @return 首部中的四位响应码。
     */
    public let responseCode: Int64
    /**
     * 首部声明的问题区规模。
     *
     * @return 问题条目数。
     */
    public let questionCount: Int64
    /**
     * 首部声明的权威区规模。
     *
     * @return 权威记录数。
     */
    public let authorityCount: Int64
    /**
     * 首部声明的附加区规模。
     *
     * @return 附加记录数。
     */
    public let additionalCount: Int64
    /**
     * 按报文顺序保留已校验的问题。
     *
     * @return 摘要持有的问题数组。
     */
    public let questions: Array<DnsQuestion>
    /**
     * 按回答、权威、附加区的顺序保留记录。
     *
     * @return 摘要持有的记录数组，仅解析外层时为空。
     */
    public let records: Array<DnsRecord>

    /**
     * 校验各区计数、记录总数及数组长度后复制数组，构造完整摘要。
     *
     * @param transactionId 16 位事务标识。
     * @param answerCount 回答记录数。
     * @param truncated 是否设置截断标志。
     * @param isResponse 是否为响应，默认 true。
     * @param opcode 四位操作码，默认 0。
     * @param responseCode 四位响应码，默认 0。
     * @param questionCount 问题数，默认 0。
     * @param authorityCount 权威记录数，默认 0。
     * @param additionalCount 附加记录数，默认 0。
     * @param questions 按报文顺序排列的问题，默认为空。
     * @param records 依次为回答、权威和附加记录，默认为空。
     * @throws IllegalArgumentException 计数或记录总数不在 0 至 65535 之间、数组长度与计数不符或操作码、响应码超出四位。
     */
    public init(
        transactionId: UInt16,
        answerCount: Int64,
        truncated: Bool,
        isResponse!: Bool = true,
        opcode!: Int64 = 0,
        responseCode!: Int64 = 0,
        questionCount!: Int64 = 0,
        authorityCount!: Int64 = 0,
        additionalCount!: Int64 = 0,
        questions!: Array<DnsQuestion> = Array<DnsQuestion>(),
        records!: Array<DnsRecord> = Array<DnsRecord>()
    ) {
        validateSummaryCounts(
            answerCount, questionCount, authorityCount, additionalCount,
            opcode, responseCode, questions.size, records.size, false
        )
        this.transactionId = transactionId
        this.isResponse = isResponse
        this.opcode = opcode
        this.answerCount = answerCount
        this.truncated = truncated
        this.responseCode = responseCode
        this.questionCount = questionCount
        this.authorityCount = authorityCount
        this.additionalCount = additionalCount
        this.questions = questions.clone()
        this.records = records.clone()
    }

    /*
     * Parser path: both arrays are freshly built and handed over without a
     * second copy. `headerOnly` admits an envelope result whose record counts
     * keep their wire values while no record is owned.
     */
    internal init(
        transactionId: UInt16,
        answerCount: Int64,
        truncated: Bool,
        isResponse: Bool,
        opcode: Int64,
        responseCode: Int64,
        questionCount: Int64,
        authorityCount: Int64,
        additionalCount: Int64,
        questions: Array<DnsQuestion>,
        records: Array<DnsRecord>,
        headerOnly: Bool
    ) {
        validateSummaryCounts(
            answerCount, questionCount, authorityCount, additionalCount,
            opcode, responseCode, questions.size, records.size, headerOnly
        )
        this.transactionId = transactionId
        this.isResponse = isResponse
        this.opcode = opcode
        this.answerCount = answerCount
        this.truncated = truncated
        this.responseCode = responseCode
        this.questionCount = questionCount
        this.authorityCount = authorityCount
        this.additionalCount = additionalCount
        this.questions = questions
        this.records = records
    }
}

/**
 * 限制 DNS 报文解析的输入长度、名称展开工作量和可分配条目数。
 */
public struct DnsParserLimits {
    /**
     * 限制整条报文长度。
     *
     * @return 允许的最大输入字节数。
     */
    public let maximumMessageBytes: Int64
    /**
     * 限制单个展开后的名称。
     *
     * @return 文本表示的最大 ASCII 字节数。
     */
    public let maximumNameBytes: Int64
    /**
     * 限制名称解压时的指针追踪。
     *
     * @return 每个名称最多跳转次数。
     */
    public let maximumIndirections: Int64
    /**
     * 限制资源记录总量。
     *
     * @return 回答、权威和附加区合计记录数上限。
     */
    public let maximumRecords: Int64
    /**
     * 限制问题区规模。
     *
     * @return 最多允许的问题数。
     */
    public let maximumQuestions: Int64

    /**
     * 在协议范围内设置解析工作上限。
     *
     * @param maximumMessageBytes 整条报文 12 至 65535 字节，默认 65535。
     * @param maximumNameBytes 展开名称 1 至 253 字节，默认 253。
     * @param maximumIndirections 单名称压缩指针 1 至 128 跳，默认 32。
     * @param maximumRecords 合计记录 1 至 65535 条，默认 1024。
     * @param maximumQuestions 问题 1 至 65535 项，默认 16。
     * @throws IllegalArgumentException 任一上限超出允许范围。
     */
    public init(
        maximumMessageBytes!: Int64 = 65535,
        maximumNameBytes!: Int64 = 253,
        maximumIndirections!: Int64 = 32,
        maximumRecords!: Int64 = 1024,
        maximumQuestions!: Int64 = 16
    ) {
        if (maximumMessageBytes < DnsHeaderBytes || maximumMessageBytes > 65535 ||
            maximumNameBytes <= 0 || maximumNameBytes > 253 ||
            maximumIndirections <= 0 || maximumIndirections > 128 ||
            maximumRecords <= 0 || maximumRecords > 65535 ||
            maximumQuestions <= 0 || maximumQuestions > 65535) {
            throw IllegalArgumentException("DNS parser limits are outside the bounded range")
        }
        this.maximumMessageBytes = maximumMessageBytes
        this.maximumNameBytes = maximumNameBytes
        this.maximumIndirections = maximumIndirections
        this.maximumRecords = maximumRecords
        this.maximumQuestions = maximumQuestions
    }
}

/**
 * 逐区解析 DNS 报文，拒绝声明区不完整或存在尾随字节的输入。名称按 ASCII 规则规范化，TXT 和未知类型保留二进制数据。
 *
 * @param message 待解析的 DNS 报文字节视图。
 * @param limits 报文、名称展开和记录数量限制，默认使用 DnsParserLimits()。
 * @return 包含全部问题和按区排序记录的独立摘要。
 * @throws DnsWireError 报文格式错误、不完整、有多余字节或超出限额。
 */
public func dnsParse(message: ByteView, limits!: DnsParserLimits = DnsParserLimits()): DnsMessageSummary {
    let reader = DnsReader(message, limits)
    let header = reader.header()
    let (questions, afterQuestions) = reader.questions(DnsHeaderBytes, header.questionCount)
    var offset = afterQuestions
    let records = ArrayList<DnsRecord>()
    for (_ in 0..header.recordCount) {
        let (record, next) = reader.resourceRecord(offset)
        records.add(record)
        offset = next
    }
    if (offset != message.size) {
        dnsMalformed("DNS message contains bytes outside its declared sections")
    }
    DnsMessageSummary(
        header.transactionId,
        header.answerCount,
        header.truncated,
        header.isResponse,
        header.opcode,
        header.responseCode,
        header.questionCount,
        header.authorityCount,
        header.additionalCount,
        questions,
        records.toArray(),
        false
    )
}

/**
 * 逐区解析 DNS 报文，拒绝声明区不完整或存在尾随字节的输入。名称按 ASCII 规则规范化，TXT 和未知类型保留二进制数据。
 *
 * @param message 解析期间就地查看的原始字节数组，不整体复制。
 * @param limits 报文、名称展开和记录数量限制，默认使用 DnsParserLimits()。
 * @return 包含全部问题和按区排序记录的独立摘要。
 * @throws DnsWireError 报文格式错误、不完整、有多余字节或超出限额。
 */
public func dnsParse(message: Array<Byte>, limits!: DnsParserLimits = DnsParserLimits()): DnsMessageSummary {
    dnsParse(ByteView(message), limits: limits)
}

/**
 * 校验响应首部的 QR 位和所有问题，不读取资源记录，便于对截断响应核对身份后改用 TCP。
 *
 * @param message 待解析的 DNS 报文字节视图。
 * @param limits 报文、名称展开和记录数量限制，默认使用 DnsParserLimits()。
 * @return 保留首部计数和问题、记录数组为空的响应摘要。
 * @throws DnsWireError 缺少响应标志、首部或问题无效或超出限额。
 */
public func dnsParseResponseEnvelope(
    message: ByteView,
    limits!: DnsParserLimits = DnsParserLimits()
): DnsMessageSummary {
    let reader = DnsReader(message, limits)
    let header = reader.header()
    if (!header.isResponse) { dnsMalformed("DNS response envelope is missing the QR bit") }
    let (questions, _) = reader.questions(DnsHeaderBytes, header.questionCount)
    DnsMessageSummary(
        header.transactionId,
        header.answerCount,
        header.truncated,
        header.isResponse,
        header.opcode,
        header.responseCode,
        header.questionCount,
        header.authorityCount,
        header.additionalCount,
        questions,
        Array<DnsRecord>(),
        true
    )
}

/**
 * 校验响应首部的 QR 位和所有问题，不读取资源记录，便于对截断响应核对身份后改用 TCP。
 *
 * @param message 解析期间就地查看的原始字节数组，不整体复制。
 * @param limits 报文、名称展开和记录数量限制，默认使用 DnsParserLimits()。
 * @return 保留首部计数和问题、记录数组为空的响应摘要。
 * @throws DnsWireError 缺少响应标志、首部或问题无效或超出限额。
 */
public func dnsParseResponseEnvelope(
    message: Array<Byte>,
    limits!: DnsParserLimits = DnsParserLimits()
): DnsMessageSummary {
    dnsParseResponseEnvelope(ByteView(message), limits: limits)
}

/**
 * 将 ASCII 字母转小写并移除一个末尾根点，根名 `.` 保持不变。标签可用字母、数字、连字符和下划线，首尾不能为连字符。
 *
 * @param name 以点分隔的 DNS 名称，标签各 1 至 63 字节。
 * @return 不超过 253 字节的规范名称。
 * @throws DnsWireError 名称为空、含无效标签或超长。
 */
public func dnsCanonicalName(name: String): String {
    if (name == ".") { return "." }
    if (name.isEmpty()) { dnsInvalidName("DNS name must not be empty") }
    var end = name.size
    if (name[end - 1] == 0x2Eu8) { end -= 1 }
    if (end <= 0 || end > 253) { dnsInvalidName("DNS name length is outside the supported ASCII profile") }
    /*
     * Canonical form keeps the label boundaries, so it is the input with each
     * label lowercased and the trailing root dot dropped. Building that byte
     * array directly avoids a per-label string and a concatenation per label.
     */
    let canonical = Array<Byte>(end, repeat: 0u8)
    var labelStart: Int64 = 0
    var index: Int64 = 0
    while (index <= end) {
        if (index == end || name[index] == 0x2Eu8) {
            let length = index - labelStart
            if (length <= 0 || length > 63) { dnsInvalidName("DNS label length is outside the supported range") }
            for (offset in 0..length) {
                let value = name[labelStart + offset]
                if (!dnsAsciiLabelByte(value)) {
                    dnsInvalidName("DNS name contains a non-ASCII or unsupported label byte")
                }
                canonical[labelStart + offset] = asciiLower(value)
            }
            if (!dnsAsciiLabelEdge(canonical[labelStart]) ||
                !dnsAsciiLabelEdge(canonical[index - 1])) {
                dnsInvalidName("DNS label may not start or end with a hyphen")
            }
            if (index < end) { canonical[index] = 0x2Eu8 }
            labelStart = index + 1
        }
        index++
    }
    String.fromUtf8(canonical)
}

/**
 * 编码仅含一个 IN 类问题且请求递归的 DNS 查询。
 *
 * @param name 按 DNS 名称规则规范化的查询名。
 * @param recordType 查询类型，类型码须为 1 至 65535。
 * @param id 写入首部的事务号。
 * @return 新建的完整查询报文字节数组，不含 TCP 长度前缀。
 * @throws DnsWireError 名称无效或类型码越界。
 */
public func dnsEncodeQuery(name: String, recordType: DnsRecordType, id: UInt16): Array<Byte> {
    let canonical = dnsCanonicalName(name)
    let typeCode = dnsTypeCode(recordType)
    if (typeCode <= 0 || typeCode > 65535) {
        dnsInvalidName("DNS query type is outside the 16-bit range")
    }
    /*
     * Presentation form is labels joined by dots; the wire form replaces each
     * dot with a length byte and appends the root terminator, so it is exactly
     * two bytes longer. Sizing the buffer up front keeps encoding to one
     * allocation.
     */
    let nameBytes = if (canonical == ".") { 1 } else { canonical.size + 2 }
    let questionTail = DnsHeaderBytes + nameBytes
    let output = Array<Byte>(questionTail + 4, repeat: 0u8)
    putU16BE(output, 0, id)
    putU16BE(output, 2, 0x0100)
    putU16BE(output, 4, 1)
    // Each dot becomes the next length slot. The root terminator stays zero.
    if (canonical != ".") {
        var start: Int64 = 0
        for (index in 0..canonical.size) {
            if (canonical[index] == b'.') {
                output[DnsHeaderBytes + start] = UInt8(index - start)
                start = index + 1
            } else {
                output[DnsHeaderBytes + index + 1] = canonical[index]
            }
        }
        output[DnsHeaderBytes + start] = UInt8(canonical.size - start)
    }
    putU16BE(output, questionTail, UInt16(typeCode))
    putU16BE(output, questionTail + 2, UInt16(DnsClassInternet))
    output
}

/**
 * 将记录类型映射为线上数值，不对 Unknown 的载荷进行范围校验。
 *
 * @param recordType 要编码的资源记录类型。
 * @return 已知类型的协议代码或 Unknown 携带的原值。
 */
public func dnsTypeCode(recordType: DnsRecordType): Int64 {
    match (recordType) {
        case DnsRecordType.A => 1
        case DnsRecordType.AAAA => 28
        case DnsRecordType.CNAME => 5
        case DnsRecordType.SRV => 33
        case DnsRecordType.TXT => 16
        case DnsRecordType.MX => 15
        case DnsRecordType.PTR => 12
        case DnsRecordType.SOA => 6
        case DnsRecordType.Unknown(value) => value
    }
}

/* Header fields plus the combined record count the sections must supply. */
private struct ParsedDnsHeader {
    let transactionId: UInt16
    let isResponse: Bool
    let opcode: Int64
    let truncated: Bool
    let responseCode: Int64
    let questionCount: Int64
    let answerCount: Int64
    let authorityCount: Int64
    let additionalCount: Int64
    let recordCount: Int64

    init(
        transactionId: UInt16,
        isResponse: Bool,
        opcode: Int64,
        truncated: Bool,
        responseCode: Int64,
        questionCount: Int64,
        answerCount: Int64,
        authorityCount: Int64,
        additionalCount: Int64
    ) {
        this.transactionId = transactionId
        this.isResponse = isResponse
        this.opcode = opcode
        this.truncated = truncated
        this.responseCode = responseCode
        this.questionCount = questionCount
        this.answerCount = answerCount
        this.authorityCount = authorityCount
        this.additionalCount = additionalCount
        this.recordCount = answerCount + authorityCount + additionalCount
    }
}

/*
 * Strict bounded reader over one complete DNS message. One instance owns the
 * per-message seen-offset map, the reusable expanded-name buffer and the
 * pointer chain, so a parse allocates no per-name bookkeeping.
 */
private class DnsReader {
    private let message: ByteView
    private let limits: DnsParserLimits
    private let knownOffsets: Array<Bool>
    private let nameScratch: Array<Byte>
    private let seenPointers: Array<Int64>

    init(message: ByteView, limits: DnsParserLimits) {
        /*
         * The size bound is decided before the offset map is allocated, so an
         * oversized message never costs memory proportional to its length.
         */
        if (message.size < DnsHeaderBytes || message.size > limits.maximumMessageBytes) {
            dnsMalformed("DNS message length is outside the configured bounds")
        }
        this.message = message
        this.limits = limits
        this.knownOffsets = Array<Bool>(message.size, repeat: false)
        this.nameScratch = Array<Byte>(limits.maximumNameBytes, repeat: 0u8)
        this.seenPointers = Array<Int64>(limits.maximumIndirections, repeat: 0)
    }

    // The enclosing header, question or RR check owns the range and DNS diagnostic.
    private func field16(offset: Int64): UInt16 {
        u16BE(message[offset], message[offset + 1])
    }

    func header(): ParsedDnsHeader {
        let flags = field16(2)
        if ((flags & 0x0040u16) != 0u16) { dnsMalformed("DNS header uses the reserved Z flag") }
        let questionCount = Int64(field16(4))
        let answerCount = Int64(field16(6))
        let authorityCount = Int64(field16(8))
        let additionalCount = Int64(field16(10))
        if (questionCount > limits.maximumQuestions) {
            dnsMalformed("DNS question count exceeds the configured limit")
        }
        if (answerCount + authorityCount + additionalCount > limits.maximumRecords) {
            dnsMalformed("DNS record count exceeds the configured limit")
        }
        ParsedDnsHeader(
            field16(0),
            (flags & 0x8000u16) != 0u16,
            Int64((flags >> 11) & 0x000Fu16),
            (flags & 0x0200u16) != 0u16,
            Int64(flags & 0x000Fu16),
            questionCount,
            answerCount,
            authorityCount,
            additionalCount
        )
    }

    func questions(start: Int64, count: Int64): (Array<DnsQuestion>, Int64) {
        var offset = start
        let parsed = ArrayList<DnsQuestion>()
        for (_ in 0..count) {
            let (name, afterName) = compressedName(offset)
            if (afterName > message.size - 4) { dnsMalformed("DNS question is truncated") }
            parsed.add(DnsQuestion(name, recordTypeOf(Int64(field16(afterName))), field16(afterName + 2)))
            offset = afterName + 4
        }
        (parsed.toArray(), offset)
    }

    func resourceRecord(start: Int64): (DnsRecord, Int64) {
        let (name, afterName) = compressedName(start)
        if (afterName > message.size - 10) { dnsMalformed("DNS resource-record header is truncated") }
        let recordType = recordTypeOf(Int64(field16(afterName)))
        let recordClass = field16(afterName + 2)
        let ttl = getU32BE(message, afterName + 4)
        let dataLength = Int64(field16(afterName + 8))
        let dataStart = afterName + 10
        if (dataLength > message.size - dataStart) { dnsMalformed("DNS resource-record data is truncated") }
        let dataEnd = dataStart + dataLength
        var targetName: ?String = None<String>
        var soaMinimum: ?UInt32 = None<UInt32>

        match (recordType) {
            case DnsRecordType.A =>
                if (dataLength != 4) { dnsMalformed("A record RDATA must contain exactly four bytes") }
            case DnsRecordType.AAAA =>
                if (dataLength != 16) { dnsMalformed("AAAA record RDATA must contain exactly sixteen bytes") }
            case DnsRecordType.CNAME | DnsRecordType.PTR =>
                if (dataLength < 1) { dnsMalformed("DNS target-name RDATA is empty") }
                let (target, next) = compressedName(dataStart)
                if (next != dataEnd) { dnsMalformed("DNS target name does not exactly consume its RDATA") }
                targetName = Some(target)
            case DnsRecordType.MX =>
                if (dataLength < 3) { dnsMalformed("MX record RDATA is too short") }
                let (target, next) = compressedName(dataStart + 2)
                if (next != dataEnd) { dnsMalformed("MX target does not exactly consume its RDATA") }
                targetName = Some(target)
            case DnsRecordType.SRV =>
                if (dataLength < 7) { dnsMalformed("SRV record RDATA is too short") }
                let (target, next) = uncompressedName(dataStart + 6, dataEnd)
                if (next != dataEnd) { dnsMalformed("SRV target does not exactly consume its RDATA") }
                targetName = Some(target)
            case DnsRecordType.TXT =>
                validateTxt(dataStart, dataEnd)
            case DnsRecordType.SOA =>
                if (dataLength < 22) { dnsMalformed("SOA record RDATA is too short") }
                let (_, afterPrimary) = compressedName(dataStart)
                if (afterPrimary >= dataEnd) { dnsMalformed("SOA primary name escapes its RDATA") }
                let (_, afterMailbox) = compressedName(afterPrimary)
                if (afterMailbox > dataEnd || dataEnd - afterMailbox != 20) {
                    dnsMalformed("SOA RDATA must end with exactly five 32-bit fields")
                }
                soaMinimum = Some(getU32BE(message, afterMailbox + 16))
            case DnsRecordType.Unknown(code) =>
                /* RFC 1035 legacy name fields can be compression targets for later records. */
                let nameCount = match (code) {
                    case 2 | 3 | 4 | 7 | 8 | 9 => 1
                    case 14 => 2
                    case _ => 0
                }
                if (nameCount > 0) {
                    var cursor = dataStart
                    for (_ in 0..nameCount) {
                        if (cursor >= dataEnd) { dnsMalformed("DNS legacy name RDATA is truncated") }
                        let (_, next) = compressedName(cursor)
                        if (next > dataEnd) { dnsMalformed("DNS legacy name escapes its RDATA") }
                        cursor = next
                    }
                    if (cursor != dataEnd) {
                        dnsMalformed("DNS legacy names do not exactly consume their RDATA")
                    }
                }
        }

        (
            DnsRecord(
                name, recordType, recordClass, ttl, copyRange(dataStart, dataLength),
                targetName: targetName, soaMinimum: soaMinimum
            ),
            dataEnd
        )
    }

    func compressedName(start: Int64): (String, Int64) {
        if (start < DnsHeaderBytes || start >= message.size) {
            dnsMalformed("DNS name offset is outside the message")
        }
        var cursor = start
        var next = start
        var jumped = false
        var hops: Int64 = 0
        var expanded: Int64 = 0

        while (true) {
            if (cursor >= message.size) { dnsMalformed("DNS name is truncated") }
            let marker = message[cursor]
            if ((marker & 0xC0u8) == 0xC0u8) {
                if (cursor + 1 >= message.size) { dnsMalformed("DNS compression pointer is truncated") }
                let pointer = Int64((UInt16(marker & 0x3Fu8) << 8) | UInt16(message[cursor + 1]))
                if (pointer < DnsHeaderBytes || pointer >= cursor || pointer >= message.size ||
                    !knownOffsets[pointer]) {
                    dnsMalformed("DNS compression pointer does not reference an earlier validated label")
                }
                if (hops >= limits.maximumIndirections) {
                    dnsMalformed("DNS compression indirection limit exceeded")
                }
                for (seen in 0..hops) {
                    if (seenPointers[seen] == pointer) { dnsMalformed("DNS compression loop detected") }
                }
                seenPointers[hops] = pointer
                mark(cursor)
                hops++
                if (!jumped) {
                    next = cursor + 2
                    jumped = true
                }
                cursor = pointer
                continue
            }
            if ((marker & 0xC0u8) != 0u8) { dnsMalformed("DNS label uses a reserved length encoding") }
            let length = Int64(marker)
            if (length == 0) {
                mark(cursor)
                if (!jumped) { next = cursor + 1 }
                break
            }
            if (cursor + 1 > message.size - length) { dnsMalformed("DNS label exceeds the message bounds") }
            expanded = appendLabel(cursor + 1, length, expanded)
            mark(cursor)
            cursor += 1 + length
        }
        (nameText(expanded), next)
    }

    func uncompressedName(start: Int64, end: Int64): (String, Int64) {
        if (start < DnsHeaderBytes || start >= end || end > message.size) {
            dnsMalformed("uncompressed DNS name bounds are invalid")
        }
        var cursor = start
        var expanded: Int64 = 0
        while (cursor < end) {
            let marker = message[cursor]
            if ((marker & 0xC0u8) != 0u8) { dnsMalformed("SRV target must not use DNS name compression") }
            let length = Int64(marker)
            if (length == 0) {
                mark(cursor)
                return (nameText(expanded), cursor + 1)
            }
            if (cursor + 1 > end - length) { dnsMalformed("uncompressed DNS label escapes its RDATA") }
            expanded = appendLabel(cursor + 1, length, expanded)
            mark(cursor)
            cursor += 1 + length
        }
        dnsMalformed("uncompressed DNS name is truncated")
    }

    /*
     * Copies and lowercases one label into the expanded-name buffer, adding the
     * presentation dot when this is not the first label. Returns the new
     * expanded length; both the length and the byte checks are done here so
     * the buffer is never written past `maximumNameBytes`.
     */
    private func appendLabel(source: Int64, length: Int64, expanded: Int64): Int64 {
        if (length <= 0 || length > 63) { dnsMalformed("DNS label length is invalid") }
        let start = if (expanded == 0) { expanded } else { expanded + 1 }
        if (start + length > limits.maximumNameBytes) {
            dnsMalformed("DNS name exceeds the expanded-name limit")
        }
        if (expanded > 0) { nameScratch[expanded] = 0x2Eu8 }
        for (index in 0..length) {
            let value = message[source + index]
            if (!dnsAsciiLabelByte(value)) { dnsMalformed("DNS name contains an unsupported label byte") }
            nameScratch[start + index] = asciiLower(value)
        }
        if (!dnsAsciiLabelEdge(nameScratch[start]) || !dnsAsciiLabelEdge(nameScratch[start + length - 1])) {
            dnsMalformed("DNS label may not start or end with a hyphen")
        }
        start + length
    }

    /* One allocation per RDATA; the view keeps the copy a single pass. */
    private func copyRange(start: Int64, length: Int64): Array<Byte> {
        let owned = Array<Byte>(length, repeat: 0u8)
        message.slice(start, length).copyTo(owned)
        owned
    }

    private func nameText(length: Int64): String {
        if (length == 0) { return "." }
        String.fromUtf8(nameScratch.slice(0, length))
    }

    private func mark(offset: Int64): Unit { knownOffsets[offset] = true }

    private func validateTxt(start: Int64, end: Int64): Unit {
        if (start == end) { dnsMalformed("TXT RDATA must contain at least one length-prefixed segment") }
        var cursor = start
        while (cursor < end) {
            let length = Int64(message[cursor])
            cursor++
            if (length > end - cursor) { dnsMalformed("TXT segment exceeds its RDATA") }
            cursor += length
        }
    }
}

private func recordTypeOf(code: Int64): DnsRecordType {
    match (code) {
        case 1 => DnsRecordType.A
        case 28 => DnsRecordType.AAAA
        case 5 => DnsRecordType.CNAME
        case 33 => DnsRecordType.SRV
        case 16 => DnsRecordType.TXT
        case 15 => DnsRecordType.MX
        case 12 => DnsRecordType.PTR
        case 6 => DnsRecordType.SOA
        case _ => DnsRecordType.Unknown(code)
    }
}

private func dnsAsciiLabelByte(value: Byte): Bool {
    isAsciiAlphanumeric(value) || value == 0x2Du8 || value == 0x5Fu8
}

private func dnsAsciiLabelEdge(value: Byte): Bool {
    isAsciiAlphanumeric(value) || value == 0x5Fu8
}

private func validateSummaryCounts(
    answerCount: Int64,
    questionCount: Int64,
    authorityCount: Int64,
    additionalCount: Int64,
    opcode: Int64,
    responseCode: Int64,
    actualQuestions: Int64,
    actualRecords: Int64,
    headerOnly: Bool
): Unit {
    if (answerCount < 0 || answerCount > 65535 ||
        questionCount < 0 || questionCount > 65535 ||
        authorityCount < 0 || authorityCount > 65535 ||
        additionalCount < 0 || additionalCount > 65535) {
        throw IllegalArgumentException("DNS section counts must fit unsigned 16-bit fields")
    }
    if (answerCount + authorityCount + additionalCount > 65535) {
        throw IllegalArgumentException("DNS combined record count exceeds the bounded range")
    }
    if (opcode < 0 || opcode > 15 || responseCode < 0 || responseCode > 15) {
        throw IllegalArgumentException("DNS opcode and response code must fit four bits")
    }
    if (actualQuestions != questionCount) {
        throw IllegalArgumentException("DNS question count does not match the owned questions")
    }
    if (headerOnly) {
        if (actualRecords != 0) {
            throw IllegalArgumentException("DNS header-only summary must not own records")
        }
    } else if (actualRecords != answerCount + authorityCount + additionalCount) {
        throw IllegalArgumentException("DNS record counts do not match the ordered records")
    }
}

/* Bad bytes: the message, not the caller's input, is at fault. */
private func dnsMalformed(message: String): Nothing {
    throw DnsWireError(DnsWireProblem.Malformed, message)
}

/* Bad caller input: a name or type that cannot be put on the wire. */
private func dnsInvalidName(message: String): Nothing {
    throw DnsWireError(DnsWireProblem.InvalidName, message)
}
