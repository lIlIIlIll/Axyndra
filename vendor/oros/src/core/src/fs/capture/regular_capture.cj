// Capture bounded system configuration, not a general filesystem backend.
// DNS and TLS assign different meanings to an unavailable or changing file.
protected package oros.fs.capture

import std.fs.{File, FileInfo, FSException, OpenMode, Path}

/**
 * 表示一次有界普通文件读取的结果，只有 Captured 携带内容。
 */
public enum RegularFileCapture {
    /**
     * 读到与元数据大小相符的独立字节数组，不保证内容来自同一时刻。
     */
    | Captured(Array<Byte>)
    /**
     * 目标不是普通文件，例如目录、设备或命名管道。
     */
    | NotRegular
    /**
     * 元数据中的文件大小低于要求的最小字节数。
     */
    | TooSmall
    /**
     * 元数据中的文件大小超过允许的字节上限。
     */
    | TooLarge
    /**
     * 未读足预期字节数就遇到文件末尾。
     */
    | Truncated
    /**
     * 读足预期字节数后仍能读到额外字节。
     */
    | Grew
    /**
     * 查询元数据、打开、读取、探测或关闭时发生 FSException。
     */
    | Unreadable
}

/**
 * 先按元数据检查普通文件大小，再补齐短读并额外探测一字节；不提供原子快照。
 *
 * @param path 要读取的标准库文件路径。
 * @param minimumBytes 允许的最小字节数，含端点。
 * @param maximumBytes 允许的最大字节数，含端点。
 * @return 成功时持有独立字节数组，否则指明类型、大小、长度变化或访问错误。
 */
public func captureRegularFile(path: Path, minimumBytes: Int64, maximumBytes: Int64): RegularFileCapture {
    try {
        let info = FileInfo(path)
        if (!info.isRegular()) { return RegularFileCapture.NotRegular }
        let size = info.size
        if (size < minimumBytes) { return RegularFileCapture.TooSmall }
        if (size > maximumBytes) { return RegularFileCapture.TooLarge }
        let file = File(path, OpenMode.Read)
        try {
            let bytes = Array<Byte>(size, repeat: 0)
            var used: Int64 = 0
            while (used < size) {
                /*
                 * A short read is normal here, not an end of file: only a zero
                 * count means the file no longer holds the verified size.
                 */
                let count = file.read(bytes.slice(used, size - used))
                if (count <= 0) { return RegularFileCapture.Truncated }
                used += count
            }
            if (file.read(Array<Byte>(1, repeat: 0)) != 0) { return RegularFileCapture.Grew }
            RegularFileCapture.Captured(bytes)
        } finally {
            file.close()
        }
    } catch (_: FSException) {
        RegularFileCapture.Unreadable
    }
}
