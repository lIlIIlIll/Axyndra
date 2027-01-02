package oros.http

import oros.io.{DirectReader, IOErrorKind, IOException, IOOptions}
import oros.time.Clock
import std.sync.AtomicBool

// Unlike a limited prefix reader, a message cannot synthesize EOF at the
// limit. Only the next real read can authorize the final chunk or END_STREAM.
private enum UploadBoundary {
    | Reading
    | Ended
    | Failed(IOException)
    | Interrupted
}

class BoundedMessageReader <: DirectReader {
    private let source: DirectReader
    private var remaining: Int64
    private var boundary = UploadBoundary.Reading
    private let reading = AtomicBool(false)

    init(source: DirectReader, maximum: Int64) {
        this.source = source
        remaining = maximum
    }

    public prop clock: Clock { get() { source.clock } }

    public func read(destination: Array<Byte>, options!: IOOptions): Int64 {
        options.checkClock(clock)
        if (destination.isEmpty()) { return 0 }
        if (!reading.compareAndSwap(false, true)) { throw IOException(IOErrorKind.Busy, 0) }
        try {
            options.checkActive(clock)
            match (boundary) {
                case Ended => return 0
                case Failed(error) => throw error
                case Interrupted => throw IllegalStateException("Upload reader was interrupted")
                case Reading => ()
            }
            if (remaining == 0) { return probe(options) }
            let target = if (destination.size > remaining) { destination.slice(0, remaining) } else { destination }
            let count = try { source.read(target, options: options) } catch (error: IOException) {
                account(error.transferred, target.size)
                throw error
            }
            account(count, target.size)
            if (count == 0) { boundary = UploadBoundary.Ended }
            count
        } finally { reading.store(false) }
    }

    private func account(count: Int64, requested: Int64): Unit {
        if (count < 0 || count > requested) {
            boundary = UploadBoundary.Interrupted
            throw IllegalStateException("Invalid upload reader progress")
        }
        remaining -= count
    }

    private func probe(options: IOOptions): Int64 {
        // Never touch the caller's destination. Even an exceptional exit
        // must not allow a second probe to consume another byte.
        let byte = [0u8]
        boundary = UploadBoundary.Interrupted
        let count = try { source.read(byte, options: options) } catch (error: IOException) {
            if (error.transferred > 1) { throw IllegalStateException("Invalid upload probe progress") }
            let failure = error.rebasedTransfer(0)
            boundary = UploadBoundary.Failed(failure)
            throw failure
        }
        if (count == 0) {
            boundary = UploadBoundary.Ended
            return 0
        }
        if (count != 1) { throw IllegalStateException("Invalid upload probe result") }
        let failure = IOException(IOErrorKind.LimitExceeded, "HTTP body exceeds its streaming byte limit")
        boundary = UploadBoundary.Failed(failure)
        throw failure
    }
}
