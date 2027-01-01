/* Adapted from the yjson number-literal validator at
 * 419990fa8978f45ae2537c06b598bccb61e960e0 (Apache-2.0). */
protected package oros.serialization.number_lexing

/**
 * 逐字节扫描十进制数字时，对当前字节的处理决定。
 */
public enum NumberStep {
    /**
     * 接受当前字节，调用方可移到下一字节。
     */
    | Accepted
    /**
     * 数字已经完整，当前字节留给外层语法判断是否为合法分隔符。
     */
    | End
    /**
     * 字节不符合当前位置的数字语法，例如整数部分的前导零后又出现数字。
     */
    | Invalid
}

/**
 * 按 JSON 语法识别整数、小数和指数。只在接受字节时推进状态。
 */
public struct NumberSyntax {
    private static const Start: Int64 = 0
    private static const Signed: Int64 = 1
    private static const Zero: Int64 = 2
    private static const Integer: Int64 = 3
    private static const Dot: Int64 = 4
    private static const Fraction: Int64 = 5
    private static const Exponent: Int64 = 6
    private static const ExponentSign: Int64 = 7
    private static const ExponentDigits: Int64 = 8

    private var state: Int64 = Start

    /**
     * 从尚未读取符号或首位数字的状态开始。
     */
    public init() {}

    /**
     * 判断输入能否恰好在此结束。
     * @return 已读到完整数字时为真；空输入、孤立负号、小数点或指数后缺数字时为假。
     */
    public prop isComplete: Bool {
        get() { state == Zero || state == Integer || state == Fraction || state == ExponentDigits }
    }

    /**
     * 试读一个字节，不跳过空白。遇到 End 或 Invalid 时不消费该字节。
     * @param byte 待判定的 ASCII 字节。
     * @return 接受并推进、数字结束或语法错误的判定。
     */
    public mut func accept(byte: Byte): NumberStep {
        let digit = byte >= b'0' && byte <= b'9'
        match {
            case state == Start || state == Signed =>
                if (digit) { state = if (byte == b'0') { Zero } else { Integer } }
                else if (state == Start && byte == b'-') { state = Signed }
                else { return NumberStep.Invalid }
            case state == Zero || state == Integer =>
                if (digit) {
                    if (state == Zero) { return NumberStep.Invalid }
                } else if (byte == b'.') { state = Dot }
                else if (byte == b'e' || byte == b'E') { state = Exponent }
                else { return NumberStep.End }
            case state == Dot =>
                if (!digit) { return NumberStep.Invalid }
                state = Fraction
            case state == Fraction =>
                if (byte == b'e' || byte == b'E') { state = Exponent }
                else if (!digit) { return NumberStep.End }
            case state == Exponent || state == ExponentSign =>
                if (digit) { state = ExponentDigits }
                else if (state == Exponent && (byte == b'+' || byte == b'-')) { state = ExponentSign }
                else { return NumberStep.Invalid }
            case _ =>
                if (!digit) { return NumberStep.End }
        }
        NumberStep.Accepted
    }
}

/**
 * 检查整个字符串是否只含一个完整的 JSON 数字。
 * @param text 不带前后分隔符的候选文本。
 * @return 全部字节被接受且最终状态完整时为真。
 */
public func isNumberLiteral(text: String): Bool {
    var syntax = NumberSyntax()
    for (offset in 0..text.size) {
        match (syntax.accept(text[offset])) {
            case NumberStep.Accepted => ()
            case _ => return false
        }
    }
    syntax.isComplete
}

/**
 * 计算整数按十进制直接写出所需的字节数。
 * @param value 待写出的有符号整数。
 * @return 数字位数加可选负号的长度，零占一字节。
 */
public func int64LiteralBytes(value: Int64): Int64 {
    var remaining = value
    var width: Int64 = if (value < 0) { 2 } else { 1 }
    while (remaining <= -10 || remaining >= 10) {
        width++
        remaining /= 10
    }
    width
}
