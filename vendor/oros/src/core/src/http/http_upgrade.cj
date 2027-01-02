/*
 * HTTP/1.1 connection takeover: 101 upgrade and CONNECT tunnel detach.
 *
 * Adapted from Wirestack `src/http/upgrade.cj` and the upgrade path of
 * `src/internal/http1/` at commit
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; see
 * THIRD_PARTY_NOTICES.md and docs/oros/wirestack-http1.md).
 *
 * Changed for Oros: Wirestack returned an `api.DuplexTransport` facade. Here
 * the takeover hands back the existing `HttpDuplex` together with the bytes
 * the head parser already read past the request, so a protocol switch never
 * loses prefetched input and never introduces a second transport type.
 *
 * The takeover is only possible after the success response was written in
 * full: `Http1ServerConnection.completeUpgrade` performs the write and the
 * detach in one step, so a short or failed response write leaves the
 * connection retired instead of handing out a half-answered duplex.
 *
 * Changed for Oros (stream-read idle): every takeover keeps its existing
 * public entry and returns a tunnel with no read idle. A new owner that wants
 * one borrows it as a reader with
 * `HttpUpgradedDuplex.readerWithStreamReadIdle(policy:)`, which carries the
 * `NetworkTimeoutPolicy` `StreamReadIdle` cap. The view is a second `DirectReader`
 * over the *same* prefetched cursor, never a second owner: the duplex, its
 * writer and its terminal resource stay with the original result. The cap is
 * re-derived from each caller read's own options, so it never extends,
 * replaces or relabels a tighter caller budget, and it never installs a timer
 * of its own. Only bytes that require an actual lower read consume it: the
 * prefetch prefix is delivered immediately. The proxy CONNECT that precedes a
 * TLS handshake never selects one, so a user's stream idle cannot cover the
 * handshake.
 */

package oros.http

import oros.text.asciiCaseEquals
import oros.bytes.ByteView
import oros.io.{DirectReader, DirectResource, DirectWriteShutdown, DirectWriter, IOErrorKind, IOException, IOOptions}
import oros.net.{NetworkStage, NetworkTimeoutPolicy}
import oros.time.Clock
import std.collection.ArrayList
import std.deriving.Derive
import std.sync.Monitor

/**
 * CONNECT 的传输交接或可读拒绝响应，两者都不归还可复用连接。
 */
public enum Http1ConnectResult {
    /**
     * 携带成功响应头、调用方拥有的隧道和先前的信息头。
     */
    | Connected(Http1ResponseHead, HttpUpgradedDuplex, Array<Http1ResponseHead>)
    /**
     * 携带须释放的非成功响应，可继续读取正文。
     */
    | Refused(Http1Response)
}

/**
 * 接管代理传输并发送 CONNECT，目标使用含有效端口的 authority；本地校验失败也终止传输。默认不设读取空闲上限，可用 readerWithStreamReadIdle 借用限时视图；承载 TLS 握手时必须使用握手自身预算，不应套用该空闲上限。
 * @param duplex 调用时转交所有权的代理传输。
 * @param origin 待建立隧道的目标。
 * @param headers 附加请求字段，默认为空。
 * @param authorization 代理认证字段值，默认无。
 * @param limits 消息大小限制，默认 HttpLimits()。
 * @param readSize 读取缓冲区字节数，默认 8192。
 * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
 * @return 由调用方继续持有的隧道或拒绝响应。
 * @throws HttpAssemblyException 消息或路由不满足装配条件。
 * @throws IllegalArgumentException 期限与时钟域不符。
 * @throws IOException 操作被停止、超时或传输失败。
 * @throws Http1ExchangeRetirementFailure 交换和资源退役都失败。
 */
public func connectHttp1(duplex: HttpDuplex, origin: HttpOrigin, headers!: HttpHeaders = HttpHeaders(),
    authorization!: ?String = None, limits!: HttpLimits = HttpLimits(), readSize!: Int64 = 8192,
    options!: IOOptions = IOOptions()): Http1ConnectResult {
    ownedHttp1Connection(duplex, origin, limits, readSize).connectOwned(headers, authorization, options)
}

