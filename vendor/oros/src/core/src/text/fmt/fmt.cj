package oros.text.fmt

import oros.text.runeCount
import std.collection.{ArrayList, HashMap}

/*
 * Formatting is a pure function of its inputs: no writer, no global state, no
 * locale lookup. A caller that wants output collects the returned `String`.
 */

/**
 * 固定宽度字段内原文的对齐方式。
 */
public enum Align {
    /**
     * 原文靠左，在右侧填充。
     */
    | Left
    /**
     * 原文靠右，在左侧填充。
     */
    | Right
}

/**
 * 字段宽度、数字格式参数或模板占位符不合法时报告的异常。
 */
public class FormatWidthError <: Exception {
    /**
     * 记录格式化失败的原因。
     *
     * @param message 供调用方诊断的错误说明。
     */
    public init(message: String) { super(message) }
}

/**
 * 按 Unicode 码点数补齐到固定宽度，不按字节或显示列计数，不截断原文。
 *
 * @param text 要对齐的文本。
 * @param width 非负目标码点数。
 * @param align 原文的对齐方向，默认靠左。
 * @param fill 单个 ASCII 填充字节，默认为空格。
 * @return 补齐后的文本，宽度已满足时返回原文。
 * @throws FormatWidthError 宽度为负、原文过宽或填充字节不是 ASCII。
 */
public func pad(text: String, width: Int64, align!: Align = Align.Left, fill!: Byte = 0x20): String {
    if (width < 0) { throw FormatWidthError("negative width") }
    if (fill >= 0x80) { throw FormatWidthError("fill byte must be ASCII") }
    let current = runeCount(text)
    if (current > width) {
        throw FormatWidthError("text of ${current} runes exceeds width ${width}")
    }
    let padding = width - current
    if (padding == 0) { return text }
    let fillBytes = Array<Byte>(padding, repeat: fill)
    let filler = String.fromUtf8(fillBytes)
    match (align) {
        case Align.Left => text + filler
        case Align.Right => filler + text
    }
}

/**
 * 按指定进制输出无符号数，不足最小宽度时在左侧补零。
 *
 * @param value 待格式化的无符号整数。
 * @param radix 进制，2 至 36，默认 10。
 * @param width 最少输出位数，默认 0。
 * @return 不带前缀的小写数字文本，超出宽度时保留全部位。
 * @throws FormatWidthError 进制越界或宽度为负。
 */
public func unsigned(value: UInt64, radix!: Int64 = 10, width!: Int64 = 0): String {
    if (radix < 2 || radix > 36) { throw FormatWidthError("radix must be 2..36") }
    if (width < 0) { throw FormatWidthError("negative width") }
    let alphabet = "0123456789abcdefghijklmnopqrstuvwxyz"
    let base = UInt64(radix)
    var count: Int64 = 1
    var remaining = value
    while (remaining >= base) {
        remaining /= base
        count++
    }
    let out = Array<Byte>(maxInt(width, count), repeat: b'0')
    remaining = value
    var i = out.size
    while (remaining != 0) {
        i--
        out[i] = alphabet[Int64(remaining % base)]
        remaining /= base
    }
    String.fromUtf8(out)
}

/**
 * 按指定进制输出有符号整数，负数在负号之后补零。
 *
 * @param value 待格式化的整数，包括 Int64 最小值。
 * @param radix 进制，2 至 36，默认 10。
 * @param width 包含负号的最小宽度，默认 0。
 * @return 使用小写字母的完整数字文本，非负数不带正号。
 * @throws FormatWidthError 进制越界或宽度为负。
 */
public func signed(value: Int64, radix!: Int64 = 10, width!: Int64 = 0): String {
    if (width < 0) { throw FormatWidthError("negative width") }
    if (value >= 0) { return unsigned(UInt64(value), radix: radix, width: width) }
    let magnitude = if (value == Int64.Min) { UInt64(Int64.Max) + 1 } else { UInt64(-value) }
    /* Pad the magnitude, then prepend the sign: `00-42` would not parse. */
    let digits = unsigned(magnitude, radix: radix, width: maxInt(width - 1, 1))
    "-" + digits
}

