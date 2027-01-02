/* Wirestack src/internal/http2/duplex_stream.cj, d496a242 (Apache-2.0).
 * The views borrow the stream's receive queue and its send permits. */
package oros.http

import oros.bytes.ByteView
import oros.http.h2.Http2SendPermit
import oros.io.{DirectReader, DirectWriter, IOErrorKind, IOException, IOOptions}
import oros.time.Clock

class Http2StreamReceiver <: DirectReader {
    private let owner: Http2Stream
    private let adopted: Bool

    init(owner: Http2Stream, adopted!: Bool = false) { this.owner = owner; this.adopted = adopted }

    public prop clock: Clock { get() { owner.clock } }

    public func read(destination: Array<Byte>, options!: IOOptions): Int64 {
        options.checkActive(owner.clock)
        if (destination.isEmpty()) {
            return synchronized(owner.gate) {
                owner.checkViewLocked(adopted)
                owner.requireGenerationViewLocked()
                0
            }
        }
        options.withStopNotifications(owner.clock, { => owner.wake() }, { =>
            synchronized(owner.gate) {
                owner.checkViewLocked(adopted)
                owner.requireGenerationViewLocked()
                if (owner.readActive) { throw IOException(IOErrorKind.Busy, 0) }
                owner.readActive = true
                try {
                    while (owner.inbound.isEmpty && !owner.peerEnded && owner.ending.isNone() && !owner.closed &&
                        !owner.generationIsRevokedLocked()) {
                        options.checkActive(owner.clock)
                        owner.gate.wait()
                    }
                    options.checkActive(owner.clock)
                    owner.requireGenerationViewLocked()
                    if (owner.closed) { throw IOException(IOErrorKind.Closed, 0) }
                    if (let Some(reason) <- owner.ending) { throw endingFailure(reason) }
                    let count = min(owner.inbound.length, destination.size)
                    if (count > 0) {
                        owner.consumeCredit(count)
                        owner.inbound.consume(destination, count)
                    }
                    count
                } finally {
                    owner.readActive = false
                }
            }
        })
    }

}

class Http2StreamWriter <: DirectWriter {
    private let owner: Http2Stream
    private let adopted: Bool

    init(owner: Http2Stream, adopted!: Bool = false) { this.owner = owner; this.adopted = adopted }


    public prop clock: Clock { get() { owner.clock } }

    public func write(source: ByteView, options!: IOOptions): Int64 {
        options.checkActive(owner.clock)
        synchronized(owner.gate) {
            owner.checkViewLocked(adopted)
            owner.requireGenerationViewLocked()
            if (source.size == 0) { return 0 }
            if (owner.closed) {
                throw IOException(IOErrorKind.Closed, "HTTP/2 stream is closed")
            }
            if (owner.localEnded || owner.localEndTicket.isSome()) {
                throw owner.outboundClosureLocked()
            }
            if (owner.ending.isSome()) {
                throw endingFailure(owner.ending.getOrThrow())
            }
            if (owner.writeActive) {
                throw IOException(IOErrorKind.Busy, "HTTP/2 stream already has an active writer")
            }
            owner.writeActive = true
        }
        try {
            let remaining = owner.awaitFinalHead(options)
            if (let Some(bytes) <- remaining && source.size > bytes) {
                throw IllegalArgumentException("HTTP/2 DATA would exceed the declared response length")
            }
            let chunk = owner.writer.dataPayloadLimit(source.size)
            while (true) {
                let allowed = match (reserveHttp2Send(owner.flow, owner.id, chunk, options, owner.clock)) {
                    case Some(permit) => permit
                    case None =>
                        synchronized(owner.gate) {
                            owner.requireGenerationViewLocked()
                            if (let Some(reason) <- owner.ending) { throw endingFailure(reason) }
                            if (owner.localEnded) { throw owner.outboundClosureLocked() }
                        }
                        throw IOException(IOErrorKind.Closed, "HTTP/2 DATA admission has ended")
                }
                try {
                    if (let Some(count) <- submit(source, allowed, options)) {
                        if (let Some(bytes) <- remaining) { owner.accountSent(count, bytes) }
                        return count
                    }
                } catch (failure: IOException) {
                    if (let Some(bytes) <- remaining) { owner.accountSent(failure.transferred, bytes) }
                    throw failure
                }
            }
            throw IllegalStateException("unreachable HTTP/2 DATA completion")
        } finally {
            synchronized(owner.gate) { owner.writeActive = false; owner.gate.notifyAll() }
        }
    }

    private func submit(source: ByteView, allowed: Http2SendPermit, options: IOOptions): ?Int64 {
        var handedOff = false
        let ticket = try {
            let validate = { => options.checkActive(owner.clock) }
            synchronized(owner.gate) {
                owner.requireGenerationViewLocked()
                if (owner.closed) { throw IOException(IOErrorKind.Closed, 0) }
                if (owner.localEnded) { throw owner.outboundClosureLocked() }
                if (let Some(reason) <- owner.ending) { throw endingFailure(reason) }
                handedOff = true
                owner.writer.enqueueDataChecked(source, allowed, validate, owner: owner.outboundOwner)
            }
        } finally { if (!handedOff) { let _ = allowed.cancel() } }
        ticket.awaitData(allowed.amount, options)
    }
}
