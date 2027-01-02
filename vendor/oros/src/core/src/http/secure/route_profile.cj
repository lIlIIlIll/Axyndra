/*
 * Prepared TLS client route profiles: the secure half of one route generation.
 *
 * Adapted from Wirestack `src/http/client_rotation.cj` and the TLS-preparation
 * cases of `src/http/client_rotation_test.cj` at commit
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; see
 * THIRD_PARTY_NOTICES.md): a replacement generation is publishable only after
 * its credential and protocol configuration has been checked without a connection
 * (`DefaultHttp1TlsHandshaker.createOwned`).
 *
 * Changed for Oros: the selected provider owns offline validation and all
 * temporary resources through `TlsClientContextPreflight`. The published
 * profile uses the existing `HttpsAssembly` / `Http2TlsConnector` /
 * `HttpAdaptiveTlsAssembly` construction seam instead of a second handshaker or
 * a pool of its own. This file has no dialer, resolver or peer address, so
 * preparation cannot resolve, dial or read a TCP stream.
 *
 * Credential lifecycle is explicit rather than garbage-collected: the prepared
 * context owns a copy of the caller's credential, a generation pins that copy
 * with a lease, and `retire` clears the copy only after the last lease and the
 * last counted connection use have returned.
 *
 * Every assembly published here is bound to the profile's admission gate. It
 * refuses at the start of an attempt (before its own dial) and again on an
 * already-acquired wire (before the selected provider is asked for an engine),
 * and each admitted attempt holds one counted use until the returned duplex's
 * own terminal proves release. A sealed profile therefore cannot be used by an
 * assembly that was issued earlier, and a credential is never cleared under a
 * running handshake.
 */

package oros.http.secure

import oros.bytes.ByteView
import oros.http.{HttpAssemblyErrorCode, HttpAssemblyException, HttpAuthenticatedSelection, HttpClientSecurityBinding,
    HttpClientSecurityPin, HttpClientSecurityPins, HttpClientSecurityRole, HttpDuplex, HttpOrigin,
    HttpPhysicalRetirementEvidence, HttpPhysicalRetirementRecovery}
import oros.io.{DirectReader, DirectResource, DirectStream, DirectStreamWriter, DirectWriteShutdown, DirectWriter,
    IOErrorKind, IOException, IOOptions}
import oros.net.{NetworkObserver, NetworkTimeoutPolicy, Resolver, TcpDialRetirement, TcpDialer, TcpRacePolicy}
import oros.time.Clock
import oros.tls.{TlsClientContext, TlsClientContextPreflight, TlsConnectRetirement, TlsErrorCode, TlsException,
    TlsLocalIdentity, TlsProvider, TlsSecurityProfile, TlsTrustPolicy}
import std.collection.ArrayList
import std.sync.Monitor

/**
 * 可发布的客户端路由配置。每次预检产生独立上下文版本及凭据快照；借用提供方、外部签名器和解密器。关闭源密钥不影响已有快照。发布前固定配置，使用结束后退役。
 */
public class HttpTlsRouteProfile {
    private let provider: TlsProvider
    private let context: TlsClientContext
    /* Fixed at offline preparation; an opening never relabels its role. */
    private let role: HttpClientSecurityRole
    private let gate = Monitor()
    private let pins = HttpClientSecurityPins()
    private var uses: Int64 = 0
    private var shredded = false
    // Uses reserve their recovery record before a wire exists. An owed use is
    // linked here without allocating on the failure path.
    private var unsettled: ?HttpTlsUse = None
    private static let MaximumUses: Int64 = 65536

    private init(provider: TlsProvider, context: TlsClientContext, role: HttpClientSecurityRole) {
        this.provider = provider
        this.context = context
        this.role = role
    }

    /* Checked, process-unique epoch of the profile's context; a replacement
     * always differs. Resumable state is partitioned on this value. */
    /**
     * 区分独立预检的上下文，即使材料相同也隔离恢复状态。
     *
     * @return 当前上下文版本号。
     */
    public prop contextVersion: UInt64 {
        get() {
            context.contextVersion
        }
    }

    /* The policy this profile was prepared with; part of its generation
     * identity, because it changes what may be negotiated. */
    /**
     * 标识预检时选定的安全配置。
     *
     * @return 客户端 TLS 安全策略。
     */
    public prop securityProfile: TlsSecurityProfile {
        get() {
            context.securityProfile
        }
    }

