/*
 * The TLS plaintext pump: one engine, one ciphertext duplex, one lifecycle.
 *
 * Adapted from Wirestack `src/internal/tls_engine/connection.cj` and the pump
 * of `src/internal/tls_engine/engine.cj` at commit
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; see
 * THIRD_PARTY_NOTICES.md and docs/oros/wirestack-tls.md).
 *
 * Changed for Oros: the package is `oros.tls`; the ciphertext side is the
 * existing `DirectReader` / `DirectWriter` / `DirectResource` triple, so a
 * caller passes the same capabilities it already uses for cleartext. There is
 * no `TlsTransport` and no second TCP host.
 *
 * Concurrency follows the Oros model: one read and one write may run at the
 * same time. What is *not* duplicated is the two single-owner resources a TLS
 * connection really has:
 *
 *   - the ciphertext **input** (`DirectReader`): exactly one direction may be
 *     inside `read` at a time, or records would be consumed out of order. A
 *     claimant waits for the current owner and then re-checks the feed
 *     generation, so a direction that was already fed by its partner returns
 *     instead of blocking on a second read.
 *   - the ciphertext **output** (`DirectWriter`): exactly one direction may be
 *     inside `write` at a time, which is what keeps records in generation
 *     order. Ownership is *not* waited for by an application read: a call that
 *     already delivered plaintext returns immediately, and a step that needs a
 *     flush waits for the owner to publish progress instead of reporting a
 *     false "no progress".
 *
 * Neither monitor is ever held across an engine step's transport wait, and the
 * engine is only stepped under a short lock that performs no I/O.
 *
 * Progress is per layer and never substituted: the plaintext prefix counted is
 * the bytes this call really put in (or took from) the caller's buffer, the
 * ciphertext counters are TLS record bytes, and the transport counters are the
 * bytes the duplex actually moved. A layered failure keeps the transport's own
 * `IOException` — with its own transferred count — in `causes`.
 *
 * Admission, termination and release are one atomic decision: a call is either
 * admitted before termination or refused, `abort` wakes any blocked transport
 * call and returns only after the engine has actually been released, and an
 * internal failure performs the same stop so a partner blocked in the other
 * direction never hangs.
 */

package oros.tls

import oros.bytes.ByteView
import oros.concurrent.CancellationSource
import oros.io.{DirectReader, DirectResource, DirectStream, DirectWriter, IOFailureReason, IOErrorKind, IOException,
    IOOptions}
import oros.time.Clock
import std.collection.ArrayList
import std.deriving.Derive
import std.sync.Monitor

/**
 * 会话的逻辑状态，不表示引擎或传输的物理退役结果。
 */
@Derive[Equatable, ToString]
public enum TlsConnectionState {
    /**
     * 会话已建立，收到对端关闭告警后仍需本端终结。
     */
    | Open
    /**
     * 已开始有序关闭，停止接纳新的应用读写。
     */
    | Closing
    /**
     * 已完成有序关闭，资源释放结果须另行检查。
     */
    | Closed
    /**
     * 本端主动中止或因操作失败终止会话。
     */
    | Aborted
}

/**
 * TLS 字节流结束的原因，资源释放后仍保留，不能代替物理退役证明。
 */
@Derive[Equatable, ToString]
public enum TlsClosureEvidence {
    /**
     * 双向 `close_notify` 交换已完成，仅收到对端告警不足以确认。
     */
    | CloseNotify
    /**
     * 尚需 TLS 记录时传输已到 EOF，后续清理不覆盖此截断证据。
     */
    | PeerClosedWithoutCloseNotify
    /**
     * 本端放弃继续握手或传输，未完成双向关闭。
     */
    | LocalAbort
}

private let TlsDefaultCiphertextChunk: Int64 = 16 * 1024
private let TlsMaximumCiphertextChunk: Int64 = 64 * 1024

enum TlsCleanupFailure {
    | Failed(Exception)
    | Panicked(Error)

    func raise(): Nothing {
        match (this) {
            case Failed(error) => throw error
            case Panicked(error) => throw error
        }
    }
}

/**
 * 仅供一次建立尝试使用的退役回执。分别记录引擎释放和密文传输停止，既覆盖交付前失败，也覆盖成功交付后的会话终结。传输失败不改写引擎释放结果。
 */
public class TlsConnectRetirement {
    private let gate = Monitor()
    private var started = false
    private var nativeReported = false
    private var nativeFailure: ?TlsCleanupFailure = None
    private var transportReported = false
    // A refused native release is not generally safe to replay. Retain its
    // owner and the first diagnostic instead of claiming a release.
    private var unretiredEngine: ?TlsEngine = None
    private var transportFailure: ?TlsCleanupFailure = None
    /* `Some` only when the transport is a tracked stream endpoint. */
    private var endpointConfirmed: ?Bool = None
    private var unretiredTransport: ?DirectResource = None
    private var transportRetrying = false
    /* The transport really exists: a refusal from here on must account for it,
     * never read as "nothing was acquired". */
    private var acquired = false

    private let acquireAuthority: ?() -> Unit

    /**
     * 创建不附加引擎接纳条件的一次性回执。
     */
    public init() { acquireAuthority = None }

    /**
     * 在引擎工厂前增加一次同步接纳检查。先检查握手期限与取消；拒绝时不创建引擎，已接管的传输仍要退役。
     *
     * @param claimEngine 须在有限时间内返回的回调，抛错拒绝进入工厂，成功不保证握手或交付成功。
     */
    public init(claimEngine: () -> Unit) { acquireAuthority = Some(claimEngine) }

    func claimEngine(options: IOOptions, reader: DirectReader): Unit {
        if (let Some(claim) <- acquireAuthority) {
            checkTlsOptions(options, reader.clock)
            claim()
        }
    }

    /* Begins unless this receipt already began for the same attempt; returns
     * false when it was used before, so reuse is still refused. */
    func beginOnce(): Bool {
        synchronized(gate) {
            if (started) { return false }
            started = true
            true
        }
    }

    /* Called by the owner of a wire as soon as that wire exists, before any
     * budget or engine decision. Idempotent. */
    func markAcquired(): Unit { synchronized(gate) { acquired = true } }

    /* Whether a wire of this attempt exists and therefore needs a transport
     * fact before the attempt can read as retired. */
    func wireAcquired(): Bool { synchronized(gate) { acquired } }

    /* Publishes the native half on its own; the transport half stays unknown. */
    func complete(value: ?TlsCleanupFailure, heldEngine!: ?TlsEngine = None): Unit {
        synchronized(gate) {
            if (nativeReported) { return }
            nativeFailure = value
            unretiredEngine = heldEngine
            nativeReported = true
        }
    }

    /*
     * Publishes the transport half: whether the stop was refused, and the
     * tracked endpoint verdict when the transport has one. A generic transport
     * reports no verdict, which is a distinct state from `false`.
     */
    func completeTransport(resource: DirectResource, value: ?TlsCleanupFailure, endpoint!: ?Bool = None): Unit {
        synchronized(gate) {
            if (transportReported) { return }
            transportFailure = value
            endpointConfirmed = endpoint
            if (value.isSome() || !(endpoint ?? true)) { unretiredTransport = Some(resource) }
            transportReported = true
        }
    }

