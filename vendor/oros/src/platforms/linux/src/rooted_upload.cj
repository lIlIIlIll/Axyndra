/* Selected Linux staging bridge. The upload owner originates in the optional
 * Oros HTTP file service adapted from Wirestack (see THIRD_PARTY_NOTICES.md). */
package oros_linux

@When[orosHttpFiles == "enabled"]
import oros.bytes.ByteView
@When[orosHttpFiles == "enabled"]
import oros.io.{IOErrorKind, IOException, IOOptions}
@When[orosHttpFiles == "enabled"]
import oros.time.Clock
@When[orosHttpFiles == "enabled"]
import std.sync.Monitor

@When[orosHttpFiles == "enabled"]
foreign {
    func oros_http_files_classify_errno(value: Int32): Int32
    func oros_http_files_upload_begin(root: CPointer<Unit>, name: CPointer<UInt8>, nameSize: UInt64,
        maximumBytes: UInt64, outHandle: CPointer<UInt64>, outErrno: CPointer<Int64>): Int32
    func oros_http_files_upload_write(handle: UInt64, input: CPointer<UInt8>, inputSize: UInt64,
        outErrno: CPointer<Int64>): Int32
    func oros_http_files_upload_prepare(handle: UInt64, outErrno: CPointer<Int64>): Int32
    func oros_http_files_upload_publish(handle: UInt64, outErrno: CPointer<Int64>): Int32
    func oros_http_files_upload_abort(handle: UInt64): Unit
}

/**
 * 同步在可信根内创建独立暂存文件，提交前不发布目标。须显式选配 `orosHttpFiles=enabled` 并链接 ABI 2 的 `liboros_http_files_native.a`。
 *
 * @param root 已配置的目录根，仅在创建时借用；关闭根不会中止已交付的上传。
 * @param filename 单个文件名，1 至 1024 字节，不能是 `.`、`..`，不能包含斜杠、反斜杠或 ASCII 控制字符。
 * @param maximumBytes 累计写入上限，单位为字节；零只允许空文件。
 * @param options 取消与截止时间；默认不指定，期限须与引擎时钟同域。
 * @return 由调用方提交或中止的暂存句柄。
 * @throws LinuxStageException 文件名无效、上限为负、根已关闭或暂存失败。
 * @throws IOException 创建前已取消或超时。
 * @throws IllegalArgumentException 期限时钟域不匹配。
 */
@When[orosHttpFiles == "enabled"]
public func stageRootedFile(root: LinuxDirectory, filename: String, maximumBytes: Int64,
    options!: IOOptions = IOOptions()): LinuxStagedFile {
    if (maximumBytes < 0) { throw LinuxStageException(LinuxFileFailure.UnsafeName) }
    let clock = root.clock
    // Clock callbacks may reenter the directory. No root lease exists yet.
    options.checkActive(clock)
    let upload = LinuxStagedFile(clock)
    let handle = Array<UInt64>(1, repeat: 0)
    let nativeCode = Array<Int64>(1, repeat: 0)
    let status = unsafe {
        let source = acquireArrayRawData(filename.rawData())
        let handlePin = acquireArrayRawData(handle)
        let errnoPin = acquireArrayRawData(nativeCode)
        try {
            let lease = root.acquireStageLease()
            // No managed callbacks between taking the lease and handing it to C.
            oros_http_files_upload_begin(lease, source.pointer, UInt64(filename.size), UInt64(maximumBytes),
                handlePin.pointer, errnoPin.pointer)
        } finally {
            releaseArrayRawData(errnoPin)
            releaseArrayRawData(handlePin)
            releaseArrayRawData(source)
        }
    }
    if (status != HttpFilesStatus.ok) { throw failStatus(status, nativeCode[0]) }
    upload.installNative(handle[0])
    upload
}

/**
 * 区分文件名不安全、路径不存在、权限不足、非普通文件、超限、目标已存在、已关闭和其他存储故障。
 */
@When[orosHttpFiles == "enabled"]
public enum LinuxFileFailure {
    /**
     * 文件名或相对路径不符合安全约束，如为空、超长、含非法字符、目录越界或遇到被拒绝的符号链接（`ELOOP`）。
     */
    | UnsafeName
    /**
     * 目标文件或目录路径不存在。
     */
    | NotFound
    /**
     * 权限不足（`EACCES` 或 `EPERM`）。
     */
    | Forbidden
    /**
     * 目标不是普通文件。
     */
    | NotRegular
    /**
     * 文件大小或累计写入字节数超出允许上限。
     */
    | TooLarge
    /**
     * 目标文件已存在且不允许覆盖。
     */
    | AlreadyExists
    /**
     * 目录根或暂存句柄已关闭或已退役。
     */
    | Closed
    /**
     * 其他底层文件系统或存储故障。
     */
    | Storage
}