func ownedHttp1Connection(duplex: HttpDuplex, origin: HttpOrigin, limits: HttpLimits, readSize: Int64):
    HttpClientConnection {
    try {
        /* Ownership already transferred: any local failure retires the
         * supplied duplex rather than leaking it. */
        HttpClientConnection(origin, duplex, limits: limits, readSize: readSize)
    }
    catch (failure: Exception) {
        try { duplex.resource.abort() }
        catch (retirement: Exception) { throw Http1ExchangeRetirementFailure(failure, { => throw retirement }) }
        catch (retirement: Error) { throw Http1ExchangeRetirementFailure(failure, { => throw retirement }) }
        throw failure
    } catch (failure: Error) {
        try { duplex.resource.abort() } catch (_: Exception) {} catch (_: Error) {}
        throw failure
    }
}

/**
 * 通用 HTTP/1.1 协议切换结果，两种结果均不回池。
 */
public enum Http1UpgradeResult {
    /**
     * 携带 101 响应头、确认的协议、交接传输和信息头数组。
     */
    | Upgraded(Http1ResponseHead, String, HttpUpgradedDuplex, Array<Http1ResponseHead>)
    /**
     * 携带可继续读取并须释放的拒绝响应。
     */
    | Refused(Http1Response)
}

/**
 * 接管传输并在写入前检查升级请求；101 须确认 Connection 中的 upgrade 及唯一一个提议的协议，忽略大小写。本地或响应校验失败时中止传输一次。默认不设读取空闲上限，可用 readerWithStreamReadIdle 选择。
 * @param duplex 立即交接的双向传输。
 * @param origin 请求目标。
 * @param request 默认空字段 GET，实际升级须提供含 Connection 和 Upgrade 的无正文非 CONNECT 请求。
 * @param limits 消息大小限制，默认 HttpLimits()。
 * @param readSize 读取缓冲区字节数，默认 8192。
 * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
 * @return 确认的协议与传输，或可读的普通响应。
 * @throws HttpAssemblyException 消息或路由不满足装配条件。
 * @throws IllegalArgumentException 期限与时钟域不符。
 * @throws IOException 操作被停止、超时或传输失败。
 * @throws Http1ExchangeRetirementFailure 交换和资源退役都失败。
 */
public func upgradeHttp1(duplex: HttpDuplex, origin: HttpOrigin,
    request!: Http1ClientRequest = Http1ClientRequest(HttpMethod("GET")),
    limits!: HttpLimits = HttpLimits(), readSize!: Int64 = 8192,
    options!: IOOptions = IOOptions()): Http1UpgradeResult {
    let connection = try {
        HttpClientConnection(origin, duplex, limits: limits, readSize: readSize)
    }
    catch (failure: Exception) {
        try { duplex.resource.abort() }
        catch (retirement: Exception) { throw Http1ExchangeRetirementFailure(failure, { => throw retirement }) }
        catch (retirement: Error) { throw Http1ExchangeRetirementFailure(failure, { => throw retirement }) }
        throw failure
    } catch (failure: Error) {
        try { duplex.resource.abort() } catch (_: Exception) {} catch (_: Error) {}
        throw failure
    }
    connection.upgradeOwned(origin, request, options)
}

/*
 * One physical terminal attempt on the lower owner.
 *
 * Two distinct facts live here: the *lower operation's* verdict, which the
 * attempt's owner reports to itself, and *public completion*, which every
 * caller (owner and joiners) may observe. A joiner must never see completion
 * before the ledger callback returned, and must receive exactly the diagnostic
 * the owner's lower operation produced.
 */
private class HttpUpgradedAttempt {
    private let gate = Monitor()
    private let owner = Thread.currentThread
    private var operated = false
    private var disposed = false
    private var published = false
    private var failure: ?() -> Nothing = None
    private var epoch: Int64 = 0

    func record(fate: Http1TransportEnd, diagnostic: ?() -> Nothing): Unit {
        synchronized(gate) {
            disposed = fate.isRetired()
            failure = diagnostic
            operated = true
        }
    }

    func provesDisposal(): Bool { synchronized(gate) { disposed } }
    func isOperated(): Bool { synchronized(gate) { operated } }
    @When[test]
    func needsPublication(): Bool { synchronized(gate) { !published } }

    func checkLowerReentry(caller: Thread): Unit {
        synchronized(gate) {
            if (!operated && owner.id == caller.id) {
                throw IllegalStateException("HTTP/1 upgraded terminal callback cannot join its own transport")
            }
        }
    }

    func publish(cleanup: ?() -> Nothing): Unit {
        synchronized(gate) {
            if (!operated || published) { return }
            if (failure.isNone()) { failure = cleanup }
            published = true
            wakeLocked()
        }
    }