    /* Package-visible: the cross-package surface is the combined proof below. */
    func nativeRetirementConfirmed(): Bool {
        synchronized(gate) { !started || (nativeReported && nativeFailure.isNone()) }
    }

    /* The transport was stopped without refusal and, when tracked, its endpoint
     * confirmation is true. */
    func transportRetirementConfirmed(): Bool {
        synchronized(gate) {
            /* Nothing was ever begun, so no transport was taken. */
            if (!started) { return true }
            if (!transportReported || transportFailure.isSome()) { return false }
            match (endpointConfirmed) {
                case Some(confirmed) => confirmed
                case None => true
            }
        }
    }

    /**
     * 仅检查引擎退役，不等待传输。未开始或已确认没有引擎需释放时正常返回；释放失败则重抛原错误。
     *
     * @throws IllegalStateException 已开始但尚无引擎释放结论。
     * @throws Exception 引擎释放时记录了异常。
     */
    public func requireNativeRetirement(): Unit {
        let problem = synchronized(gate) {
            if (started && !nativeReported) { throw IllegalStateException("TLS native retirement is not confirmed") }
            nativeFailure
        }
        if (let Some(error) <- problem) { error.raise() }
    }

    /**
     * 检查引擎释放、已取得传输的停止及可用的端点确认。若清理失败，优先报告引擎原错误。
     *
     * @throws IllegalStateException 尚无完整退役证明且未记录清理错误。
     * @throws Exception 引擎或传输清理时记录了异常。
     */
    public func requireCombinedRetirement(): Unit {
        let (problem, native, transport) = synchronized(gate) {
            (if (nativeFailure.isSome()) { nativeFailure } else { transportFailure },
                nativeConfirmedLocked(), transportConfirmedLocked())
        }
        if (!native && problem.isNone()) { throw IllegalStateException("TLS native retirement is not confirmed") }
        if (let Some(error) <- problem) { error.raise() }
        if (!transport) { throw IllegalStateException("TLS transport retirement is not confirmed") }
    }

    private func nativeConfirmedLocked(): Bool { !started || (nativeReported && nativeFailure.isNone()) }

    private func transportConfirmedLocked(): Bool {
        !acquired || (transportReported && transportFailure.isNone() && (endpointConfirmed ?? true))
    }

    /**
     * 查询本次尝试是否已无待退役资源，不抛出清理错误。
     *
     * @return 尚未开始或引擎及所取得的传输均确认退役时为 `true`；可跟踪端点还须确认自身退役。
     */
    public func combinedRetirementConfirmed(): Bool {
        synchronized(gate) { nativeConfirmedLocked() && transportConfirmedLocked() }
    }

    /**
     * 只重试保留了原所有者的密文传输停止，不重放引擎释放。只有引擎已确认退役时才允许重试。
     *
     * @return 两部分均已确认时为 `true`；无可用所有者、重试未成功或另一重试仍在进行时为 `false`。
     */
    public func retryCombinedRetirement(): Bool {
        let selected: ?DirectResource = synchronized(gate) {
            if (!nativeConfirmedLocked()) { return false }
            if (transportConfirmedLocked()) { return true }
            if (transportRetrying) { return false }
            if (unretiredTransport.isSome()) { transportRetrying = true }
            unretiredTransport
        }
        if (let Some(resource) <- selected) {
            var confirmed = false
            try {
                resource.abort()
                confirmed = trackedEndpoint(resource) ?? true
            } catch (_: Exception) { () }
              catch (_: Error) { () }
            finally {
                synchronized(gate) {
                    if (confirmed) {
                        endpointConfirmed = Some(true)
                        transportFailure = None
                        unretiredTransport = None
                    }
                    transportRetrying = false
                }
            }
            return confirmed
        }
        false
    }
}

/*
 * The single-owner ciphertext input. Only one direction may sit in
 * `DirectReader.read`; a partner that is already fed re-checks the generation
 * and returns instead of reading again.
 */
private class TlsRecordInput {
    private let gate = Monitor()
    private var owned = false
    private var generation: Int64 = 0
    private var terminal = false

    func generationNow(): Int64 { synchronized(gate) { generation } }

    /* True when this caller may read; false when it must re-evaluate instead. */
    func claim(observed: Int64): Bool {
        synchronized(gate) {
            while (owned && !terminal && generation == observed) { gate.wait() }
            if (terminal || owned) { return false }
            if (generation != observed) { return false }
            owned = true
            true
        }
    }

    /* Blocks until ownership is available; used by shutdown, never by a read. */
    func acquire(): Bool {
        synchronized(gate) {
            while (owned && !terminal) { gate.wait() }
            if (terminal) { return false }
            owned = true
            true
        }
    }

    func publish(): Unit {
        synchronized(gate) {
            generation += 1
            // Ownership lasts until the feeder's finally; publication is not release.
            gate.notifyAll()
        }
    }

    func release(): Unit {
        synchronized(gate) {
            owned = false
            gate.notifyAll()
        }
    }

    func terminate(): Unit {
        synchronized(gate) {
            terminal = true
            gate.notifyAll()
        }
    }
}

// An owned protocol has drained its writer and handed the next record read
// to close_notify. This is neither peer EOF nor an application read failure.
private class TlsReadHandoff <: Exception {}

/*
 * The single-owner ciphertext output. `tryOwn` never blocks, so a read that
 * already delivered plaintext returns without waiting on a blocked write; a
 * step that needs a flush waits on the *generation* instead.
 */
private class TlsRecordOutput {
    private let gate = Monitor()
    private var owned = false
    private var generation: Int64 = 0
    private var terminal = false

    func generationNow(): Int64 { synchronized(gate) { generation } }

    func tryOwn(): Bool {
        synchronized(gate) {
            if (terminal || owned) { return false }
            owned = true
            true
        }
    }

    /* Blocking ownership for shutdown and for a step that must flush. */
    func acquire(): Bool {
        synchronized(gate) {
            while (owned && !terminal) { gate.wait() }
            if (terminal) { return false }
            owned = true
            true
        }
    }

    /* Waits for the current owner to publish at least one more drain. */
    func awaitProgress(observed: Int64): Bool {
        synchronized(gate) {
            while (!terminal && owned && generation == observed) { gate.wait() }
            !terminal
        }
    }

    func publish(): Unit {
        synchronized(gate) {
            generation += 1
            gate.notifyAll()
        }
    }

    func release(): Unit {
        synchronized(gate) {
            owned = false
            gate.notifyAll()
        }
    }

    func terminate(): Unit {
        synchronized(gate) {
            terminal = true
            gate.notifyAll()
        }
    }
}

/**
 * 拥有一个引擎和密文双工的 TLS 会话。建立入口无论成败均接管传输。允许一个应用读和一个应用写并行；调用方须用 `close` 或 `abort` 终结会话。
 */
public class TlsSession {
    private let engine: TlsEngine
    private let reader: DirectReader
    private let writer: DirectWriter
    private let resource: DirectResource
    private let establishment: ?TlsConnectRetirement
    private let ciphertextChunk: Int64