/**
 * 报告暂存失败的文件系统分类，并在可用时保留 Linux 原生错误码。
 */
@When[orosHttpFiles == "enabled"]
public class LinuxStageException <: Exception {
    /**
     * 区分调用参数、文件状态与存储故障。
     *
     * @return 本次失败对应的 `LinuxFileFailure` 分类。
     */
    public let failure: LinuxFileFailure
    /**
     * 保留导致失败的系统错误。
     *
     * @return 原生 errno，未提供时为零。
     */
    public let nativeStatus: Int32

    init(failure: LinuxFileFailure, nativeStatus!: Int32 = 0) {
        super("Linux staging failed; native status ${nativeStatus}")
        this.failure = failure
        this.nativeStatus = nativeStatus
    }

    /**
     * 按 Linux 文件服务规则将 errno 映射到文件故障类别。
     *
     * @param nativeStatus 系统调用返回的正 errno。
     * @return 对应的失败分类，未知错误归为 `Storage`。
     */
    public static func classifyErrno(nativeStatus: Int32): LinuxFileFailure {
        fileFailure(unsafe { oros_http_files_classify_errno(nativeStatus) })
    }
}

@When[orosHttpFiles == "enabled"]
private func failStatus(status: Int32, nativeCode: Int64): LinuxStageException {
    LinuxStageException(fileFailure(status), nativeStatus: Int32(nativeCode))
}

@When[orosHttpFiles == "enabled"]
private func fileFailure(status: Int32): LinuxFileFailure {
    match (status) {
        case 1 | 5 => LinuxFileFailure.UnsafeName
        case 3 => LinuxFileFailure.NotFound
        case 4 => LinuxFileFailure.Forbidden
        case 6 => LinuxFileFailure.NotRegular
        case 7 => LinuxFileFailure.TooLarge
        case 8 => LinuxFileFailure.AlreadyExists
        case 9 => LinuxFileFailure.Closed
        case _ => LinuxFileFailure.Storage
    }
}

@When[orosHttpFiles == "enabled"]
private class HttpFilesStatus {
    static let ok: Int32 = 0
}

/* A native handle is held either in the open/ready state or by its sole
 * active caller. Retired is published only after publish or cleanup returns. */
@When[orosHttpFiles == "enabled"]
private enum UploadPhase {
    | Open(UInt64)
    | Claimed(Thread)
    | SealedClaim(Thread)
    | ReleaseReady(UInt64)
    | Retiring
    | Retired
}

/**
 * 独占一次上传的临时文件。每次只接纳一个写入或提交，失败后应调用 `abort()` 清理。
 */
@When[orosHttpFiles == "enabled"]
public class LinuxStagedFile {
    private let mutex = Monitor()
    private let clock: Clock
    private var phase = UploadPhase.Retired

    init(clock: Clock) { this.clock = clock }
    func installNative(handle: UInt64): Unit { phase = UploadPhase.Open(handle) }

    private func claim(): UInt64 {
        synchronized(mutex) {
            match (phase) {
                case UploadPhase.Open(handle) =>
                    phase = UploadPhase.Claimed(Thread.currentThread)
                    handle
                case UploadPhase.Claimed(_) => throw IOException(IOErrorKind.Busy, 0)
                case _ => throw LinuxStageException(LinuxFileFailure.Closed)
            }
        }
    }

    private func returnClaim(handle: UInt64, consumed: Bool): Unit {
        synchronized(mutex) {
            phase = if (consumed) { UploadPhase.Retired }
                else if (let UploadPhase.SealedClaim(_) <- phase) { UploadPhase.ReleaseReady(handle) }
                else { UploadPhase.Open(handle) }
            mutex.notifyAll()
        }
    }

