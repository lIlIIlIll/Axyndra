/*
 * Caller-owned TLS key operations, resumable sessions, SNI routing and
 * system-trust sources.
 *
 * Adapted from Wirestack `src/private_key_contract.cj`,
 * `src/internal/tls_engine/session.cj` and `src/internal/tls_engine/server_name.cj`
 * at commit d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; see
 * THIRD_PARTY_NOTICES.md and docs/oros/wirestack-tls.md).
 *
 * Changed for Oros: the package is `oros.tls`; the Wirestack root aliases and
 * the native handle machinery are absent, so these values are pure data and
 * callbacks. Session entries are keyed by a secret-free partition and bounded
 * by entry, per-session and total byte ceilings. SNI routing is exact-match and
 * refuses to fall back to an unrelated certificate. The system-trust source is
 * a caller-selected snapshot: this library never searches the file system on
 * its own and never proceeds with an empty anchor set.
 */

package oros.tls

import std.collection.ArrayList
import std.deriving.Derive
import std.fs.{Directory, FileInfo, FSException, canonicalize, exists}
import std.sync.Monitor
import oros.env.nonEmptyVariable
import oros.fs.capture.{RegularFileCapture, captureRegularFile}
import oros.io.IOOptions
import oros.time.{Clock, MonotonicInstant, SystemClock}

/* ---- external key operations ---- */

/**
 * 外部签名请求可指定的 TLS 签名方案，使用提供方 ABI 的方案编号。
 */
@Derive[Equatable, ToString]
public enum TlsSignatureAlgorithm {
    /**
     * 使用 RSAE 公钥和 SHA-256 的 RSA-PSS 签名。
     */
    | RsaPssRsaeSha256
    /**
     * 使用 RSAE 公钥和 SHA-384 的 RSA-PSS 签名。
     */
    | RsaPssRsaeSha384
    /**
     * 使用 RSAE 公钥和 SHA-512 的 RSA-PSS 签名。
     */
    | RsaPssRsaeSha512
    /**
     * 使用 SHA-256 的 RSA PKCS#1 v1.5 签名。
     */
    | RsaPkcs1Sha256
    /**
     * 使用 SHA-384 的 RSA PKCS#1 v1.5 签名。
     */
    | RsaPkcs1Sha384
    /**
     * 使用 SHA-512 的 RSA PKCS#1 v1.5 签名。
     */
    | RsaPkcs1Sha512
    /**
     * 使用 secp256r1 曲线和 SHA-256 的 ECDSA 签名。
     */
    | EcdsaSecp256r1Sha256
    /**
     * 使用 secp384r1 曲线和 SHA-384 的 ECDSA 签名。
     */
    | EcdsaSecp384r1Sha384
    /**
     * 使用 secp521r1 曲线和 SHA-512 的 ECDSA 签名。
     */
    | EcdsaSecp521r1Sha512
    /**
     * 使用 Ed25519 的签名方案。
     */
    | Ed25519

    /**
     * 将签名方案表示为提供方可识别的编号。
     *
     * @return 此方案的 ABI 代码。
     */
    public prop code: Int32 {
        get() {
            match (this) {
                case RsaPssRsaeSha256 => 0x0804
                case RsaPssRsaeSha384 => 0x0805
                case RsaPssRsaeSha512 => 0x0806
                case RsaPkcs1Sha256 => 0x0401
                case RsaPkcs1Sha384 => 0x0501
                case RsaPkcs1Sha512 => 0x0601
                case EcdsaSecp256r1Sha256 => 0x0403
                case EcdsaSecp384r1Sha384 => 0x0503
                case EcdsaSecp521r1Sha512 => 0x0603
                case Ed25519 => 0x0807
            }
        }
    }

    /**
     * 从提供方报告的代码识别签名方案。
     *
     * @param code 签名方案 ABI 代码。
     * @return 已知代码对应的方案，未知时为 `None`。
     */
    public static func fromCode(code: Int32): ?TlsSignatureAlgorithm {
        match (code) {
            case 0x0804 => Some(RsaPssRsaeSha256)
            case 0x0805 => Some(RsaPssRsaeSha384)
            case 0x0806 => Some(RsaPssRsaeSha512)
            case 0x0401 => Some(RsaPkcs1Sha256)
            case 0x0501 => Some(RsaPkcs1Sha384)
            case 0x0601 => Some(RsaPkcs1Sha512)
            case 0x0403 => Some(EcdsaSecp256r1Sha256)
            case 0x0503 => Some(EcdsaSecp384r1Sha384)
            case 0x0603 => Some(EcdsaSecp521r1Sha512)
            case 0x0807 => Some(Ed25519)
            case _ => None
        }
    }

    func isRsa(): Bool {
        match (this) {
            case RsaPssRsaeSha256 | RsaPssRsaeSha384 | RsaPssRsaeSha512 |
                RsaPkcs1Sha256 | RsaPkcs1Sha384 | RsaPkcs1Sha512 => true
            case _ => false
        }
    }
}