    /**
     * 区分停止准入和实际清除。
     *
     * @return 自有凭据已清除时为 true。
     */
    public prop isRetired: Bool {
        get() {
            synchronized(gate) {
                shredded
            }
        }
    }

    /**
     * 预检不发送 ALPN 的 HTTP/1.1 配置，允许对端不选择协议。
     *
     * @param provider 借用的 TLS 提供方。
     * @param trust 用于验证服务端的信任策略。
     * @param identity 需复制的客户端身份，默认无。
     * @param policy TLS 安全策略，默认 Modern。
     * @return 拥有独立凭据快照的 HTTP/1.1 路由配置。
     * @throws TlsException 提供方不支持 TlsClientContextPreflight，或信任、身份、安全策略预检失败。
     */
    public static func prepareHttp11(provider: TlsProvider, trust: TlsTrustPolicy, identity!: ?TlsLocalIdentity = None,
        policy!: TlsSecurityProfile = TlsSecurityProfile.Modern): HttpTlsRouteProfile {
        prepared(provider, trust, identity, policy, HttpClientSecurityRole.Http1, Array<String>(), false)
    }

    /**
     * 预检仅提供并强制协商 h2 的配置。
     *
     * @param provider 借用的 TLS 提供方。
     * @param trust 用于验证服务端的信任策略。
     * @param identity 需复制的客户端身份，默认无。
     * @param policy TLS 安全策略，默认 Modern。
     * @return 拥有独立凭据快照的 HTTP/2 路由配置。
     * @throws TlsException 提供方不支持 TlsClientContextPreflight，或信任、身份、安全策略预检失败。
     */
    public static func prepareHttp2(provider: TlsProvider, trust: TlsTrustPolicy, identity!: ?TlsLocalIdentity = None,
        policy!: TlsSecurityProfile = TlsSecurityProfile.Modern): HttpTlsRouteProfile {
        prepared(provider, trust, identity, policy, HttpClientSecurityRole.Http2, ["h2"], false)
    }

    /**
     * 预检优先 h2 的双协议配置，缺失选择时使用 HTTP/1.1。
     *
     * @param provider 借用的 TLS 提供方。
     * @param trust 用于验证服务端的信任策略。
     * @param identity 需复制的客户端身份，默认无。
     * @param policy TLS 安全策略，默认 Modern。
     * @return 拥有独立凭据快照的自适应配置。
     * @throws TlsException 提供方不支持 TlsClientContextPreflight，或信任、身份、安全策略预检失败。
     */
    public static func prepareAdaptive(provider: TlsProvider, trust: TlsTrustPolicy,
        identity!: ?TlsLocalIdentity = None,
        policy!: TlsSecurityProfile = TlsSecurityProfile.Modern): HttpTlsRouteProfile {
        prepared(provider, trust, identity, policy, HttpClientSecurityRole.Adaptive, ["h2", "http/1.1"], true)
    }

    private static func prepared(provider: TlsProvider, trust: TlsTrustPolicy, identity: ?TlsLocalIdentity,
        profile: TlsSecurityProfile, role: HttpClientSecurityRole, alpn: Array<String>,
        optionalAlpn: Bool): HttpTlsRouteProfile {
        let preflight = (provider as TlsClientContextPreflight).getOrThrow({
            => TlsException(TlsErrorCode.UnsupportedCapability, "TLS provider cannot validate a client context offline")
        })
        var builder = TlsClientContext.builder(provider.capabilities()).trust(trust).securityProfile(profile)
        if (!alpn.isEmpty()) {
            builder = builder.alpn(alpn)
        }
        if (optionalAlpn) {
            builder = builder.optionalAlpnSelection()
        }
        if (let Some(credentials) <- identity) {
            builder = builder.identity(credentials)
        }
        let context = builder.build()
        try {
            preflight.validateClientContext(context)
            HttpTlsRouteProfile(provider, context, role)
        } catch (failure: Exception) {
            discardPreparedCredential(context)
            throw failure
        } catch (failure: Error) {
            discardPreparedCredential(context)
            throw failure
        }
    }