/**
 * 按十进制定点数输出整数除以缩放因子的结果，多余小数向零截断，负输入保留负号。
 *
 * @param value 已缩放的有符号整数。
 * @param scale 十的 k 次幂，k 为 0 至 18。
 * @param decimals 保留的小数位数，默认 2，须在 0 至 k 之间。
 * @return 固定小数位的文本，零位时不含小数点。
 * @throws FormatWidthError 缩放因子无效或小数位数越界。
 */
public func fixed(value: Int64, scale: Int64, decimals!: Int64 = 2): String {
    let power = powerOfTen(scale)
    if (power < 0 || decimals < 0 || decimals > power) {
        throw FormatWidthError("scale must be 10^k (k<=18) and decimals <= k")
    }
    let negative = value < 0
    let magnitude = if (value == Int64.Min) { UInt64(Int64.Max) + 1 } else { UInt64(if (negative) { -value } else { value }) }
    let scaleBits = UInt64(scale)
    let whole = magnitude / scaleBits
    var remainder = magnitude % scaleBits
    let head = unsigned(whole, width: 1)
    if (decimals == 0) { return if (negative) { "-" + head } else { head } }
    let digits = ArrayList<String>()
    for (_ in 0..decimals) {
        /* remainder < 10^k and 10^k <= 1e18, so this cannot overflow. */
        remainder = remainder * 10
        let digit = remainder / scaleBits
        digits.add(unsigned(digit, width: 1))
        remainder = remainder % scaleBits
    }
    let builder = StringBuilder()
    if (negative) { builder.append("-") }
    builder.append(head)
    builder.append(".")
    for (d in digits) { builder.append(d) }
    builder.toString()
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

func maxInt(left: Int64, right: Int64): Int64 { if (left > right) { left } else { right } }

/**
 * 用显式映射一次性替换 `{name}`，不读取环境变量，也不递归解析替换值。
 *
 * @param source 含占位符的模板原文。
 * @param values 从占位符名称到替换文本的映射。
 * @return 替换全部占位符后的文本。
 * @throws FormatWidthError 左花括号未闭合或映射中没有对应名称。
 */
public func template(source: String, values: HashMap<String, String>): String {
    let builder = StringBuilder()
    var index = 0
    while (index < source.size) {
        let ch = source[index]
        if (ch != 0x7B) {
            /* Copy the literal run up to the next placeholder: one byte at a
             * time would cut a multi-byte character in half. */
            let start = index
            while (index < source.size && source[index] != 0x7B) { index++ }
            builder.append(source[start..index])
            continue
        }
        let close = findClose(source, index + 1)
        if (close < 0) { throw FormatWidthError("unclosed placeholder at ${index}") }
        let name = source[index + 1..close]
        match (values.get(name)) {
            case Some(replacement) => builder.append(replacement)
            case None => throw FormatWidthError("unknown placeholder ${name}")
        }
        index = close + 1
    }
    builder.toString()
}

func findClose(source: String, from: Int64): Int64 {
    var index = from
    while (index < source.size) {
        if (source[index] == 0x7D) { return index }
        index++
    }
    -1
}

/**
 * 按原顺序拼接文本，仅在相邻项之间插入分隔符。
 *
 * @param items 不额外引用或转义的文本数组。
 * @param separator 项间分隔文本，默认为逗号和一个空格。
 * @return 拼接后的字符串，空数组对应空串。
 */
public func join(items: Array<String>, separator!: String = ", "): String {
    let builder = StringBuilder()
    for (i in 0..items.size) {
        if (i > 0) { builder.append(separator) }
        builder.append(items[i])
    }
    builder.toString()
}