/**
 * 一次外部签名请求，保存握手选定的方案及确切待签字节。
 */
public struct TlsSignatureRequest {
    /**
     * 指定服务应采用的签名方案。
     *
     * @return 本次请求选择的算法。
     */
    public let algorithm: TlsSignatureAlgorithm
    /* The exact bytes to sign; owned by the request. */
    private let input: Array<Byte>

    /**
     * 按长度限制复制签名输入，不改变原数组。
     *
     * @param algorithm 本次签名所用方案。
     * @param input 1 至 65536 字节的待签内容。
     * @throws IllegalArgumentException 输入为空或超过 65536 字节。
     */
    public init(algorithm: TlsSignatureAlgorithm, input: Array<Byte>) {
        if (input.isEmpty() || input.size > 64 * 1024) {
            throw IllegalArgumentException("a TLS signing input must contain 1..65536 bytes")
        }
        this.algorithm = algorithm
        this.input = input.clone()
    }

    /**
     * 复制请求保存的确切待签内容。
     *
     * @return 调用方拥有的独立字节数组。
     */
    public func inputBytes(): Array<Byte> { input.clone() }
}

/**
 * 调用方拥有的线程安全签名服务。回调在握手任务中执行，不持有引擎或传输锁，须在有限时间内退出；取消不会强制终止回调。
 */
public interface TlsExternalSigner {
    /**
     * 按请求方案签名一次。未观察到停止时，握手将服务异常作为 `PrivateKeyFailure` 的原因，`Error` 原样传播。
     *
     * @param request 协商算法和待签输入。
     * @param options 原握手的取消和期限选项，不另起预算。
     * @return 1 至 16384 字节的签名，越界时握手拒绝结果。
     */
    func sign(request: TlsSignatureRequest, options: IOOptions): Array<Byte>
}

/**
 * 一次原始 RSA 私钥操作请求。提供方负责校验并去除 PKCS#1 填充。
 */
public struct TlsDecryptionRequest {
    private let ciphertext: Array<Byte>

    /**
     * 校验密文长度并保留独立副本。
     *
     * @param ciphertext 1 至 1024 字节的 RSA 密文。
     * @throws TlsContextException 密文为空或超过 1024 字节，错误码为 `InvalidHook`。
     */
    public init(ciphertext: Array<Byte>) {
        if (ciphertext.isEmpty() || ciphertext.size > 1024) {
            throw TlsContextException(TlsContextErrorCode.InvalidHook,
                "external decryption requires 1..1024 ciphertext bytes")
        }
        this.ciphertext = ciphertext.clone()
    }

    /**
     * 指定原始私钥操作类型。
     *
     * @return 固定为 `RSA_RAW`。
     */
    public prop algorithm: String { get() { "RSA_RAW" } }

    /**
     * 复制原始 RSA 密文。
     *
     * @return 调用方拥有的独立密文数组。
     */
    public func ciphertextBytes(): Array<Byte> { ciphertext.clone() }
}

/**
 * 调用方拥有的原始 RSA 私钥服务，在握手任务中同步执行。取消不强制中断回调，服务应遵守原握手预算。
 */
public interface TlsExternalDecryptor {
    /**
     * 返回未经去填充的完整块。提交前观察到停止则拒绝请求；提交后的停止不能撤销已完成的操作。
     *
     * @param request 原始 RSA 密文及操作类型。
     * @param options 原握手的取消和期限选项。
     * @return 与密文等长的模数块数组，所有权移交给握手，使用后会被覆盖。
     */
    func decrypt(request: TlsDecryptionRequest, options: IOOptions): Array<Byte>
}

/**
 * 与实际提供方绑定的不可变外部凭据。提供方可安装公开材料，只有握手会调用借用的私钥服务。
 */
public class TlsExternalKey {
    private let owner: Object
    private let manifest: TlsProviderManifest
    private let spki: Array<Byte>
    private let algorithms: Array<TlsSignatureAlgorithm>
    let signer: TlsExternalSigner
    let decryptor: ?TlsExternalDecryptor

    init(provider: TlsProvider, spki: Array<Byte>, algorithms: Array<TlsSignatureAlgorithm>,
        signer: TlsExternalSigner, decryptor: ?TlsExternalDecryptor) {
        if (spki.isEmpty() || spki.size > 16384 || algorithms.isEmpty() || algorithms.size > 16) {
            throw TlsContextException(TlsContextErrorCode.InvalidHook, "Invalid external TLS public key or scheme count")
        }
        for (index in 0..algorithms.size) {
            for (previous in 0..index) {
                if (algorithms[index] == algorithms[previous]) {
                    throw TlsContextException(TlsContextErrorCode.InvalidHook, "Duplicate external TLS signature scheme")
                }
            }
        }
        owner = (provider as Object).getOrThrow({ =>
            TlsContextException(TlsContextErrorCode.InvalidHook, "External TLS keys require a reference provider")
        })
        this.manifest = provider.manifest()
        this.spki = spki.clone()
        this.algorithms = algorithms.clone()
        this.signer = signer
        this.decryptor = decryptor
    }