    func waitForPublication(clock: Clock, options: IOOptions): ?() -> Nothing {
        if (!synchronized(gate) { published }) {
            options.withStopNotifications<Unit>(clock, { => synchronized(gate) { wakeLocked() } }, { =>
                while (true) {
                    let observed = synchronized(gate) {
                        if (published) { return }
                        epoch
                    }
                    options.checkActive(clock)
                    synchronized(gate) { if (epoch == observed && !published) { gate.wait() } }
                }
            })
        }
        synchronized(gate) { failure }
    }

    // A started lower call owns its verdict through ledger publication.
    // Only observers of someone else's attempt can stop waiting.
    func awaitOwnPublication(): ?() -> Nothing {
        synchronized(gate) {
            while (!published) { gate.wait() }
            failure
        }
    }

    private func wakeLocked(): Unit {
        epoch++
        gate.notifyAll()
    }
}

private enum HttpUpgradedTerminalState {
    | Open
    | Running
    | Publishing(Thread, Http1TransportEnd)
    | Held(?() -> Nothing)
    | Retired
}

private enum HttpUpgradedTerminalClaim {
    | Done
    | Own(HttpUpgradedAttempt)
    | Join(HttpUpgradedAttempt)
    | WaitThenAbort(HttpUpgradedAttempt)
}

/*
 * The one terminal of a switched connection.
 *
 * The cursor is fenced before an attempt becomes visible to another caller, so
 * no escalator can reach the lower owner while admitted prefix bytes are still
 * committable. Public state (`isClosed`, duplicates) follows the ledger: an
 * attempt publishes only after its settlement callback returned.
 */
class HttpUpgradedResource <: DirectResource {
    private let inner: DirectResource
    private let cursor: UpgradedPrefetchedCursor
    private let settle: ?(Http1TransportEnd) -> Unit
    private let gate = Monitor()
    private var graceful: ?HttpUpgradedAttempt = None
    private var aborting: ?HttpUpgradedAttempt = None
    private var state = HttpUpgradedTerminalState.Open

    init(inner: DirectResource, cursor: UpgradedPrefetchedCursor, settle: ?(Http1TransportEnd) -> Unit) {
        this.inner = inner
        this.cursor = cursor
        this.settle = settle
    }

    public prop clock: Clock { get() { inner.clock } }

    public func isClosed(): Bool {
        if (synchronized(gate) { if (let HttpUpgradedTerminalState.Open <- state) { true } else { false } }) {
            let lowerClosed = inner.isClosed()
            return synchronized(gate) {
                match (state) {
                    case HttpUpgradedTerminalState.Open => lowerClosed
                    case HttpUpgradedTerminalState.Retired => true
                    case _ => false
                }
            }
        }
        synchronized(gate) {
            if (let HttpUpgradedTerminalState.Retired <- state) { true } else { false }
        }
    }

    public func close(options!: IOOptions = IOOptions()): Unit {
        options.checkClock(clock)
        terminate(options, force: false)
    }

    public func abort(): Unit { terminate(IOOptions(), force: true) }

    private func terminate(options: IOOptions, force!: Bool): Unit {
        while (true) {
            match (claim(force)) {
                case HttpUpgradedTerminalClaim.Done => return
                case HttpUpgradedTerminalClaim.Own(attempt) => runTerminal(attempt, options, force); return
                case HttpUpgradedTerminalClaim.Join(attempt) =>
                    signalJoin()
                    if (let Some(raise) <- attempt.waitForPublication(clock, options)) { raise() }
                    return
                case HttpUpgradedTerminalClaim.WaitThenAbort(prior) =>
                    signalJoin()
                    // The Held verdict belongs to the prior close; this caller
                    // still owes its abort attempt after that verdict lands.
                    let _ = prior.waitForPublication(clock, options)
            }
        }
    }

    private func claim(force: Bool): HttpUpgradedTerminalClaim {
        synchronized(gate) {
            if (let HttpUpgradedTerminalState.Retired <- state) { return HttpUpgradedTerminalClaim.Done }
            checkReentryLocked()
            if (let HttpUpgradedTerminalState.Held(_) <- state && !lowerPendingLocked()) {
                graceful = None
                aborting = None
                state = HttpUpgradedTerminalState.Running
            }
            if (!force && let Some(prior) <- graceful) { return HttpUpgradedTerminalClaim.Join(prior) }
            if (let Some(prior) <- aborting) { return HttpUpgradedTerminalClaim.Join(prior) }
            if (force && let Some(prior) <- graceful &&
                let HttpUpgradedTerminalState.Publishing(_, verdict) <- state) {
                if (verdict.isRetired()) { return HttpUpgradedTerminalClaim.Join(prior) }
                return HttpUpgradedTerminalClaim.WaitThenAbort(prior)
            }
            if (let HttpUpgradedTerminalState.Open <- state) { state = HttpUpgradedTerminalState.Running }
            let attempt = HttpUpgradedAttempt()
            cursor.fence()
            if (force) { aborting = Some(attempt) } else { graceful = Some(attempt) }
            HttpUpgradedTerminalClaim.Own(attempt)
        }
    }