    /*
     * Releases exactly the credential copy this transaction created.
     *
     * `TlsClientContextBuilder.build` snapshots a caller identity: PKCS#8 bytes
     * are cloned into a new `TlsPrivateKey` and an external binding is a further
     * reference to the caller's immutable key. So `close` here clears the
     * snapshot's own bytes or drops its binding; the caller's source key, the
     * provider wrapper and any borrowed external signer or decryptor are never
     * touched. A context built without an identity has nothing to release.
     */
    static func discardPreparedCredential(context: TlsClientContext): Unit {
        if (let Some(identity) <- context.identity) {
            identity.privateKey.close()
        }
    }

    /*
     * One provisional publication candidate for an existing HTTP pool.
     *
     * The reservation is made here, before publication, and it never activates:
     * only the pool's install step may do that. A refused publication or an
     * abandoned candidate returns exactly this reservation, which does not seal
     * the profile. The role is the one fixed by offline preparation, so an
     * opening can never relabel the generation it was admitted under.
     *
     * The authenticator below reads both authorities inside the one engine
     * claim the receipt already carries: this generation's active pin, and the
     * opening's original stop source. Neither is inferred from a wake
     * notification, and no provider, resolver, proxy or clock is called by
     * preparing the binding. Nothing here waits for the pool: the installed
     * pin is the only durable fact, and an uninstalled candidate cannot open
     * an attempt because its reservation never authorizes one.
     */
    /**
     * 预留池绑定候选，不访问网络。只有池安装步骤能激活；放弃候选应归还预留。
     *
     * @param timeouts 网络分阶段超时策略，默认 NetworkTimeoutPolicy()。
     * @return 沿用预检协议角色的未激活绑定。
     */
    public func prepareBinding(timeouts!: NetworkTimeoutPolicy = NetworkTimeoutPolicy()): HttpClientSecurityBinding {
        let handshaker = preparedHandshaker(timeouts: timeouts)
        let lease = reserveLease()
        var published = false
        try {
            let binding = HttpClientSecurityBinding(role, context.contextVersion, lease.pin, {=> lease.release()}, {
                origin, wire, start, register, options => authenticatePrepared(lease, handshaker, origin, wire,
                    {=> start.requireOpen()}, register, options)
            })
            published = true
            binding
        } finally {
            if (!published) {
                lease.release()
            }
        }
    }

    // The one configured handshake for this prepared role; it owns no dialer.
    func preparedHandshaker(timeouts!: NetworkTimeoutPolicy = NetworkTimeoutPolicy()): HttpTlsHandshaker {
        HttpTlsHandshaker(provider, context, timeouts, tlsProfile())
    }

    private func tlsProfile(): TlsHttpProfile {
        match (role) {
            case HttpClientSecurityRole.Http1 => TlsHttpProfile.ExplicitHttp11
            case HttpClientSecurityRole.Http2 => TlsHttpProfile.ExplicitHttp2
            case HttpClientSecurityRole.Adaptive => TlsHttpProfile.Selected
        }
    }

    /*
     * The prepared opening. The counted use is opened only here, under the pin
     * the pool activated; the one claim proves both authorities immediately
     * before the provider's factory, after key binding and a real wire. The
     * pin check runs first and is not skipped when the opening authority is
     * still open: a queued or reactivated reservation is not a factory win.
     * A refused claim is settled by the same shared rules as every other
     * opening: the acquired wire is stopped, and the use is returned only on
     * real retirement evidence.
     */
    func authenticatePrepared(lease: HttpTlsRouteLease, handshaker: HttpTlsHandshaker, origin: HttpOrigin,
        wire: HttpDuplex, authority: () -> Unit, register: (() -> Unit) -> Unit,
        options: IOOptions): HttpAuthenticatedSelection {
        requireLease(lease)
        let retirement = TlsConnectRetirement(
            {
                =>
                    lease.claimEngine()
                    authority()
            }
        )
        let use = lease.openUse()
        handshaker.authenticatePrepared(origin, wire, register, options, use, retirement,
            { => reconcilePreparedUse(use, retirement) })
    }

