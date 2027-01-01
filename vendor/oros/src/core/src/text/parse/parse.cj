package oros.text.parse

/**
 * 一次前缀解析的结果，同时记录下一次读取的位置。
 */
public struct Parsed<T> {
    /**
     * 保存已经解析的内容。
     *
     * @return 消费前缀得到的值。
     */
    public let value: T
    /**
     * 指向尚未消费的输入。
     *
     * @return 原文中首个未消费字节的偏移，全部读完时等于原文字节数。
     */
    public let next: Int64

    /**
     * 组合解析值和后续读取位置，不检查偏移。
     *
     * @param value 已解析出的内容。
     * @param next 下一次读取的绝对字节偏移。
     */
    public init(value: T, next: Int64) {
        this.value = value
        this.next = next
    }
}

/**
 * 区分解析失败的原因，具体位置由 ParseError 提供。
 */
public enum ParseProblem {
    /**
     * 需要数字时已到达输入或区间末尾。
     */
    | Empty
    /**
     * 起始数字、字面量或预期文本不符合规则。
     */
    | InvalidDigit
    /**
     * 结果超过目标数值范围或指定上限。
     */
    | Overflow
    /**
     * 要求完整解析的区间内仍有未消费的字符。
     */
    | TrailingGarbage
    /**
     * 偏移、进制、缩放因子或精度超出允许范围。
     */
    | OutOfRange
}

/**
 * 携带失败类别和原文字节位置的解析异常。
 */
public class ParseError <: Exception {
    /**
     * 标识拒绝输入的原因。
     *
     * @return 解析失败的分类。
     */
    public let problem: ParseProblem
    /**
     * 定位原文中的失败位置。
     *
     * @return 从零开始的字节偏移，输入结束处可等于字节数。
     */
    public let position: Int64

    /**
     * 将错误说明和位置合并到异常消息中。
     *
     * @param problem 失败类别。
     * @param position 原文中的绝对字节偏移。
     * @param message 描述失败原因的文本。
     */
    public init(problem: ParseProblem, position: Int64, message: String) {
        super("${message} at ${position}")
        this.problem = problem
        this.position = position
    }
}

func atEnd(text: String, index: Int64): Bool { index >= text.size }

/* One guard for every radix-taking entry point: outside 2..36 is an error. */
func requireRadix(radix: Int64, from: Int64): Unit {
    if (radix < 2 || radix > 36) {
        throw ParseError(ParseProblem.OutOfRange, from, "radix must be 2..36")
    }
}

/* One guard for every entry point: no reader may index before this check. */
func requireStart(text: String, from: Int64): Unit {
    if (from < 0 || from > text.size) {
        throw ParseError(ParseProblem.OutOfRange, from, "start offset outside input")
    }
}

/* One bounded multiply-add, shared so every integer entry reports overflow the same way. */
func accumulateDigit(value: UInt64, digit: Int64, radix: Int64, limit: UInt64,
    position: Int64, operation: String): UInt64 {
    let wide = UInt64(digit)
    let base = UInt64(radix)
    /* Overflow is decided before the multiply, so it reports, not traps. */
    if (wide > limit || value > (limit - wide) / base) {
        throw ParseError(ParseProblem.Overflow, position, "${operation} overflow")
    }
    value * base + wide
}

/* Magnitude-only digits, with no sign of its own. */
func digits(text: String, from: Int64, end: Int64, radix: Int64, operation: String,
    limit!: UInt64 = UInt64.Max): Parsed<UInt64> {
    var index = from
    var value: UInt64 = 0
    let start = index
    while (index < end) {
        let digit = digitValue(text[index])
        if (digit < 0 || digit >= radix) { break }
        value = accumulateDigit(value, digit, radix, limit, index, operation)
        index++
    }
    if (index == start) {
        if (index == end) {
            throw ParseError(ParseProblem.Empty, start, "no digits")
        }
        throw ParseError(ParseProblem.InvalidDigit, start, "invalid digit")
    }
    Parsed(value, index)
}

/* Signed conversion from an already bounded magnitude; Int64.Min is mapped directly. */
func signedMagnitude(magnitude: UInt64, negative: Bool): Int64 {
    if (!negative) { return Int64(magnitude) }
    if (magnitude == UInt64(Int64.Max) + 1) { return Int64.Min }
    -Int64(magnitude)
}

func digitValue(byte: Byte): Int64 {
    if (byte >= 0x30 && byte <= 0x39) { return Int64(byte - 0x30) }
    if (byte >= 0x61 && byte <= 0x7A) { return Int64(byte - 0x61) + 10 }
    if (byte >= 0x41 && byte <= 0x5A) { return Int64(byte - 0x41) + 10 }
    -1
}

