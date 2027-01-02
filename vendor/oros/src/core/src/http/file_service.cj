/*
 * Bounded file download/upload handler for `Http1ServerConnection`.
 *
 * Adapted from Wirestack `src/http/file_handler.cj` at commit
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; see
 * THIRD_PARTY_NOTICES.md and docs/oros/wirestack-http1.md).
 *
 * Changed for Oros: the package is `oros.http`; Wirestack called its native
 * `http_files` shim directly, which would have made every HTTP build carry that
 * archive. Here the handler talks to an injected `HttpFileRoot`, so the HTTP
 * core stays pure and a Linux application selects the native filesystem root
 * (`oros_http_files`, a separate optional archive) or a different root — for
 * tests, an in-memory one. The handler therefore contains no FFI and no path
 * traversal logic of its own beyond the request-facing path checks; the root
 * owns descriptor confinement.
 *
 * Ownership: the handler answers through the connection, never with a bare
 * response value, because a download opens a live reader. `sendResponse`
 * reserves the exact pending request, performs the file work and the final
 * write under the connection's single exchange lease, and retires the reader
 * before leaving that lease. The connection assembles the only framing field,
 * so no status or download writes `Content-Length` itself.
 *
 * Unchanged: download requires GET and rejects absolute paths, `..` and
 * backslash components; upload requires POST, exactly one filename-bearing
 * part, a staged write that is published only after a complete body, and an
 * `application/octet-stream` download with `X-Content-Type-Options: nosniff`.
 */

package oros.http

import oros.bytes.ByteView
import oros.io.{DirectReader, DirectResource, IOOptions}

/**
 * 文件处理器区分的稳定失败类别。
 */
public enum HttpFileErrorCode <: Equatable<HttpFileErrorCode> {
    /**
     * 请求方法与处理模式不符。
     */
    | MethodNotAllowed
    /**
     * 请求目标或上传文件名不是安全的根相对名称。
     */
    | UnsafeName
    /**
     * 根目录中没有指定对象。
     */
    | NotFound
    /**
     * 发布位置已存在同名对象。
     */
    | AlreadyExists
    /**
     * 权限不足，根目录拒绝访问。
     */
    | Forbidden
    /**
     * 声明或实际传输的文件超限。
     */
    | TooLarge
    /**
     * 目标不是普通文件。
     */
    | NotRegular
    /**
     * 上传未包含恰好一个可用文件部件。
     */
    | InvalidUpload
    /**
     * 底层存储因其他原因失败。
     */
    | StorageFailure

    /**
     * 比较文件服务失败类别。
     * @param other 另一错误码。
     * @return 两者表示同类错误时为真。
     */
    public operator func ==(other: HttpFileErrorCode): Bool {
        match ((this, other)) {
            case (HttpFileErrorCode.MethodNotAllowed, HttpFileErrorCode.MethodNotAllowed) |
                (HttpFileErrorCode.UnsafeName, HttpFileErrorCode.UnsafeName) |
                (HttpFileErrorCode.NotFound, HttpFileErrorCode.NotFound) |
                (HttpFileErrorCode.AlreadyExists, HttpFileErrorCode.AlreadyExists) |
                (HttpFileErrorCode.Forbidden, HttpFileErrorCode.Forbidden) |
                (HttpFileErrorCode.TooLarge, HttpFileErrorCode.TooLarge) |
                (HttpFileErrorCode.NotRegular, HttpFileErrorCode.NotRegular) |
                (HttpFileErrorCode.InvalidUpload, HttpFileErrorCode.InvalidUpload) |
                (HttpFileErrorCode.StorageFailure, HttpFileErrorCode.StorageFailure) => true
            case _ => false
        }
    }
}

/**
 * 携带文件服务拒绝原因和可选底层异常的诊断。
 */
