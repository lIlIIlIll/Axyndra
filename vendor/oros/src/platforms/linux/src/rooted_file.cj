package oros_linux

import oros.io.{Admission, AdmittedRequest, AttachedOpeningFile, AttachedProvider, CallContext,
    Completion, DirectResource, IOErrorKind, IOFailureReason, IOException, IOOptions, ProviderBinding, ProviderFileTerminal,
    ProviderHost, ProviderReadOnlyFile}
import oros.concurrent.{TaskScope, spawnScoped}
import oros.fs.FileSnapshotSource
import oros.io.readExactDirect
import oros.time.Clock
import std.env.getWorkingDirectory
import std.sync.Monitor

foreign {
    func ol_directory_open_status(path: CString, status: CPointer<Int32>): CPointer<Unit>
    func ol_file_prepare_rooted(): CPointer<Unit>
    func ol_request_rooted_attach(request: CPointer<Unit>, directory: CPointer<Unit>): Int32
    func ol_request_rooted_detach(request: CPointer<Unit>): Unit
    func ol_request_close_key(request: CPointer<Unit>, sequence: Int64): Int32
    func ol_rooted_request_block_bytes(): Int64
}

foreign {
    func ol_directory_lease(directory: CPointer<Unit>, borrowed: CPointer<Int32>): Int32
    func ol_directory_verify(directory: CPointer<Unit>): Int32
}

private let MaxRootedNameBytes: Int64 = 4096
let OpenBeneathOpcode: Int32 = 12
let FileCloseOpcode: Int32 = 11

/**
 * 持有已打开的可信目录。关闭根会阻止新获取，不会终结已经交付的读流或独立暂存的上传。
 */
public class LinuxDirectory <: DirectResource & FileSnapshotSource {
    private var publishing = false
    private let engine: LinuxEngine
    private let gate = Monitor()
    private var root: ?CPointer<Unit>
    private var terminal: ?ProviderFileTerminal = None

    init(engine: LinuxEngine, directory: CPointer<Unit>) {
        this.engine = engine
        this.root = Some(directory)
    }

    func installTerminal(owner: ProviderFileTerminal): Unit { terminal = Some(owner) }
    private func owner(): ProviderFileTerminal { terminal.getOrThrow() }
    /**
     * 确定操作截止时间所属的时钟域。
     *
     * @return 创建引擎时选定的时钟。
     */
    public prop clock: Clock { get() { owner().clock } }

    /**
     * 在 Oros 任务作用域中打开根下的普通文件，不跟随符号链接。
     *
     * @param relativePath 安全相对路径，长度为 1 至 4096 字节。
     * @param maximumBytes 允许打开的文件字节数上限，非负，零只允许空文件。
     * @param options 取消与截止时间；默认不指定，期限须与引擎时钟同域。
     * @return 调用方负责关闭的顺序读流及打开时的字节长度。
     * @throws IllegalArgumentException 路径长度越界、上限为负或期限时钟域不匹配。
     * @throws IllegalStateException 不在任务作用域内，或调用来自文件完成分发线程。
     * @throws IOException 根已关闭、文件不符合限制、操作停止或获取失败。
     */
    public func openRead(relativePath: String, maximumBytes: Int64,
        options!: IOOptions = IOOptions()): (ProviderReadOnlyFile, Int64) {
        if (maximumBytes < 0 || relativePath.size == 0 || relativePath.size > MaxRootedNameBytes) {
            throw IllegalArgumentException("Invalid rooted file name length or byte bound")
        }
        engine.requireOutsideFileDispatcher()
        options.checkClock(clock)
        if (TaskScope.current().isNone()) { throw IllegalStateException("No registered Oros task scope") }
        if (!owner().admitsDependents()) { throw IOException(IOErrorKind.Closed, 0, IOFailureReason.FileAcquisition) }
        return engine.openBeneath(RootedOpening(this, relativePath, maximumBytes), options)
    }

    func acquire(request: CPointer<Unit>): Int32 {
        synchronized(gate) {
            if (!owner().admitsDependents()) { return IOErrorKind.Closed.statusCode }
            if (let Some(directory) <- root) { return unsafe { ol_request_rooted_attach(request, directory) } }
            return IOErrorKind.Closed.statusCode
        }
    }