    func validateLeaf(leaf: TlsCertificate): Unit {
        let validator = (owner as TlsExternalIdentityValidator).getOrThrow({ =>
            TlsContextException(TlsContextErrorCode.InvalidHook, "Provider cannot validate external TLS identities")
        })
        validator.validateExternalIdentity(leaf, this)
    }

    /**
     * 复制绑定的公钥编码。
     *
     * @return 独立的 SubjectPublicKeyInfo DER 字节数组。
     */
    public func subjectPublicKeyInfoDer(): Array<Byte> { spki.clone() }
    /**
     * 按绑定时的顺序列出支持的签名方案。
     *
     * @return 签名方案数组的独立副本。
     */
    public func signatureAlgorithms(): Array<TlsSignatureAlgorithm> { algorithms.clone() }
    /**
     * 检查是否显式绑定原始 RSA 解密服务。
     *
     * @return 已绑定解密服务时为 `true`，仅配置签名时为 `false`。
     */
    public prop hasDecryptor: Bool { get() { decryptor.isSome() } }

    func requireProvider(actual: TlsProvider): Unit {
        if (let Some(candidate) <- (actual as Object) && refEq(owner, candidate)) { return }
        throw TlsException(TlsErrorCode.ProviderMismatch, "External TLS private key belongs to another provider")
    }

    func requireAlgorithm(algorithm: TlsSignatureAlgorithm): Unit {
        for (allowed in algorithms) { if (allowed == algorithm) { return } }
        throw TlsException(TlsErrorCode.PrivateKeyFailure, "Provider requested a TLS signature scheme not bound to the key")
    }

    func checkContext(capabilities: TlsCapabilities, server: Bool, minimum: TlsVersion): Unit {
        if (!manifest.sameProviderInstance(capabilities.manifest)) {
            throw TlsContextException(TlsContextErrorCode.InvalidHook, "External key and TLS context use different providers")
        }
        requireTlsCapability(capabilities, TlsCapability.ExternalSigner, "external TLS signature")
        if (hasDecryptor) {
            if (!server || minimum != TlsVersion.Tls12) {
                throw TlsContextException(TlsContextErrorCode.InvalidHook, "Raw RSA requires a server allowing TLS 1.2")
            }
            if (!algorithms.any({ scheme => scheme.isRsa() })) {
                throw TlsContextException(TlsContextErrorCode.InvalidHook, "Raw RSA requires an RSA signing scheme")
            }
            requireTlsCapability(capabilities, TlsCapability.ExternalDecryptor, "raw RSA decryption")
        }
    }
}

/* ---- resumable sessions ---- */

/**
 * 不含票据秘密的会话分区键。缓存必须同时匹配全部字段才可复用，客户端可用 `TlsClientContext.sessionKey` 生成。
 */
public class TlsSessionKey {
    /**
     * 标识目标服务，而非本地临时地址。
     *
     * @return 客户端生成时包含服务端口、参考身份和 SNI 的分区文本。
     */
    public let serverIdentity: String
    /**
     * 区分应用协议协商配置。
     *
     * @return 客户端生成时包含候选顺序和是否允许无选值的文本。
     */
    public let alpnContext: String
    /**
     * 区分证书信任配置。
     *
     * @return 信任策略及其材料的分区标识。
     */
    public let trustContextIdentity: String
    /**
     * 隔离不同客户端身份。
     *
     * @return 客户端凭据标识，未配置时客户端生成空串。
     */
    public let clientIdentity: String
    /**
     * 区分提供方构建。
     *
     * @return 非空的提供方标识文本。
     */
    public let providerIdentity: String
    /**
     * 隔离不同协议安全配置。
     *
     * @return 客户端生成时包含预设和版本范围的文本。
     */
    public let securityContext: String
    /**
     * 区分相同配置的独立构建。
     *
     * @return 参与缓存匹配的上下文代次。
     */
    public let contextVersion: UInt64

    /**
     * 使用调用方提供的各个分区维度构造缓存键，不解析或规范化字段。
     *
     * @param serverIdentity 非空服务标识。
     * @param alpnContext 应用协议协商配置。
     * @param trustContextIdentity 信任策略标识。
     * @param clientIdentity 客户端凭据标识。
     * @param providerIdentity 非空提供方标识。
     * @param securityContext 非空安全配置标识。
     * @param contextVersion 上下文代次。
     * @throws IllegalArgumentException 服务、提供方或安全配置标识为空。
     */
    public init(serverIdentity: String, alpnContext: String, trustContextIdentity: String,
        clientIdentity: String, providerIdentity: String, securityContext: String,
        contextVersion: UInt64) {
        if (serverIdentity.isEmpty() || providerIdentity.isEmpty() || securityContext.isEmpty()) {
            throw IllegalArgumentException("a TLS session key requires server, provider and security identity")
        }
        this.serverIdentity = serverIdentity
        this.alpnContext = alpnContext
        this.trustContextIdentity = trustContextIdentity
        this.clientIdentity = clientIdentity
        this.providerIdentity = providerIdentity
        this.securityContext = securityContext
        this.contextVersion = contextVersion
    }

