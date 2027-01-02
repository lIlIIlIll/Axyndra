package oros.http

import oros.concurrent.{CancellationSource, TaskScope, spawnScoped}
import oros.io.{IOException, IOOptions}
import oros.net.NetworkStage
import oros.time.{Clock, MonotonicInstant, WakeToken}
import std.sync.Monitor

private enum Http1UploadVote { | Pending | Ready | Sending | Done }

private type ContinuedResponse = (Http1ResponseHead, ?Array<Http1ResponseHead>)
private enum ContinueEnd { | Pending | Published | Expired(Http1StageTimeout) }
private enum ContinueWrite { | Skipped | Sent(Bool) | Failed(IOException, Bool) }

private class Http1UploadGate {
    private let gate = Monitor()
    private var vote = Http1UploadVote.Pending
    private var epoch: Int64 = 0
    private var end = ContinueEnd.Pending

    func approve(): Unit {
        synchronized(gate) {
            if (let Http1UploadVote.Pending <- vote) { vote = Http1UploadVote.Ready; changed() }
        }
    }

    func completeParser(): ?Http1StageTimeout {
        synchronized(gate) {
            let expiry = if (let ContinueEnd.Expired(error) <- end) { Some(error) } else { None<Http1StageTimeout> }
            if (let ContinueEnd.Pending <- end) { end = ContinueEnd.Published }
            finishUnclaimedUpload()
            expiry
        }
    }

    func expireResponse(error: Http1StageTimeout): Bool {
        synchronized(gate) {
            if (let ContinueEnd.Pending <- end) {
                end = ContinueEnd.Expired(error)
                finishUnclaimedUpload()
                return true
            }
            false
        }
    }

    func responseWonUploadFailure(): Bool {
        synchronized(gate) {
            if (let ContinueEnd.Expired(_) <- end) { return true }
            end = ContinueEnd.Published
            false
        }
    }

    // Only the exchange owner can move Ready to Sending. Once admitted, the
    // writer reports its own exact progress before the parser can be joined.
    private func finishUnclaimedUpload(): Unit {
        match (vote) {
            case Http1UploadVote.Pending | Http1UploadVote.Ready => vote = Http1UploadVote.Done; changed()
            case _ => ()
        }
    }

    func claimUpload(): Bool {
        synchronized(gate) {
            if (let Http1UploadVote.Ready <- vote) { vote = Http1UploadVote.Sending; true } else { false }
        }
    }

    func awaitDecision(clock: Clock, soft: MonotonicInstant, options: IOOptions): Unit {
        // The soft alarm only opens the gate. It never cancels a TCP/TLS read.
        let alarm = clock.scheduleWake(soft, approve)
        var waitingSucceeded = false
        try {
            options.withStopNotifications(clock, { => synchronized(gate) { changed() } }, { =>
                while (true) {
                    let observed = synchronized(gate) {
                        if (let Http1UploadVote.Pending <- vote) { Some(epoch) } else { None<Int64> }
                    }
                    options.checkActive(clock)
                    if (let Some(prior) <- observed) {
                        synchronized(gate) { if (epoch == prior) { gate.wait() } }
                    } else { return }
                }
            })
            options.checkActive(clock)
            waitingSucceeded = true
        } finally {
            if (waitingSucceeded) { alarm.cancelWake() }
            else { try { alarm.cancelWake() } catch (_: Exception) {} catch (_: Error) {} }
        }
    }

    private func changed(): Unit {
        epoch++
        gate.notifyAll()
    }
}

/* Only the response task touches parser state, including a partial head held
 * across the soft alarm. The caller alone touches the one-shot upload. */
func exchangeHttp1Continue(channel: Http1MessageChannel, request: Http1ClientRequest, framing: Http1BodyFraming,
    writing: Http1StageBudget, options: IOOptions, lease: HttpMessageLease
): (Http1ResponseHead, ?Array<Http1ResponseHead>, Bool) {
    let stop = CancellationSource()
    let owner = TaskScope.current().map { scope => scope.registerRetirement({ => lease.stopParticipant(stop) }) }
    try {
        options.withAdditionalCancellation(stop.token, { active =>
            let signals = ContinueSignals(channel.clock, request, options, active, stop)
            let alarm = if (signals.response.capped) {
                signals.response.options.scheduleTrackedDeadline(channel.clock,
                    { failure => signals.expireResponse(failure, lease) }, duringWake: lease.duringStopCallback)
            } else { None<WakeToken> }
            var succeeded = false
            try {
                let result = runContinueUpload(channel, request, framing, writing, lease, signals)
                succeeded = true
                result
            } finally { retireHttpStageWake(alarm, succeeded) }
        })
    } finally { if (let Some(registration) <- owner) { registration.retired() } }
}