    /* One scratch per plaintext direction; never shared. */
    private let readScratch: Array<Byte>
    private let writeScratch: Array<Byte>
    /* One scratch for the ciphertext output owner only. */
    private let recordScratch: Array<Byte>

    private let input = TlsRecordInput()
    private let output = TlsRecordOutput()
    private let lifecycle = TlsLifecycle()
    /* Engine steps only: never held across a transport call. */
    private let engineLock = Monitor()
    // Owned by engineLock. A peer alert seals application data, not the
    // shutdown lane: only a completed two-way shutdown proves CloseNotify.
    private var peerAlertReceived = false
    private let stateGate = Monitor()

    private var stateValue = TlsConnectionState.Open
    private var evidence: ?TlsClosureEvidence = None
    private var negotiated: ?TlsHandshakeInfo = None
    private var closedFlag = false
    private var duplexStopped = false
    /* A stop that could not be performed is a fact, never a silent success. */
    private var transportStopError: ?Exception = None
    private var stoppingNow = false
    private let closeRead = CancellationSource()

    private var plaintextReadCount: Int64 = 0
    private var plaintextWriteCount: Int64 = 0
    private var ciphertextDrainedCount: Int64 = 0
    private var ciphertextFedCount: Int64 = 0
    private var transportReadCount: Int64 = 0
    private var transportWriteCount: Int64 = 0

    private init(engine: TlsEngine, reader: DirectReader, writer: DirectWriter,
        resource: DirectResource, ciphertextChunk: Int64, establishment: ?TlsConnectRetirement) {
        this.engine = engine
        this.reader = reader
        this.writer = writer
        this.resource = resource
        this.establishment = establishment
        this.ciphertextChunk = ciphertextChunk
        readScratch = Array<Byte>(ciphertextChunk, repeat: 0)
        writeScratch = Array<Byte>(ciphertextChunk, repeat: 0)
        recordScratch = Array<Byte>(ciphertextChunk, repeat: 0)
    }

    /* ---- read-only progress, one layer per property ---- */

    /**
     * 累计交付到应用读缓冲区的数据，包括随后刷新失败时已交付的前缀。
     *
     * @return 明文字节数，不含 TLS 记录开销。
     */
    public prop plaintextBytesRead: Int64 { get() { synchronized(stateGate) { plaintextReadCount } } }
    /**
     * 累计引擎已接受的应用数据，不表示已发送到对端。
     *
     * @return 已接受的明文字节数。
     */
    public prop plaintextBytesWritten: Int64 {
        get() { synchronized(stateGate) { plaintextWriteCount } }
    }
    /**
     * 累计从引擎取出的输出，可能尚未全部写入传输。
     *
     * @return 已排出的密文字节数。
     */
    public prop ciphertextBytesDrained: Int64 {
        get() { synchronized(stateGate) { ciphertextDrainedCount } }
    }
    /**
     * 累计引擎已接受的传输输入。
     *
     * @return 已送入引擎的密文字节数。
     */
    public prop ciphertextBytesFed: Int64 { get() { synchronized(stateGate) { ciphertextFedCount } } }
    /**
     * 累计底层实际读取量，包含 I/O 失败时报告的进度。
     *
     * @return 从传输读入的字节数，包括握手流量。
     */
    public prop transportBytesRead: Int64 { get() { synchronized(stateGate) { transportReadCount } } }
    /**
     * 累计底层实际写入量，包含 I/O 失败时报告的进度。
     *
     * @return 写入传输的字节数，包括握手流量。
     */
    public prop transportBytesWritten: Int64 {
        get() { synchronized(stateGate) { transportWriteCount } }
    }

    /**
     * 查询会话逻辑生命周期。
     *
     * @return 当前打开、关闭中、已关闭或已中止状态。
     */
    public prop state: TlsConnectionState { get() { synchronized(stateGate) { stateValue } } }
    /**
     * 查询 TLS 层的终结依据，不用于确认端点释放。
     *
     * @return 已记录的结束原因，尚无结论时为 `None`。
     */
    public prop closureEvidence: ?TlsClosureEvidence {
        get() { synchronized(stateGate) { evidence } }
    }
    /**
     * 确定 IOOptions 期限所用时钟域。
     *
     * @return 底层密文读取器的时钟。
     */
    public prop clock: Clock { get() { reader.clock } }

    /**
     * 保留首次停止底层传输时记录的异常，后续重试成功也不清除此诊断。
     *
     * @return 首次停止异常，尚未记录时为 `None`；是否退役另查 `physicalRetirementConfirmed`。
     */
    public prop transportStopFailure: ?Exception {
        get() { synchronized(stateGate) { transportStopError } }
    }

    /**
     * 读取握手时保存的协商结果，不访问传输或复制证书，关闭后仍可用。
     *
     * @return 协商快照，若引擎不支持 `TlsHandshakeReporting` 则为 `None`。
     */
    public func handshakeInfo(): ?TlsHandshakeInfo { negotiated }

    /**
     * 按需查询本次握手证据，不执行传输 I/O。查询与引擎操作串行，已接纳的查询完成后才能释放引擎。
     *
     * @return 关闭后仍可读的证据；`None` 表示引擎不支持报告，区别于没有对端证书。
     * @throws TlsException 会话已开始关闭时报告 `Closed`，或提供方提取证据失败。
     */
    public func peerEvidence(): ?TlsPeerEvidence {
        if (!lifecycle.admit()) { throw TlsException(TlsErrorCode.Closed, "TLS session is closing") }
        try {
            if (let Some(reporting) <- (engine as TlsPeerEvidenceReporting)) {
                return synchronized(engineLock) { Some(reporting.peerEvidence()) }
            }
            None<TlsPeerEvidence>
        } finally {
            if (lifecycle.leave()) { releaseResources() }
        }
    }

    /* ---- construction ---- */

    /**
     * 在已打开的密文双工上完成客户端握手，不代为拨号。
     *
     * @param provider 显式选择的客户端提供方。
     * @param context 用于核验对端的客户端配置。
     * @param reference 须按证书验证的 DNS 或 IP 身份。
     * @param reader 接管的密文读取器，其时钟用于握手。
     * @param writer 同一双工的密文写入器。
     * @param resource 双工终结权，入口即接管，失败时也会尝试中止。
     * @param serverName 可选 SNI，默认 `None`，不替代参考身份。
     * @param peerPort 会话缓存使用的非零服务端口，默认 `None`，不自动查找票据。
     * @param signer 未绑定外部密钥时可提供的签名服务，默认 `None`。
     * @param decryptor 未绑定外部密钥时可提供的解密服务，默认 `None`。
     * @param ciphertextChunk 每块密文字节数，1 至 65536，默认 16384。
     * @param options 握手和外部私钥操作共用的预算，默认 `IOOptions()`。
     * @param retirement 本次建立及最终清理专用的一次性回执，默认 `None`。
     * @return 已完成握手、由调用方终结的客户端会话。
     * @throws IllegalArgumentException 密文块大小越界或试图覆盖已绑定的私钥服务。
     * @throws IllegalStateException 重用退役回执或身份密钥已关闭。
     * @throws TlsException 提供方能力不足、配置不匹配、握手或私钥操作失败。
     * @throws IOException 握手被取消、超时或传输失败。
     * @throws Exception 接纳回调拒绝时传播原异常。
     */
    public static func connect(provider: TlsProvider, context: TlsClientContext,
        reference: TlsReferenceIdentity, reader: DirectReader, writer: DirectWriter,
        resource: DirectResource, serverName!: ?String = None, peerPort!: ?UInt16 = None,
        signer!: ?TlsExternalSigner = None, decryptor!: ?TlsExternalDecryptor = None,
        ciphertextChunk!: Int64 = TlsDefaultCiphertextChunk,
        options!: IOOptions = IOOptions(), retirement!: ?TlsConnectRetirement = None): TlsSession {
        let services = beginKeyDispatch(provider, resource, retirement, signer, decryptor)
        establish({ =>
            if (let Some(identity) <- context.identity) { services.bind(identity.privateKey) }
            if (let Some(record) <- retirement) { record.claimEngine(options, reader) }
            provider.createClientEngine(context, reference, serverName: serverName, peerPort: peerPort)
        }, reader, writer, resource, ciphertextChunk, services, options, retirement: retirement)
    }