    /* Internal comparison; keeps the type free of a public equality contract. */
    func sameAs(other: TlsSessionKey): Bool {
        serverIdentity == other.serverIdentity && alpnContext == other.alpnContext &&
            trustContextIdentity == other.trustContextIdentity &&
            clientIdentity == other.clientIdentity && providerIdentity == other.providerIdentity &&
            securityContext == other.securityContext && contextVersion == other.contextVersion
    }
}

/**
 * 缓存数量与容量快照，不含会话密钥或票据字节。
 */
public struct TlsSessionCacheSnapshot {
    /**
     * 记录快照时保留的会话数量。
     *
     * @return 缓存条目数。
     */
    public let entries: Int64
    /**
     * 统计编码内容占用，不包含键及对象开销。
     *
     * @return 缓存编码的总字节数。
     */
    public let encodedBytes: Int64

    /**
     * 将条目数量和编码大小保存为一份统计值。
     *
     * @param entries 会话条目数。
     * @param encodedBytes 会话编码总字节数。
     */
    public init(entries: Int64, encodedBytes: Int64) {
        this.entries = entries
        this.encodedBytes = encodedBytes
    }
}

private class TlsSessionEntry {
    let key: TlsSessionKey
    let expiresAt: MonotonicInstant
    let singleUse: Bool
    var encoded: Array<Byte>
    var consumed = false

    init(key: TlsSessionKey, expiresAt: MonotonicInstant, singleUse: Bool, encoded: Array<Byte>) {
        this.key = key
        this.expiresAt = expiresAt
        this.singleUse = singleUse
        this.encoded = encoded
    }

    func expired(now: MonotonicInstant): Bool { now >= expiresAt }

    func take(): ?Array<Byte> {
        if (singleUse) {
            if (consumed) { return None }
            consumed = true
        }
        /* The caller receives an owned copy; the stored bytes stay zeroizable. */
        Some<Array<Byte>>(encoded.clone())
    }

    func clear(): Unit {
        for (index in 0..encoded.size) { encoded[index] = 0 }
        encoded = Array<Byte>()
    }
}

/**
 * 有界的会话编码缓存。并发访问串行化，空间不足时优先淘汰最久未使用的条目；过期、替换、淘汰和关闭时清零缓存内的编码。
 */
public class TlsSessionCache <: Resource {
    /**
     * 默认允许同时保留的会话数。
     *
     * @return 256 个条目。
     */
    public static let DefaultMaximumEntries: Int64 = 256
    /**
     * 默认允许保留的会话编码总量。
     *
     * @return 4 MiB 对应的字节数。
     */
    public static let DefaultMaximumBytes: Int64 = 4 * 1024 * 1024
    /**
     * 默认单条会话编码限制。
     *
     * @return 256 KiB 对应的字节数。
     */
    public static let DefaultMaximumSessionBytes: Int64 = 256 * 1024

    private let gate = Monitor()
    /**
     * 用于判定会话过期的时钟。
     *
     * @return 构造时选定的时钟对象。
     */
    public let clock: Clock
    private let maximumEntries: Int64
    private let maximumBytes: Int64
    private let maximumSessionBytes: Int64
    private var entries = ArrayList<TlsSessionEntry>()
    private var encodedBytes: Int64 = 0
    private var closed = false

    /**
     * 创建空缓存并固定各项容量上限。
     *
     * @param maximumEntries 1 至 4096 条，默认 256。
     * @param maximumEncodedBytes 编码总字节上限，须为正且不超过 64 MiB，默认 4 MiB。
     * @param maximumOneSessionBytes 单条字节上限，须为正且不超过 1 MiB 或总上限中的较小者，默认 256 KiB。
     * @param clock 判定有效期的时钟，默认 `SystemClock()`。
     * @throws IllegalArgumentException 任一容量超出范围。
     */
    public init(maximumEntries!: Int64 = DefaultMaximumEntries,
        maximumEncodedBytes!: Int64 = DefaultMaximumBytes,
        maximumOneSessionBytes!: Int64 = DefaultMaximumSessionBytes, clock!: Clock = SystemClock()) {
        if (maximumEntries <= 0 || maximumEntries > 4096 || maximumEncodedBytes <= 0 ||
            maximumEncodedBytes > 64 * 1024 * 1024 || maximumOneSessionBytes <= 0 ||
            maximumOneSessionBytes > 1024 * 1024 || maximumOneSessionBytes > maximumEncodedBytes) {
            throw IllegalArgumentException("TLS session cache limits are invalid")
        }
        this.maximumEntries = maximumEntries
        this.maximumBytes = maximumEncodedBytes
        this.maximumSessionBytes = maximumOneSessionBytes
        this.clock = clock
    }

