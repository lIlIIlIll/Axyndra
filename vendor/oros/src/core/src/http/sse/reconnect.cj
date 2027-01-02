/* Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea, src/sse/session.cj
 * and session_policy.cj (Apache-2.0). The current pull owns the wait and response. */
package oros.http.sse

import oros.http.{Http1RequestFailureStage, Http1TruncatedMessage}
import oros.io.{IOErrorKind, IOFailureReason, IOException, IOOptions}
import oros.net.{ConnectDisposition, ConnectRaceFailure, NetworkErrorCode, NetworkIOException, NetworkPhase}
import oros.time.{Clock, MonotonicInstant}
import std.random.Random
import std.sync.Monitor

struct SseReadFailure {
    let error: IOException
    let mayReconnect: Bool
    init(error: IOException, mayReconnect: Bool) {
        this.error = error
        this.mayReconnect = mayReconnect
    }
}

struct SseReadResult {
    let count: Int64
    let failure: ?SseReadFailure
    init(count: Int64, failure!: ?SseReadFailure = None) {
        this.count = count
        this.failure = failure
    }
}

func sseRecoverableOpen(phase: ?Http1RequestFailureStage, error: IOException): Bool {
    match (phase) {
        case Some(Http1RequestFailureStage.Assembly) =>
            if (let Some(race) <- (error as ConnectRaceFailure)) { sseExhaustedTcpRace(race) }
            else { sseTcpDialFailure(error) }
        case Some(Http1RequestFailureStage.RequestHead) => sseSocketFailure(error)
        case Some(Http1RequestFailureStage.ResponseHead) => sseRecoverableBody(error)
        case None => false
    }
}

private func sseExhaustedTcpRace(race: ConnectRaceFailure): Bool {
    if (!race.allCandidatesFailed || race.cleanupError.isSome()) { return false }
    let attempts = race.attempts
    if (attempts.isEmpty()) { return false }
    for (attempt in attempts) {
        if (let ConnectDisposition.Failed <- attempt.disposition && let Some(error) <- attempt.error &&
            sseTcpDialFailure(error)) { continue }
        return false
    }
    true
}

func sseRecoverableBody(error: IOException): Bool { error is Http1TruncatedMessage || sseSocketFailure(error) }

private func sseSocketFailure(error: IOException): Bool {
    match (error.failureReason) {
        case Some(IOFailureReason.SocketReset) => error.kind == IOErrorKind.Other
        case Some(IOFailureReason.SocketBrokenPipe) => error.kind == IOErrorKind.Other || error.kind == IOErrorKind.BrokenPipe
        case _ => false
    }
}

private func sseTcpDialFailure(error: Exception): Bool {
    if (let Some(dial) <- (error as NetworkIOException) && dial.kind == IOErrorKind.Other) {
        return match (dial.phase) {
            case NetworkPhase.TcpConnect => match (dial.code) {
                case NetworkErrorCode.ConnectRefused | NetworkErrorCode.NetworkUnreachable | NetworkErrorCode.HostUnreachable => true
                case _ => false
            }
            case _ => false
        }
    }
    false
}

class SseReconnect {
    let body: SseHttpBody
    let maximum: Int64
    private let policy: SseSessionPolicy
    private var base: Duration
    private var random: ?Random = None
    private let gate = Monitor()
    private var signalled = false

    init(body: SseHttpBody, policy: SseSessionPolicy) {
        this.body = body
        this.policy = policy
        maximum = policy.maximumReconnects
        base = policy.initialRetryDelay
    }

    func wait(options: IOOptions, hint: ?UInt64): Unit {
        let clock = body.clock
        options.checkActive(clock)
        if (let Some(ms) <- hint) { base = sseDelayHint(ms, policy) }
        let delay = if (policy.jitterPermille == 0) { base } else { sseJitteredDelay(base, policy, draw) }
        let due = clock.now() + delay
        let wake = { => synchronized(gate) { signalled = true; gate.notifyAll() } }
        options.withStopNotifications(clock, wake, { =>
            options.checkActive(clock)
            let alarm = clock.scheduleWake(due, wake)
            try { awaitDue(options, clock, due) } finally { alarm.cancelWake() }
        })
        base = min(policy.maximumRetryDelay, base * 2)
    }

    private func awaitDue(options: IOOptions, clock: Clock, due: MonotonicInstant): Unit {
        while (true) {
            synchronized(gate) { signalled = false }
            options.checkActive(clock)
            if (clock.now() >= due) { return }
            synchronized(gate) { while (!signalled) { gate.wait() } }
        }
    }

    private func draw(upper: UInt64): UInt64 {
        if (random.isNone()) { random = Some(Random()) }
        random.getOrThrow().nextUInt64(upper)
    }
}

func sseDelayHint(milliseconds: UInt64, policy: SseSessionPolicy): Duration {
    let maxMilliseconds = UInt64(policy.maximumRetryDelay.toNanoseconds() / 1_000_000)
    if (milliseconds > maxMilliseconds) { return policy.maximumRetryDelay }
    max(policy.minimumRetryDelay, Int64(milliseconds) * Duration.millisecond)
}

func sseJitteredDelay(base: Duration, policy: SseSessionPolicy, draw: (UInt64) -> UInt64): Duration {
    let ns = base.toNanoseconds()
    let magnitude = ns / 1000 * policy.jitterPermille
    if (magnitude == 0) { return base }
    let delta = Int64(draw(UInt64(2 * magnitude + 1))) - magnitude
    min(policy.maximumRetryDelay, max(policy.minimumRetryDelay, Duration.nanosecond * (ns + delta)))
}