/**
 * 读取可选正号和最长有效数字前缀，不跳过空白，字母数字不区分大小写。
 *
 * @param text 包含数字的原文。
 * @param from 起始字节偏移，默认 0。
 * @param radix 进制，2 至 36，默认 10。
 * @return 无符号整数和首个未消费字节的位置。
 * @throws ParseError 起点或进制越界、缺少有效数字或超过 UInt64 范围。
 */
public func unsigned(text: String, from!: Int64 = 0, radix!: Int64 = 10): Parsed<UInt64> {
    requireRadix(radix, from)
    requireStart(text, from)
    var index = from
    if (!atEnd(text, index) && text[index] == 0x2B) { index++ }
    digits(text, index, text.size, radix, "integer")
}

/**
 * 将整个非空半开区间解析为十进制数字，允许前导零，不接受符号和空白。
 *
 * @param text 包含数字区间的原文。
 * @param start 包含的起始字节偏移。
 * @param end 不包含的结束字节偏移。
 * @param maximum 允许的最大值，默认 UInt64.Max。
 * @return 不超过指定上限的整数。
 * @throws ParseError 区间无效、为空、含非数字或超过上限；溢出位置指向首个会超限的数字。
 */
public func unsignedExact(text: String, start: Int64, end: Int64, maximum!: UInt64 = UInt64.Max): UInt64 {
    requireStart(text, start)
    if (end < start || end > text.size) {
        throw ParseError(ParseProblem.OutOfRange, end, "end offset outside input range")
    }
    let number = digits(text, start, end, 10, "integer", limit: maximum)
    if (number.next != end) {
        throw ParseError(ParseProblem.TrailingGarbage, number.next, "expected decimal digit")
    }
    number.value
}

/**
 * 读取可选单个正负号和最长有效数字前缀，不跳过空白。
 *
 * @param text 包含整数的原文。
 * @param from 起始字节偏移，默认 0。
 * @param radix 进制，2 至 36，默认 10。
 * @return 有符号整数和首个未消费字节的位置。
 * @throws ParseError 起点或进制越界、缺少有效数字或超过 Int64 范围。
 */
public func integer(text: String, from!: Int64 = 0, radix!: Int64 = 10): Parsed<Int64> {
    requireRadix(radix, from)
    requireStart(text, from)
    var index = from
    var negative = false
    if (!atEnd(text, index)) {
        if (text[index] == 0x2B) {
            index++
        } else if (text[index] == 0x2D) {
            negative = true
            index++
        }
    }
    /* Magnitude only: a second sign such as `++1` must not parse. */
    let limit = if (negative) { UInt64(Int64.Max) + 1 } else { UInt64(Int64.Max) }
    let magnitude = digits(text, index, text.size, radix, "signed integer", limit: limit)
    Parsed(signedMagnitude(magnitude.value, negative), magnitude.next)
}

/**
 * 解析整个区间内的十进制或带 `0b`、`0o`、`0x` 前缀的整数，前缀可大写。只允许负号，下划线只能分隔同进制数字且不能紧接起始零。
 *
 * @param text 含字面量的原文，不自动去空白。
 * @param start 包含的起始字节偏移。
 * @param end 不包含的结束字节偏移。
 * @return 完整字面量对应的有符号整数。
 * @throws ParseError 区间无效、字面量不完整、含非法字符或超出 Int64 范围，位置为原文绝对字节偏移。
 */