    /**
     * 使用固定身份在已接收的密文双工上完成服务端握手。
     *
     * @param provider 显式选择的服务端提供方。
     * @param context 固定的服务端身份及客户端认证配置。
     * @param reader 接管的密文读取器，其时钟用于握手。
     * @param writer 同一双工的密文写入器。
     * @param resource 双工终结权，入口即接管，失败时也会尝试中止。
     * @param signer 未绑定外部密钥时可提供的签名服务，默认 `None`。
     * @param decryptor 未绑定外部密钥时可提供的解密服务，默认 `None`。
     * @param ciphertextChunk 每块密文字节数，1 至 65536，默认 16384。
     * @param options 握手和外部私钥操作共用的预算，默认 `IOOptions()`。
     * @param retirement 本次建立及最终清理专用的一次性回执，默认 `None`。
     * @return 已完成握手、由调用方终结的固定服务端会话。
     * @throws IllegalArgumentException 密文块大小越界或试图覆盖已绑定的私钥服务。
     * @throws IllegalStateException 重用退役回执或身份密钥已关闭。
     * @throws TlsException 提供方能力不足、配置不匹配、握手或私钥操作失败。
     * @throws IOException 握手被取消、超时或传输失败。
     * @throws Exception 接纳回调拒绝时传播原异常。
     */
    public static func accept(provider: TlsProvider, context: TlsServerContext,
        reader: DirectReader, writer: DirectWriter, resource: DirectResource,
        signer!: ?TlsExternalSigner = None, decryptor!: ?TlsExternalDecryptor = None,
        ciphertextChunk!: Int64 = TlsDefaultCiphertextChunk,
        options!: IOOptions = IOOptions(), retirement!: ?TlsConnectRetirement = None): TlsSession {
        let services = beginKeyDispatch(provider, resource, retirement, signer, decryptor)
        establish({ =>
            services.bind(context.identity.privateKey)
            if (let Some(record) <- retirement) { record.claimEngine(options, reader) }
            provider.createServerEngine(context)
        }, reader, writer, resource, ciphertextChunk, services, options, retirement: retirement)
    }

    /**
     * 按 ClientHello 的 SNI 选择完整上下文并完成握手。无默认证书，不支持路由时仍接管传输。
     *
     * @param provider 实现 `TlsRoutedServerProvider` 的提供方。
     * @param selector 精确服务名路由表，外部私钥服务随选中上下文确定。
     * @param reader 接管的密文读取器，其时钟用于握手。
     * @param writer 同一双工的密文写入器。
     * @param resource 双工终结权，入口即接管，失败时也会尝试中止。
     * @param ciphertextChunk 每块密文字节数，1 至 65536，默认 16384。
     * @param options 握手和外部私钥操作共用的预算，默认 `IOOptions()`。
     * @param retirement 本次建立及最终清理专用的一次性回执，默认 `None`。
     * @return 已完成握手、由调用方终结的路由服务端会话。
     * @throws IllegalArgumentException 密文块大小越界。
     * @throws IllegalStateException 重用退役回执。
     * @throws TlsException 提供方能力不足、配置不匹配、握手或私钥操作失败。
     * @throws IOException 握手被取消、超时或传输失败。
     * @throws Exception 接纳回调拒绝时传播原异常。
     */
    public static func accept(provider: TlsProvider, selector: TlsServerContextSelector,
        reader: DirectReader, writer: DirectWriter, resource: DirectResource,
        ciphertextChunk!: Int64 = TlsDefaultCiphertextChunk, options!: IOOptions = IOOptions(),
        retirement!: ?TlsConnectRetirement = None): TlsSession {
        let services = beginKeyDispatch(provider, resource, retirement, None, None, routed: true)
        establish({ =>
            match (provider as TlsRoutedServerProvider) {
                case Some(routed) =>
                    if (let Some(record) <- retirement) { record.claimEngine(options, reader) }
                    routed.createRoutedServerEngine(selector)
                case None => throw TlsException(TlsErrorCode.UnsupportedCapability, "provider does not implement TLS SNI routing")
            }
        }, reader, writer, resource, ciphertextChunk, services, options, retirement: retirement)
    }

    private static func establish(acquire: () -> TlsEngine, reader: DirectReader, writer: DirectWriter,
        resource: DirectResource, ciphertextChunk: Int64, services: TlsKeyDispatch,
        options: IOOptions, retirement!: ?TlsConnectRetirement = None): TlsSession {
        let engine = try { acquire() }
            catch (error: Exception) {
                /* No engine exists, but the transport stop is still a fact this
                 * receipt must carry: a swallowed refusal would otherwise let a
                 * caller read this attempt as retired. */
                if (let Some(record) <- retirement) { record.complete(None) }
                stopUnused(resource, retirement)
                throw error
            } catch (error: Error) {
                if (let Some(record) <- retirement) { record.complete(None) }
                stopUnused(resource, retirement)
                throw error
            }
        if (ciphertextChunk <= 0 || ciphertextChunk > TlsMaximumCiphertextChunk) {
            discardBeforeHandshake(engine, resource, retirement)
            throw IllegalArgumentException("TLS ciphertext chunk size must be in 1..65536")
        }
        let session = try {
            TlsSession(engine, reader, writer, resource, ciphertextChunk, retirement)
        } catch (error: Exception) { discardBeforeHandshake(engine, resource, retirement); throw error }
          catch (error: Error) { discardBeforeHandshake(engine, resource, retirement); throw error }
        if (!session.lifecycle.admit()) {
            session.terminate(TlsClosureEvidence.LocalAbort)
            throw TlsException(TlsErrorCode.Closed, "the TLS session is closed")
        }
        try {
            session.handshake(options, services)
            if (let Some(reporting) <- (engine as TlsHandshakeReporting)) {
                session.negotiated = Some(reporting.handshakeInfo())
            }
            checkTlsOptions(options, session.clock)
            session
        } catch (error: Exception) {
            session.terminate(TlsClosureEvidence.LocalAbort)
            throw error
        } catch (error: Error) {
            session.terminate(TlsClosureEvidence.LocalAbort)
            throw error
        } finally {
            if (session.lifecycle.leave()) { session.releaseResources() }
        }
    }