public class HttpFileException <: Exception {
    /**
     * 记录文件服务的拒绝类别。
     * @return 文件服务的拒绝类别。
     */
    public let code: HttpFileErrorCode
    /**
     * 记录关联的底层异常，未保留时为 None。
     * @return 关联的底层异常，未保留时为 None。
     */
    public let cause: ?Exception

    /**
     * 保存文件处理失败信息。
     * @param code 失败类别。
     * @param message 面向调用方的诊断。
     * @param cause 可选原始异常，默认无。
     */
    public init(code: HttpFileErrorCode, message: String, cause!: ?Exception = None<Exception>) {
        super(message)
        this.code = code
        this.cause = cause
    }

    /**
     * 提供异常显示名称。
     * @return 文件服务异常类名。
     */
    protected override func getClassName(): String { "HttpFileException" }
}

/**
 * 同时提供读取和终止能力的文件流，由打开者负责关闭，不同于仅借用的消息正文读取器。
 */
public interface HttpFileStream <: DirectReader & DirectResource {}

/**
 * 限制文件访问范围的根能力；实现负责描述符隔离和符号链接策略，并遵守请求时钟域和停止条件。
 */
public interface HttpFileRoot {
    /**
     * 在根下按给定预算打开普通文件。
     * @param relativePath 已校验的根相对路径。
     * @param maximumBytes 允许的最大文件字节数。
     * @param options 所属请求的 I/O 预算。
     * @return 声明长度和须关闭的文件流。
     * @throws HttpFileException 目标不可用、非普通文件或大小超限。
     * @throws IOException 获取文件失败或操作停止。
     */
    func openRead(relativePath: String, maximumBytes: Int64, options!: IOOptions): HttpFileReader
    /**
     * 创建提交前不可见的暂存上传。
     * @param filename 单个安全文件名。
     * @param maximumBytes 最大有效载荷字节数。
     * @param options 所属请求的 I/O 预算。
     * @return 须提交或中止的上传对象。
     * @throws HttpFileException 根拒绝暂存或名称不合法。
     * @throws IOException 获取资源失败或操作停止。
     */
    func beginUpload(filename: String, maximumBytes: Int64, options!: IOOptions): HttpFileUpload
}

/**
 * 已打开的下载流和相应声明长度。
 */
public class HttpFileReader {
    /**
     * 记录声明的文件字节数。
     * @return 声明的文件字节数。
     */
    public let length: Int64
    /**
     * 记录调用方应在使用后关闭的文件流。
     * @return 调用方应在使用后关闭的文件流。
     */
    public let content: HttpFileStream

    /**
     * 关联文件流与已知长度。
     * @param content 已打开的文件流。
     * @param length 文件长度，单位字节。
     * @throws IllegalArgumentException 长度为负。
     */
    public init(content: HttpFileStream, length: Int64) {
        if (length < 0) { throw IllegalArgumentException("file length cannot be negative") }
        this.content = content
        this.length = length
    }
}

/**
 * 暂存上传，成功提交后发布并释放暂存资源；不论提交成功或失败都可安全调用 abort。
 */
public interface HttpFileUpload {
    /**
     * 向暂存文件追加本批有效载荷。
     * @param bytes 待写入的字节范围。
     * @param options 请求的写入预算。
     * @throws HttpFileException 超过文件限制或存储拒绝。
     * @throws IOException 写入失败或被停止。
     */
    func write(bytes: ByteView, options!: IOOptions): Unit
    /**
     * 发布暂存文件，不替换已有对象，成功时同时退役暂存资源。
     * @param options 请求的提交预算。
     * @throws HttpFileException 目标已存在或发布失败。
     * @throws IOException 提交操作失败或被停止。
     */
    func commit(options!: IOOptions): Unit
    /**
     * 丢弃未发布的暂存文件，成功提交后及重复调用均无操作。
     */
    func abort(): Unit
}

/**
 * 限定文件处理器接受的方法及文件来源。
 */
