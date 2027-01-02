/* Session admission and retirement adapted from Wirestack src/internal/tls_engine/connection.cj
 * at d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0), using Oros I/O lanes. */
package oros.tls

import oros.io.{IOFailureReason, IOErrorKind, IOException, IOOptions}
import oros.time.Clock
import std.sync.Monitor

/* Admission and real release: one decision, one counter. */
enum TlsLane { | Control | Read | Write }

private enum TlsAdmission {
    | Open
    | ClosingGracefully
    | Stopped

    func isOpen(): Bool { if (let Open <- this) { true } else { false } }
}

class TlsLifecycle {
    private let gate = Monitor()
    private var admission = TlsAdmission.Open
    private var active = 0
    private var reading = false
    private var writing = false
    private var claimed = false
    private var releaseFailure: ?TlsCleanupFailure = None
    private var nativeFailure: ?TlsCleanupFailure = None
    private var nativeReleased = false
    private var released = false

    /* False once admission stopped: the caller must not touch the engine. */
    func admit(lane!: TlsLane = TlsLane.Control): Bool {
        synchronized(gate) {
            if (!admission.isOpen()) {
                if (let TlsLane.Read <- lane && let TlsAdmission.ClosingGracefully <- admission) {
                    throw TlsException(IOFailureReason.LocalReadRetired)
                }
                return false
            }
            match (lane) {
                case TlsLane.Read =>
                    if (reading) { throw IOException(IOErrorKind.Busy, 0) }
                    reading = true
                case TlsLane.Write =>
                    if (writing) { throw IOException(IOErrorKind.Busy, 0) }
                    writing = true
                case TlsLane.Control => ()
            }
            active += 1
            true
        }
    }

    /* The last returning direction releases the engine. */
    func leave(lane!: TlsLane = TlsLane.Control): Bool {
        synchronized(gate) {
            match (lane) {
                case TlsLane.Read => reading = false
                case TlsLane.Write => writing = false
                case TlsLane.Control => ()
            }
            active -= 1
            gate.notifyAll()
            active == 0 && !admission.isOpen() && !claimed
        }
    }

    /* Stops admission once and reports whether this caller must release. */
    func stop(clean!: Bool = false): Bool {
        synchronized(gate) {
            if (!clean || admission.isOpen()) { admission = TlsAdmission.Stopped }
            gate.notifyAll()
            active == 0 && !claimed
        }
    }

    func admitShutdown(): Bool {
        synchronized(gate) {
            if (!admission.isOpen()) { return false }
            admission = TlsAdmission.ClosingGracefully
            active++
            true
        }
    }

    func awaitOtherCalls(clock: Clock, options: IOOptions): Unit {
        options.withStopNotifications(clock, { => synchronized(gate) { gate.notifyAll() } }, { =>
            synchronized(gate) {
                while (active > 1) {
                    options.checkActive(clock)
                    gate.wait()
                }
                options.checkActive(clock)
            }
        })
    }

    /* Marks the release so it happens exactly once. */
    func claimRelease(): Bool {
        synchronized(gate) {
            if (claimed || admission.isOpen() || active != 0) { return false }
            claimed = true
            true
        }
    }

    func isStopping(): Bool { synchronized(gate) { !admission.isOpen() } }

    func completeRelease(failure: ?TlsCleanupFailure): Unit {
        synchronized(gate) {
            releaseFailure = failure
            released = true
            gate.notifyAll()
        }
    }

    /* Engine release finished with no cleanup failure. This says nothing about
     * the transport; the session combines both facts. */
    func releaseConfirmed(): Bool { synchronized(gate) { released && releaseFailure.isNone() } }

    /* The native half alone, before any raw-stop outcome is folded in. */
    func nativeReleaseConfirmed(): Bool { synchronized(gate) { nativeReleased && nativeFailure.isNone() } }

    func completeNativeRelease(failure: ?TlsCleanupFailure): Unit {
        synchronized(gate) { nativeFailure = failure; nativeReleased = true; gate.notifyAll() }
    }

    /* Public abort waits here for the real release. */
    func awaitRelease(): Unit {
        synchronized(gate) {
            while (!released) { gate.wait() }
            if (let Some(failure) <- releaseFailure) { failure.raise() }
        }
    }
}