public func integerLiteral(text: String, start: Int64, end: Int64): Int64 {
    requireStart(text, start)
    if (end < start || end > text.size) {
        throw ParseError(ParseProblem.OutOfRange, end, "end offset outside input range")
    }
    var index = start
    var negative = false
    if (index < end && text[index] == 0x2D) {
        negative = true
        index++
    }
    if (index == end) { throw ParseError(ParseProblem.Empty, end, "no digits") }
    if (text[index] == 0x2B) {
        throw ParseError(ParseProblem.InvalidDigit, index, "invalid digit")
    }
    var radix: Int64 = 10
    if (text[index] == 0x30 && index + 1 < end) {
        let marker = text[index + 1]
        if (marker == 0x78 || marker == 0x58) {
            radix = 16
            index += 2
        } else if (marker == 0x62 || marker == 0x42) {
            radix = 2
            index += 2
        } else if (marker == 0x6F || marker == 0x4F) {
            radix = 8
            index += 2
        } else if (!(marker >= 0x30 && marker <= 0x39)) {
            throw ParseError(ParseProblem.InvalidDigit, index + 1, "invalid number prefix")
        }
    }
    let limit = if (negative) { UInt64(Int64.Max) + 1 } else { UInt64(Int64.Max) }
    var value: UInt64 = 0
    var digitCount: Int64 = 0
    let digitStart = index
    while (index < end) {
        let byte = text[index]
        let digit = digitValue(byte)
        if (digit >= 0 && digit < radix) {
            value = accumulateDigit(value, digit, radix, limit, index, "integer literal")
            digitCount++
            index++
        } else if (byte == 0x5F) {
            if (digitCount == 0 || index + 1 >= end) {
                throw ParseError(ParseProblem.InvalidDigit, index, "misplaced separator")
            }
            let nextDigit = digitValue(text[index + 1])
            if (nextDigit < 0 || nextDigit >= radix) {
                throw ParseError(ParseProblem.InvalidDigit, index, "misplaced separator")
            }
            index++
        } else {
            break
        }
    }
    if (digitCount == 0) {
        if (index == end) { throw ParseError(ParseProblem.Empty, end, "no digits") }
        throw ParseError(ParseProblem.InvalidDigit, digitStart, "invalid digit")
    }
    if (index != end) {
        throw ParseError(ParseProblem.TrailingGarbage, index, "trailing characters")
    }
    signedMagnitude(value, negative)
}

/**
 * 读取可带正负号的十进制定点数前缀，整数部分必填，小数点后必须有数字，不舍入或截断。
 *
 * @param text 包含定点数的原文。
 * @param from 起始字节偏移，默认 0。
 * @param scale 十的 k 次幂，k 为 0 至 18，默认 100。
 * @return 精确乘以缩放因子后的整数及首个未消费字节的位置。
 * @throws ParseError 起点或缩放因子无效、缺数字、小数位超过 k 或数值溢出。
 */
public func decimal(text: String, from!: Int64 = 0, scale!: Int64 = 100): Parsed<Int64> {
    requireStart(text, from)
    let power = powerOfTen(scale)
    if (power < 0) { throw ParseError(ParseProblem.OutOfRange, from, "scale must be 10^k") }
    var index = from
    var negative = false
    if (!atEnd(text, index)) {
        if (text[index] == 0x2B) {
            index++
        } else if (text[index] == 0x2D) {
            negative = true
            index++
        }
    }
    let whole = digits(text, index, text.size, 10, "decimal")
    var next = whole.next
    /* Bound the magnitude before scaling, so the multiply below cannot trap. */
    let limit = if (negative) { UInt64(Int64.Max) + 1 } else { UInt64(Int64.Max) }
    let scaleBits = UInt64(scale)
    if (whole.value > limit / scaleBits) {
        throw ParseError(ParseProblem.Overflow, index, "decimal overflow")
    }
    var magnitude = whole.value * scaleBits
    if (!atEnd(text, next) && text[next] == 0x2E) {
        next++
        let fractionStart = next
        let fraction = digits(text, next, text.size, 10, "fraction")
        next = fraction.next
        let digitCount = next - fractionStart
        if (digitCount > power) {
            throw ParseError(ParseProblem.OutOfRange, fractionStart, "fraction finer than the scale")
        }
        /* Exact by construction: scale is 10^power and digits <= power. */
        var factor: UInt64 = 1
        for (_ in 0..(power - digitCount)) { factor *= 10 }
        let part = fraction.value * factor
        if (part > limit - magnitude) {
            throw ParseError(ParseProblem.Overflow, fractionStart, "decimal overflow")
        }
        magnitude += part
    }
    Parsed(signedMagnitude(magnitude, negative), next)
}

/* Returns k when `scale == 10^k`, else -1. */
func powerOfTen(scale: Int64): Int64 {
    if (scale <= 0) { return -1 }
    var remaining = scale
    var power: Int64 = 0
    while (remaining > 1) {
        if (remaining % 10 != 0) { return -1 }
        remaining /= 10
        power++
    }
    power
}

/**
 * 严格匹配小写 `true` 或 `false` 前缀，不消费其后的内容。
 *
 * @param text 待解析的原文。
 * @param from 起始字节偏移，默认 0。
 * @return 布尔值和词尾之后的绝对字节位置。
 * @throws ParseError 起点越界或指定位置不是合法布尔前缀。
 */
public func boolean(text: String, from!: Int64 = 0): Parsed<Bool> {
    requireStart(text, from)
    if (startsWithAt(text, from, "true")) { return Parsed(true, from + 4) }
    if (startsWithAt(text, from, "false")) { return Parsed(false, from + 5) }
    throw ParseError(ParseProblem.InvalidDigit, from, "expected true or false")
}