    /*
     * The check the pool registers for this exact attempt — not the native-only
     * half. The pool runs it after its own raw retire step, so this is the one
     * place an outstanding prepared use is reconciled.
     *
     * It only ever reaches this attempt's own retained owner (the `Wire` or
     * `Session` record `abandonAdmission` / `admissionAfterFailure` kept), never
     * a profile-wide sweep, and a retry may only re-enter the already idempotent
     * raw guard: a native release that already happened is never replayed.
     *
     * A raw stop that raised while independently proving its endpoint is
     * settled here on that proof; the raised diagnostic was already delivered to
     * its caller and is neither repeated nor rewritten. Without proof the use
     * stays charged and the receipt's own diagnostic is what the pool sees.
     */
    func reconcilePreparedUse(use: HttpTlsUse, retirement: TlsConnectRetirement): Unit {
        if (use.isReleased) {
            return
        }
        /* Exactly one retry per pool rollback, and only of this attempt's own
         * retained owner. The receipt's transport half is never re-driven here:
         * the attempt's fail path already recorded it, and a second call would
         * re-enter the same raw guard within one rollback. */
        if (let Some(owed) <- owedFor(use)) {
            use.retry(owed)
        }
        if (use.isReleased) {
            return
        }
        retirement.requireCombinedRetirement()
        throw IllegalStateException("the prepared TLS attempt has not returned its generation use")
    }

    /* This attempt's own retained cleanup. The use belongs to this profile and
     * its field is guarded by this same monitor, so no list is scanned: another
     * attempt's record can never be reached from here. */
    private func owedFor(use: HttpTlsUse): ?HttpTlsOwedCleanup {
        synchronized(gate) { use.owed }
    }

    /*
     * Pins the profile for one generation. The generation owner holds the lease
     * for as long as a connection of that generation may still start a
     * handshake, and releases it exactly once when the generation is retired.
     * Pinning is refused after `retire`, so a retired profile cannot publish.
     */
    /**
     * 为一代路由固定配置，退役后不再接受新租约。
     *
     * @return 使用结束时必须释放的租约。
     */
    public func pin(): HttpTlsRouteLease {
        let lease = reserveLease()
        var committed = false
        try {
            commitLease(lease)
            committed = true
            lease
        } finally {
            if (!committed) {
                lease.release()
            }
        }
    }

    // An unpublished reservation keeps the snapshot alive, but does not
    // authorize assembly, dialing, or a native factory.
    func reserveLease(): HttpTlsRouteLease {
        let reservation = pins.reserve()
        try {
            HttpTlsRouteLease(this, reservation)
        } catch (failure: Error) {
            releasePin(reservation);
            throw failure
        }
    }

    func commitLease(lease: HttpTlsRouteLease): Unit {
        requireLeaseOwner(lease)
        lease.pin.activate()
    }

    /*
     * Admission for one connection attempt, decided together with the increment.
     *
     * The issuing lease must still be open: releasing one lease does not make
     * an assembly issued under it usable when another lease remains. The use is
     * counted before any dial, so a seal can never clear a credential a live
     * attempt may still need.
     */
    func openUse(lease: HttpTlsRouteLease): HttpTlsUse {
        let use = HttpTlsUse(this)
        synchronized(gate) {
            requireLease(lease)
            if (uses == HttpTlsRouteProfile.MaximumUses) {
                throw IOException(IOErrorKind.Busy, 0)
            }
            uses++
        }
        use
    }

    func remember(use: HttpTlsUse, cleanup: HttpTlsOwedCleanup): Unit {
        synchronized(gate) {
            if (use.owed.isSome() || use.isReleased) {
                return
            }
            use.owed = Some(cleanup)
            use.nextOwed = unsettled
            unsettled = Some(use)
        }
    }

    private func forgetLocked(use: HttpTlsUse): Unit {
        var previous: ?HttpTlsUse = None
        var current = unsettled
        while (let Some(entry) <- current) {
            let next = entry.nextOwed
            if (refEq(entry, use)) {
                if (let Some(prior) <- previous) {
                    prior.nextOwed = next
                } else {
                    unsettled = next
                }
                entry.nextOwed = None
                entry.owed = None
                return
            }
            previous = current
            current = next
        }
    }

    @When[test]
    func unsettledUses(): Int64 {
        synchronized(gate) {
            collectOwedLocked().size
        }
    }

    private func collectOwedLocked(): ArrayList<(HttpTlsUse, HttpTlsOwedCleanup)> {
        let found = ArrayList<(HttpTlsUse, HttpTlsOwedCleanup)>()
        var current = unsettled
        while (let Some(entry) <- current) {
            if (let Some(cleanup) <- entry.owed) {
                found.add((entry, cleanup))
            }
            current = entry.nextOwed
        }
        found
    }

    func releaseUse(use: HttpTlsUse): Unit {
        synchronized(gate) {
            if (use.owed.isSome()) {
                forgetLocked(use)
            }
            uses--
            maybeShredLocked()
        }
    }