private class ContinueSignals {
    let caller: IOOptions
    let active: IOOptions
    let response: Http1StageBudget
    let soft: MonotonicInstant
    let stopParser: CancellationSource
    let upload = Http1UploadGate()

    init(clock: Clock, request: Http1ClientRequest, options: IOOptions, active: IOOptions, stop: CancellationSource) {
        caller = options
        this.active = active
        soft = clock.now() + request.continueWait
        response = Http1StageBudget(NetworkStage.ResponseHeaders, options, clock, request.timeouts)
        stopParser = stop
    }

    func expireResponse(failure: IOException, lease: HttpMessageLease): Unit {
        if (upload.expireResponse(Http1StageTimeout(NetworkStage.ResponseHeaders, failure))) {
            lease.stopParticipant(stopParser)
        }
    }
}

private func runContinueUpload(channel: Http1MessageChannel, request: Http1ClientRequest, framing: Http1BodyFraming,
    writing: Http1StageBudget, lease: HttpMessageLease, signals: ContinueSignals
): (Http1ResponseHead, ?Array<Http1ResponseHead>, Bool) {
    let upload = signals.upload
    let response = spawnScoped {
        try {
            lease.withParticipant({ =>
                parseContinueResponse(channel, request.method, signals.active, upload)
            })
        } finally { let _ = upload.completeParser() }
    }
    var joining = false
    try {
        upload.awaitDecision(channel.clock, signals.soft, signals.caller)
        if (let Some(failure) <- signals.response.expiry(channel.clock)) { signals.expireResponse(failure, lease) }
        let write = if (upload.claimUpload()) {
            sendContinuePayload(channel, request, framing, writing, signals, lease)
        } else { ContinueWrite.Skipped }
        let sent = match (write) {
            case ContinueWrite.Skipped => false
            case ContinueWrite.Sent(complete) => complete
            case ContinueWrite.Failed(failure, duringBody) =>
                if (upload.responseWonUploadFailure()) {
                    joining = true
                    try { let _ = response.await() }
                    catch (expiry: Http1StageTimeout) {
                        let terminal = if (duringBody) { expiry.withInterruptedUpload(failure) }
                            else { expiry.withSecondaryFailure(failure) }
                        // Joining preserves the parser's final-head veto. Only
                        // the original writer witness can survive decoration.
                        if (channel.isContinueTransportFailure(failure)) {
                            channel.recordContinueTransportFailure(terminal)
                        }
                        throw terminal
                    }
                }
                throw failure
        }
        joining = true
        let (head, interim) = try { response.await() } catch (failure: IOException) {
            channel.recordContinueTransportFailure(failure)
            throw failure
        }
        (head, interim, sent)
    } finally {
        if (!joining) {
            try { lease.stopParticipant(signals.stopParser) } catch (_: Exception) {} catch (_: Error) {}
            try { let _ = response.await() } catch (_: Exception) {} catch (_: Error) {}
        }
    }
}

private func sendContinuePayload(channel: Http1MessageChannel, request: Http1ClientRequest, framing: Http1BodyFraming,
    writing: Http1StageBudget, signals: ContinueSignals, lease: HttpMessageLease): ContinueWrite {
    let options = writing.options.withToken(signals.active.token)
    let source = try {
        options.checkActive(channel.clock)
        writing.bodySource(request.body.getOrThrow().open(), signals.caller, channel.clock, lease)
    } catch (failure: IOException) {
        return ContinueWrite.Failed(writing.failure(failure), false)
    }
    try { ContinueWrite.Sent(channel.writeConcurrentBody(source, framing, options)) }
    catch (failure: IOException) {
        let decided = writing.failure(failure)
        if (channel.isBodyTransportFailure(failure)) { channel.recordContinueTransportFailure(decided) }
        ContinueWrite.Failed(decided, true)
    }
}

private func parseContinueResponse(channel: Http1MessageChannel, method: HttpMethod, options: IOOptions,
    upload: Http1UploadGate): ContinuedResponse {
    let result = try {
        channel.readFinalResponseHead(method, options, checkFailedPrefix: true, onContinue: Some(upload.approve))
    }
    catch (failure: Exception) {
        if (!(failure is IOException) || (failure is Http1TruncatedMessage)) {
            channel.headFailureWithoutReplayEvidence = true
        }
        if (let Some(expiry) <- upload.completeParser()) { throw expiry.withSecondaryFailure(failure) }
        throw failure
    }
    // Seeing a final head vetoes replay even if the upload (or its deadline)
    // wins the caller's error. The caller inspects this only after joining us.
    channel.headFailureWithoutReplayEvidence = true
    if (let Some(expiry) <- upload.completeParser()) { throw expiry }
    result
}