    /* ---- handshake: exclusive, before application traffic ---- */

    private func handshake(options: IOOptions, services: TlsKeyDispatch): Unit {
        // The handshake exclusively owns the unpublished engine and duplex.
        let handshakeClock = clock
        while (true) {
            checkTlsOptions(options, handshakeClock)
            let observed = input.generationNow()
            let step = stepHandshake()
            let flushed = match (step) {
                // Pending private operations own their flush and refusal.
                case TlsHandshakeStep.NeedSignature | TlsHandshakeStep.NeedDecryption => 0
                case _ => flushOwned(options)
            }
            match (step) {
                case TlsHandshakeStep.Complete =>
                    checkTlsOptions(options, handshakeClock)
                    return
                case TlsHandshakeStep.WantWrite => requireFlush(flushed)
                case TlsHandshakeStep.WantRead => feedOnce(readScratch, observed, options)
                case TlsHandshakeStep.NeedSignature => serviceSignature(options, services, handshakeClock)
                case TlsHandshakeStep.NeedDecryption => serviceDecryption(options, services, handshakeClock)
                case TlsHandshakeStep.NeedServerSelection => serviceServerSelection(options)
            }
        }
        throw tlsNoProgress("TLS handshake loop")
    }

    /* ---- application data ---- */

    /**
     * 读取一段应用明文。对端 `close_notify` 后仍须调用 `close` 或 `abort`；本端有序收尾退役应用读时报告 `LocalReadRetired`，不作对端 EOF。
     *
     * @param destination 接收明文的数组，空数组只检查选项及关闭状态。
     * @param options 本次读取的取消与期限选项，默认 `IOOptions()`。
     * @return 写入目标前缀的字节数；空目标返回 0，非空目标仅在收到对端关闭告警后返回 0。
     * @throws TlsException 会话关闭、记录无效、无进度或底层提前 EOF；截断为 `PeerClosedWithoutCloseNotify`。
     * @throws IOException 并发读报告 `Busy`，取消、超时或传输失败时 `transferred` 仅计本次已交付明文；已接纳的读失败通常中止会话。
     */
    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        if (destination.isEmpty()) { requireOpen(options); return 0 }
        checkTlsOptions(options, clock)
        if (!lifecycle.admit(lane: TlsLane.Read)) {
            throw TlsException(TlsErrorCode.Closed, "the TLS session is closed")
        }
        try {
            return readLoop(destination, options)
        } catch (_: TlsReadHandoff) {
            throw TlsException(IOFailureReason.LocalReadRetired)
        } catch (error: Exception) {
            /* Stop both directions so a partner blocked in write is woken. */
            terminate(TlsClosureEvidence.LocalAbort)
            throw error
        } catch (error: Error) {
            terminate(TlsClosureEvidence.LocalAbort)
            throw error
        } finally {
            if (lifecycle.leave(lane: TlsLane.Read)) { releaseResources() }
        }
    }

    private func readLoop(destination: Array<Byte>, options: IOOptions): Int64 {
        var delivered: Int64 = 0
        try {
            while (true) {
                checkTlsOptions(options, clock)
                let observed = input.generationNow()
                let step = stepRead(destination)
                /* A Data step already wrote the caller's array: it is theirs. */
                match (step) {
                    case TlsPlaintextRead.Data(count) =>
                        if (count <= 0 || count > destination.size) {
                            throw tlsNoProgress("TLS plaintext read")
                        }
                        delivered = count
                        synchronized(stateGate) { plaintextReadCount += count }
                    case _ => ()
                }
                /* Never block here: if the partner owns the writer it will flag. */
                let flushed = tryFlush(options)
                match (step) {
                    case TlsPlaintextRead.Data(count) => return count
                    case TlsPlaintextRead.PeerClosed => return 0
                    case TlsPlaintextRead.WantRead => feedOnce(readScratch, observed, options, applicationRead: true)
                    case TlsPlaintextRead.WantWrite => awaitFlush(flushed, options)
                }
            }
            throw tlsNoProgress("TLS plaintext read loop")
        } catch (error: IOException) {
            throw tlsAttemptFailure(error, delivered)
        }
    }

    /**
     * 向引擎提交一段明文，短写时只续写剩余部分。收到对端关闭告警后非空写被拒绝，不妨碍本端继续关闭握手。
     *
     * @param source 本次借用的明文视图。
     * @param options 本次写入的取消与期限选项，默认 `IOOptions()`。
     * @return 已接受的明文前缀字节数，空输入通过选项和关闭检查后返回 0。
     * @throws TlsException 会话关闭、无进度或协议失败；收到对端关闭告警后非空写报 `Closed` 且进度为 0。
     * @throws IOException 并发写报告 `Busy`，取消、超时或传输失败时 `transferred` 只计本次已接受明文，不表示对端已收到。
     */
    public func write(source: ByteView, options!: IOOptions = IOOptions()): Int64 {
        requireOpen(options)
        if (source.size == 0) { return 0 }
        if (!lifecycle.admit(lane: TlsLane.Write)) {
            throw TlsException(TlsErrorCode.Closed, "the TLS session is closed")
        }
        let result = try {
            writeLoop(source, options)
        } catch (error: Exception) {
            terminate(TlsClosureEvidence.LocalAbort)
            throw error
        } catch (error: Error) {
            terminate(TlsClosureEvidence.LocalAbort)
            throw error
        } finally {
            if (lifecycle.leave(lane: TlsLane.Write)) { releaseResources() }
        }
        // A refused application write does not abort the reciprocal shutdown.
        result.getOrThrow({ => TlsException(TlsErrorCode.Closed, "TLS peer sent close_notify") })
    }

    private func writeLoop(source: ByteView, options: IOOptions): ?Int64 {
        var accepted: Int64 = 0
        try {
            while (true) {
                checkTlsOptions(options, clock)
                let observed = input.generationNow()
                let step = stepWrite(source)
                match (step) {
                    case TlsPlaintextWrite.Consumed(count) =>
                        if (count <= 0 || count > source.size) {
                            throw tlsNoProgress("TLS plaintext write")
                        }
                        accepted = count
                        synchronized(stateGate) { plaintextWriteCount += count }
                    case _ => ()
                }
                let flushed = tryFlush(options)
                match (step) {
                    case TlsPlaintextWrite.Consumed(count) => return Some(count)
                    case TlsPlaintextWrite.PeerClosed => return None
                    case TlsPlaintextWrite.WantRead => feedOnce(writeScratch, observed, options)
                    case TlsPlaintextWrite.WantWrite => awaitFlush(flushed, options)
                }
            }
            throw tlsNoProgress("TLS plaintext write loop")
        } catch (error: IOException) {
            throw tlsAttemptFailure(error, accepted)
        }
    }

    /*
     * Only this attempt's plaintext prefix reaches `IOException.transferred`;
     * the transport failure keeps its own count and identity in `causes`.
     */
    private func tlsAttemptFailure(error: IOException, plaintext: Int64): IOException {
        if (let Some(classified) <- (error as TlsException)) {
            if (classified.transferred == plaintext) { return error }
        }
        let causes = ArrayList<Exception>()
        causes.add(error)
        for (cause in error.causes) { causes.add(cause) }
        match (error as TlsException) {
            case Some(classified) => TlsException(classified.tlsCode, error.message, transferred: plaintext,
                verificationCode: classified.verificationCode, providerStatus: classified.providerStatus,
                peerAlert: classified.peerAlert, causes: causes.toArray())
            case None => error.rebasedTransfer(plaintext, causes.toArray())
        }
    }

    /* ---- lifecycle ---- */

    /**
     * 停止接纳并请求应用读退出，等在途调用归还后交换 `close_notify`。失败时中止会话，已记录的截断原因保留；重复调用等待释放，不重复握手。
     *
     * @param options 等待在途调用和关闭握手的预算，默认 `IOOptions()`，不限定实际清理耗时。
     * @throws TlsException 双向关闭失败，包括仍需记录时传输提前结束。
     * @throws IOException 操作取消、到期或传输失败。
     * @throws Exception 资源释放报告原始清理异常。
     */
    public func close(options!: IOOptions = IOOptions()): Unit {
        if (!lifecycle.admitShutdown()) {
            lifecycle.awaitRelease()
            return
        }
        synchronized(stateGate) {
            if (!closedFlag) { stateValue = TlsConnectionState.Closing }
        }
        try {
            closeRead.cancel()
            lifecycle.awaitOtherCalls(clock, options)
            shutdownLoop(options)
            terminate(TlsClosureEvidence.CloseNotify)
        } catch (error: Exception) {
            terminate(TlsClosureEvidence.LocalAbort)
            throw error
        } catch (error: Error) {
            terminate(TlsClosureEvidence.LocalAbort)
            throw error
        } finally {
            if (lifecycle.leave()) { releaseResources() }
        }
        lifecycle.awaitRelease()
    }

    /**
     * 停止接纳并尝试打断密文传输，不主动发送 `close_notify`。正常返回前等待实际释放；若停止被拒绝，在途调用仍持有资源直至退出。
     *
     * @throws Exception 传输停止或引擎释放失败时报告原异常。
     */
    public func abort(): Unit {
        if (isClosed()) {
            lifecycle.awaitRelease()
            return
        }
        let releaseNow = lifecycle.stop()
        input.terminate()
        output.terminate()
        let stopFailure = stopDuplexOnce()
        if (releaseNow) {
            markAborted()
            releaseResources()
        }
        if (let Some(failure) <- stopFailure) { failure.raise() }
        markAborted()
        lifecycle.awaitRelease()
    }

    /* Terminal state for a local abort; release is decided by the caller. */
    private func markAborted(): Unit {
        synchronized(stateGate) {
            if (closedFlag) { return }
            closedFlag = true
            if (evidence.isNone()) { evidence = Some(TlsClosureEvidence.LocalAbort) }
            stateValue = TlsConnectionState.Aborted
        }
    }

    /**
     * 判断会话是否已进入逻辑终态，不等待资源释放。
     *
     * @return 已关闭或中止时为 `true`，仅开始有序关闭时仍为 `false`。
     */
    public func isClosed(): Bool { synchronized(stateGate) { closedFlag } }

    /* The native half: the engine was released and no cleanup failure was
     * recorded for it. This says nothing about the transport. */
    func nativeRetirementConfirmed(): Bool { lifecycle.nativeReleaseConfirmed() }

    /*
     * The transport half: the duplex stop really happened and none is in
     * flight.
     *
     * `transportStopFailure` is a diagnostic about an attempt, never a veto: a
     * refused first stop is retried while the engine is released, and a later
     * stop that really completed is the fact that decides. The failure stays
     * observable through `transportStopFailure` either way.
     */
    func transportRetirementConfirmed(): Bool {
        synchronized(stateGate) { duplexStopped && !stoppingNow }
    }

    /*
     * What this transport can say about its endpoint, when it can say anything.
     *
     * `Some(...)` only for a tracked stream endpoint, whose own release is
     * independent of this session's stop call. `None` means the resource offers
     * no equivalent evidence; that is a distinct state from "endpoint not
     * retired" and is never reported as a confirmation.
     */
    func transportEndpointRetirement(): ?Bool { trackedEndpoint(resource) }

    /**
     * 核对逻辑终态、引擎无错误释放以及密文双工实际停止。可跟踪流还须确认端点退役；普通传输只能以停止成功为据。
     *
     * @return 上述条件全部满足时为 `true`，停止仍在进行时为 `false`。
     */
    public func physicalRetirementConfirmed(): Bool {
        synchronized(stateGate) { if (!closedFlag) { return false } }
        if (!transportRetirementConfirmed() || !nativeRetirementConfirmed()) { return false }
        match (transportEndpointRetirement()) {
            case Some(confirmed) => confirmed
            case None => true
        }
    }

    private func shutdownLoop(options: IOOptions): Unit {
        while (true) {
            checkTlsOptions(options, clock)
            let observed = input.generationNow()
            let step = stepShutdown()
            let flushed = flushOwned(options)
            match (step) {
                case TlsShutdownStep.Complete =>
                    checkTlsOptions(options, clock)
                    return
                case TlsShutdownStep.Sent => requireFlush(flushed)
                case TlsShutdownStep.WantWrite => requireFlush(flushed)
                case TlsShutdownStep.WantRead => feedOnce(writeScratch, observed, options)
            }
        }
        throw tlsNoProgress("TLS shutdown loop")
    }

    /*
     * Delegated key operations. The callback runs between two native calls, never
     * inside one, and a callback failure is converted to `fail` so no exception
     * crosses the provider boundary. Absence of a service is a refusal, never an
     * unverified continuation.
     */
    private func serviceSignature(options: IOOptions, services: TlsKeyDispatch, handshakeClock: Clock): Unit {
        let signing = match (engine as TlsExternalSigningEngine) {
            case Some(value) => value
            case None => throw TlsException(TlsErrorCode.UnsupportedCapability,
                "the engine requested a signature but exposes no signing facet")
        }
        let operation = TlsPrivateOperation(options, handshakeClock)
        operation.run({ =>
            let _ = flushOwned(options)
            let algorithm = signing.pendingSignatureAlgorithm()
            let service = services.signer(engine, algorithm)
            let request = TlsSignatureRequest(algorithm, signing.pendingSignatureInput())
            let signature = operation.invoke({ => service.sign(request, options) })
            operation.submit({ =>
                if (signature.isEmpty() || signature.size > 16 * 1024) {
                    throw TlsException(TlsErrorCode.PrivateKeyFailure, "the external signature must contain 1..16384 bytes")
                }
                signing.completeSignature(signature)
            })
        }, signing.failSignature)
    }

    private func serviceDecryption(options: IOOptions, services: TlsKeyDispatch, handshakeClock: Clock): Unit {
        let decrypting = match (engine as TlsExternalDecryptingEngine) {
            case Some(value) => value
            case None => throw TlsException(TlsErrorCode.UnsupportedCapability,
                "the engine requested decryption but exposes no decryption facet")
        }
        let operation = TlsPrivateOperation(options, handshakeClock)
        operation.run({ =>
            let _ = flushOwned(options)
            let service = services.decryptor(engine)
            let ciphertext = decrypting.pendingDecryptionCiphertext()
            let request = TlsDecryptionRequest(ciphertext)
            let block = operation.invoke({ => service.decrypt(request, options) })
            try {
                operation.submit({ =>
                    if (block.size != ciphertext.size) {
                        throw TlsException(TlsErrorCode.PrivateKeyFailure,
                            "the raw RSA result must equal the ciphertext length")
                    }
                    decrypting.completeDecryption(block)
                })
            } finally {
                for (index in 0..block.size) { block[index] = 0 }
            }
        }, decrypting.failDecryption)
    }

    private func serviceServerSelection(options: IOOptions): Unit {
        let selecting = match (engine as TlsServerNameSelectingEngine) {
            case Some(value) => value
            case None => throw TlsException(TlsErrorCode.UnsupportedCapability,
                "the engine requested server-name selection but exposes no selection facet")
        }
        checkTlsOptions(options, clock)
        selecting.selectServerContext()
    }

    /* ---- ciphertext plumbing ---- */

    /* Engine steps: short lock, never held across a transport call. */
    private func stepHandshake(): TlsHandshakeStep {
        synchronized(engineLock) { engine.handshakeStep() }
    }

    private func stepRead(destination: Array<Byte>): TlsPlaintextRead {
        synchronized(engineLock) {
            if (peerAlertReceived) { return TlsPlaintextRead.PeerClosed }
            let step = engine.readPlaintext(destination)
            if (let TlsPlaintextRead.PeerClosed <- step) { peerAlertReceived = true }
            step
        }
    }

    private func stepWrite(source: ByteView): TlsPlaintextWrite {
        synchronized(engineLock) {
            if (peerAlertReceived) { return TlsPlaintextWrite.PeerClosed }
            let step = engine.writePlaintext(source)
            if (let TlsPlaintextWrite.PeerClosed <- step) { peerAlertReceived = true }
            step
        }
    }

    private func stepShutdown(): TlsShutdownStep {
        synchronized(engineLock) { engine.shutdownStep() }
    }

    private func pendingCiphertext(): Int64 {
        synchronized(engineLock) { engine.pendingCiphertext() }
    }

    private func drainCiphertext(destination: Array<Byte>): Int64 {
        synchronized(engineLock) { engine.drainCiphertext(destination) }
    }

    private func feedCiphertext(source: ByteView): Int64 {
        synchronized(engineLock) { engine.feedCiphertext(source) }
    }

    /*
     * Flush when no other direction owns the writer. A non-owner returns
     * `None`, which is not a failure: the owner drains before it releases.
     */
    private func tryFlush(options: IOOptions): ?Int64 {
        if (!output.tryOwn()) { return None }
        try {
            return Some(drainAndWrite(options))
        } finally {
            output.release()
        }
    }

    /* Flush with ownership already held; used by handshake and shutdown. */
    private func flushOwned(options: IOOptions): Int64 {
        drainAndWrite(options)
    }

    /*
     * One owner, generation order: every record drained here is written before
     * the next drain, and the write never happens under the engine lock.
     */
    private func drainAndWrite(options: IOOptions): Int64 {
        var total: Int64 = 0
        while (true) {
            let pending = pendingCiphertext()
            if (pending <= 0) { return total }
            checkTlsOptions(options, clock)
            let drained = drainCiphertext(recordScratch)
            if (drained <= 0 || drained > recordScratch.size) {
                throw tlsNoProgress("TLS ciphertext drain")
            }
            synchronized(stateGate) { ciphertextDrainedCount += drained }
            var view = ByteView(recordScratch).slice(0, drained)
            while (view.size > 0) {
                checkTlsOptions(options, clock)
                let written = try {
                    writer.write(view, options: options)
                } catch (error: IOException) {
                    synchronized(stateGate) { transportWriteCount += error.transferred }
                    throw error
                }
                if (written <= 0 || written > view.size) {
                    throw tlsNoProgress("TLS ciphertext transport write")
                }
                synchronized(stateGate) { transportWriteCount += written }
                total += written
                view = view.slice(written, view.size - written)
            }
            /* Publishing lets a waiting partner re-evaluate instead of retrying. */
            output.publish()
        }
        total
    }

    /*
     * A step that needs a flush either drains itself or waits for the owner to
     * publish progress. It never reports "no progress" merely because another
     * direction legitimately owns the writer.
     */
    private func awaitFlush(flushed: ?Int64, options: IOOptions): Unit {
        match (flushed) {
            case Some(written) => if (written <= 0) { throw tlsNoProgress("TLS ciphertext flush") }
            case None =>
                while (true) {
                    checkTlsOptions(options, clock)
                    if (pendingCiphertext() <= 0) { return }
                    let observed = output.generationNow()
                    if (!output.awaitProgress(observed)) {
                        throw TlsException(TlsErrorCode.Closed, "the TLS session is closed")
                    }
                    if (pendingCiphertext() <= 0) { return }
                    /* The owner released after draining; take over if free. */
                    let again = tryFlush(options)
                    match (again) {
                        case Some(written) =>
                            if (written <= 0) { throw tlsNoProgress("TLS ciphertext flush") }
                            return
                        case None => ()
                    }
                }
        }
    }

    private func requireFlush(flushed: Int64): Unit {
        if (flushed <= 0) { throw tlsNoProgress("TLS ciphertext flush") }
    }

    /*
     * Feeds at least one transport read into the engine. The reader is a single
     * owner: a direction that was already fed by its partner re-checks the
     * generation and returns without a second, out-of-order read.
     */
    private func feedOnce(buffer: Array<Byte>, observed: Int64, options: IOOptions,
        applicationRead!: Bool = false): Unit {
        if (!input.claim(observed)) {
            /* Partner advanced the generation (already fed) or the session ended. */
            if (lifecycle.isStopping()) {
                throw TlsException(TlsErrorCode.Closed, "the TLS session is closed")
            }
            return
        }
        try {
            if (input.generationNow() != observed) { return }
            checkTlsOptions(options, clock)
            let count = try {
                if (applicationRead) {
                    options.withAdditionalCancellation(closeRead.token, { active => reader.read(buffer, options: active) })
                } else { reader.read(buffer, options: options) }
            } catch (error: IOException) {
                synchronized(stateGate) { transportReadCount += error.transferred }
                if (applicationRead && closeRead.token.isCancellationRequested && error.kind == IOErrorKind.Cancelled) {
                    // Ordinary cancellation and deadlines retain their existing
                    // behavior. For a drain, conserve any ciphertext delivered
                    // by the retiring request before releasing its read lane.
                    try { checkTlsOptions(options, clock) }
                    catch (_: IOException) { throw error }
                    if (error.transferred < 0 || error.transferred > buffer.size) {
                        throw tlsNoProgress("TLS ciphertext transport read during drain")
                    }
                    if (error.transferred > 0) { feedPrefix(buffer, error.transferred) }
                    throw TlsReadHandoff()
                }
                throw error
            }
            /* Count the real transfer before any stop decision. */
            synchronized(stateGate) { transportReadCount += count }
            checkTlsOptions(options, clock)
            if (count == 0) {
                /* Bare transport EOF is truncation; retain it before the caller
                 * turns the failed direction into its terminal transition. */
                synchronized(stateGate) {
                    if (!closedFlag) { evidence = Some(TlsClosureEvidence.PeerClosedWithoutCloseNotify) }
                }
                throw TlsException(TlsErrorCode.PeerClosedWithoutCloseNotify,
                    "the ciphertext duplex reached end of stream while TLS expected a record")
            }
            if (count < 0 || count > buffer.size) {
                throw tlsNoProgress("TLS ciphertext transport read")
            }
            feedPrefix(buffer, count)
        } finally {
            input.release()
        }
    }

    private func feedPrefix(buffer: Array<Byte>, count: Int64): Unit {
        var view = ByteView(buffer).slice(0, count)
        while (view.size > 0) {
            let accepted = feedCiphertext(view)
            if (accepted <= 0 || accepted > view.size) { throw tlsNoProgress("TLS ciphertext feed") }
            synchronized(stateGate) { ciphertextFedCount += accepted }
            view = view.slice(accepted, view.size - accepted)
        }
        input.publish()
    }

    private func requireOpen(options: IOOptions): Unit {
        checkTlsOptions(options, clock)
        if (isClosed()) { throw TlsException(TlsErrorCode.Closed, "the TLS session is closed") }
    }

    /*
     * Records a terminal outcome, stops admission, wakes both directions and
     * the blocked transport call. The engine is released by the last returning
     * direction (or here, when nothing is in flight).
     */
    private func terminate(outcome: TlsClosureEvidence): Unit {
        let releaseNow = lifecycle.stop(clean: outcome == TlsClosureEvidence.CloseNotify)
        input.terminate()
        output.terminate()
        let _ = stopDuplexOnce()
        synchronized(stateGate) {
            if (!closedFlag) {
                closedFlag = true
                // Do not overwrite a bare transport EOF with its cleanup action.
                if (evidence.isNone()) { evidence = Some(outcome) }
                stateValue = match (outcome) {
                    case TlsClosureEvidence.LocalAbort => TlsConnectionState.Aborted
                    case _ => TlsConnectionState.Closed
                }
            }
        }
        if (releaseNow) { releaseResources() }
    }

    /*
     * Closes the ciphertext duplex once so a blocked call returns. A failure is
     * recorded and rethrown: "stop requested" is not "stop succeeded", and an
     * unperformed stop must never let the session claim it retired.
     */
    private func stopDuplexOnce(): ?TlsCleanupFailure {
        synchronized(stateGate) {
            while (stoppingNow) { stateGate.wait() }
            if (duplexStopped) { return None }
            stoppingNow = true
        }
        var failure: ?TlsCleanupFailure = None
        try {
            resource.abort()
        } catch (error: Exception) {
            synchronized(stateGate) {
                if (transportStopError.isNone()) { transportStopError = Some(error) }
            }
            failure = Some(TlsCleanupFailure.Failed(error))
        } catch (error: Error) {
            failure = Some(TlsCleanupFailure.Panicked(error))
        } finally {
            synchronized(stateGate) {
                if (failure.isNone()) { duplexStopped = true }
                stoppingNow = false
                stateGate.notifyAll()
            }
        }
        failure
    }

    /* Releases the engine once, then the duplex; the first error is preserved. */
    private func releaseResources(): Unit {
        if (!lifecycle.claimRelease()) { return }
        let failure = synchronized(engineLock) { retireEngine(engine) }
        lifecycle.completeNativeRelease(failure)
        if (let Some(record) <- establishment) {
            record.complete(failure, heldEngine: if (failure.isSome()) { Some(engine) } else { None })
        }
        let stopFailure = stopDuplexOnce()
        if (let Some(record) <- establishment) {
            record.completeTransport(resource, stopFailure, endpoint: transportEndpointRetirement())
        }
        lifecycle.completeRelease(if (failure.isSome()) { failure } else { stopFailure })
    }
}

