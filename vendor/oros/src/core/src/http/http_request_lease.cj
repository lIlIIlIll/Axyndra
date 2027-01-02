package oros.http

import oros.net.{NetworkEventKind, NetworkEventOutcome, NetworkObserver}
import oros.time.Clock

// The synchronous caller owns a request through all attempts. Only its final
// response takes the receipt. No intermediate redirect or retry sees it.
class HttpRequestLease {
    private let ledger: HttpRequestLedger
    private let observer: ?NetworkObserver
    private let clock: Clock
    private let requestId: Int64
    private var attemptId: ?Int64 = None
    private var streamId: ?(Int64, Int64) = None
    let key: HttpOriginKey
    var charged = false
    var resource: ?HttpResourceCharge = None

    func releaseResource(): Unit {
        if (let Some(charge) <- resource) {
            resource = None
            charge.release()
        }
    }

    init(ledger: HttpRequestLedger, key: HttpOriginKey, observer: ?NetworkObserver, clock: Clock) {
        this.ledger = ledger
        this.key = key
        this.observer = observer
        this.clock = clock
        requestId = observer.map { sink => sink.nextProtocolId() } ?? 0
        report(NetworkEventKind.RequestStarted, NetworkEventOutcome.Started)
    }

    private func report(kind: NetworkEventKind, outcome: NetworkEventOutcome): Unit {
        if (let Some(sink) <- observer) {
            ledger.duringCallback({ =>
                sink.reportProtocol(kind, outcome, requestId, attemptId, clock, stream: streamId)
            })
        }
    }

    func beginAttempt(): Unit {
        if (let Some(sink) <- observer) {
            attemptId = Some(sink.nextProtocolId())
            report(NetworkEventKind.AttemptStarted, NetworkEventOutcome.Started)
        }
    }

    func endAttempt(succeeded: Bool): Unit {
        report(NetworkEventKind.AttemptCompleted,
            if (succeeded) { NetworkEventOutcome.Succeeded } else { NetworkEventOutcome.Failed })
    }

    func attempt<T>(action: () -> T): T {
        beginAttempt()
        var succeeded = false
        try {
            let value = action()
            succeeded = true
            value
        } finally { endAttempt(succeeded) }
    }

    func fail(): Unit {
        ledger.endCall()
        let _ = ledger.release(this)
        report(NetworkEventKind.RequestCompleted, NetworkEventOutcome.Failed)
    }

    func deliver(response: Http1Response): Http1Response {
        response.bindRequest(this)
        delivered()
        response
    }

    func deliver(stream: Http2Stream): Http2Stream {
        streamId = stream.observationId.map { id => (id, Int64(stream.id.value)) }
        stream.bindRequest(this)
        delivered()
        stream
    }

    func deliver(response: HttpAdaptiveResponse): HttpAdaptiveResponse {
        match (response) {
            case Http1(message) => let _ = deliver(message)
            case Http2(stream) => let _ = deliver(stream)
        }
        response
    }

    private func delivered(): Unit {
        ledger.endCall()
        report(NetworkEventKind.RequestCompleted, NetworkEventOutcome.Succeeded)
        report(NetworkEventKind.BodyStarted, NetworkEventOutcome.Started)
    }

    func finish(consumed: Bool): Unit {
        if (!ledger.release(this)) { return }
        report(NetworkEventKind.BodyCompleted,
            if (consumed) { NetworkEventOutcome.Succeeded } else { NetworkEventOutcome.Discarded })
    }
}