    /**
     * 从当前单调时间起计算有效期，按 `putUntil` 规则复制并存入会话。
     *
     * @param key 会话分区键。
     * @param encoded 非空会话编码，原数组仍归调用方。
     * @param lifetimeSeconds 有效秒数，必须为正且纳秒数可由 Int64 表示。
     * @param singleUse 是否取出一次即移除，默认 `false`。
     * @return 成功为 `true`；有效期非法、已到期、编码为空或超限为 `false`。
     * @throws TlsException 有效期参数通过检查但缓存已关闭。
     */
    public func put(key: TlsSessionKey, encoded: Array<Byte>, lifetimeSeconds: UInt64,
        singleUse!: Bool = false): Bool {
        if (lifetimeSeconds == 0u64 || lifetimeSeconds > UInt64(Int64.Max / 1000000000)) { return false }
        putUntil(key, encoded, clock.now() + Duration.second * Int64(lifetimeSeconds), singleUse: singleUse)
    }

    /**
     * 按签发时钟的绝对到期点替换同键条目，不因应用读取延迟而续期。同键同内容仍有效时保留较早到期点。
     *
     * @param key 会话分区键。
     * @param encoded 要复制的非空会话编码。
     * @param expiresAt 缓存时钟域内的单调到期点，达到该点即失效。
     * @param singleUse 是否只允许取出一次，默认 `false`。
     * @return 存入成功为 `true`；已到期、编码为空或超限为 `false`。
     * @throws TlsException 缓存已关闭。
     */
    public func putUntil(key: TlsSessionKey, encoded: Array<Byte>, expiresAt: MonotonicInstant,
        singleUse!: Bool = false): Bool {
        synchronized(gate) {
            if (closed) { throw TlsException(TlsErrorCode.Closed, "the TLS session cache is closed") }
            if (encoded.isEmpty() || encoded.size > maximumSessionBytes) { return false }
            let now = clock.now()
            if (expiresAt <= now) { return false }
            prune(now)
            var expiry = expiresAt
            for (index in 0..entries.size) {
                if (entries[index].key.sameAs(key)) {
                    let previous = entries[index]
                    if (previous.encoded == encoded && previous.expiresAt < expiry) { expiry = previous.expiresAt }
                    encodedBytes -= entries[index].encoded.size
                    entries[index].clear()
                    entries.remove(at: index)
                    break
                }
            }
            while (entries.size > 0 &&
                (entries.size >= maximumEntries || encodedBytes + encoded.size > maximumBytes)) {
                let victim = entries[0]
                encodedBytes -= victim.encoded.size
                victim.clear()
                entries.remove(at: 0)
            }
            entries.add(TlsSessionEntry(key, expiry, singleUse, encoded.clone()))
            encodedBytes += encoded.size
            true
        }
    }

    /**
     * 取出可用会话。单次票据立即移除，其他命中项更新为最近使用。
     *
     * @param key 须全部字段匹配的分区键。
     * @return 调用方拥有的编码副本；未命中或已过期时为 `None`。
     * @throws TlsException 缓存已关闭。
     */
    public func take(key: TlsSessionKey): ?Array<Byte> {
        synchronized(gate) {
            if (closed) { throw TlsException(TlsErrorCode.Closed, "the TLS session cache is closed") }
            prune(clock.now())
            for (index in 0..entries.size) {
                let entry = entries[index]
                if (!entry.key.sameAs(key)) { continue }
                let value = entry.take()
                if (entry.singleUse || value.isNone()) {
                    encodedBytes -= entry.encoded.size
                    entry.clear()
                    entries.remove(at: index)
                } else {
                    /* Recency: a hit moves the entry to the young end. */
                    entries.remove(at: index)
                    entries.add(entry)
                }
                return value
            }
            None
        }
    }

    /**
     * 清除过期项后统计缓存，不取出票据。
     *
     * @return 条目数和编码字节数，关闭后均为 0。
     */
    public func snapshot(): TlsSessionCacheSnapshot {
        synchronized(gate) {
            if (!closed) { prune(clock.now()) }
            TlsSessionCacheSnapshot(entries.size, encodedBytes)
        }
    }

    /**
     * 清零缓存内全部会话编码，移除条目并永久关闭缓存，可重复调用。
     */
    public func close(): Unit {
        synchronized(gate) {
            for (entry in entries) { entry.clear() }
            entries = ArrayList<TlsSessionEntry>()
            encodedBytes = 0
            closed = true
        }
    }

