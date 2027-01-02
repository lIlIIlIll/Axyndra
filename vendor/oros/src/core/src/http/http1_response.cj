package oros.http

import oros.io.{DirectReader, DirectResource, IOOptions}
import oros.time.Clock
import std.sync.Monitor

/* One H1 response can return only its own exclusive physical checkout. */
abstract class Http1PoolLease {
    let connection: HttpClientConnection

    init(connection: HttpClientConnection) { this.connection = connection }

    public func authorizeDelivery(options: IOOptions): Unit
    public func returnToPool(options: IOOptions): Bool
    public func leaveCheckout(): Unit
    public open func withResponseRelease<T>(body: () -> T): T { body() }
    public open func markDraining(): Unit { () }
    public open func revocationFence(): ?HttpConfigurationFence { None }

    func withRevocationWake<T>(options: IOOptions, body: (IOOptions) -> T): T {
        if (let Some(fence) <- revocationFence()) { return fence.withWake(options, body) }
        body(options)
    }
    /* Only an H1 checkout can transfer its physical connection out of the ledger. */
    public open func transferUpgraded(): ?Http1UpgradeTransfer { None<Http1UpgradeTransfer> }

    func returnAfterFailure(options: IOOptions): Unit {
        try { let _ = returnToPool(options) } catch (_: Exception) {} catch (_: Error) {}
    }
}

/**
 * 持有当前消息租约的流式响应；读完后仍须释放。
 */
public class Http1Response <: DirectReader & DirectResource {
    /**
     * 记录最终响应头，不含先前的信息响应。
     * @return 最终响应头，不含先前的信息响应。
     */
    public let head: Http1ResponseHead
    /**
     * 记录与本响应共享读取位置的正文读取器。
     * @return 与本响应共享读取位置的正文读取器。
     */
    public let body: Http1BodyReader
    private let informational: ?Array<Http1ResponseHead>

    /**
     * 读取最终响应之前按接收顺序保留的信息头数组。
     * @return 最终响应之前按接收顺序保留的信息头数组。
     */
    public prop interim: Array<Http1ResponseHead> {
        get() {
            if (let Some(prior) <- informational) { prior.clone() } else { Array<Http1ResponseHead>() }
        }
    }

    private let connection: HttpClientConnection
    private let keepAlive: Bool
    private let poolLease: ?Http1PoolLease
    /* D-037: set once, by the client, on the response the caller receives.
     * Nothing is settled until this response is released or abandoned. */
    private var requestLease: ?HttpRequestLease = None
    private var released = false

    init(head: Http1ResponseHead, interim: ?Array<Http1ResponseHead>, body: Http1BodyReader,
        connection: HttpClientConnection, keepAlive: Bool, poolLease: ?Http1PoolLease) {
        this.head = head
        informational = interim
        this.body = body
        this.connection = connection
        this.keepAlive = keepAlive
        this.poolLease = poolLease
    }

    private let gate = Monitor()
    private var releasing: ?Thread = None
    private var outcome = Http1Release.Discarded
    private var terminalFailure: ?() -> Unit = None
    private var releaseEpoch: Int64 = 0

