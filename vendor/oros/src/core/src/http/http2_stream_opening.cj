package oros.http

import oros.concurrent.CancellationToken
import oros.http.h2.{Http2ConnectionStateMachine, Http2StreamRegistry, Http2StreamStateMachine}
import oros.io.{IOErrorKind, IOException, IOOptions}

// Admission covers one stream number, never the connection or a later retry.
struct Http2StreamOpening {
    Http2StreamOpening(let caller: CancellationToken, let authority: ?HttpConfigurationFence,
        let resourceCharge: ?HttpResourceCharge) {}

    static func reserve(group: ?HttpAdmissionGroup, key: ?HttpResourceKey, options: IOOptions,
        caller: CancellationToken, authority: ?HttpConfigurationFence): Http2StreamOpening {
        if (let Some(bound) <- group && bound.metered) {
            let charge = bound.reserveResource(key.getOrThrow(), HttpResourceKind.Stream, options, caller: caller)
            if (charge.isNone()) { throw IOException(IOErrorKind.Busy, 0) }
            return Http2StreamOpening(caller, authority, charge)
        }
        Http2StreamOpening(caller, authority, None)
    }

    // Failure to obtain a number never transfers the reservation to a view.
    func open(machine: Http2ConnectionStateMachine, registry: Http2StreamRegistry,
        ends: Bool): ?Http2StreamStateMachine {
        var allocated = false
        try {
            let state = machine.tryOpenLocalStream(registry, endStream: ends)
            allocated = state.isSome()
            state
        } finally { if (!allocated) { release() } }
    }

    func release(): Unit {
        if (let Some(charge) <- resourceCharge) { charge.release() }
    }
}