    // A successful lease is consumed by exactly one native verify/begin call.
    func acquireDirectoryLease(): CPointer<Unit> {
        synchronized(gate) {
            if (owner().admitsDependents() && let Some(directory) <- root) {
                let status = unsafe { ol_directory_lease(directory, CPointer<Int32>()) }
                if (status == 0) { return directory }
                throw IOException(IOErrorKind.Other, 0, nativeStatus: status)
            }
            throw IOException(IOErrorKind.Closed, 0)
        }
    }

    @When[orosHttpFiles == "enabled"]
    func acquireStageLease(): CPointer<Unit> {
        try { acquireDirectoryLease() } catch (error: IOException) {
            if (error.kind == IOErrorKind.Closed) { throw LinuxStageException(LinuxFileFailure.Closed) }
            throw LinuxStageException(LinuxFileFailure.Storage, nativeStatus: error.nativeStatus)
        }
    }

    func checkChild(name: String, options: IOOptions): Unit {
        if (name.isEmpty() || name.size > MaxRootedNameBytes || name == "." || name == "..") {
            throw IllegalArgumentException("Expected a single child name")
        }
        for (i in 0..name.size) {
            let b = name[i]
            if (b < 0x20 || b == 0x7f || b == b'/' || b == b'\\') {
                throw IllegalArgumentException("Invalid child name byte")
            }
        }
        engine.requireOutsideFileDispatcher()
        if (TaskScope.current().isNone()) { throw IllegalStateException("No registered Oros task scope") }
        options.checkActive(clock)
    }

    private func verifyRoot(progress: Int64): Unit {
        let lease = try { acquireDirectoryLease() } catch (error: IOException) {
            throw error.rebasedTransfer(progress)
        }
        let status = unsafe { ol_directory_verify(lease) }
        if (status < 0) { throw IOException(IOErrorKind.Other, progress, nativeStatus: -status) }
    }

    /**
     * 读取直属普通文件在打开时的完整长度，忽略之后的增长，不隔离并发内容修改；返回前关闭文件。
     *
     * @param name 单个子项名，1 至 4096 字节，不得为 `.`、`..`，也不能含路径分隔符或 ASCII 控制字符。
     * @param maxBytes 允许读取的最大字节数，须非负。
     * @param options 调用方的取消与截止时间，期限须与引擎时钟同域。
     * @return 独占的文件字节数组。
     * @throws IllegalArgumentException 名称、上限或期限时钟域无效。
     * @throws IllegalStateException 不在任务作用域内或调用来自文件完成分发线程。
     * @throws IOException 提前到达 EOF、根身份校验失败、操作停止或文件操作失败。
     */
    public func readFileBytes(name: String, maxBytes: Int64, options!: IOOptions): Array<Byte> {
        if (maxBytes < 0) { throw IllegalArgumentException("Negative snapshot bound") }
        checkChild(name, options)
        verifyRoot(0)
        let (file, length) = openRead(name, maxBytes, options: options)
        var complete = false
        try {
            let bytes = Array<Byte>(length, repeat: 0)
            readExactDirect(file, bytes, options: options)
            verifyRoot(length)
            complete = true
            bytes
        } finally {
            if (complete) {
                try { file.close() } catch (error: IOException) { throw error.rebasedTransfer(length) }
            } else {
                try { file.close() } catch (_: Exception) { () } catch (_: Error) { () }
            }
        }
    }

    func claimPublish(): LinuxEngine {
        synchronized(gate) {
            if (publishing) { throw IOException(IOErrorKind.Busy, 0) }
            publishing = true
        }
        engine
    }

    func finishPublish(): Unit { synchronized(gate) { publishing = false } }

    func seal(): Unit { synchronized(gate) { root = None } }
    /**
     * 停止新获取并等待目录退役；在任务作用域外调用时自行建立作用域。
     *
     * @param options 取消与截止时间；默认不指定，期限须与引擎时钟同域。
     * @throws IllegalStateException 文件完成分发线程试图等待自身。
     * @throws IOException 等待被取消、超时或关闭失败。
     */
    public func close(options!: IOOptions = IOOptions()): Unit {
        engine.requireOutsideFileDispatcher()
        if (TaskScope.current().isSome()) { owner().close(options: options) }
        else { spawnScoped { owner().close(options: options) }.await() }
    }
    /**
     * 中止目录根的使用并交由宿主退役，已交付的读流仍独立有效。
     *
     * @throws IllegalStateException 文件完成分发线程试图等待自身。
     */
    public func abort(): Unit {
        engine.requireOutsideFileDispatcher()
        owner().abort()
    }
    /**
     * 检查目录绑定的关闭状态。
     *
     * @return 宿主已标记该目录关闭时为 `true`。
     */
    public func isClosed(): Bool { owner().isClosed() }