    /**
     * 同步追加整块数据，不发布目标。存储失败可能已写入部分数据，应中止而非重试同一块。
     *
     * @param bytes 本次借用的内容，受累计字节上限约束。
     * @param options 取消与截止时间；默认不指定，期限须与引擎时钟同域。
     * @throws IOException 写入或提交正在进行、已取消或超时。
     * @throws LinuxStageException 句柄已关闭、写入超限或存储失败。
     */
    public func write(bytes: ByteView, options!: IOOptions = IOOptions()): Unit {
        let live = claim()
        try {
            options.checkActive(clock)
            let nativeCode = Array<Int64>(1, repeat: 0)
            let status = unsafe {
                let source = acquireArrayRawData(bytes.toArray())
                let nativePin = acquireArrayRawData(nativeCode)
                try {
                    oros_http_files_upload_write(live, source.pointer, UInt64(bytes.size),
                        nativePin.pointer)
                } finally {
                    releaseArrayRawData(nativePin)
                    releaseArrayRawData(source)
                }
            }
            if (status != HttpFilesStatus.ok) { throw failStatus(status, nativeCode[0]) }
        } finally { returnClaim(live, false) }
    }

    /**
     * 同步刷盘并关闭临时文件，复查停止状态后发布，不覆盖已有目标。提交期间检测到取消或超时会清理暂存；发布失败后仍须中止。
     *
     * @param options 取消与截止时间；默认不指定，期限须与引擎时钟同域。
     * @throws IOException 与其他操作冲突、已取消或超时。
     * @throws LinuxStageException 句柄已关闭、目标已存在或准备、发布失败。
     */
    public func commit(options!: IOOptions = IOOptions()): Unit {
        let live = claim()
        var consumed = false
        try {
            options.checkActive(clock)
            let nativeCode = Array<Int64>(1, repeat: 0)
            let prepared = unsafe {
                let nativePin = acquireArrayRawData(nativeCode)
                try {
                    oros_http_files_upload_prepare(live, nativePin.pointer)
                } finally {
                    releaseArrayRawData(nativePin)
                }
            }
            if (prepared != HttpFilesStatus.ok) {
                throw failStatus(prepared, nativeCode[0])
            }
            options.checkActive(clock)
            let publishedCode = unsafe {
                let nativePin = acquireArrayRawData(nativeCode)
                try {
                    oros_http_files_upload_publish(live, nativePin.pointer)
                } finally {
                    releaseArrayRawData(nativePin)
                }
            }
            if (publishedCode != HttpFilesStatus.ok) {
                throw failStatus(publishedCode, nativeCode[0])
            }
            consumed = true
        } catch (failure: IOException) {
            if (failure.kind == IOErrorKind.Cancelled || failure.kind == IOErrorKind.TimedOut) {
                // The claim remains exclusive until native abort has returned.
                unsafe { oros_http_files_upload_abort(live) }
                consumed = true
            }
            throw failure
        } finally { returnClaim(live, consumed) }
    }

    /**
     * 拒绝后续操作，等待在途操作完成并清理未发布的临时文件。可重复调用，不删除已发布的目标。
     *
     * @throws IllegalStateException 正在写入或提交的线程重入并等待自身。
     */
    public func abort(): Unit {
        if (let Some(handle) <- takeForAbort()) {
            try { unsafe { oros_http_files_upload_abort(handle) } }
            finally {
                synchronized(mutex) {
                    phase = UploadPhase.Retired
                    mutex.notifyAll()
                }
            }
        }
    }

    private func takeForAbort(): ?UInt64 {
        synchronized(mutex) {
            while (true) {
                match (phase) {
                    case UploadPhase.Open(handle) =>
                        phase = UploadPhase.Retiring
                        return Some(handle)
                    case UploadPhase.ReleaseReady(handle) =>
                        phase = UploadPhase.Retiring
                        return Some(handle)
                    case UploadPhase.Claimed(owner) =>
                        rejectSelfWait(owner)
                        phase = UploadPhase.SealedClaim(owner)
                        if (ObserveUploadWait) { observeUploadSealWait() }
                        mutex.wait()
                    case UploadPhase.SealedClaim(owner) =>
                        rejectSelfWait(owner)
                        mutex.wait()
                    case UploadPhase.Retiring =>
                        if (ObserveUploadWait) { observeUploadFollowerWait() }
                        mutex.wait()
                    case UploadPhase.Retired => return None
                }
            }
        }
        throw IllegalStateException("unreachable upload retirement")
    }

    private func rejectSelfWait(owner: Thread): Unit {
        if (owner.id == Thread.currentThread.id) {
            throw IllegalStateException("A staging claimant cannot join its own close")
        }
    }
}