    private func runTerminal(attempt: HttpUpgradedAttempt, options: IOOptions, force: Bool): Unit {
        let lower = if (force) { captureHttpRetirementFailure(inner.abort) }
            else { captureHttpRetirementFailure({ => inner.close(options: options) }) }
        let proof = http1RetirementAfterTerminal(inner, lower)
        let diagnostic = match (proof) {
            case Http1TransportEnd.Unconfirmed(failure) => failure
            case _ => lower
        }
        settleAttempt(attempt, proof, diagnostic)
        observeOwnWait(attempt)
        if (let Some(raise) <- attempt.awaitOwnPublication()) { raise() }
    }

    private func settleAttempt(attempt: HttpUpgradedAttempt, proof: Http1TransportEnd, diagnostic: ?() -> Nothing): Unit {
        let decision = synchronized(gate) {
            attempt.record(proof, diagnostic)
            decideLocked(diagnostic)
        }
        if (let Some(fate) <- decision) {
            let cleanup = if (let Some(notify) <- settle) { captureHttpRetirementFailure({ => notify(fate) }) }
                else { None<() -> Nothing> }
            synchronized(gate) {
                state = if (cleanup.isNone() && fate.isRetired()) { HttpUpgradedTerminalState.Retired }
                    else { HttpUpgradedTerminalState.Held(cleanup) }
                publishReadyLocked(cleanup)
            }
        }
    }

    private func decideLocked(diagnostic: ?() -> Nothing): ?Http1TransportEnd {
        match (state) {
            case HttpUpgradedTerminalState.Running =>
                let confirmed = (graceful.map { attempt => attempt.provesDisposal() } ?? false) ||
                    (aborting.map { attempt => attempt.provesDisposal() } ?? false)
                if (!confirmed && lowerPendingLocked()) { return None }
                let fate = if (confirmed) { Http1TransportEnd.Retired } else { Http1TransportEnd.Unconfirmed(diagnostic) }
                state = HttpUpgradedTerminalState.Publishing(Thread.currentThread, fate)
                Some(fate)
            case HttpUpgradedTerminalState.Retired => publishReadyLocked(None); None
            case HttpUpgradedTerminalState.Held(cleanup) => publishReadyLocked(cleanup); None
            case _ => None
        }
    }

    private func lowerPendingLocked(): Bool {
        if (let Some(attempt) <- graceful && !attempt.isOperated()) { return true }
        if (let Some(attempt) <- aborting && !attempt.isOperated()) { return true }
        false
    }

    private func publishReadyLocked(cleanup: ?() -> Nothing): Unit {
        if (let Some(attempt) <- graceful) { attempt.publish(cleanup) }
        if (let Some(attempt) <- aborting) { attempt.publish(cleanup) }
    }

    private func checkReentryLocked(): Unit {
        let caller = Thread.currentThread
        if (let HttpUpgradedTerminalState.Publishing(owner, _) <- state && owner.id == caller.id) {
            throw IllegalStateException("HTTP/1 upgraded terminal callback cannot join its own transport")
        }
        if (let Some(attempt) <- graceful) { attempt.checkLowerReentry(caller) }
        if (let Some(attempt) <- aborting) { attempt.checkLowerReentry(caller) }
    }

    func checkRetirementWait(): Unit { synchronized(gate) { checkReentryLocked() } }

    @When[test]
    var afterJoinWait: ?() -> Unit = None
    @When[test]
    var beforeOwnWait: ?() -> Unit = None
    @When[test]
    private func observeOwnWait(attempt: HttpUpgradedAttempt): Unit {
        if (attempt.needsPublication() && let Some(notify) <- beforeOwnWait) { notify() }
    }
    @When[!test]
    private func observeOwnWait(_: HttpUpgradedAttempt): Unit { () }
    @When[test]
    private func signalJoin(): Unit { if (let Some(notify) <- afterJoinWait) { notify() } }
    @When[!test]
    private func signalJoin(): Unit { () }