public enum HttpFileHandlerMode {
    /**
     * 仅接受 GET，提供指定的安全根相对路径。
     */
    | Download(String)
    /**
     * 仅接受 POST，接收带安全文件名的单个文件部件。
     */
    | Upload
}

/**
 * 有界的文件处理器；下载路径由配置固定，不从请求路径取值，上传名称来自校验后的 filename。
 */
public class HttpFileHandler {
    /**
     * 记录允许的操作模式和下载目标。
     * @return 允许的操作模式和下载目标。
     */
    public let mode: HttpFileHandlerMode
    /**
     * 记录处理器借用的根目录能力。
     * @return 处理器借用的根目录能力。
     */
    public let root: HttpFileRoot
    /**
     * 记录文件净字节上限，不计 multipart 元数据和分隔符。
     * @return 文件净字节上限，不计 multipart 元数据和分隔符。
     */
    public let maximumBytes: Int64
    /**
     * 记录流式复制缓冲区的字节数。
     * @return 流式复制缓冲区的字节数。
     */
    public let bufferSize: Int64
    private let maximumUploadBodyBytes: Int64
    /**
     * 记录上传允许的部件总数上限。
     * @return 上传允许的部件总数上限。
     */
    public let maximumParts: Int64
    /**
     * 记录单个上传部件头部的字节上限。
     * @return 单个上传部件头部的字节上限。
     */
    public let maximumHeaderBytes: Int64
    private let filenamePolicy: (String) -> Bool

    /**
     * 配置固定下载或单文件上传服务。
     * @param mode 处理模式。
     * @param root 借用的文件根。
     * @param maximumBytes 非负文件字节上限，默认 1 GiB。
     * @param bufferSize 4096 至 1048576 字节，默认 64 KiB。
     * @param filenamePolicy 通过基础安全检查后的文件名筛选，默认接受。
     * @param maximumParts 1 至 4096，默认 128。
     * @param maximumHeaderBytes 1 至 1048576 字节，默认 64 KiB。
     * @throws IllegalArgumentException 限制越界或上传总上限溢出。
     * @throws HttpFileException 下载路径不安全。
     */
    public init(mode: HttpFileHandlerMode, root: HttpFileRoot,
        maximumBytes!: Int64 = 1024 * 1024 * 1024,
        bufferSize!: Int64 = 64 * 1024,
        filenamePolicy!: (String) -> Bool = { _ => true },
        maximumParts!: Int64 = 128,
        maximumHeaderBytes!: Int64 = 64 * 1024) {
        if (maximumBytes < 0) { throw IllegalArgumentException("file byte bound cannot be negative") }
        if (bufferSize < 4096 || bufferSize > 1024 * 1024) {
            throw IllegalArgumentException("file buffer size must be 4096..1048576")
        }
        if (maximumParts <= 0 || maximumParts > 4096 ||
            maximumHeaderBytes <= 0 || maximumHeaderBytes > 1024 * 1024) {
            throw IllegalArgumentException("file upload multipart limits are invalid")
        }
        // The bounds above cap metadata at 2^32 bytes. Wirestack also allows
        // 4096 bytes for multipart delimiters, independently of the file cap.
        let overhead = maximumParts * maximumHeaderBytes + 4096
        maximumUploadBodyBytes = match (mode) {
            case HttpFileHandlerMode.Download(path) =>
                validateRelativePath(path)
                maximumBytes
            case HttpFileHandlerMode.Upload =>
                if (maximumBytes > Int64.Max - overhead) {
                    throw IllegalArgumentException("file upload multipart aggregate limit overflows")
                }
                maximumBytes + overhead
        }
        this.mode = mode
        this.root = root
        this.maximumBytes = maximumBytes
        this.bufferSize = bufferSize
        this.filenamePolicy = filenamePolicy
        this.maximumParts = maximumParts
        this.maximumHeaderBytes = maximumHeaderBytes
    }

