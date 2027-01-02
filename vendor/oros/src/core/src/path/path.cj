package oros.path

import std.collection.ArrayList

/**
 * 保留原始拼写的 POSIX 词法路径，仅以 `/` 分隔。反斜杠、冒号、波浪号和通配符按普通字符处理，不访问文件系统或解析符号链接。
 */
public struct Path <: Equatable<Path> & Hashable & ToString {
    private let text: String

    /**
     * 保存原始路径，包括重复和末尾分隔符。
     *
     * @param text 允许为空的路径文本。
     * @throws IllegalArgumentException 文本含 NUL 字符。
     */
    public init(text: String) {
        /* A C string boundary would truncate here; refuse instead. */
        if (text.contains("\u{0}")) {
            throw IllegalArgumentException("Path must not contain a NUL character")
        }
        this.text = text
    }

    /**
     * 还原未自动规范化的路径。
     *
     * @return 构造时保存的完整文本。
     */
    public func toString(): String { text }

    /**
     * 逐字比较路径，不折叠分隔符或点分量。
     *
     * @param other 另一条词法路径。
     * @return 原始文本完全一致时为 true。
     */
    public operator func ==(other: Path): Bool { text == other.text }

    /**
     * 按原始文本计算哈希。
     *
     * @return 与逐字相等规则一致的哈希值。
     */
    public func hashCode(): Int64 { text.hashCode() }

    /**
     * 判断路径是否从根开始。
     *
     * @return 文本以 `/` 开头时为 true。
     */
    public func isAbsolute(): Bool { text.startsWith("/") }

    /**
     * 拼接路径，不做规范化或目录约束检查，`..` 可能越出基路径。
     *
     * @param other 绝对路径直接替换基路径，相对路径按需补一个分隔符后追加。
     * @return 拼接结果，任一操作数为空时取另一项。
     */
    public func join(other: Path): Path {
        if (other.isAbsolute()) { return other }
        if (other.text.isEmpty()) { return this }
        if (text.isEmpty()) { return other }
        if (text.endsWith("/")) { return Path(text + other.text) }
        Path(text + "/" + other.text)
    }

    /**
     * 去掉末尾分隔符、最后一个分量和它前面的分隔符串，保留根前缀且不解析点分量。
     *
     * @return 空路径或纯根返回 None，单分量相对路径的父路径为空路径，其余返回词法父路径。
     */
    public prop parent: Option<Path> {
        get() {
            if (text.isEmpty() || isAllSeparators(text)) { return None }
            let trimmed = trimEndSlash(text)
            if (trimmed.isEmpty()) { return None }
            let cut = match (trimmed.lastIndexOf("/")) {
                case Some(index) => index
                case None => -1
            }
            if (cut < 0) { return Some(Path("")) }
            var end = cut
            while (end > 0 && trimmed[end - 1] == 0x2f) { end-- }
            if (end == 0) {
                /* Absolute: keep the original all-leading-slash root prefix. */
                var root: Int64 = 0
                while (root < text.size && text[root] == 0x2f) { root++ }
                return Some(Path(text[0..root]))
            }
            Some(Path(trimmed[0..end]))
        }
    }

    /**
     * 忽略末尾分隔符，读取最后一个普通分量。
     *
     * @return 末分量的原文；空路径、纯根或末分量为 `.`、`..` 时为 None。
     */
    public prop fileName: Option<String> {
        get() {
            if (text.isEmpty() || isAllSeparators(text)) { return None }
            let trimmed = trimEndSlash(text)
            if (trimmed.isEmpty()) { return None }
            let cut = match (trimmed.lastIndexOf("/")) {
                case Some(index) => index
                case None => -1
            }
            let name = if (cut < 0) { trimmed } else { trimmed[(cut + 1)..] }
            if (name == "." || name == "..") { None } else { Some(name) }
        }
    }

    /**
     * 合并分隔符、去掉末尾斜杠和 `.`，用 `..` 抵消前一普通分量。相对路径保留无法抵消的 `..`，绝对路径不会越过根。
     *
     * @return 规范化路径；空输入仍为空，非空路径消尽后为 `.` 或 `/`。
     */
    public func normalize(): Path {
        if (text.isEmpty()) { return this }
        let absolute = isAbsolute()
        let parts = ArrayList<String>()
        var start: Int64 = 0
        while (start <= text.size) {
            var stop = start
            while (stop < text.size && text[stop] != 0x2f) { stop++ }
            let part = text[start..stop]
            if (part == "..") {
                if (!parts.isEmpty() && parts[parts.size - 1] != "..") {
                    parts.remove(at: parts.size - 1)
                } else if (!absolute) {
                    parts.add(part)
                }
            } else if (!part.isEmpty() && part != ".") {
                parts.add(part)
            }
            start = stop + 1
        }
        if (parts.isEmpty()) { return Path(if (absolute) { "/" } else { "." }) }
        let out = StringBuilder()
        if (absolute) { out.append("/") }
        for (i in 0..parts.size) {
            if (i > 0) { out.append("/") }
            out.append(parts[i])
        }
        Path(out.toString())
    }

    private static func isAllSeparators(value: String): Bool {
        if (value.isEmpty()) { return false }
        for (i in 0..value.size) {
            if (value[i] != 0x2f) { return false }
        }
        true
    }

    private static func trimEndSlash(value: String): String {
        var end = value.size
        while (end > 0 && value[end - 1] == 0x2f) { end-- }
        value[0..end]
    }
}
