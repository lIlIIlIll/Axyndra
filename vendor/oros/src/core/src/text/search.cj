package oros.text

import std.unicode.*

/**
 * 可复用的不可变子串查询，按双方转小写后的结果匹配，不进行 Unicode 规范化。
 */
public struct CaseInsensitiveQuery {
    private let needle: String
    private let ascii: Bool

    /**
     * 预先保存查询串的小写形式。
     *
     * @param needle 要查找的子串，允许为空。
     */
    public init(needle: String) {
        this.needle = needle.toLower()
        this.ascii = isAscii(this.needle)
    }

    /**
     * 判断小写化后的文本是否包含小写化后的查询串。
     *
     * @param text 待搜索的原文。
     * @return 包含时为 true，空查询串始终匹配。
     */
    public func matches(text: String): Bool {
        if (needle.isEmpty()) { return true }
        if (isAscii(text)) {
            if (!ascii) { return false }
            if (text.size < needle.size) { return false }
            let last = text.size - needle.size
            var start: Int64 = 0
            while (start <= last) {
                if (asciiCaseEquals(text, start, start + needle.size, needle)) { return true }
                start++
            }
            false
        } else {
            text.toLower().contains(needle)
        }
    }
}