    /**
     * 查询缓存是否已停止接受存取操作。
     *
     * @return 已关闭时为 `true`。
     */
    public func isClosed(): Bool { synchronized(gate) { closed } }

    /* Expired entries never occupy a slot. */
    private func prune(now: MonotonicInstant): Unit {
        var index = entries.size
        while (index > 0) {
            index--
            if (entries[index].expired(now)) {
                let victim = entries[index]
                encodedBytes -= victim.encoded.size
                victim.clear()
                entries.remove(at: index)
            }
        }
    }
}

/* ---- SNI routing ---- */

/**
 * 区分 SNI 路由表配置错误及握手名称选择失败。
 */
@Derive[Equatable, ToString]
public enum TlsServerNameErrorCode {
    /**
     * 没有配置任何服务名路由。
     */
    | EmptyRoutes
    /**
     * 路由数量超过 256 条。
     */
    | TooManyRoutes
    /**
     * 不同路由的上下文属于不同提供方实例。
     */
    | MixedProviders
    /**
     * 规范化后有重复的服务名。
     */
    | DuplicateServerName
    /**
     * 客户端未发送 SNI 名称。
     */
    | MissingServerName
    /**
     * 服务名无效或没有精确匹配的路由。
     */
    | NoMatchingServerName
}

/**
 * SNI 配置或选择失败，可能附带相关服务名。
 */
public class TlsServerNameException <: Exception {
    /**
     * 失败对应的路由规则。
     *
     * @return SNI 错误分类。
     */
    public let code: TlsServerNameErrorCode
    /**
     * 标识发生冲突或查找失败的名称。
     *
     * @return 相关服务名，未提供时为 `None`。
     */
    public let serverName: ?String

    /**
     * 保存路由拒绝原因和可选名称。
     *
     * @param code 错误分类。
     * @param message 诊断文本。
     * @param serverName 涉及的服务名，默认 `None`。
     */
    public init(code: TlsServerNameErrorCode, message: String, serverName!: ?String = None) {
        super(message)
        this.code = code
        this.serverName = serverName
    }

    /**
     * 标识服务名路由异常。
     *
     * @return 类名 `TlsServerNameException`。
     */
    protected override func getClassName(): String { "TlsServerNameException" }
}

/**
 * 一个规范化服务名与固定服务端上下文的精确映射。
 */
public class TlsServerNameRoute {
    /**
     * 指定精确匹配的 SNI。
     *
     * @return 小写且去掉末尾根点的 ASCII 主机名。
     */
    public let serverName: String
    /**
     * 指定名称匹配后采用的完整配置。
     *
     * @return 该路由持有的原服务端上下文。
     */
    public let context: TlsServerContext

    /**
     * 按 DNS 参考名称规则检查并规范化服务名，不解析地址。
     *
     * @param serverName ASCII 主机名，不允许通配符。
     * @param context 命中时使用的服务端配置。
     * @throws TlsServerNameException 名称不合法。
     */
    public init(serverName: String, context: TlsServerContext) {
        this.serverName = canonicalServerName(serverName)
        this.context = context
    }
}

/**
 * 不可变的 SNI 精确匹配表。缺少名称或名称未知时拒绝，不使用默认证书。
 */
public class TlsServerContextSelector {
    private let routes: Array<TlsServerNameRoute>
    /**
     * 标记所有路由共同绑定的实例。
     *
     * @return 共享的提供方清单。
     */
    public let manifest: TlsProviderManifest

    /**
     * 复制路由数组并校验实例和名称，保留各路由的原上下文。
     *
     * @param routes 同一提供方实例下的 1 至 256 个唯一服务名映射。
     * @throws TlsServerNameException 路由为空、超限、混用实例或规范化名称重复。
     */
    public init(routes: Array<TlsServerNameRoute>) {
        if (routes.isEmpty()) {
            throw TlsServerNameException(TlsServerNameErrorCode.EmptyRoutes,
                "a TLS SNI table requires at least one route")
        }
        if (routes.size > 256) {
            throw TlsServerNameException(TlsServerNameErrorCode.TooManyRoutes,
                "a TLS SNI table supports at most 256 routes")
        }
        let snapshot = routes.clone()
        let owner = snapshot[0].context.capabilities.manifest
        for (index in 0..snapshot.size) {
            if (!owner.sameProviderInstance(snapshot[index].context.capabilities.manifest)) {
                throw TlsServerNameException(TlsServerNameErrorCode.MixedProviders, "TLS SNI routes must share one provider")
            }
            for (prior in 0..index) {
                if (snapshot[prior].serverName == snapshot[index].serverName) {
                    throw TlsServerNameException(TlsServerNameErrorCode.DuplicateServerName,
                        "TLS SNI route names must not repeat",
                        serverName: Some(snapshot[index].serverName))
                }
            }
        }
        this.routes = snapshot
        this.manifest = owner
    }