    /* A sealed profile clears the snapshot only after every owner settles. */
    private func maybeShredLocked(): Unit {
        if (uses == 0 && !shredded && pins.retirementReady()) {
            shredded = true
            discardPreparedCredential(context)
        }
    }

    /**
     * 封闭新准入并在最后一次占用归还后清除凭据。可重复请求，允许重试密文传输停止，不重复释放原生引擎。
     *
     * @return 返回时已清除为 true，仍需等待占用归还则为 false。
     */
    public func retire(): Bool {
        synchronized(gate) {
            pins.seal();
            maybeShredLocked()
        }
        settleOwedUses()
        synchronized(gate) {
            shredded
        }
    }

    /*
     * Retries every owed cleanup under its original owner. Bounded by the
     * recorded entries; each entry either settles its use or stays charged, and
     * no cleanup result ever replaces a caller's primary failure.
     */
    private func settleOwedUses(): Unit {
        let owed = synchronized(gate) {
            if (unsettled.isNone()) {
                return
            }
            collectOwedLocked()
        }
        for ((use, cleanup) in owed) {
            use.retry(cleanup)
        }
    }

    /* Whether the copied credential snapshot is gone. Package-visible for the
     * regression cases that must distinguish the copy from the caller's key. */
    @When[test]
    func preparedCredentialClosedForTest(): Bool {
        match (context.identity) {
            case Some(identity) => identity.privateKey.isClosed()
            case None => true
        }
    }

    func releasePin(pin: HttpClientSecurityPin): Unit {
        synchronized(gate) {
            pin.release()
            maybeShredLocked()
        }
    }

    private func requireLeaseOwner(lease: HttpTlsRouteLease): Unit {
        if (!refEq(lease.owner(), this)) {
            throw IllegalStateException("the TLS route lease does not pin this profile")
        }
    }

    func requireLease(lease: HttpTlsRouteLease): Unit {
        requireLeaseOwner(lease)
        lease.pin.requireActive()
    }

    /**
     * 使用本配置的有效租约创建 HTTP/1.1 组装器，不立即拨号。
     *
     * @param lease 固定当前配置的有效租约。
     * @param dialer 借用的 TCP 拨号器。
     * @param resolver 可选名称解析器，默认不指定。
     * @param timeouts 网络分阶段超时策略，默认 NetworkTimeoutPolicy()。
     * @param observer 借用的网络观察者，默认不启用。
     * @param race 可选 TCP 竞速拨号策略，默认不指定。
     * @return 依赖该租约的 HTTPS 组装器。
     * @throws IllegalStateException 租约不属于本配置或已失效。
     */
    public func http11Assembly(lease: HttpTlsRouteLease, dialer: TcpDialer, resolver!: ?Resolver = None,
        timeouts!: NetworkTimeoutPolicy = NetworkTimeoutPolicy(), observer!: ?NetworkObserver = None,
        race!: ?TcpRacePolicy = None): HttpsAssembly {
        requireLease(lease)
        let assembly = HttpsAssembly(provider, context, dialer, resolver: resolver, timeouts: timeouts,
            observer: observer, race: race)
        assembly.bindAdmission(lease)
        assembly
    }

    /**
     * 使用本配置的有效租约创建严格 h2 连接器。
     *
     * @param lease 固定当前配置的有效租约。
     * @param dialer 借用的 TCP 拨号器。
     * @param resolver 可选名称解析器，默认不指定。
     * @param timeouts 网络分阶段超时策略，默认 NetworkTimeoutPolicy()。
     * @param observer 借用的网络观察者，默认不启用。
     * @param race 可选 TCP 竞速拨号策略，默认不指定。
     * @return 依赖该租约的 HTTP/2 连接器。
     * @throws IllegalStateException 租约不属于本配置或已失效。
     */
    public func http2Assembly(lease: HttpTlsRouteLease, dialer: TcpDialer, resolver!: ?Resolver = None,
        timeouts!: NetworkTimeoutPolicy = NetworkTimeoutPolicy(), observer!: ?NetworkObserver = None,
        race!: ?TcpRacePolicy = None): Http2TlsConnector {
        requireLease(lease)
        let connector = Http2TlsConnector(provider, context, dialer, resolver: resolver, timeouts: timeouts,
            observer: observer, race: race)
        connector.bindAdmission(lease)
        connector
    }

