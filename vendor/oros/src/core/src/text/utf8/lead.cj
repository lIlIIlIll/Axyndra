/*
 * The single UTF-8 lead-byte rule shared inside the Oros module.
 *
 * Both the WHATWG Server-Sent Events replacement decoder and the RFC 6455 text
 * validator need the same three facts about a non-ASCII lead byte: how many
 * bytes the sequence occupies, and which range its first continuation byte may
 * occupy. The range is what excludes overlong forms, the surrogate block and
 * values above U+10FFFF; every later continuation is plain 0x80..0xBF.
 *
 * The module-private package keeps that table from becoming public API. What
 * differs between the consumers is not the rule but what they do with a
 * rejection: the SSE decoder replaces the whole accepted prefix with U+FFFD and
 * reprocesses the offending byte, while the WebSocket validator fails the
 * message. Those policies stay in `oros.http.sse` and `oros.http`, so this file
 * contains no state machine and no replacement text.
 *
 * `oros.io` keeps its own copy: the frozen package graph makes `oros.text` a
 * sibling of `oros.io` rather than a dependency, and the I/O text layer's lead
 * width rule is already shared by its sync and async readers.
 */

protected package oros.text.utf8

/**
 * 限定通用 UTF-8 续字节范围的下端点。
 *
 * @return 允许的最小续字节 0x80。
 */
public let Utf8ContinuationLower: Byte = 0x80u8

/**
 * 限定通用 UTF-8 续字节范围的上端点。
 *
 * @return 允许的最大续字节 0xBF。
 */
public let Utf8ContinuationUpper: Byte = 0xbfu8

/**
 * 描述一个 UTF-8 首字节决定的序列宽度和首个续字节的允许范围。
 */
public struct Utf8LeadShape {
    /**
     * 记录整个序列所需的字节数。
     *
     * @return 非法首字节为 0，ASCII 为 1，其余合法首字节为 2 至 4。
     */
    public let width: Int64
    /**
     * 限定第一个续字节的最小取值。
     *
     * @return 包含的下界，仅宽度至少为 2 时有效。
     */
    public let lower: Byte
    /**
     * 限定第一个续字节的最大取值。
     *
     * @return 包含的上界，仅宽度至少为 2 时有效。
     */
    public let upper: Byte

    /**
     * 直接保存宽度和首个续字节范围，不检查组合是否合法。
     *
     * @param width 含首字节的序列总字节数。
     * @param lower 首个续字节的包含式下界。
     * @param upper 首个续字节的包含式上界。
     */
    public init(width: Int64, lower: Byte, upper: Byte) {
        this.width = width
        this.lower = lower
        this.upper = upper
    }
}

/**
 * 分类单个首字节，收紧首个续字节范围以排除过长编码、代理区及超过 U+10FFFF 的值。
 *
 * @param lead 可能位于 UTF-8 序列开头的字节。
 * @return 序列宽度和首个续字节的约束，非法首字节对应零宽度。
 */
public func utf8LeadShape(lead: Byte): Utf8LeadShape {
    if (lead <= 0x7fu8) { return Utf8LeadShape(1, Utf8ContinuationLower, Utf8ContinuationUpper) }
    if (lead >= 0xc2u8 && lead <= 0xdfu8) {
        return Utf8LeadShape(2, Utf8ContinuationLower, Utf8ContinuationUpper)
    }
    if (lead >= 0xe0u8 && lead <= 0xefu8) {
        /* 0xE0 must be followed by 0xA0..0xBF to forbid an overlong form. */
        let lower = if (lead == 0xe0u8) { 0xa0u8 } else { Utf8ContinuationLower }
        /* 0xED must be followed by 0x80..0x9F to forbid a surrogate. */
        let upper = if (lead == 0xedu8) { 0x9fu8 } else { Utf8ContinuationUpper }
        return Utf8LeadShape(3, lower, upper)
    }
    if (lead >= 0xf0u8 && lead <= 0xf4u8) {
        /* 0xF0 must be followed by 0x90..0xBF to forbid an overlong form. */
        let lower = if (lead == 0xf0u8) { 0x90u8 } else { Utf8ContinuationLower }
        /* 0xF4 must be followed by 0x80..0x8F to forbid above U+10FFFF. */
        let upper = if (lead == 0xf4u8) { 0x8fu8 } else { Utf8ContinuationUpper }
        return Utf8LeadShape(4, lower, upper)
    }
    /* 0x80..0xC1 and 0xF5..0xFF can never begin a sequence. */
    Utf8LeadShape(0, Utf8ContinuationLower, Utf8ContinuationUpper)
}