private func discardBeforeHandshake(engine: TlsEngine, resource: DirectResource, retirement: ?TlsConnectRetirement): Unit {
    let failure = retireEngine(engine)
    if (let Some(record) <- retirement) {
        record.complete(failure, heldEngine: if (failure.isSome()) { Some(engine) } else { None })
    }
    let stopFailure = try {
        resource.abort()
        None<TlsCleanupFailure>
    } catch (failure: Exception) { Some(TlsCleanupFailure.Failed(failure)) }
      catch (failure: Error) { Some(TlsCleanupFailure.Panicked(failure)) }
    if (let Some(record) <- retirement) {
        record.completeTransport(resource, stopFailure, endpoint: trackedEndpoint(resource))
    }
}

/* What a transport says about its own endpoint, when it can say anything. */
private func trackedEndpoint(resource: DirectResource): ?Bool {
    if (let Some(stream) <- (resource as DirectStream)) { return Some(stream.endpointRetirementConfirmed()) }
    None<Bool>
}

private func retireEngine(engine: TlsEngine): ?TlsCleanupFailure {
    try { engine.close(); None<TlsCleanupFailure> }
    catch (failure: Exception) { Some(TlsCleanupFailure.Failed(failure)) }
    catch (failure: Error) { Some(TlsCleanupFailure.Panicked(failure)) }
}