    /**
     * 将固定的自适应配置交给负责直连或 CONNECT 的路由。
     *
     * @param lease 固定当前配置的有效租约。
     * @param timeouts 网络分阶段超时策略，默认 NetworkTimeoutPolicy()。
     * @return 不自行拨号的认证组装器。
     * @throws IllegalStateException 租约不属于本配置或已失效。
     */
    public func adaptiveAssembly(lease: HttpTlsRouteLease,
        timeouts!: NetworkTimeoutPolicy = NetworkTimeoutPolicy()): HttpAdaptiveTlsAssembly {
        requireLease(lease)
        let assembly = HttpAdaptiveTlsAssembly(provider, context, timeouts: timeouts)
        assembly.bindAdmission(lease)
        assembly
    }
}

/**
 * One counted connection use of a generation.
 *
 * It is opened before a dial and closed only when that attempt's own terminal
 * proved real release. A failed or unproven stop keeps it held, so the copied
 * credential stays readable exactly as long as someone may still need it, and
 * the generation can never look retired while an engine it started is alive.
 */
class HttpTlsUse {
    private let profile: HttpTlsRouteProfile
    private let gate = Monitor()
    private var released = false
    private var retrying = false
    // Publication and removal use the profile monitor, independent of the
    // use's terminal/retry gate. Neither gate encloses a resource callback.
    var owed: ?HttpTlsOwedCleanup = None
    var nextOwed: ?HttpTlsUse = None

    init(profile: HttpTlsRouteProfile) {
        this.profile = profile
    }

    /* Exactly one release, after the attempt's real terminal returned. */
    func complete(): Unit {
        synchronized(gate) {
            if (released) {
                return
            }
            released = true
        }
        profile.releaseUse(this)
    }

    prop isReleased: Bool {
        get() {
            synchronized(gate) {
                released
            }
        }
    }

    func retry(cleanup: HttpTlsOwedCleanup): Unit {
        synchronized(gate) {
            if (released || retrying) {
                return
            }
            retrying = true
        }
        try {
            let proven = match (cleanup) {
                case HttpTlsOwedCleanup.Wire(resource) => stopWire(resource)
                case HttpTlsOwedCleanup.Session(receipt) => receipt.retryCombinedRetirement()
            }
            if (proven) {
                complete()
            }
        } finally {
            synchronized(gate) {
                retrying = false
            }
        }
    }

    func profileOwner(): HttpTlsRouteProfile {
        profile
    }
}

enum HttpTlsOwedCleanup {
    | Wire(DirectResource)
    | Session(TlsConnectRetirement)
}

/*
 * Settles an admitted attempt that failed after the provider was reached.
 *
 * The combined receipt is the proof: the native engine was released and the
 * transport half of this very attempt was recorded. When TLS never consumed the
 * wire that is the `abandonAdmission` path, not this one.
 */
func admissionAfterFailure(use: ?HttpTlsUse, retirement: ?TlsConnectRetirement): Unit {
    match (use) {
        case Some(admitted) =>
            if (let Some(receipt) <- retirement) {
                if (receipt.combinedRetirementConfirmed()) {
                    admitted.complete()
                    return
                }
                /* Unproven: the profile keeps the charge with this exact
                 * retryable owner; the caller's primary failure is untouched. */
                admitted.profileOwner().remember(admitted, HttpTlsOwedCleanup.Session(receipt))
                return
            }
            admitted.complete()
        case None => ()
    }
}

/* A dialed resource is recorded before duplex wrapping, and handed to TLS
 * only once all its inputs are built. */
class HttpTlsOpening {
    var unconsumed: ?DirectResource
    var transferred = false
    let tcpRetirement: ?TcpDialRetirement
    private let guard: Option<(HttpDuplex) -> HttpDuplex>

    init(unconsumed!: ?DirectResource = None, guardWire!: Option<(HttpDuplex) -> HttpDuplex> = None,
        tcpRetirement!: ?TcpDialRetirement = None) {
        this.unconsumed = unconsumed
        guard = guardWire
        this.tcpRetirement = tcpRetirement
    }

    func guardWire(raw: HttpDuplex): HttpDuplex {
        if (let Some(protect) <- guard) {
            let guarded = protect(raw)
            unconsumed = Some(guarded.resource)
            return guarded
        }
        raw
    }