    @When[test]
    prop refundedForTest: Bool {
        get() { synchronized(gate) { if (let HttpUpgradedTerminalState.Retired <- state) { true } else { false } } }
    }
    @When[test]
    prop heldForTest: Bool {
        get() { synchronized(gate) { if (let HttpUpgradedTerminalState.Held(_) <- state) { true } else { false } } }
    }
}

/*
 * The write direction of a switched connection: a `DirectWriter` and nothing
 * else, so a caller cannot cast it back to the physical terminal the way a
 * shared reader/writer/resource triple would allow.
 */
class HttpUpgradedWriter <: DirectWriter {
    private let inner: DirectWriter
    private let cursor: UpgradedPrefetchedCursor
    init(inner: DirectWriter, cursor: UpgradedPrefetchedCursor) {
        this.inner = inner
        this.cursor = cursor
    }
    public prop clock: Clock { get() { inner.clock } }
    public func write(source: ByteView, options!: IOOptions = IOOptions()): Int64 {
        /* A terminal decision ends data admission, including a held one. */
        if (cursor.isFenced()) { throw IOException(IOErrorKind.Closed, 0) }
        inner.write(source, options: options)
    }
}

/*
 * The same restricted writer, extended with the half-close the lower owner
 * really offers. It keeps `DirectStreamWriter` usable for a TCP peer without
 * exposing termination: the terminal stays behind the fenced resource.
 */
class HttpUpgradedHalfCloseWriter <: DirectWriter & DirectWriteShutdown {
    private let inner: DirectWriter
    private let half: DirectWriteShutdown
    private let cursor: UpgradedPrefetchedCursor
    init(inner: DirectWriter, half: DirectWriteShutdown, cursor: UpgradedPrefetchedCursor) {
        this.inner = inner
        this.half = half
        this.cursor = cursor
    }
    public prop clock: Clock { get() { inner.clock } }
    public func write(source: ByteView, options!: IOOptions = IOOptions()): Int64 {
        if (cursor.isFenced()) { throw IOException(IOErrorKind.Closed, 0) }
        inner.write(source, options: options)
    }
    public func shutdownWrite(options!: IOOptions = IOOptions()): Unit {
        /* A terminal decision ends data admission, half-close included. */
        if (cursor.isFenced()) { throw IOException(IOErrorKind.Closed, 0) }
        half.shutdownWrite(options: options)
    }
}

/**
 * 协议切换后由新协议负责终止的传输，先交付头部之后的预读字节。
 */
public class HttpUpgradedDuplex <: DirectResource {
    private let rawReader: DirectReader
    /* The single prefetched cursor every read view drains. */
    private let cursor: UpgradedPrefetchedCursor
    private let source: DirectReader
    private let writerValue: DirectWriter
    private let resourceValue: HttpUpgradedResource
    private let clockValue: Clock
    /* The same three restricted capabilities, assembled for a caller that
     * works with an `HttpDuplex`. The terminal behind `resource` is the fenced
     * owner, and neither direction can reach the physical transport. */
    private let duplexValue: HttpDuplex

    /*
     * `settle` replaces the terminal when the takeover must also settle a pool
     * charge. Only restricted capabilities leave this object: the stored reader
     * shares the prefetched cursor, the writer is a plain `DirectWriter`, and
     * the resource is the fenced terminal. None of them can recover the
     * original transport, so no cast can bypass the fence or the ledger.
     */
    internal init(duplex: HttpDuplex, prefetched: ByteView,
        settle!: ?(Http1TransportEnd) -> Unit = None) {
        let prefetchedBytes = prefetched.toArray()
        this.rawReader = duplex.reader
        this.cursor = UpgradedPrefetchedCursor(prefetchedBytes)
        this.resourceValue = HttpUpgradedResource(duplex.resource, cursor, settle)
        /* Built even for an empty prefix: the plain view must own the same
         * read slot as any idle-capped borrowing view. */
        this.source = UpgradedPrefixedReader(cursor, duplex.reader, resourceValue, None)
        /* Half-close is offered only when the lower owner really has it. */
        this.writerValue = match (duplex.writer as DirectWriteShutdown) {
            case Some(half) => HttpUpgradedHalfCloseWriter(duplex.writer, half, cursor)
            case None => HttpUpgradedWriter(duplex.writer, cursor)
        }
        this.clockValue = duplex.clock
        this.duplexValue = HttpDuplex(source, writerValue, resourceValue)
    }

