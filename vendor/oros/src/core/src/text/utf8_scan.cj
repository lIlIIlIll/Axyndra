package oros.text

import oros.bytes.ByteView
import oros.text.utf8.{utf8LeadShape, Utf8ContinuationLower, Utf8ContinuationUpper}

/**
 * 查看一个 UTF-8 序列时可能得到的完整码点、不完整前缀或非法序列。
 */
public enum Utf8Step {
    /**
     * 已解码的 Unicode 标量及其占用的字节数。
     */
    | Scalar(Rune, Int64)
    /**
     * 剩余字节为空或仍可能组成合法序列，需要更多输入。
     */
    | NeedMore
    /**
     * 已知序列无效；携带首字节要求的宽度，非法首字节记为 1，该值不是建议跳过的距离。
     */
    | Invalid(Int64)
}

/**
 * 从指定位置查看至多四个借用字节，不消费输入。
 *
 * @param source 提供 UTF-8 字节的视图。
 * @param from 起始字节偏移，默认 0，允许等于视图长度。
 * @return 完整标量、需要更多字节或非法序列的分类结果，空尾部返回 NeedMore。
 * @throws IndexOutOfBoundsException 偏移为负或超过视图长度。
 */
public func scanUtf8(source: ByteView, from!: Int64 = 0): Utf8Step {
    let end = source.size
    if (from < 0 || from > end) { throw IndexOutOfBoundsException() }
    if (from == end) { return Utf8Step.NeedMore }
    let lead = source[from]
    if (lead < 0x80) { return Utf8Step.Scalar(Rune(UInt32(lead)), 1) }
    let shape = utf8LeadShape(lead)
    if (shape.width == 0) { return Utf8Step.Invalid(1) }
    var code = UInt32(lead) & (0x7fu32 >> shape.width)
    for (i in 1..shape.width) {
        if (i >= end - from) { return Utf8Step.NeedMore }
        let byte = source[from + i]
        let low = if (i == 1) { shape.lower } else { Utf8ContinuationLower }
        let high = if (i == 1) { shape.upper } else { Utf8ContinuationUpper }
        if (byte < low || byte > high) { return Utf8Step.Invalid(shape.width) }
        code = (code << 6) | UInt32(byte & 0x3f)
    }
    Utf8Step.Scalar(Rune(code), shape.width)
}
