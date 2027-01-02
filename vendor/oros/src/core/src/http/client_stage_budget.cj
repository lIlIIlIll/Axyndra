package oros.http

import oros.concurrent.CancellationSource
import oros.io.{DirectReader, IOErrorKind, IOException, IOOptions}
import oros.net.{NetworkBudget, NetworkStage, NetworkTimeoutPolicy}
import oros.time.{Clock, WakeToken}
import std.sync.Monitor

/**
 * 由 HTTP/1 指定阶段的期限触发的超时，不代表任意 TimedOut 错误。
 */
public class Http1StageTimeout <: IOException {
    /**
     * 记录实际触发超时的网络阶段。
     * @return 实际触发超时的网络阶段。
     */
    public let stage: NetworkStage
    /**
     * 记录响应期限中断上传时已接受的有效载荷字节数，无法提供时为 None。
     * @return 响应期限中断上传时已接受的有效载荷字节数，无法提供时为 None。
     */
    public let interruptedUploadBytes: ?Int64

    init(stage: NetworkStage, primary: IOException) {
        super(IOErrorKind.TimedOut, primary.transferred, nativeStatus: primary.nativeStatus, causes: [primary])
        this.stage = stage
        this.interruptedUploadBytes = None
    }

    private init(previous: Http1StageTimeout, child: Exception, uploaded: ?Int64) {
        super(IOErrorKind.TimedOut, previous.transferred, nativeStatus: previous.nativeStatus, causes: [previous, child])
        this.stage = previous.stage
        this.interruptedUploadBytes = uploaded
    }

    func withSecondaryFailure(error: Exception): Http1StageTimeout { Http1StageTimeout(this, error, None) }

    func withInterruptedUpload(error: IOException): Http1StageTimeout {
        Http1StageTimeout(this, error, Some(error.transferred))
    }
}

/* Start each stage at its wire boundary, always from the same leased call. */
struct Http1StageBudget {
    let options: IOOptions
    private let stage: NetworkStage
    let capped: Bool

    init(stage: NetworkStage, options: IOOptions, clock: Clock, policy: NetworkTimeoutPolicy) {
        this.stage = stage
        if (policy.cap(stage).isSome()) {
            let selected = NetworkBudget(clock, options: options, policy: policy).forStage(stage)
            this.capped = selected.deadlineStage.isSome()
            this.options = if (capped) { selected.options.trackingDeadline() } else { options }
        } else {
            this.capped = false
            this.options = options
        }
    }

    func failure(error: IOException): IOException {
        if (capped && options.deadlineCaused(error)) { return Http1StageTimeout(stage, error) }
        error
    }

    func expiry(clock: Clock): ?IOException {
        try { options.checkActive(clock); None }
        catch (error: IOException) {
            if (options.deadlineCaused(error)) { return Some(error) }
            None
        }
    }

    func bodySource(reader: DirectReader, caller: IOOptions, clock: Clock, lease: HttpMessageLease): DirectReader {
        if (!capped || refEq(reader.clock.now().domain, options.deadline.getOrThrow().domain)) { return reader }
        HttpDeadlineBodySource(reader, caller, clock, reader.clock, lease.duringStopCallback)
    }
}

private enum BodyReadEnd { | Pending | Published | Expired(IOException) }

private class BodyReadExpiry {
    private let gate = Monitor()
    private var end = BodyReadEnd.Pending

    func expire(failure: IOException): Bool {
        synchronized(gate) {
            if (let BodyReadEnd.Pending <- end) { end = BodyReadEnd.Expired(failure); true } else { false }
        }
    }

    func publish(): ?IOException {
        synchronized(gate) {
            if (let BodyReadEnd.Expired(failure) <- end) { return Some(failure) }
            end = BodyReadEnd.Published
            None
        }
    }
}

/* A foreign-clock producer keeps its original options. Only this stage's
 * deadline is routed as a cancellation, never relabelled onto its clock. */
class HttpDeadlineBodySource <: DirectReader {
    private let reader: DirectReader
    private let caller: IOOptions
    private let wireClock: Clock
    private let viewClock: Clock
    private let duringWake: (() -> Unit) -> Unit

    init(reader: DirectReader, caller: IOOptions, wireClock: Clock, viewClock: Clock,
        duringWake: (() -> Unit) -> Unit) {
        this.reader = reader
        this.caller = caller
        this.wireClock = wireClock
        this.viewClock = viewClock
        this.duringWake = duringWake
    }

    public prop clock: Clock { get() { viewClock } }

    public func read(destination: Array<Byte>, options!: IOOptions): Int64 {
        options.checkActive(wireClock)
        let stop = CancellationSource()
        let outcome = BodyReadExpiry()
        let alarm = options.scheduleTrackedDeadline(wireClock, { failure =>
            if (outcome.expire(failure)) { stop.cancel() }
        }, duringWake: duringWake)
        var succeeded = false
        try {
            let count = try {
                caller.withToken(options.token).withAdditionalCancellation(stop.token,
                    { child => reader.read(destination, options: child) })
            } catch (failure: IOException) {
                if (let Some(error) <- outcome.publish()) {
                    throw error.rebasedTransfer(failure.transferred, [failure])
                }
                throw failure
            }
            if (let Some(error) <- outcome.publish()) { throw error.rebasedTransfer(count) }
            succeeded = true
            count
        } finally { retireHttpStageWake(alarm, succeeded) }
    }
}

func retireHttpStageWake(alarm: ?WakeToken, succeeded: Bool): Unit {
    if (let Some(wake) <- alarm) {
        if (succeeded) { wake.cancelWake() }
        else { try { wake.cancelWake() } catch (_: Exception) {} catch (_: Error) {} }
    }
}
