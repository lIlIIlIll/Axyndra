package oros.encoding

import oros.bytes.ByteView
import oros.text.{Utf8Step, scanUtf8}

/**
 * 串行增量解码 UTF-8，每个非法字节替换为一个 U+FFFD；仅复制需跨块保留的未完成前缀。
 */
public class Utf8ReplacementDecoder {
    private let tail = Array<Byte>(4, repeat: 0)
    private var held: Int64 = 0

    /**
     * 创建尚无待续字节的解码器。
     */
    public init() {}

    /**
     * 继续解码当前段，空块不会结束该段。
     *
     * @param chunk 本次借用的字节块，调用后无需继续保留。
     * @return 本次可确定的文本，末尾未完成前缀留到下次处理。
     * @throws IllegalArgumentException 输出超过 SDK 字符串容量，原有待续状态不变。
     */
    public func feed(chunk: ByteView): String {
        let length = chunk.size
        if (length == 0) { return "" }
        // Keep the default small builder for fragments; cap eager allocation for large streams.
        let output = if (length <= 16) { StringBuilder() } else { StringBuilder(min(length, 4096) + held) }
        var size: Int64 = 0
        var offset: Int64 = 0
        if (held > 0) {
            // Only append beyond the committed prefix until output succeeds.
            let added = min(4 - held, length)
            chunk.slice(0, added).copyTo(tail, destinationOffset: held)
            match (scanUtf8(ByteView(tail).slice(0, held + added))) {
                case Utf8Step.NeedMore =>
                    held += added
                    return ""
                case Utf8Step.Invalid(_) =>
                    // Every held byte after the lead is a lone continuation.
                    for (_ in 0..held) { output.append(r'\u{fffd}') }
                    size = held * 3
                case Utf8Step.Scalar(value, width) =>
                    output.append(value)
                    size = width
                    offset = width - held
            }
        }
        while (offset < length) {
            let lead = chunk[offset]
            if (lead < 0x80) {
                size = checkedOutputSize(size, 1)
                output.append(Rune(UInt32(lead)))
                offset++
                continue
            }
            match (scanUtf8(chunk, from: offset)) {
                case Utf8Step.NeedMore => break
                case Utf8Step.Invalid(_) =>
                    size = checkedOutputSize(size, 3)
                    output.append(r'\u{fffd}')
                    offset++
                case Utf8Step.Scalar(value, width) =>
                    size = checkedOutputSize(size, width)
                    output.append(value)
                    offset += width
            }
        }
        let result = output.toString()
        held = length - offset
        if (held > 0) { chunk.slice(offset, held).copyTo(tail) }
        result
    }

    /**
     * 结束当前段并清空待续状态，下次可开始新段。
     *
     * @return 有未完成前缀时仅返回一个 U+FFFD，否则返回空串。
     */
    public func finish(): String {
        if (held == 0) { return "" }
        held = 0
        "\u{fffd}"
    }
}

func checkedOutputSize(size: Int64, width: Int64): Int64 {
    if (size > Int64(UInt32.Max) - width) { throw IllegalArgumentException("Decoded UTF-8 exceeds String capacity") }
    size + width
}