    /**
     * 处理当前请求并发送文件或处理结果；连接验证请求确为当前等待应答的交换。
     * @param connection 接收请求的 HTTP/1.1 服务端连接。
     * @param request 该连接的当前请求。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @return 最终响应的连接复用决定。
     * @throws IllegalStateException 请求不属于当前交换。
     * @throws IllegalArgumentException 期限与时钟域不符。
     * @throws IOException 操作被停止、超时或传输失败。
     */
    public func sendResponse(connection: Http1ServerConnection, request: Http1ServerRequest,
        options!: IOOptions = IOOptions()): Http1Release {
        match (mode) {
            case HttpFileHandlerMode.Download(path) => sendDownload(connection, request, path, options)
            case HttpFileHandlerMode.Upload => sendUpload(connection, request, options)
        }
    }

    private func sendDownload(connection: Http1ServerConnection, request: Http1ServerRequest,
        path: String, options: IOOptions): Http1Release {
        if (!isMethod(request, "GET")) {
            /*
             * The body is left unconsumed on purpose: `Http1ServerConnection`
             * then announces `Connection: close` instead of reusing a
             * connection whose request was only partly read.
             */
            return sendFileMethodRefusal(connection, request.head, "GET", options)
        }
        return connection.sendPrepared(request.head,
            { child: IOOptions =>
                /* A GET body is never needed; consume it so the connection may be reused. */
                discardBody(request.body, child)
                try {
                    let opened = root.openRead(path, maximumBytes, options: child)
                    HttpFileDownload.opened(opened, maximumBytes)
                } catch (error: HttpFileException) {
                    HttpFileDownload.refused(error.code)
                }
            },
            { prepared: HttpFileDownload => prepared.answer() },
            { prepared: HttpFileDownload => prepared.retire() },
            options: options)
    }

    private func sendUpload(connection: Http1ServerConnection, request: Http1ServerRequest,
        options: IOOptions): Http1Release {
        if (!isMethod(request, "POST")) {
            /* Unconsumed body ⇒ the connection is finished, never reused. */
            return sendFileMethodRefusal(connection, request.head, "POST", options)
        }
        return connection.sendPrepared(request.head,
            { child: IOOptions => stageUpload(request, child) },
            { answer: Http1ServerResponse => answer },
            { _: Http1ServerResponse => () },
            options: options)
    }

    /*
     * Streams the sole filename-bearing part into one staged upload and
     * publishes it only after the body ended exactly. Staging is aborted on
     * every exit that did not publish; a published upload ignores `abort`.
     */
    private func stageUpload(request: Http1ServerRequest,
        options: IOOptions): Http1ServerResponse {
        let limits = MultipartLimits(maximumParts: maximumParts,
            maximumHeaderBytes: maximumHeaderBytes, maximumHeaderCount: 32,
            maximumPartBytes: maximumBytes, maximumBodyBytes: maximumUploadBodyBytes,
            readBufferBytes: bufferSize)
        let held = UploadRetirement()
        var accepted = false
        try {
            let answer = stageUploadBody(request, limits, options, held)
            accepted = answer.status < 400
            answer
        } finally {
            let cleanup = held.retire()
            // A storage or protocol refusal has already won. A cleanup
            // diagnostic may prevent success, but cannot replace that refusal.
            if (accepted && let Some(raise) <- cleanup) { raise() }
        }
    }

