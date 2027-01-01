package oros.io

import oros.bytes.ByteView

/*
 * Writes text to any `Writer` as UTF-8. It keeps no byte buffer of its own: the
 * string's existing UTF-8 representation goes to `writeAll`, and a single Rune
 * uses at most four bytes of per-instance scratch space.
 *
 * I/O failures fault the instance; `flush` still runs so accepted bytes are not
 * abandoned. Closing is valid in every state.
 */
/**
 * 同步UTF-8 整写器，以目标已接受的字节计进度，不跨调用暂存文本。文本传输发生 I/O 失败后，后续文本操作报 Faulted。
 */
public class Utf8Writer <: Flusher & Resource {
    private let output: Writer
    private let lowerFlusher: Option<Flusher>
    private let lowerResource: Option<Resource>

    private let leaveOpen: Bool
    private let scratch = Array<Byte>(4, repeat: 0)
    private var closed = false
    private var faulted = false

    /**
     * 把文本编码到指定字节输出，自动续写下层接受后的剩余部分。
     *
     * @param output 接收 UTF-8 编码字节的下层输出。
     * @param leaveOpen 是否在本层终结后保留下层，默认为 true；为 false 时向具备对应能力的下层传播终结。
     */
    public init(output: Writer, leaveOpen!: Bool = true) {
        this.output = output
        /* `as` yields Option; `as?` would nest a second Option. */
        this.lowerFlusher = match (output as Flusher) {
            case Some(lower) => Some(lower)
            case None => None
        }
        this.lowerResource = match (output as Resource) {
            case Some(lower) => Some(lower)
            case None => None
        }
        this.leaveOpen = leaveOpen
    }

    /**
     * 检查本层是否已关闭，不查询下层状态。
     *
     * @return 本层已标记关闭时为真，不能据此判定下层是否也已关闭。
     */
    public func isClosed(): Bool { closed }

    /**
     * 关闭本层前尝试刷新，即使刷新失败仍尝试释放。重复关闭无操作。仅在 leaveOpen 为 false 且下层具备对应资源能力时关闭下层。
     *
     * @throws IOException 刷新或下层关闭失败；两者均失败时按顺序保留原因，关闭进度为零。
     */
    public func close(): Unit {
        if (closed) { return }
        var flushFailure: Option<IOException> = None
        var releaseFailure: Option<IOException> = None
        var programFailure: Option<Exception> = None
        var fatalFailure: Option<Error> = None

        try { flush() }
        catch (error: IOException) { flushFailure = Some(error) }
        catch (error: Exception) { programFailure = Some(error) }
        catch (error: Error) { fatalFailure = Some(error) }

        closed = true
        if (!leaveOpen) {
            if (let Some(resource) <- lowerResource) {
                try { resource.close() }
                catch (error: IOException) { releaseFailure = Some(error) }
                catch (error: Exception) {
                    if (programFailure.isNone() && fatalFailure.isNone()) { programFailure = Some(error) }
                }
                catch (error: Error) {
                    if (programFailure.isNone() && fatalFailure.isNone()) { fatalFailure = Some(error) }
                }
            }
        }

        if (let Some(error) <- programFailure) { throw error }
        if (let Some(error) <- fatalFailure) { throw error }
        if (let Some(error) <- flushFailure) {
            if (let Some(release) <- releaseFailure) {
                throw IOException(error.kind, 0, nativeStatus: error.nativeStatus, causes: [error, release])
            }
            throw IOException(error.kind, 0, nativeStatus: error.nativeStatus, causes: [error])
        }
        if (let Some(error) <- releaseFailure) {
            throw IOException(error.kind, 0, nativeStatus: error.nativeStatus, causes: [error])
        }
    }

    /* Valid while faulted: accepted bytes still belong to the lower layer. */
    /**
     * 请求支持刷新的下层刷新，即使文本写入已进入 Faulted 也可调用。
     *
     * @throws IOException 文本层关闭或下层刷新失败，文本层进度为零。
     */
    public func flush(): Unit {
        if (closed) { throw IOException(IOErrorKind.Closed, "Text writer is closed") }
        if (let Some(lower) <- lowerFlusher) {
            try { lower.flush() } catch (error: IOException) {
                faulted = true
                throw IOException(error.kind, 0, nativeStatus: error.nativeStatus, causes: [error])
            }
        }
    }

    /**
     * 按 UTF-8 整写字符串，不追加换行。
     *
     * @param text 按原样编码的正文，允许空串。
     * @throws IOException 已关闭、文本层已故障、下层写入失败或零进展；transferred 为本次累计接受的 UTF-8 字节数。
     * @throws IllegalStateException 下层返回无效的传输计数或失败进度。
     */
    public func write(text: String): Unit { writeBytes(ByteView(text)) }

    /**
     * 把单个码点编码为一至四个 UTF-8 字节并整写。
     *
     * @param value 待编码的 Unicode 码点。
     * @throws IOException 已关闭、文本层已故障、下层写入失败或零进展；transferred 为本次累计接受的 UTF-8 字节数。
     * @throws IllegalStateException 下层返回无效的传输计数或失败进度。
     */
    public func writeRune(value: Rune): Unit {
        let size = encodeRuneInto(value, scratch)
        writeBytes(ByteView(scratch).slice(0, size))
    }

    /**
     * 先整写正文，再追加一个 LF；换行写入失败时进度仍包含已接受的正文。
     *
     * @param text 按原样编码的正文，允许空串。
     * @throws IOException 已关闭、文本层已故障、下层写入失败或零进展；transferred 为本次累计接受的 UTF-8 字节数。
     * @throws IllegalStateException 下层返回无效的传输计数或失败进度。
     */
    public func writeLine(text: String): Unit {
        let body = ByteView(text)
        writeBytes(body)
        try { writeBytes(ByteView("\n")) } catch (error: IOException) {
            if (body.size == 0) { throw error }
            throw IOException(error.kind, body.size + error.transferred,
                nativeStatus: error.nativeStatus, causes: [error])
        }
    }

    /*
     * Whole-text write. On failure the error keeps the bytes this call already
     * accepted; the body-then-LF case in `writeLine` relies on the same counting.
     */
    private func writeBytes(bytes: ByteView): Unit {
        if (closed) { throw IOException(IOErrorKind.Closed, "Text writer is closed") }
        if (faulted) { throw IOException(IOErrorKind.Faulted, "Text writer already failed") }
        try {
            writeAll(bytes, to: output)
        } catch (e: IOException) {
            faulted = true
            throw e
        }
    }
}
