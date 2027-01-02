package oros.http

import oros.io.{IOErrorKind, IOFailureReason, IOException, IOOptions}
import oros.net.{ConnectDisposition, ConnectRaceFailure, DnsError, DnsResolveReason, NetworkErrorCode,
    NetworkIOException, NetworkPhase}
import oros.time.Clock

/**
 * 声明方法的重放安全性，不允许重放一次性正文。
 */
public enum HttpRetrySafety { /** 仅允许 GET、HEAD、PUT、DELETE、OPTIONS 和 TRACE 方法。 */ | IdempotentMethods /** 调用方显式确认操作可以重复执行。 */ | ExplicitlySafe }

/**
 * 限制单次逻辑请求的尝试次数，仍需满足故障和预算条件。
 */
public struct HttpRetryPolicy {
    /**
     * 记录包含首次请求在内的尝试次数上限。
     * @return 包含首次请求在内的尝试次数上限。
     */
    public let maximumAttempts: Int64
    /**
     * 记录允许重试的方法范围。
     * @return 允许重试的方法范围。
     */
    public let safety: HttpRetrySafety

    /**
     * 设定重试边界。
     * @param maximumAttempts 一至十次，默认两次，设为一表示不再尝试。
     * @param safety 默认仅允许幂等方法。
     * @throws IllegalArgumentException 次数不在一至十之间。
     */
    public init(maximumAttempts!: Int64 = 2, safety!: HttpRetrySafety = HttpRetrySafety.IdempotentMethods) {
        if (maximumAttempts < 1 || maximumAttempts > 10) {
            throw IllegalArgumentException("HTTP retry attempt limit must be in 1..10")
        }
        this.maximumAttempts = maximumAttempts
        this.safety = safety
    }

    func permits(request: Http1ClientRequest): Bool {
        if (let Some(body) <- request.body && let HttpBodyOwnership.OneShot <- body.ownership) { return false }
        if (let HttpRetrySafety.ExplicitlySafe <- safety) { return true }
        match (request.method.value) {
            case "GET" | "HEAD" | "PUT" | "DELETE" | "OPTIONS" | "TRACE" => true
            case _ => false
        }
    }
}

func retryableHttp1Failure(error: Exception, evidence: Http1AttemptEvidence): Bool {
    match (evidence.stageFor(error)) {
        case Some(Http1RequestFailureStage.Assembly) => confirmedOpeningFailure(error)
        case Some(Http1RequestFailureStage.RequestHead) | Some(Http1RequestFailureStage.ResponseHead) =>
            confirmedExchangeFailure(error)
        case None => evidence.isRetiredWireFailure(error) && confirmedExchangeFailure(error)
    }
}

func retryableOpeningFailure(error: Exception, evidence: Http1AttemptEvidence): Bool {
    if (let Some(Http1RequestFailureStage.Assembly) <- evidence.stageFor(error)) {
        return confirmedOpeningFailure(error)
    }
    false
}

func retryBudgetActive(options: IOOptions, clock: Clock): Bool {
    try { options.checkActive(clock); true } catch (_: IOException) { false }
}

private func confirmedExchangeFailure(error: Exception): Bool {
    confirmedSocketFailure(error) || (error is Http1StageTimeout)
}

private func confirmedOpeningFailure(error: Exception): Bool {
    if (let Some(dns) <- (error as DnsError)) {
        if (let DnsResolveReason.TemporaryFailure <- dns.reason) { return true }
        return false
    }
    if (let Some(lookup) <- (error as NetworkIOException) && lookup.kind == IOErrorKind.Other &&
        let NetworkPhase.Dns <- lookup.phase && let NetworkErrorCode.TemporaryFailure <- lookup.code) {
        return true
    }
    if (let Some(race) <- (error as ConnectRaceFailure)) {
        if (!race.allCandidatesFailed || race.cleanupError.isSome()) { return false }
        let attempts = race.attempts
        return !attempts.isEmpty() && attempts.all({ attempt =>
            if (let ConnectDisposition.Failed <- attempt.disposition && let Some(cause) <- attempt.error) {
                retryableTcpFailure(cause)
            } else { false }
        })
    }
    retryableTcpFailure(error)
}

private func retryableTcpFailure(error: Exception): Bool {
    if (let Some(dial) <- (error as NetworkIOException) && dial.kind == IOErrorKind.Other &&
        let NetworkPhase.TcpConnect <- dial.phase) {
        return match (dial.code) {
            case NetworkErrorCode.ConnectRefused | NetworkErrorCode.NetworkUnreachable |
                NetworkErrorCode.HostUnreachable => true
            case _ => false
        }
    }
    false
}

private func confirmedSocketFailure(error: Exception): Bool {
    if (let Some(wire) <- (error as IOException)) {
        return match ((wire.kind, wire.failureReason)) {
            case (IOErrorKind.Other, Some(IOFailureReason.SocketReset)) |
                (IOErrorKind.Other, Some(IOFailureReason.SocketBrokenPipe)) => true
            case (IOErrorKind.BrokenPipe, Some(IOFailureReason.SocketBrokenPipe)) => true
            case _ => false
        }
    }
    false
}