    func transfer(): Unit {
        unconsumed = None
        transferred = true
    }

    func fail(use: ?HttpTlsUse, retirement: ?TlsConnectRetirement): Unit {
        if (transferred) {
            admissionAfterFailure(use, retirement)
        } else {
            abandonAdmission(use, unconsumed)
        }
    }
}

/*
 * Handoff guard: the duplex wrapper and its restricted views are allocated
 * after a live session exists. If that allocation fails, the session must be
 * retired and the counted use settled on proof rather than stranded.
 */
func handOffAdmission(use: ?HttpTlsUse, retirement: ?TlsConnectRetirement, wire: HttpDuplex): HttpDuplex {
    try {
        admittedDuplex(use, retirement, wire)
    } catch (failure: Exception) {
        discardAdmittedWire(wire)
        admissionAfterFailure(use, retirement)
        throw failure
    } catch (failure: Error) {
        discardAdmittedWire(wire)
        admissionAfterFailure(use, retirement)
        throw failure
    }
}

private func discardAdmittedWire(wire: HttpDuplex): Unit {
    try {
        wire.resource.abort()
    } catch (_: Exception) {} catch (_: Error) {}
}

func settleAdmission(use: ?HttpTlsUse): Unit {
    if (let Some(admitted) <- use) {
        admitted.complete()
    }
}

/*
 * A failure before the provider was asked. The acquired wire is still this
 * caller's, so it is stopped exactly once here — never a second time by the
 * thrower — and the counted use is returned only when that stop is provable:
 * a tracked stream endpoint that really retired. A generic transport offers no
 * equivalent evidence, so its use stays charged instead of being refunded on
 * an unproven close.
 */
func abandonAdmission(use: ?HttpTlsUse, wire: ?DirectResource): Unit {
    if (let Some(resource) <- wire && !stopWire(resource)) {
        if (let Some(admitted) <- use) {
            admitted.profileOwner().remember(admitted, HttpTlsOwedCleanup.Wire(resource))
        }
    } else {
        settleAdmission(use)
    }
}

/*
 * Stops one acquired wire and reports whether its own retirement protocol
 * confirms it.
 *
 * The verdict comes from the protocol the resource implements, never from its
 * class: an explicit physical-receipt capability, then a tracked stream
 * endpoint. A resource that offers no verdict capability only tells us that its
 * stop call returned without refusing; that is the fact its own owner publishes
 * (`HttpAssemblyRetirement`, for instance, raises when it cannot confirm the
 * terminal it guards), so a non-refusing stop is accepted exactly there.
 */
func stopWire(resource: DirectResource): Bool {
    /* A refusing stop is a diagnostic, not a verdict: the physical proof is
     * sampled after the attempt either way, exactly as the HTTP transport
     * retirement rule does. The diagnostic keeps its own identity and is never
     * replayed here; only a repeated stop of an already retired guard is a
     * no-op. Without proof the attempt stays charged. */
    var refused = false
    try {
        resource.abort()
    } catch (_: Exception) {
        refused = true
    } catch (_: Error) {
        refused = true
    }
    if (let Some(evidence) <- (resource as HttpPhysicalRetirementEvidence)) {
        return evidence.physicalRetirementConfirmed()
    }
    if (refused) { return false }
    match (resource as DirectStream) {
        case Some(stream) => stream.endpointRetirementConfirmed()
        case None => true
    }
}

/*
 * Binds the counted use to the duplex whose terminal call settles it.
 *
 * Neither direction keeps its original object: both are replaced by views that
 * forward only reader/writer (and, for the write side, half-close), so a cast
 * from either view can never reach a terminal that retires the session without
 * returning the use.
 */
func admittedDuplex(use: ?HttpTlsUse, retirement: ?TlsConnectRetirement, wire: HttpDuplex): HttpDuplex {
    match (use) {
        case Some(admitted) => HttpDuplex(HttpTlsReaderView(wire.reader), HttpTlsWriterView(wire.writer),
            HttpTlsAdmittedResource(admitted, wire.resource, retirement))
        case None => wire
    }
}

/* Read direction only; no resource, no cast to the original terminal. */
class HttpTlsReaderView <: DirectReader {
    private let inner: DirectReader

    init(inner: DirectReader) {
        this.inner = inner
    }

    public prop clock: Clock {
        get() {
            inner.clock
        }
    }