func startsWithAt(text: String, index: Int64, token: String): Bool {
    if (index < 0 || index > text.size || token.size > text.size - index) { return false }
    for (i in 0..token.size) {
        if (text[index + i] != token[i]) { return false }
    }
    true
}

/**
 * 按字节推进的字符串游标，按需从原文计算行号和列号。
 */
public class TextCursor {
    private let text: String
    private var offset: Int64 = 0

    /**
     * 在输入的首字节建立游标。
     *
     * @param text 供后续读取的原文。
     */
    public init(text: String) { this.text = text }

    /**
     * 标识下一次读取位置。
     *
     * @return 从零开始的原文字节偏移。
     */
    public prop position: Int64 { get() { offset } }
    /**
     * 统计尚未读取的数据。
     *
     * @return 当前位置至末尾的字节数。
     */
    public prop remaining: Int64 { get() { text.size - offset } }
    /**
     * 检查是否已耗尽输入。
     *
     * @return 没有剩余字节时为 true。
     */
    public prop atEnd: Bool { get() { offset >= text.size } }

    /**
     * 查看当前字节而不推进。
     *
     * @return 当前位置的字节，到达末尾时为 None。
     */
    public func peek(): Option<Byte> {
        if (atEnd) { return None }
        Some(text[offset])
    }

    /**
     * 按字节前移，可停在多字节码点内部。
     *
     * @param count 要跳过的非负字节数，默认 1。
     * @throws ParseError 数量为负或超过剩余字节数，位置不变。
     */
    public func advance(count!: Int64 = 1): Unit {
        if (count < 0 || count > remaining) {
            throw ParseError(ParseProblem.OutOfRange, offset, "advance past input")
        }
        offset += count
    }

    /**
     * 完全匹配后才消费指定文本。
     *
     * @param token 从当前位置起应逐字节匹配的文本，空串不推进。
     * @throws ParseError 匹配失败时报告首个不符字节或输入末尾，游标位置不变。
     */
    public func expect(token: String): Unit {
        var mismatch = offset
        var matched = true
        var checked: Int64 = 0
        while (checked < token.size && checked < remaining) {
            if (text[offset + checked] != token[checked]) {
                mismatch = offset + checked
                matched = false
                break
            }
            checked++
        }
        if (matched && checked < token.size) {
            mismatch = text.size
            matched = false
        }
        if (!matched) {
            throw ParseError(ParseProblem.InvalidDigit, mismatch, "expected ${token}")
        }
        offset += token.size
    }

    /**
     * 按字节扫描最长匹配前缀并返回文本，边界校验失败或判定函数抛错时不提交新位置。
     *
     * @param predicate 对每个字节返回是否继续的判定函数。
     * @return 消费的完整码点序列，首字节即不匹配时为空串。
     * @throws ParseError 起点或停止位置切断 UTF-8 码点。
     */
    public func takeWhile(predicate: (Byte) -> Bool): String {
        let start = offset
        requireRuneBoundary(start)
        var stop = start
        while (stop < text.size && predicate(text[stop])) { stop++ }
        requireRuneBoundary(stop)
        let selected = text[start..stop]
        offset = stop
        selected
    }

    private func requireRuneBoundary(index: Int64): Unit {
        if (index < text.size && (text[index] & 0xC0) == 0x80) {
            throw ParseError(ParseProblem.OutOfRange, index, "position splits a UTF-8 code point")
        }
    }

    /**
     * 逐字节跳过匹配前缀，不校验码点边界。判定函数抛错时保留已推进的位置。
     *
     * @param predicate 返回 true 时跳过当前字节的判定函数。
     */
    public func skipWhile(predicate: (Byte) -> Bool): Unit {
        while (!atEnd && predicate(text[offset])) { offset++ }
    }

    /**
     * 计算指定位置的行号和字节列号，仅 LF 换行，不改变游标。
     *
     * @param at 从零开始的绝对字节偏移，允许指向末尾。
     * @return 从 1 开始的行号和列号。
     * @throws ParseError 偏移为负或超过原文字节数。
     */
    public func lineColumn(at: Int64): (Int64, Int64) {
        if (at < 0 || at > text.size) {
            throw ParseError(ParseProblem.OutOfRange, at, "position outside input")
        }
        var line: Int64 = 1
        var column: Int64 = 1
        for (i in 0..at) {
            if (text[i] == 0x0A) {
                line++
                column = 1
            } else {
                column++
            }
        }
        (line, column)
    }
}
