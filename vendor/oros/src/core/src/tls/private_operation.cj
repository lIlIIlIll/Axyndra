package oros.tls

import oros.io.IOOptions
import oros.time.Clock

/* One exclusive handshake owns the pending native key request. The callback
 * runs on that handshake with no engine or transport monitor held. Stops
 * are sampled at the boundaries, not delivered through user notifications. */
class TlsPrivateOperation {
    private let options: IOOptions
    private let clock: Clock

    init(options: IOOptions, clock: Clock) {
        this.options = options
        this.clock = clock
    }

    func run(action: () -> Unit, refuse: () -> Unit): Unit {
        try { options.checkActive(clock); action() }
        catch (failure: Exception) { refuseAfterFailure(refuse); throw failure }
        catch (failure: Error) { refuseAfterFailure(refuse); throw failure }
    }

    func invoke(action: () -> Array<Byte>): Array<Byte> {
        options.checkActive(clock)
        try { action() }
        catch (failure: Exception) {
            options.checkActive(clock)
            throw TlsException(TlsErrorCode.PrivateKeyFailure, "TLS private key service failed", causes: [failure])
        }
    }

    func submit(complete: () -> Unit): Unit {
        options.checkActive(clock)
        complete()
    }

    private func refuseAfterFailure(refuse: () -> Unit): Unit {
        try { refuse() } catch (_: Exception) {} catch (_: Error) {}
    }
}