    /* The upload body itself: it stages and may publish, never retires. */
    private func stageUploadBody(request: Http1ServerRequest, limits: MultipartLimits,
        options: IOOptions, held: UploadRetirement): Http1ServerResponse {
        try {
            let opened = MultipartReader.fromRequest(request, limits: limits)
            held.reader = Some(opened)
            var stagedName: ?String = None<String>
            while (true) {
                match (opened.next(options: options)) {
                    case Some(part) =>
                        try {
                            match (part.filename) {
                                case Some(filename) =>
                                    if (stagedName.isSome()) {
                                        return statusResponse(400, "Bad Request")
                                    }
                                    if (!safeUploadFilename(filename) || !filenamePolicy(filename)) {
                                        return statusResponse(400, "Bad Request")
                                    }
                                    let target = root.beginUpload(filename, maximumBytes,
                                        options: options)
                                    held.upload = Some(target)
                                    copyPart(part.body, target, options)
                                    stagedName = Some(filename)
                                case None => ()
                            }
                        } finally {
                            part.close()
                        }
                    case None => break
                }
            }
            let target = match (held.upload) {
                case Some(value) => value
                case None => return statusResponse(400, "Bad Request")
            }
            target.commit(options: options)
            held.upload = None
            statusResponse(201, "Created")
        } catch (error: MultipartException) {
            match (error.code) {
                case MultipartErrorCode.PartLimitExceeded | MultipartErrorCode.HeaderLimitExceeded |
                    MultipartErrorCode.PartBytesLimitExceeded | MultipartErrorCode.BodyBytesLimitExceeded =>
                    statusResponse(413, "Payload Too Large")
                case MultipartErrorCode.ContextStopped => throw error
                case _ => statusResponse(400, "Bad Request")
            }
        } catch (error: HttpFileException) {
            statusResponse(fileStatusOf(error.code), reasonOf(error.code))
        }
    }

    /* Streams one part into the staged upload without accumulating it. */
    private func copyPart(source: DirectReader, target: HttpFileUpload, options: IOOptions): Unit {
        let buffer = Array<Byte>(bufferSize, repeat: 0u8)
        while (true) {
            let count = source.read(buffer, options: options)
            if (count == 0) { return }
            target.write(ByteView(buffer).slice(0, count), options: options)
        }
    }

    private func discardBody(body: DirectReader, options: IOOptions): Unit {
        let buffer = Array<Byte>(bufferSize, repeat: 0u8)
        while (body.read(buffer, options: options) != 0) {}
    }
}

/* The two resources one upload answer owns, retired once and independently. */
private class UploadRetirement {
    var reader: ?MultipartReader = None<MultipartReader>
    var upload: ?HttpFileUpload = None<HttpFileUpload>

    func retire(): ?() -> Nothing {
        let staging = upload.flatMap { target => captureHttpRetirementFailure(target.abort) }
        let parser = reader.flatMap { body => captureHttpRetirementFailure(body.close) }
        if (staging.isSome()) { staging } else { parser }
    }
}

/* One opened download held for the whole exchange, with its single framing decision. */
private class HttpFileDownload {
    private let reader: ?HttpFileReader
    private let refusedCode: ?HttpFileErrorCode
    private let oversized: Bool

    private init(reader: ?HttpFileReader, refusedCode: ?HttpFileErrorCode, oversized: Bool) {
        this.reader = reader
        this.refusedCode = refusedCode
        this.oversized = oversized
    }

    static func opened(reader: HttpFileReader, maximumBytes: Int64): HttpFileDownload {
        HttpFileDownload(reader, None<HttpFileErrorCode>, reader.length > maximumBytes)
    }

    static func refused(code: HttpFileErrorCode): HttpFileDownload {
        HttpFileDownload(None<HttpFileReader>, Some(code), false)
    }

    func answer(): Http1ServerResponse {
        if (let Some(code) <- refusedCode) {
            return statusResponse(fileStatusOf(code), reasonOf(code))
        }
        if (oversized) { return statusResponse(413, "Payload Too Large") }
        let opened = reader.getOrThrow()
        let headers = HttpHeaders.builder()
            .add("Content-Type", "application/octet-stream")
            .add("X-Content-Type-Options", "nosniff")
            .build()
        /*
         * The length travels in the message body so the connection writes the
         * one `Content-Length` field. The opener only borrows the stream: this
         * object retires it, so it must never be closed by the body writer.
         */
        Http1ServerResponse(200, reason: "OK", headers: headers,
            body: Some(Http1MessageBody(Some(opened.length), { => opened.content })))
    }