    static func provision(path: String): CPointer<Unit> {
        if (path.size == 0 || path.size > MaxRootedNameBytes || path.contains("\u{0}")) {
            throw IOException(IOErrorKind.InvalidData, 0)
        }
        // Bind the spelling to the caller's cwd without normalizing symlinks
        // or '..'. A later cwd change must not redirect identity verification.
        let absolute = if (path.startsWith("/")) { path } else { getWorkingDirectory().join(path).toString() }
        let status = Array<Int32>(1, repeat: 0)
        let directory = unsafe {
            let c = LibC.mallocCString(absolute)
            try {
                let pin = acquireArrayRawData(status)
                try { ol_directory_open_status(c, CPointer<Int32>(pin.pointer)) }
                finally { releaseArrayRawData(pin) }
            } finally { LibC.free(c.getChars()) }
        }
        if (unsafe { directory.isNull() }) { throw IOException(IOErrorKind.Other, 0, nativeStatus: status[0]) }
        directory
    }
}

class RootedOpening {
    let directory: LinuxDirectory
    let relativePath: String
    let maximumBytes: Int64

    init(directory: LinuxDirectory, relativePath: String, maximumBytes: Int64) {
        this.directory = directory
        this.relativePath = relativePath
        this.maximumBytes = maximumBytes
    }

    func submission(nativeBytes: Int64): ?Submission {
        let nameBytes = relativePath.size + 1
        if (nameBytes > nativeBytes - unsafe { ol_rooted_request_block_bytes() }) { return None }
        Some(Submission(OpenBeneathOpcode, argument: maximumBytes, size: nameBytes))
    }

    func fillName(destination: CPointer<UInt8>): Unit {
        // The native request owns the exact-sized destination. The managed
        // string is read by indexed access and its storage never escapes.
        unsafe {
            let name = relativePath.rawData()
            for (i in 0..name.size) { destination.write(i, name[i]) }
            destination.write(name.size, 0u8)
        }
    }
}

/* The root and its read children each use one already allocated Close node.
 * ProviderHost orders close after its own admitted ordinary operations. A root
 * close has the additional native lease fence across other File bindings. */
enum RootedFileFacet {
    | Directory(LinuxDirectory)
    | Opening(RootedOpening)
}

class RootedFileBinding <: ProviderBinding & AttachedOpeningFile {
    private let engine: LinuxEngine
    private let file: CPointer<Unit>
    private let closeNode: CPointer<Unit>
    private let facet: RootedFileFacet
    private var reserved: ?Pending = None

    init(engine: LinuxEngine, file: CPointer<Unit>, closeNode: CPointer<Unit>, facet: RootedFileFacet) {
        this.engine = engine
        this.file = file
        this.closeNode = closeNode
        this.facet = facet
    }

    public func attach(host: ProviderHost): AttachedProvider {
        if (reserved.isSome()) { throw IllegalStateException("Rooted binding already attached") }
        reserved = Some(Pending(engine, host, None, closeNode, file, Submission(FileCloseOpcode)))
        return this
    }

    public func invokeOpen(admission: Admission, context: CallContext, nativeBytes: Int64): Unit {
        if (let RootedFileFacet.Opening(source) <- facet) {
            let port = reserved.getOrThrow().host
            if (let Some(submission) <- source.submission(nativeBytes)) {
                engine.submitNative(port, admission, context, file, submission, opening: Some(source))
            } else {
                let failure = Completion(IOErrorKind.LimitExceeded.statusCode)
                port.publish(admission, port.decideBeforeDelegation(admission, failure), true)
            }
            return
        }
        throw IllegalStateException("A directory binding cannot acquire a data descriptor")
    }

    public func invoke(admitted: AdmittedRequest): Unit {
        let ending = reserved.getOrThrow()
        match (admitted.request) {
            case Close =>
                if (let RootedFileFacet.Directory(root) <- facet) { root.seal() }
                engine.submitReservedClose(ending, admitted.admission)
            case ReadSeq(_, _) =>
                engine.submit(ending.host, admitted, file)
            case _ => throw IllegalStateException("A rooted file permits sequential read and close only")
        }
    }

    // The host joins this adapter only after its native Close record returns.
    // There is no per-binding dispatcher or independent reference to release.
    public func shutdown(): Unit { () }
}