    /**
     * 规范化请求名称后精确匹配，不匹配后缀或通配符。
     *
     * @param serverName 客户端发送的名称，`None` 表示缺少 SNI。
     * @return 路由表中原有的服务端上下文。
     * @throws TlsServerNameException 缺少名称、名称无效或无匹配路由。
     */
    public func select(serverName: ?String): TlsServerContext {
        let requested = match (serverName) {
            case Some(value) => value
            case None => throw TlsServerNameException(TlsServerNameErrorCode.MissingServerName,
                "TLS SNI routing is enabled but the client sent no server name")
        }
        let canonical = canonicalServerName(requested)
        for (route in routes) {
            if (route.serverName == canonical) { return route.context }
        }
        throw TlsServerNameException(TlsServerNameErrorCode.NoMatchingServerName,
            "no TLS context matches the requested server name", serverName: Some(canonical))
    }
}

private func canonicalServerName(value: String): String {
    try {
        return TlsReferenceIdentity.Dns(value).text
    } catch (_: TlsIdentityException) {
        throw TlsServerNameException(TlsServerNameErrorCode.NoMatchingServerName,
            "a TLS server name must be a canonical ASCII host name")
    }
}

/* ---- caller-selected system trust ---- */

/**
 * 区分系统信任材料的采集来源。
 */
@Derive[Equatable, ToString]
public enum TlsSystemTrustKind {
    /**
     * 来自单个 PEM 证书集合文件。
     */
    | CaBundle
    /**
     * 来自按哈希值和序号组织的目录。
     */
    | HashedDirectory
}

/**
 * 一份不可变 PEM 输入，目录成员的名称哈希须由提供方按解码后的主体或签发者核验。
 */
public class TlsTrustPem {
    /**
     * 记录索引文件名给出的预期哈希。
     *
     * @return 目录成员的 32 位哈希，单文件集合为 `None`。
     */
    public let expectedHash: ?UInt32
    /**
     * 标识此输入是否来自吊销列表索引。
     *
     * @return 目录中的 `.r` 编号项为 `true`。
     */
    public let isCrl: Bool
    private let bytes: Array<Byte>

    internal init(bytes: Array<Byte>, hash: ?UInt32, crl: Bool) {
        this.bytes = bytes
        expectedHash = hash
        isCrl = crl
    }

    /**
     * 复制采集时读到的 PEM 内容。
     *
     * @return 独立字节数组，不重新打开路径。
     */
    public func pemBytes(): Array<Byte> { bytes.clone() }
}

private const TrustMaxBytes: Int64 = 16 * 1024 * 1024
private const TrustMaxEntries: Int64 = 16384
private const TrustMaxInputs: Int64 = 4096

/**
 * 从调用方控制的文件或目录采集系统信任快照。采集期间须保持输入稳定，完成后不再打开路径，证书内容由提供方校验。
 */
public class TlsSystemTrustSource {
    /**
     * 区分集合文件与索引目录。
     *
     * @return 采集来源类别。
     */
    public let kind: TlsSystemTrustKind
    /**
     * 记录本次采集使用的路径。
     *
     * @return 调用方指定的绝对路径。
     */
    public let path: String
    /**
     * 区分不同采集操作，不按文件内容去重。
     *
     * @return 本次快照独有的分区标识。
     */
    public let sourceIdentity: String

    private let inputs: Array<TlsTrustPem>

    private init(kind: TlsSystemTrustKind, path: String, inputs: Array<TlsTrustPem>) {
        this.kind = kind
        this.path = path
        this.inputs = inputs
        sourceIdentity = "system-capture:${allocateTlsContextVersion()}"
    }

    /**
     * 列出已采集的输入，不重新扫描来源。
     *
     * @return 独立数组，元素为共享的不可变 PEM 输入。
     */
    public func pemInputs(): Array<TlsTrustPem> { inputs.clone() }

    /**
     * 读取一个非空普通文件，允许解析符号链接，最多 16 MiB。
     *
     * @param path 不含空字符、以 `/` 开头的绝对路径。
     * @return 包含一个 PEM 输入的系统信任快照。
     * @throws TlsContextException 路径无效、文件不可读、非普通文件、为空、超限或读取时长度变化。
     * @throws IllegalStateException 快照代次耗尽。
     */
    public static func caBundle(path: String): TlsSystemTrustSource {
        validateAbsolute(path, "CA bundle")
        TlsSystemTrustSource(TlsSystemTrustKind.CaBundle, path,
            [TlsTrustPem(readTrustPem(path, TrustMaxBytes), None, false)])
    }