    /* Retirement is not the exchange's decision: stop it, but always close. */
    func retire(): Unit {
        if (let Some(opened) <- reader) { opened.content.close(options: IOOptions()) }
    }
}

private func sendFileMethodRefusal(connection: Http1ServerConnection, request: Http1RequestHead,
    allowed: String, options: IOOptions): Http1Release {
    connection.sendPrepared(request,
        { _: IOOptions => statusResponse(405, "Method Not Allowed", allow: Some(allowed)) },
        { answer: Http1ServerResponse => answer },
        { _: Http1ServerResponse => () },
        options: options)
}

/**
 * 只校验相对路径语法，不解析符号链接。
 * @param value 长度为 1 至 4096 字节的斜杠分隔路径。
 * @throws HttpFileException 存在前导斜杠、空段、单点或双点段、反斜杠、控制字节或长度越界。
 */
public func validateRelativePath(value: String): Unit {
    if (!safeRelativePath(value)) {
        throw HttpFileException(HttpFileErrorCode.UnsafeName,
            "download path is not a safe relative path")
    }
}

func safeRelativePath(value: String): Bool {
    let bytes = value.toArray()
    if (bytes.isEmpty() || bytes.size > 4096 || bytes[0] == b'/' || value.contains("\\")) {
        return false
    }
    var start: Int64 = 0
    var index: Int64 = 0
    while (index <= bytes.size) {
        if (index == bytes.size || bytes[index] == b'/') {
            let length = index - start
            if (length == 0 || (length == 1 && bytes[start] == b'.') ||
                (length == 2 && bytes[start] == b'.' && bytes[start + 1] == b'.')) {
                return false
            }
            for (position in start..index) {
                let byte = bytes[position]
                if (byte < 0x20u8 || byte == 0x7Fu8) { return false }
            }
            start = index + 1
        }
        index++
    }
    true
}

/* An uploaded filename must be one safe basename. */
func safeUploadFilename(value: String): Bool {
    let bytes = value.toArray()
    if (bytes.isEmpty() || bytes.size > 1024 || value.contains("/") || value.contains("\\")) {
        return false
    }
    safeRelativePath(value) && !value.contains("/")
}

private func isMethod(request: Http1ServerRequest, expected: String): Bool {
    request.head.method.value == expected
}

/*
 * A status-only answer. It declares no framing at all: the connection derives
 * `Content-Length: 0` from the absent body, so the field exists exactly once.
 */
private func statusResponse(status: UInt16, reason: String,
    allow!: ?String = None<String>): Http1ServerResponse {
    let builder = HttpHeaders.builder()
    if (let Some(value) <- allow) { let _ = builder.add("Allow", value) }
    Http1ServerResponse(status, reason: reason, headers: builder.build())
}

private func fileStatusOf(code: HttpFileErrorCode): UInt16 {
    match (code) {
        case HttpFileErrorCode.NotFound => 404
        case HttpFileErrorCode.AlreadyExists => 409
        case HttpFileErrorCode.Forbidden => 403
        case HttpFileErrorCode.TooLarge => 413
        case HttpFileErrorCode.UnsafeName | HttpFileErrorCode.NotRegular |
            HttpFileErrorCode.InvalidUpload => 400
        case HttpFileErrorCode.MethodNotAllowed => 405
        case HttpFileErrorCode.StorageFailure => 500
    }
}

private func reasonOf(code: HttpFileErrorCode): String {
    match (code) {
        case HttpFileErrorCode.NotFound => "Not Found"
        case HttpFileErrorCode.AlreadyExists => "Conflict"
        case HttpFileErrorCode.Forbidden => "Forbidden"
        case HttpFileErrorCode.TooLarge => "Payload Too Large"
        case HttpFileErrorCode.MethodNotAllowed => "Method Not Allowed"
        case HttpFileErrorCode.StorageFailure => "Internal Server Error"
        case _ => "Bad Request"
    }
}