    /**
     * 创建与 reader 共享预读游标的读取视图，不转移写入或关闭权限。
     * @param policy StreamReadIdle 限制每次等待底层读取的时间，调用方更紧的期限保留原错误身份。
     * @return 借用读取端；无空闲上限时直接返回原读取端。
     */
    public func readerWithStreamReadIdle(policy!: NetworkTimeoutPolicy): DirectReader {
        if (policy.cap(NetworkStage.StreamReadIdle).isNone()) { return source }
        UpgradedPrefixedReader(cursor, rawReader, resourceValue, policy)
    }

    /**
     * 读取未消费预读内容的快照。
     * @return 未消费预读内容的快照。
     */
    public prop prefetched: ByteView {
        get() { cursor.snapshot() }
    }

    /**
     * 读取先消费预读前缀并与其他读取视图共用游标的读取端。
     * @return 先消费预读前缀并与其他读取视图共用游标的读取端。
     */
    public prop reader: DirectReader {
        get() { source }
    }

    /**
     * 读取不可通过其取得底层终止权限的写入端。
     * @return 不可通过其取得底层终止权限的写入端。
     */
    public prop writer: DirectWriter {
        get() { writerValue }
    }

    /**
     * 读取封装读写与终止权限的受限传输，不暴露底层所有者。
     * @return 封装读写与终止权限的受限传输，不暴露底层所有者。
     */
    public prop duplex: HttpDuplex {
        get() { duplexValue }
    }

    /**
     * 读取交接传输的期限时钟。
     * @return 交接传输的期限时钟。
     */
    public prop clock: Clock {
        get() { clockValue }
    }

    /**
     * 关闭已交接传输并等待收尾。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @throws IOException 传输关闭或等待失败。
     */
    public func close(options!: IOOptions = IOOptions()): Unit {
        resourceValue.close(options: options)
    }

    /**
     * 中止已交接的底层资源。
     */
    public func abort(): Unit { resourceValue.abort() }

    /**
     * 检查传输终止状态。
     * @return 资源已关闭时为真。
     */
    public func isClosed(): Bool { resourceValue.isClosed() }

    /**
     * Refuses a pool waiter that is inside this terminal's own lower owner.
     * Awaiting a generation receipt from a callback that must return first
     * would wait on itself; the pool calls this before parking.
     */
    func checkPoolRetirementWait(): Unit { resourceValue.checkRetirementWait() }

    /* Test-only observation of the terminal fence decision. */
    @When[test]
    func awaitFenceForTest(observe: () -> Unit): Unit { cursor.afterFence = Some(observe) }

    @When[test]
    func onJoinForTest(notify: () -> Unit): Unit { resourceValue.afterJoinWait = notify }

    @When[test]
    func onOwningWaitForTest(notify: () -> Unit): Unit { resourceValue.beforeOwnWait = notify }

    @When[test]
    prop refundedForTest: Bool { get() { resourceValue.refundedForTest } }
    @When[test]
    prop heldForTest: Bool { get() { resourceValue.heldForTest } }
}

/**
 * 终止失败后复核另行保留的物理所有者，不重复原生释放，也不改写先前结论。
 */
public interface HttpPhysicalRetirementRecovery <: HttpPhysicalRetirementEvidence {
    /**
     * 重新检查物理退役证据。
     * @return 可确认物理所有者已退役时为真。
     */
    func retryPhysicalRetirement(): Bool
}

/* Which part of a read currently holds the one shared slot. */
@Derive[Equatable]
enum UpgradedSlot {
    | Admitted
    | Busy
    | Fenced
}

/*
 * The one prefetched-byte cursor a takeover result owns. Every read view of
 * those bytes drains this same state, and one nonblocking slot covers the
 * prefix copy and the lower read. The gate is held only for memory work and
 * state transitions: no clock is sampled and no lower I/O runs under it.
 */
class UpgradedPrefetchedCursor {
    private let bytes: Array<Byte>
    private let gate = Monitor()
    private var offset: Int64 = 0
    private var active = false
    private var fenced = false
    /* Observes the terminal decision itself; set only by a test. */
    @When[test]
    var afterFence: ?() -> Unit = None

    init(bytes: Array<Byte>) { this.bytes = bytes }

