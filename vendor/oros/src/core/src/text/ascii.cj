package oros.text

/**
 * 仅将 ASCII 大写字母转换为小写。
 *
 * @param value 待转换的单个字节。
 * @return 对应的小写字母字节，其他字节原样返回。
 */
public func asciiLower(value: Byte): Byte {
    if (value >= b'A' && value <= b'Z') { value + 32u8 } else { value }
}

// Canonical components must retain their original storage on a no-op.
/**
 * 仅将字符串中的 ASCII 大写字母转换为小写。
 *
 * @param text 待转换的 UTF-8 文本。
 * @return 转换后的字符串，无需转换时沿用原存储。
 */
protected func asciiLower(text: String): String {
    for (index in 0..text.size) {
        if (asciiLower(text[index]) != text[index]) { return text.toAsciiLower() }
    }
    text
}

/**
 * 仅将 ASCII 小写字母转换为大写。
 *
 * @param value 待转换的单个字节。
 * @return 对应的大写字母字节，其他字节原样返回。
 */
public func asciiUpper(value: Byte): Byte {
    if (value >= b'a' && value <= b'z') { value - 32u8 } else { value }
}

/**
 * 检查字节是否表示十进制数字。
 *
 * @param value 待检查的字节。
 * @return 属于 ASCII 字符 0 到 9 时为 true。
 */
public func isAsciiDigit(value: Byte): Bool { value >= b'0' && value <= b'9' }

/**
 * 检查字节是否为英文字母。
 *
 * @param value 待检查的字节。
 * @return 属于 ASCII 大写或小写字母时为 true。
 */
public func isAsciiLetter(value: Byte): Bool {
    (value >= b'a' && value <= b'z') || (value >= b'A' && value <= b'Z')
}

/**
 * 检查字节是否为英文字母或数字。
 *
 * @param value 待检查的字节。
 * @return 属于 ASCII 字母或十进制数字时为 true。
 */
public func isAsciiAlphanumeric(value: Byte): Bool { isAsciiDigit(value) || isAsciiLetter(value) }

/**
 * 解析一个不区分大小写的十六进制数字。
 *
 * @param value 待解析的 ASCII 字节。
 * @return 0 至 15 的数值，其他字节返回 None。
 */
public func asciiHexValue(value: Byte): Option<Int64> {
    if (isAsciiDigit(value)) { return Some(Int64(value - b'0')) }
    let lower = asciiLower(value)
    if (lower >= b'a' && lower <= b'f') { Some(Int64(lower - b'a') + 10) } else { None }
}

/**
 * 逐字节比较文本，只忽略 ASCII 字母的大小写。
 *
 * @param left 左侧 UTF-8 文本。
 * @param right 右侧 UTF-8 文本。
 * @return 字节数相同且按上述规则逐字节相等时为 true。
 */
public func asciiCaseEquals(left: String, right: String): Bool {
    left.size == right.size && matchesAsciiAt(left, 0, right)
}

/**
 * 直接比较原文的半开字节区间，只忽略 ASCII 字母大小写，不创建子串。
 *
 * @param text 包含待比较范围的原文。
 * @param start 包含在内的起始字节偏移。
 * @param end 不包含在内的结束字节偏移。
 * @param literal 与区间内容比较的完整文本。
 * @return 区间与目标等长且折叠后相等时为 true。
 * @throws IndexOutOfBoundsException 起点为负、终点小于起点或终点超过原文字节数。
 */
public func asciiCaseEquals(text: String, start: Int64, end: Int64, literal: String): Bool {
    if (start < 0 || end < start || end > text.size) {
        throw IndexOutOfBoundsException("ASCII comparison range outside text")
    }
    end - start == literal.size && matchesAsciiAt(text, start, literal)
}

/**
 * 按字节检查前缀，只忽略 ASCII 字母的大小写。
 *
 * @param text 待检查的文本。
 * @param prefix 待匹配的前缀。
 * @return 前缀匹配时为 true，空前缀始终匹配。
 */
public func asciiCasePrefix(text: String, prefix: String): Bool {
    prefix.size <= text.size && matchesAsciiAt(text, 0, prefix)
}

private func matchesAsciiAt(text: String, start: Int64, literal: String): Bool {
    for (index in 0..literal.size) {
        let a = text[start + index]
        let b = literal[index]
        if (a != b && asciiLower(a) != asciiLower(b)) { return false }
    }
    true
}
