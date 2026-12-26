package process4cj

import std.time.*

// Restrictive host-side admission only: no process/Run/permission is created.
// Each lease covers one nonblocking syscall, never pipe readiness or a reply.
public interface ProcessWriteLease { func close(): Unit }
public interface ProcessWriteAdmission {
    func check(): Unit
    func enter(): ProcessWriteLease
}

func nativeProcessWriteAdmitted(fd: Int32, data: Array<Byte>, admission: ProcessWriteAdmission,
    cancelled: () -> Bool, chunkSize!: Int64 = 4096): Unit {
    if (chunkSize < 1 || chunkSize > 65536) {
        throw ProcessError(ProcessErrorKind.Io, "guarded stdin chunk size must be within 1..65536")
    }
    let (held, flags): (Int32, Int32) = unsafe {
        let pointer = LibC.malloc<Int32>()
        try {
            pointer.write(0)
            let selected = process4cj_borrow_writer(fd, pointer)
            (selected, pointer.read())
        } finally { LibC.free(pointer) }
    }
    if (held < 0) { throw ProcessError(ProcessErrorKind.Io, "guarded stdin requires an owned pipe") }
    try {
        var offset: Int64 = 0
        while (offset < data.size) {
            if (cancelled()) { throw ProcessError(ProcessErrorKind.Cancelled, "guarded stdin process ended") }
            // A small nonblocking write may fit the current pipe page even
            // when poll does not report POLLOUT. Try the admitted syscall first.
            let chunk = data[offset..(offset + min(chunkSize, data.size - offset))]
            let lease = admission.enter()
            let written = try {
                if (cancelled()) { throw ProcessError(ProcessErrorKind.Cancelled, "guarded stdin process ended") }
                unsafe {
                    let raw = acquireArrayRawData(chunk)
                    try { process4cj_try_write(held, raw.pointer, chunk.size) }
                    finally { releaseArrayRawData(raw) }
                }
            } finally { lease.close() }
            if (written < 0) { throw ProcessError(ProcessErrorKind.BrokenPipe, "guarded stdin write failed") }
            if (written == 0) {
                // No admission lease spans readiness waiting. Revocation
                // since the last syscall must be checked before that wait.
                if (cancelled()) { throw ProcessError(ProcessErrorKind.Cancelled, "guarded stdin process ended") }
                admission.check()
                let ready = unsafe { process4cj_wait_writable(held, 10) }
                if (ready < 0) { throw ProcessError(ProcessErrorKind.BrokenPipe, "guarded stdin is unavailable") }
                if (ready == 0) { sleep(Duration.millisecond) }
            } else { offset += written }
        }
    } finally {
        if (unsafe { process4cj_release_writer(held, flags) } != 0) {
            throw ProcessError(ProcessErrorKind.Io, "guarded stdin descriptor release failed")
        }
    }
}