    /* Claims the one slot, or reports why it cannot be claimed. */
    func admit(): UpgradedSlot {
        synchronized(gate) {
            if (fenced) { return UpgradedSlot.Fenced }
            if (active) { return UpgradedSlot.Busy }
            active = true
            UpgradedSlot.Admitted
        }
    }

    /*
     * Copies at most one destination's worth, in order and only once. The copy
     * and the fence decision share this gate, so a committed fence can never be
     * followed by a published prefix byte; the work under the gate is memory
     * only. A fenced cursor yields -1 and copies nothing.
     */
    func drainAdmitted(destination: Array<Byte>): Int64 {
        synchronized(gate) {
            if (fenced) { return -1 }
            let available = bytes.size - offset
            let count = min(destination.size, available)
            for (index in 0..count) { destination[index] = bytes[offset + index] }
            offset += count
            count
        }
    }

    func release(): Unit { synchronized(gate) { active = false } }

    func isFenced(): Bool { synchronized(gate) { fenced } }

    /* The immutable prefetched view, without consuming or exposing storage. */
    func snapshot(): ByteView { ByteView(bytes) }

    /*
     * One terminal decision, taken before the physical owner is touched. It
     * never waits for an admitted reader: that reader may be inside arbitrary
     * clock code, or a lower read that needs exactly this terminal action to
     * return. Correctness comes from the shared gate above, not from waiting.
     */
    func fence(): Unit {
        synchronized(gate) {
            if (fenced) { return }
            fenced = true
            observeFence()
        }
    }

    /* Paired so the observation exists in test builds only. */
    @When[test]
    private func observeFence(): Unit { if (let Some(observer) <- afterFence) { observer() } }
    @When[!test]
    private func observeFence(): Unit { () }
}

/*
 * The prefetched prefix then the transport, in that order and only once over
 * one shared cursor.
 *
 * `idlePolicy` bounds only reads that must wait on the transport. Prefix bytes
 * were already received, so they are delivered without deriving or installing
 * any budget; a caller remaining within its own tighter deadline is never
 * relabelled as a stream-idle expiry. Each view owns no resource and closes
 * nothing.
 */
class UpgradedPrefixedReader <: DirectReader {
    private let cursor: UpgradedPrefetchedCursor
    private let source: DirectReader
    private let resource: DirectResource
    /* Set only by an explicit selection; `None` forwards the caller options. */
    private let idlePolicy: ?NetworkTimeoutPolicy

    /* A private owner of its own prefix, for a session that never shares it. */
    init(prefix: Array<Byte>, source: DirectReader, resource: DirectResource) {
        this(UpgradedPrefetchedCursor(prefix), source, resource, None)
    }

    init(cursor: UpgradedPrefetchedCursor, source: DirectReader, resource: DirectResource,
        policy: ?NetworkTimeoutPolicy) {
        this.cursor = cursor
        this.source = source
        this.resource = resource
        this.idlePolicy = policy
    }

    public prop clock: Clock {
        get() { source.clock }
    }

    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        /* Same order as the direct I/O contract: foreign-clock deadline is an
         * argument error, then lifecycle, then the empty-read fast path. */
        options.checkClock(clock)
        if (resource.isClosed()) { throw IOException(IOErrorKind.Closed, 0) }
        /*
         * Published order: lifecycle, then the empty no-op, then slot conflict.
         * An empty read therefore never competes for the one read slot, but it
         * still observes a terminal decision as closed.
         */
        if (destination.size == 0) {
            if (cursor.isFenced()) { throw IOException(IOErrorKind.Closed, 0) }
            return 0
        }
        match (cursor.admit()) {
            case UpgradedSlot.Fenced => throw IOException(IOErrorKind.Closed, 0)
            case UpgradedSlot.Busy => throw IOException(IOErrorKind.Busy, 0)
            case UpgradedSlot.Admitted => ()
        }
        try {
            options.checkActive(clock)
            let count = cursor.drainAdmitted(destination)
            /* A terminal decision landed first: publish no prefix at all. */
            if (count < 0) { throw IOException(IOErrorKind.Closed, 0) }
            if (count > 0) { return count }
            readTransport(destination, options)
        } finally { cursor.release() }
    }

    private func readTransport(destination: Array<Byte>, options: IOOptions): Int64 {
        if (idlePolicy.isNone()) { return source.read(destination, options: options) }
        /* One logical idle budget per actual lower read, ending there. The
         * policy is held, so this path allocates no per-call policy value. */
        let stage = Http1StageBudget(NetworkStage.StreamReadIdle, options, source.clock,
            idlePolicy.getOrThrow())
        try {
            source.read(destination, options: stage.options)
        } catch (error: IOException) {
            throw stage.failure(error)
        }
    }
}