    /**
     * 扫描至多 16384 个目录项。按八位小写十六进制哈希，从 `.0` 或 `.r0` 起读取连续编号，遇到缺号停止该组，最多 4096 份输入、合计 16 MiB。
     *
     * @param path 可读目录的绝对路径，以 `/` 开头且不含空字符。
     * @return 包含索引证书或吊销列表的不可变快照。
     * @throws TlsContextException 路径无效、无索引材料、读取失败、输入为空或超限。
     * @throws IllegalStateException 快照代次耗尽。
     */
    public static func hashedDirectory(path: String): TlsSystemTrustSource {
        validateAbsolute(path, "hashed certificate directory")
        let info = fileInfo(path, "hashed certificate directory")
        if (!info.isDirectory() || !info.canRead()) {
            throw TlsContextException(TlsContextErrorCode.MissingTrust,
                "the hashed certificate directory must be readable")
        }
        let capture = TrustDirectoryCapture()
        try { Directory.walk(path, { entry => capture.visit(path, entry.name); true }) }
        catch (_: FSException) { throw missingTrust("cannot capture CA directory") }
        if (capture.parts.isEmpty()) { throw missingTrust("CA directory has no indexed PEM material") }
        TlsSystemTrustSource(TlsSystemTrustKind.HashedDirectory, path, capture.parts.toArray())
    }

    /**
     * 优先采集非空 `SSL_CERT_FILE`，否则使用非空 `SSL_CERT_DIR`，不猜测默认路径，文件采集失败不回退到目录。
     *
     * @return 选定来源的快照，两者均未设置或为空时为 `None`。
     * @throws TlsContextException 选定来源不符合对应文件或目录采集要求。
     * @throws IllegalStateException 快照代次耗尽。
     */
    public static func fromEnvironment(): ?TlsSystemTrustSource {
        if (let Some(file) <- nonEmptyVariable("SSL_CERT_FILE")) {
            return Some(caBundle(file))
        }
        if (let Some(directory) <- nonEmptyVariable("SSL_CERT_DIR")) {
            return Some(hashedDirectory(directory))
        }
        None
    }

}

private class TrustDirectoryCapture {
    let parts = ArrayList<TlsTrustPem>()
    private var total: Int64 = 0
    private var visited: Int64 = 0

    func visit(path: String, name: String): Unit {
        visited++
        if (visited > TrustMaxEntries) { throw missingTrust("CA directory scan limit exceeded") }
        let crl = name.endsWith(".r0")
        if (!((crl && name.size == 11) || (name.endsWith(".0") && name.size == 10))) { return }
        if (let Some(hash) <- trustNameHash(name)) {
            let prefix = path + "/" + name[0..(name.size - 1)]
            var suffix: Int64 = 0
            while (suffix == 0 || exists(prefix + suffix.toString())) {
                if (parts.size == TrustMaxInputs) { throw missingTrust("CA input limit exceeded") }
                let bytes = readTrustPem(prefix + suffix.toString(), TrustMaxBytes - total)
                parts.add(TlsTrustPem(bytes, Some(hash), crl))
                total += bytes.size
                suffix++
            }
        }
    }
}

private func missingTrust(reason: String): TlsContextException {
    TlsContextException(TlsContextErrorCode.MissingTrust, reason)
}

private func trustNameHash(name: String): ?UInt32 {
    var hash: UInt32 = 0
    for (index in 0..8) {
        let ch = name[index]
        let nibble = if (ch >= b'0' && ch <= b'9') { ch - b'0' }
            else if (ch >= b'a' && ch <= b'f') { ch - b'a' + 10 }
            else { return None }
        hash = (hash << 4) | UInt32(nibble)
    }
    Some(hash)
}

private func readTrustPem(path: String, remaining: Int64): Array<Byte> {
    /*
     * Follow ordinary CA symlinks once, then capture only that target: all later
     * checks and imports use the captured bytes, never the path again. An empty
     * input is refused here rather than reported as a size shortfall.
     */
    let target = try {
        canonicalize(path)
    } catch (_: FSException) {
        throw missingTrust("cannot read CA input")
    }
    match (captureRegularFile(target, 1, remaining)) {
        case RegularFileCapture.Captured(bytes) => bytes
        case RegularFileCapture.TooSmall | RegularFileCapture.NotRegular | RegularFileCapture.TooLarge =>
            throw missingTrust("CA input must be a bounded non-empty regular file")
        case RegularFileCapture.Truncated =>
            throw missingTrust("CA input was truncated during capture")
        case RegularFileCapture.Grew => throw missingTrust("CA input grew during capture")
        case RegularFileCapture.Unreadable => throw missingTrust("cannot read CA input")
    }
}

private func validateAbsolute(path: String, what: String): Unit {
    if (path.isEmpty() || path.contains("\u{0}") || !path.startsWith("/")) {
        throw TlsContextException(TlsContextErrorCode.MissingTrust,
            "the ${what} path must be absolute and non-empty")
    }
}

private func fileInfo(path: String, what: String): FileInfo {
    try {
        FileInfo(path)
    } catch (_: FSException) {
        throw TlsContextException(TlsContextErrorCode.MissingTrust,
            "the ${what} cannot be inspected")
    }
}
