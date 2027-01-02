package oros.http

import oros.http.h2.{Http2FlowController, Http2SendAdmission, Http2SendEnrollment, Http2SendPermit,
    Http2SendPoll, Http2StreamId}
import oros.io.{IOErrorKind, IOException, IOOptions}
import oros.time.Clock

/** Waits for one logical producer's credit, before claiming the wire writer. */
func reserveHttp2Send(flow: Http2FlowController, id: Http2StreamId, requested: Int64,
    options: IOOptions, clock: Clock): ?Http2SendPermit {
    options.checkActive(clock)
    match (flow.tryReserveOrEnroll(id, requested)) {
        case Http2SendAdmission.Granted(permit) => Some(permit)
        case Http2SendAdmission.Enrolled(enrollment) =>
            var published: ?Http2SendPermit = None
            try {
                published = Http2SendWait(enrollment).acquire(options, clock)
                published
            } finally { enrollment.withdraw(publishGrant: published.isSome()) }
        case Http2SendAdmission.Retired => None
        case Http2SendAdmission.Full => throw IOException(IOErrorKind.Busy, "HTTP/2 send waiter limit")
    }
}

private class Http2SendWait {
    private let enrollment: Http2SendEnrollment
    private var changed = false
    private var provisional: ?Http2SendPermit = None

    init(enrollment: Http2SendEnrollment) { this.enrollment = enrollment }

    func acquire(options: IOOptions, clock: Clock): ?Http2SendPermit {
        var delivered = false
        try {
            options.withStopNotifications(clock, wake, { =>
                park(options, clock)
                // Stop publication can precede delivery of our callback. Do
                // not expose either a grant or retirement on a stale sample.
                options.checkActive(clock)
            })
            delivered = true
            provisional
        } finally {
            if (let Some(permit) <- provisional && !delivered) { let _ = permit.cancel() }
        }
    }

    private func wake(): Unit {
        let gate = enrollment.monitor
        synchronized(gate) { changed = true; gate.notifyAll() }
    }

    private func park(options: IOOptions, clock: Clock): Unit {
        let gate = enrollment.monitor
        while (true) {
            // A custom clock is outside the flow gate. The stop callback
            // closes the interval between this sample and parking.
            options.checkActive(clock)
            synchronized(gate) {
                if (changed) { changed = false; continue }
                match (enrollment.pollLocked()) {
                    case Http2SendPoll.Granted(permit) => provisional = Some(permit); return
                    case Http2SendPoll.Retired => return
                    case Http2SendPoll.Pending => gate.wait()
                }
            }
        }
    }
}

@When[test]
func awaitHttp2SendWaiters(flow: Http2FlowController, count: Int64): Unit {
    let gate = flow.sendMonitorForTest()
    synchronized(gate) { while (flow.sendEnrollmentsForTestLocked() != count) { gate.wait() } }
}