/* Stops a consumed duplex and records the outcome in the receipt, so "no engine
 * was created" never hides a refused transport stop. */
private func stopUnused(resource: DirectResource, retirement: ?TlsConnectRetirement): Unit {
    let failure = try {
        resource.abort()
        None<TlsCleanupFailure>
    } catch (error: Exception) { Some(TlsCleanupFailure.Failed(error)) }
      catch (error: Error) { Some(TlsCleanupFailure.Panicked(error)) }
    if (let Some(record) <- retirement) {
        record.completeTransport(resource, failure, endpoint: trackedEndpoint(resource))
    }
}

/* Terminates the consumed duplex once; never hides the first error. */
private func abortUnused(resource: DirectResource): Unit {
    try {
        resource.abort()
    } catch (_: Exception) {
        /* The lifecycle result is authoritative; this handle is unusable. */
    } catch (_: Error) {
        ()
    }
}

private func beginKeyDispatch(provider: TlsProvider, resource: DirectResource, retirement: ?TlsConnectRetirement,
    signer: ?TlsExternalSigner, decryptor: ?TlsExternalDecryptor, routed!: Bool = false): TlsKeyDispatch {
    /* Begin before a dispatch allocation, capability query or engine creation
     * can fail. A used receipt never attaches to the new, consumed duplex. */
    if (let Some(record) <- retirement) {
        if (!record.beginOnce()) {
            abortUnused(resource)
            throw IllegalStateException("TLS retirement receipt was already used")
        }
        record.markAcquired()
    }
    try { TlsKeyDispatch(provider, signer, decryptor, routed: routed) }
    catch (failure: Exception) {
        if (let Some(record) <- retirement) { record.complete(None) }
        stopUnused(resource, retirement)
        throw failure
    } catch (failure: Error) {
        if (let Some(record) <- retirement) { record.complete(None) }
        stopUnused(resource, retirement)
        throw failure
    }
}