    /**
     * 读取正文读取使用的时钟。
     * @return 正文读取使用的时钟。
     */
    public prop clock: Clock { get() { body.clock } }
    /**
     * 从正文游标读取，不交付分帧字节。
     * @param destination 从起始位置写入的目标数组。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @return 本次正文净字节数，目标为空或正文结束时为零。
     * @throws IOException 读取受阻、停止或失败，transferred 只计本次交付前缀。
     * @throws Http1ChunkException 分块正文非法或超限。
     */
    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        body.read(destination, options: options)
    }
    /**
     * 检查释放是否已经结束。
     * @return 已释放且无正在执行的收尾时为真。
     */
    public func isClosed(): Bool { synchronized(gate) { released && releasing.isNone() } }

    /**
     * 读取不再消费正文时当前能否复用连接，实际以释放结果为准。
     * @return 不再消费正文时当前能否复用连接，实际以释放结果为准。
     */
    public prop isReusable: Bool {
        get() { synchronized(gate) { !released && releasing.isNone() } && keepAlive && body.isReusable &&
            !connection.isUnusable && httpStopKind(IOOptions(), connection.clock) == 0 }
    }

    /* The redirect driver alone holds this unexposed response. The failure
     * that caused abandonment is authoritative over terminal cleanup. */
    func abandonRedirect(options: IOOptions): Unit {
        try { connection.abandon(options) } catch (_: Exception) {} catch (_: Error) {}
        if (let Some(lease) <- poolLease) { lease.returnAfterFailure(options) }
    }

    // Only the final, not-yet-published response inherits the request.
    func bindRequest(lease: HttpRequestLease): Unit { requestLease = Some(lease) }

    /**
     * 结束正文租约并归还连接；正文未完整消费时不复用。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @return 本次归还的实际复用决定。
     * @throws IllegalStateException 已释放、释放进行中或当前读取不能重入释放。
     * @throws IOException 等待或终止传输失败。
     */
    public func release(options!: IOOptions = IOOptions()): Http1Release {
        finish(options, false, false)
    }

    /**
     * 关闭本条消息并等待已开始的释放，不关闭共享客户端。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @throws IOException 等待或收尾失败。
     */
    public func close(options!: IOOptions = IOOptions()): Unit { let _ = finish(options, true, false) }
    /**
     * 中止当前消息，主动中止时不保留连接。
     */
    public func abort(): Unit { let _ = finish(IOOptions(), true, true) }

    private func finish(options: IOOptions, join: Bool, discard: Bool): Http1Release {
        if (let Some(lease) <- poolLease) {
            return lease.withResponseRelease({ => finishResponse(options, join, discard) })
        }
        finishResponse(options, join, discard)
    }

    private func finishResponse(options: IOOptions, join: Bool, discard: Bool): Http1Release {
        connection.checkTerminalDomain(options)
        // An active reader must not join a concurrent closer waiting for that same read.
        body.checkReleaseAllowed()
        while (true) {
            let claimed = synchronized(gate) {
                if (let Some(owner) <- releasing) {
                    if (!join || owner.id == Thread.currentThread.id) {
                        throw IllegalStateException("HTTP/1 response release already in progress")
                    }
                    false
                } else if (released) {
                    if (!join) { throw IllegalStateException("HTTP/1 response was already released") }
                    if (let Some(raise) <- terminalFailure) { raise() }
                    return outcome
                } else {
                    releasing = Some(Thread.currentThread)
                    true
                }
            }
            if (claimed) { break }
            awaitRelease(options)
        }
        var bodyRetired = false
        var returned = false
        try {
            body.endLease()
            bodyRetired = true
            synchronized(gate) { released = true }
            try {
                let reusableNow = !discard && keepAlive && body.isReusable && !connection.isUnusable &&
                    httpStopKind(options, connection.clock) == 0
                if (!reusableNow && let Some(lease) <- poolLease) { lease.markDraining() }
                let revoked = poolLease.flatMap { lease => lease.revocationFence() }
                let kept = if (let Some(fence) <- revoked) {
                    fence.withWake(options, { active => connection.completeMessage(body.messageRemainder, reusableNow,
                        !discard && body.isComplete, active, revoked) })
                } else {
                    connection.completeMessage(body.messageRemainder, reusableNow, !discard && body.isComplete, options, None)
                }
                let reissued = if (let Some(lease) <- poolLease) { lease.returnToPool(options) } else { kept }
                returned = true
                synchronized(gate) {
                    outcome = if (kept && reissued) { Http1Release.Reusable } else { Http1Release.Discarded }
                    outcome
                }
            } catch (error: Exception) {
                synchronized(gate) { terminalFailure = Some({ => throw error }) }
                connection.abandon(options); throw error
            } catch (error: Error) {
                synchronized(gate) { terminalFailure = Some({ => throw error }) }
                connection.abandon(options); throw error
            }
        } finally {
            try {
                if (!returned && bodyRetired && let Some(lease) <- poolLease) { lease.returnAfterFailure(options) }
            } finally {
                try {
                    if (bodyRetired && let Some(lease) <- requestLease) {
                        requestLease = None
                        lease.finish(!discard && returned && body.isComplete)
                    }
                } finally { synchronized(gate) { releasing = None; signalReleaseLocked() } }
            }
        }
    }

    private func awaitRelease(options: IOOptions): Unit {
        options.withStopNotifications(clock, { => synchronized(gate) { signalReleaseLocked() } }, { =>
            while (true) {
                let version = synchronized(gate) {
                    if (releasing.isNone()) { return }
                    releaseEpoch
                }
                options.checkActive(clock)
                synchronized(gate) { if (version == releaseEpoch) { gate.wait() } }
            }
        })
    }

    private func signalReleaseLocked(): Unit {
        releaseEpoch++
        gate.notifyAll()
    }
}
