/* Adapted from Wirestack src/http/body.cj at d496a242 (Apache-2.0).
 * Oros uses the selected file root and explicitly scopes borrowed attempts. */
package oros.http

import oros.io.{DirectLimitedReader, DirectReader, IOErrorKind, IOException, IOOptions}
import oros.time.Clock

/**
 * 以借用根目录下的普通文件构造可重放正文。须保持根目录打开和文件内容稳定，长度相同不代表内容相同。获取、读取及关闭可能等待 I/O，应在 spawnScoped 内使用。
 */
public class HttpFileBody {
    private let root: HttpFileRoot
    private let path: String
    private let maximum: Int64
    /**
     * 记录构造时确认的文件长度，单位为字节。
     * @return 构造时确认的文件长度，单位为字节。
     */
    public let length: Int64

    /**
     * 打开并关闭一次文件以确定长度，不读取内容。
     * @param root 借用的文件根能力。
     * @param path 安全的根相对路径。
     * @param maximumBytes 允许的最大文件字节数。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @throws IllegalArgumentException 字节上限为负。
     * @throws HttpFileException 路径不安全、文件超限或根拒绝访问。
     * @throws IOException 获取或关闭失败。
     */
    public init(root: HttpFileRoot, path: String, maximumBytes!: Int64, options!: IOOptions = IOOptions()) {
        if (maximumBytes < 0) { throw IllegalArgumentException("Negative HTTP file body bound") }
        validateRelativePath(path)
        let file = openBoundedFile(root, path, maximumBytes, options)
        file.content.close(options: IOOptions())
        this.root = root
        this.path = path
        maximum = maximumBytes
        length = file.length
    }

    /**
     * 重新打开并核对长度，读取最多交付声明的字节数。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @return 游标独立、须由调用方关闭的流。
     * @throws HttpFileException 文件超限或根拒绝访问。
     * @throws IOException 长度在上限内发生变化时报 InvalidData(0)，打开失败也会抛出。
     */
    public func open(options!: IOOptions = IOOptions()): HttpFileStream {
        let file = openBoundedFile(root, path, maximum, options)
        var transferred = false
        try {
            if (file.length != length) { throw IOException(IOErrorKind.InvalidData, "File length changed") }
            let stream = HttpFileBodyStream(file.content, length)
            transferred = true
            stream
        } finally {
            // Preserve the original refusal or allocation failure.
            if (!transferred) { let _ = captureHttpRetirementFailure({ => file.content.close(options: IOOptions()) }) }
        }
    }

    /**
     * 同步顺序借用可重放正文，每次尝试先退役前一读取端再按给定预算打开文件；正文和读取端都不得逃逸。
     * @param use 同步使用正文的回调，异常原样传播。
     * @param options 每次打开文件的 I/O 预算，默认 IOOptions()。
     * @throws HttpFileException 打开文件遭拒或文件超限。
     * @throws IOException 长度变化或文件操作失败。
     */
    public func withBody(use: (Http1MessageBody) -> Unit, options!: IOOptions = IOOptions()): Unit {
        let attempts = FileBodyAttempts(this, options)
        var completed = false
        try {
            use(Http1MessageBody(Some(length), attempts.next, ownership: HttpBodyOwnership.Replayable))
            completed = true
        } finally {
            let cleanup = captureHttpRetirementFailure(attempts.finish)
            if (completed && let Some(raise) <- cleanup) { raise() }
        }
    }
}

private func openBoundedFile(root: HttpFileRoot, path: String, maximum: Int64, options: IOOptions): HttpFileReader {
    let file = root.openRead(path, maximum, options: options)
    if (file.length <= maximum) { return file }
    let _ = captureHttpRetirementFailure({ => file.content.close(options: IOOptions()) })
    throw HttpFileException(HttpFileErrorCode.TooLarge, "File exceeds bound")
}

private class FileBodyAttempts {
    private let file: HttpFileBody
    private let options: IOOptions
    private var active: ?HttpFileStream = None
    private var sealed = false

    init(file: HttpFileBody, options: IOOptions) { this.file = file; this.options = options }

    func next(): DirectReader {
        if (sealed) { throw IllegalStateException("HTTP file replay is no longer active") }
        sealed = true
        closeActive()
        // A failed acquisition transferred nothing. The next explicit
        // attempt may retry; a failure to retire the previous stream may not.
        try {
            let stream = file.open(options: options)
            active = Some(stream)
            stream
        } finally { sealed = false }
    }

    func finish(): Unit { sealed = true; closeActive() }

    private func closeActive(): Unit {
        if (let Some(stream) <- active) {
            active = None
            stream.close(options: IOOptions())
        }
    }
}

private class HttpFileBodyStream <: HttpFileStream {
    private let file: HttpFileStream
    private let reader: DirectLimitedReader<HttpFileStream>

    init(file: HttpFileStream, length: Int64) {
        this.file = file
        reader = DirectLimitedReader<HttpFileStream>(file, length)
    }

    public prop clock: Clock { get() { reader.clock } }
    public func read(destination: Array<Byte>, options!: IOOptions): Int64 {
        options.checkClock(clock)
        if (file.isClosed()) { throw IOException(IOErrorKind.Closed, 0) }
        reader.read(destination, options: options)
    }
    public func close(options!: IOOptions): Unit { file.close(options: options) }
    public func abort(): Unit { file.abort() }
    public func isClosed(): Bool { file.isClosed() }
}
