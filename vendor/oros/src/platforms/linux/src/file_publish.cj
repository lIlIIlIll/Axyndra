package oros_linux

import oros.bytes.ByteView
import oros.fs.{AtomicFilePublisher, FilePublishMode}
import oros.io.{DirectFile, IOException, IOErrorKind, IOOptions, writeAllDirect}
import std.collection.ArrayList

// Mirrors ol_stage_result. Only a successful begin transfers the two handles.
@C
struct StageResult {
    var stage: CPointer<Unit> = CPointer<Unit>()
    var file: CPointer<Unit> = CPointer<Unit>()
    var removal: Int32 = 0
    var pinClose: Int32 = 0
    var fileClose: Int32 = 0
    var directoryClose: Int32 = 0
}

// Synchronous metadata operations, not FastNative. All buffers are native
// allocations. No address into managed storage survives a blocking call.
foreign {
    func ol_file_stage_begin_v2(lease: CPointer<Unit>, name: CString, size: Int64,
        result: CPointer<StageResult>): Int32
    func ol_file_stage_publish(stage: CPointer<Unit>, replace: Int32): Int32
    func ol_file_stage_abort(stage: CPointer<Unit>): Int32
}

private func stageFailure(status: Int32, result: StageResult): IOException {
    let primary = IOException(IOErrorKind.Other, 0, nativeStatus: -status)
    if (result.removal == 0 && result.pinClose == 0 && result.fileClose == 0 && result.directoryClose == 0) {
        return primary
    }
    let causes = ArrayList<Exception>()
    causes.add(primary)
    for (code in [result.removal, result.pinClose, result.fileClose, result.directoryClose]) {
        if (code < 0) { causes.add(IOException(IOErrorKind.Other, 0, nativeStatus: -code)) }
    }
    primary.rebasedTransfer(0, causes.toArray())
}

private func beginStage(root: LinuxDirectory, name: String): (CPointer<Unit>, CPointer<Unit>) {
    let slots = LibC.malloc<StageResult>()
    try {
        let text = unsafe { LibC.mallocCString(name) }
        try {
            let lease = root.acquireDirectoryLease()
            // begin consumes the lease even on failure. Both result slots belong
            // to this call and are transferred independently on success.
            let status = unsafe { ol_file_stage_begin_v2(lease, text, name.size, slots) }
            let result = unsafe { slots.read() }
            if (status < 0) { throw stageFailure(status, result) }
            (result.stage, result.file)
        } finally { unsafe { LibC.free(text.getChars()) } }
    } finally { unsafe { LibC.free(slots) } }
}

private func prepareStage(file: DirectFile, source: ByteView, options: IOOptions): Unit {
    var written = false
    var primary: ?IOException = None
    var completed = false
    try {
        writeAllDirect(file, source, options: options)
        written = true
        file.flush(options: options)
        if (file.length(options: options) != source.size) { throw IOException(IOErrorKind.InvalidData, 0) }
        completed = true
    } catch (error: IOException) {
        primary = Some(error)
        if (written) { throw error.rebasedTransfer(source.size) }
        throw error
    } finally {
        try { file.close() }
        catch (cleanup: Exception) {
            if (let Some(error) <- primary) {
                let accepted = if (written) { source.size } else { error.transferred }
                throw error.rebasedTransfer(accepted, [error, cleanup])
            }
            if (completed) {
                if (let Some(error) <- (cleanup as IOException)) { throw error.rebasedTransfer(source.size) }
                throw cleanup
            }
        } catch (fatal: Error) {
            if (completed) { throw fatal }
        }
    }
}

// A callback owns its exception, including any I/O progress and cause snapshot.
// Linux exposes a writable cause link, so no wrapper needs to replace that object.
private func abortPublication(stage: CPointer<Unit>, primary: Exception, checking: Bool): Exception {
    let status = unsafe { ol_file_stage_abort(stage) }
    if (status == 0) { return primary }
    let cleanup = IOException(IOErrorKind.Other, 0, nativeStatus: -status)
    if (!checking && let Some(io) <- (primary as IOException)) {
        return io.rebasedTransfer(io.transferred, [io, cleanup])
    }
    cleanup.causedBy = primary.causedBy
    primary.causedBy = Some(cleanup)
    primary
}

/**
 * 为可信目录提供原子文件发布能力，通过临时文件写入并重命名发布目标。
 */
extend LinuxDirectory <: AtomicFilePublisher {
    /**
     * 同步将整块字节写入同目录临时文件，通过复查后再重命名发布，不提供持久化屏障。调用方须拥有该目录并在复查期间串行化外部变更。
     *
     * @param name 单个目标文件名，1 至 4096 字节，不能为 `.`、`..`，不能含路径分隔符或 ASCII 控制字符。
     * @param source 本次借用的完整文件内容。
     * @param mode 发布模式，`CreateOnly` 拒绝覆盖已有目标，`Replace` 允许原子替换。
     * @param beforePublish 写入完成、正式发布前执行的同步复查回调；抛出异常时保留原异常身份并中止暂存，若中止也失败则将其 I/O 错误链入 `causedBy` 前端。
     * @param options 调用方的取消与截止时间，期限须与引擎时钟同域。
     * @throws IllegalArgumentException 文件名无效或期限时钟域不匹配。
     * @throws IllegalStateException 不在任务作用域内，或调用来自文件完成分发线程。
     * @throws IOException 目录正有另一发布在进行、已取消或超时、目录关闭或暂存及发布失败。
     */
    public func writeAtomically(name: String, source: ByteView, mode: FilePublishMode,
        beforePublish: () -> Unit, options!: IOOptions): Unit {
        checkChild(name, options)
        let engine = claimPublish()
        try {
            let (stage, native) = beginStage(this, name)
            var ownsStage = true
            var checking = false
            try {
                prepareStage(engine.bindOwnedFile(native).direct, source, options)
                checkPublication(options, source.size)
                checking = true
                beforePublish()
                checking = false
                checkPublication(options, source.size)
                let replace: Int32 = match (mode) { case CreateOnly => 0; case Replace => 1 }
                // Success consumes stage. No fallible work follows the rename.
                let status = unsafe { ol_file_stage_publish(stage, replace) }
                if (status < 0) { throw IOException(IOErrorKind.Other, source.size, nativeStatus: -status) }
                ownsStage = false
            } catch (error: Exception) {
                ownsStage = false
                throw abortPublication(stage, error, checking)
            } finally {
                // Error has no cause channel. Abort without allocating or replacing it.
                if (ownsStage) { unsafe { ol_file_stage_abort(stage) } }
            }
        } finally { finishPublish() }
    }

    private func checkPublication(options: IOOptions, accepted: Int64): Unit {
        try { options.checkActive(clock) } catch (error: IOException) { throw error.rebasedTransfer(accepted) }
    }
}