/**
 * 按方法及字段识别非 CONNECT 升级意图，不检查正文边界。
 * @param head 解析出的请求头。
 * @return 非 CONNECT 且可提取升级字段值时为真。
 */
public func isUpgradeHead(head: Http1RequestHead): Bool {
    if (head.method.value == "CONNECT") { return false }
    return upgradeProtocolOf(head.headers).isSome()
}

/*
 * True for one `Upgrade` protocol name: a non-empty RFC 7230 token with at
 * most one `/` and never a `/` at either edge (`websocket`, `review/1`).
 */
internal func isUpgradeProtocol(value: String): Bool {
    if (value.size == 0) { return false }
    var separator: Int64 = -1
    for (index in 0..value.size) {
        let byte = value[index]
        if (byte == 0x2F) {
            if (separator >= 0) { return false }
            separator = index
        } else if (!isUpgradeTokenByte(byte)) {
            return false
        }
    }
    separator != 0 && separator != value.size - 1
}

/* RFC 7230 token bytes minus the `/` this grammar handles separately. */
private func isUpgradeTokenByte(byte: Byte): Bool {
    (byte >= 0x61 && byte <= 0x7A) || (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x30 && byte <= 0x39) ||
        byte == 0x21 || byte == 0x23 || byte == 0x24 || byte == 0x25 || byte == 0x26 || byte == 0x27 ||
        byte == 0x2A || byte == 0x2B || byte == 0x2D || byte == 0x2E || byte == 0x5E || byte == 0x5F ||
        byte == 0x60 || byte == 0x7C || byte == 0x7E
}

/*
 * Every protocol member of every `Upgrade` field, trimmed, non-empty and
 * validated, in wire order. An empty result means the request offers none;
 * a malformed member is a local refusal, so a partially valid offer can never
 * be sent and then trusted.
 */
internal func upgradeOffers(headers: HttpHeaders): Array<String> {
    let offers = ArrayList<String>()
    for (field in headers.getAll("upgrade")) {
        for (member in field.split(",")) {
            let protocol = member.trimAscii()
            if (protocol.isEmpty()) { continue }
            if (!isUpgradeProtocol(protocol)) {
                throw HttpAssemblyException(HttpAssemblyErrorCode.UnsupportedUpgrade,
                    "HTTP/1 Upgrade offers a protocol outside the token grammar")
            }
            offers.add(protocol)
        }
    }
    offers.toArray()
}

/**
 * 检查 Connection 是否列出 upgrade 并提取唯一 Upgrade 字段，不校验其完整协议语法。
 * @param headers 请求字段集合。
 * @return 去除首尾 ASCII 空白的字段值，缺失、重复、空值或连接令牌不符时为 None。
 */
public func upgradeProtocolOf(headers: HttpHeaders): ?String {
    let tokens = headerTokenList(headers, "connection")
    let named = headerValues(headers, "upgrade")
    if (tokens.isNone() || named.size != 1) { return None<String> }
    var hasUpgrade = false
    for (token in tokens.getOrThrow()) {
        if (asciiCaseEquals(token, "upgrade")) { hasUpgrade = true }
    }
    if (!hasUpgrade) { return None<String> }
    let protocol = named[0].trimAscii()
    if (protocol.isEmpty()) { return None<String> }
    Some(protocol)
}

/**
 * 检查方法是否为 CONNECT，authority 格式由头部解析器保证。
 * @param head 已解析请求头。
 * @return 请求方法精确匹配 CONNECT 时为真。
 */
public func isConnectHead(head: Http1RequestHead): Bool {
    head.method.value == "CONNECT"
}

/*
 * Splits every field of `name` on commas, keeping the elements in order.
 */
private func headerTokenList(headers: HttpHeaders, name: String): ?Array<String> {
    let values = headerValues(headers, name)
    if (values.size == 0) { return None<Array<String>> }
    let tokens = ArrayList<String>()
    for (value in values) {
        for (element in value.split(",")) {
            let token = element.trimAscii()
            if (!token.isEmpty()) { tokens.add(token) }
        }
    }
    Some(tokens.toArray())
}

/* All field values for one name, or an empty array. */
private func headerValues(headers: HttpHeaders, name: String): Array<String> {
    headers.getAll(name)
}