    public func read(destination: Array<Byte>, options!: IOOptions): Int64 {
        inner.read(destination, options: options)
    }
}

/* Write direction plus the optional half-close, never the terminal. */
class HttpTlsWriterView <: DirectStreamWriter {
    private let inner: DirectWriter

    init(inner: DirectWriter) {
        this.inner = inner
    }

    public prop clock: Clock {
        get() {
            inner.clock
        }
    }

    public func write(source: ByteView, options!: IOOptions): Int64 {
        inner.write(source, options: options)
    }

    public func shutdownWrite(options!: IOOptions): Unit {
        if (let Some(half) <- (inner as DirectWriteShutdown)) {
            half.shutdownWrite(options: options)
            return
        }
        throw HttpAssemblyException(HttpAssemblyErrorCode.DuplexUnavailable, "This duplex writer cannot half-close")
    }
}

/**
 * The returned duplex of an admitted attempt. It forwards every capability to
 * the session and returns the counted use only when the terminal call itself
 * proved release; a throwing stop leaves the use charged.
 */
class HttpTlsAdmittedResource <: DirectResource & HttpPhysicalRetirementRecovery {
    private let use: HttpTlsUse
    private let inner: DirectResource
    private let retirement: ?TlsConnectRetirement
    private let gate = Monitor()
    private var released = false

    init(use: HttpTlsUse, inner: DirectResource, retirement: ?TlsConnectRetirement) {
        this.use = use
        this.inner = inner
        this.retirement = retirement
    }

    public prop clock: Clock {
        get() {
            inner.clock
        }
    }

    public func close(options!: IOOptions = IOOptions()): Unit {
        options.checkClock(clock)
        if (use.isReleased) {
            return
        }
        try {
            inner.close(options: options)
        } finally {
            settleTerminal()
        }
    }

    public func abort(): Unit {
        if (use.isReleased) {
            return
        }
        try {
            inner.abort()
        } finally {
            settleTerminal()
        }
    }

    public func isClosed(): Bool {
        inner.isClosed()
    }

    // A lower refusal can leave a real raw owner. Register it as soon as this
    // terminal finishes, including when no HTTP caller received the duplex.
    private func settleTerminal(): Unit {
        if (physicalRetirementConfirmed()) {
            complete()
        } else if (let Some(receipt) <- retirement) {
            use.profileOwner().remember(use, HttpTlsOwedCleanup.Session(receipt))
        }
    }

    /* The physical receipt of the wrapped terminal, when it can offer one.
     * A protocol owner above this duplex probes for exactly this capability, so
     * forwarding it keeps a pooled charge tied to real retirement. */
    public func physicalRetirementConfirmed(): Bool {
        if (let Some(receipt) <- retirement) {
            return receipt.combinedRetirementConfirmed()
        }
        if (let Some(evidence) <- (inner as HttpPhysicalRetirementEvidence)) {
            return evidence.physicalRetirementConfirmed()
        }
        false
    }

    public func retryPhysicalRetirement(): Bool {
        if (let Some(receipt) <- retirement && receipt.retryCombinedRetirement()) {
            complete()
            return true
        }
        false
    }

    /* A terminal call returned without raising. The use is still only returned
     * when the wrapped terminal itself confirms the physical retirement. */
    private func complete(): Unit {
        // Proof was sampled outside the settlement gate.
        synchronized(gate) {
            if (released) {
                return
            }
            released = true
        }
        use.complete()
    }
}

/**
 * 固定某一代已预检配置的租约。释放后不得再用来创建组装器。
 */
public class HttpTlsRouteLease {
    private let profile: HttpTlsRouteProfile
    let pin: HttpClientSecurityPin

    init(profile: HttpTlsRouteProfile, pin: HttpClientSecurityPin) {
        this.profile = profile
        this.pin = pin
    }

    func owner(): HttpTlsRouteProfile {
        profile
    }
    func openUse(): HttpTlsUse {
        profile.openUse(this)
    }
    func claimEngine(): Unit {
        profile.requireLease(this)
    }

    /**
     * 查询此代的固定权是否已归还。
     *
     * @return 租约已释放时为 true。
     */
    public prop isReleased: Bool {
        get() {
            pin.isReturned
        }
    }

    /**
     * 幂等归还固定权。配置已退役且没有其他占用时清除凭据快照。
     */
    public func release(): Unit {
        profile.releasePin(pin)
    }
}
