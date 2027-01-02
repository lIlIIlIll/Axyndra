/*
 * Provider-neutral TLS session configuration and the sealed execution SPI.
 *
 * Adapted from Wirestack `src/internal/tls_engine/{package,context}.cj` and the
 * configuration value types of `src/tls_contract.cj` at commit
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; see
 * THIRD_PARTY_NOTICES.md and docs/oros/wirestack-intake.md).
 *
 * Changed for Oros: the package is `oros.tls`; the Wirestack root-package type
 * aliases are gone, so every name here is declared once in this package. The
 * provider handle, `TlsProviderFactory` and native selection live in the
 * separate `oros_awslc` CJPM module and are reached only through the
 * sealed `TlsProvider` interface, which carries no handle, no native
 * archive and no default instance. Security policy, capability gating, ALPN
 * validation, version-range validation and trust resolution are the upstream
 * rules; naming a context never creates a provider, resolves DNS or touches a
 * file system.
 *
 * Nothing here performs I/O. A context is a validated immutable description;
 * `TlsConnection` in this package does the pumping, and an application supplies
 * the provider instance explicitly.
 */

package oros.tls

import std.deriving.Derive
import std.sync.{AtomicUInt64, Monitor}

/**
 * 构建 TLS 上下文时可检查的提供方及平台能力。
 */
@Derive[Equatable, ToString]
public enum TlsCapability {
    /**
     * 平台可提供系统信任材料，仍需显式传入快照。
     */
    | SystemTrust
    /**
     * 支持应用指定的信任根。
     */
    | CustomRoots
    /**
     * 平台支持硬件密钥。
     */
    | HardwareKeys
    /**
     * 支持客户端证书认证。
     */
    | ClientCertificate
    /**
     * 可创建服务端引擎。
     */
    | ServerMode
    /**
     * 可协商 TLS 1.2。
     */
    | Tls12
    /**
     * 可协商 TLS 1.3。
     */
    | Tls13
    /**
     * 支持通过 ALPN 协商 `h2`。
     */
    | Http2
    /**
     * 支持委托外部服务签名。
     */
    | ExternalSigner
    /**
     * 平台支持网络绑定。
     */
    | NetworkBinding
    /**
     * 支持委托外部服务执行原始 RSA 解密。
     */
    | ExternalDecryptor
    /**
     * 仅测试构建可显式启用的密钥日志能力，发布版不提供。
     */
    | KeyLog
}

/**
 * 上下文可协商的 TLS 协议版本。
 */
@Derive[Equatable, ToString]
public enum TlsVersion {
    /**
     * TLS 1.2 协议版本。
     */
    | Tls12
    /**
     * TLS 1.3 协议版本。
     */
    | Tls13
}

/**
 * 固定安全预设，不能传入任意密码套件字符串。
 */
@Derive[Equatable, ToString]
public enum TlsSecurityProfile {
    /**
     * 兼容预设，默认允许 TLS 1.2 和 1.3。
     */
    | Compatible
    /**
     * 现代预设，默认允许 TLS 1.2 和 1.3。
     */
    | Modern
    /**
     * 严格预设，仅允许 TLS 1.3。
     */
    | StrictTls13
}

/**
 * 服务端对客户端证书的要求。
 */
@Derive[Equatable, ToString]
public enum ClientAuthentication {
    /**
     * 不要求客户端证书。
     */
    | None
    /**
     * 允许不出示证书，出示时必须验证。
     */
    | Optional
    /**
     * 要求出示并通过验证的客户端证书。
     */
    | Required
}

/**
 * TLS 上下文配置被拒绝的原因。
 */
@Derive[Equatable, ToString]
public enum TlsContextErrorCode {
    /**
     * 缺少所需的信任策略或信任根快照。
     */
    | MissingTrust
    /**
     * 缺少可用的本地身份。
     */
    | MissingIdentity
    /**
     * 版本上下界颠倒或违反安全预设。
     */
    | InvalidVersionRange
    /**
     * ALPN 名称、顺序列表或选择策略无效。
     */
    | InvalidAlpn
    /**
     * 所需能力不在当前能力集合内。
     */
    | UnsupportedCapability
    /**
     * 配置的扩展钩子不符合约束。
     */
    | InvalidHook
}

/**
 * 上下文构建或配置失败，按错误码及相关能力定位原因。
 */
public class TlsContextException <: Exception {
    /**
     * 上下文违反的配置规则。
     *
     * @return 配置错误分类。
     */
    public let code: TlsContextErrorCode
    /**
     * 与本次拒绝有关的 TLS 功能。
     *
     * @return 所需能力，未指明时为 `None`。
     */
    public let capability: ?TlsCapability

    /**
     * 记录配置错误及可选能力。
     *
     * @param code 失败规则。
     * @param message 诊断说明。
     * @param capability 涉及的能力，默认 `None`。
     */
    public init(code: TlsContextErrorCode, message: String, capability!: ?TlsCapability = None) {
        super(message)
        this.code = code
        this.capability = capability
    }

    /**
     * 标识上下文异常。
     *
     * @return 类名 `TlsContextException`。
     */
    protected override func getClassName(): String { "TlsContextException" }
}

/**
 * 固定的协议安全策略。全部预设都禁用压缩、重新协商、空或匿名密码套件以及 0-RTT。
 */
public struct TlsSecurityPolicy {
    /**
     * 生成策略所用的安全预设。
     *
     * @return 预设类别。
     */
    public let profile: TlsSecurityProfile
    /**
     * 允许协商的版本下界。
     *
     * @return 最低版本，包含该版本。
     */
    public let minimumVersion: TlsVersion
    /**
     * 允许协商的版本上界。
     *
     * @return 最高版本，包含该版本。
     */
    public let maximumVersion: TlsVersion

    init(profile: TlsSecurityProfile, minimumVersion: TlsVersion, maximumVersion: TlsVersion) {
        this.profile = profile
        this.minimumVersion = minimumVersion
        this.maximumVersion = maximumVersion
    }

    /**
     * 按预设确定默认协议范围，不检查提供方能力。
     *
     * @param profile 要采用的安全预设。
     * @return 严格预设仅允许 TLS 1.3，其余允许 TLS 1.2 至 1.3。
     */
    public static func forProfile(profile: TlsSecurityProfile): TlsSecurityPolicy {
        match (profile) {
            case TlsSecurityProfile.StrictTls13 =>
                TlsSecurityPolicy(profile, TlsVersion.Tls13, TlsVersion.Tls13)
            case _ => TlsSecurityPolicy(profile, TlsVersion.Tls12, TlsVersion.Tls13)
        }
    }

    /**
     * 检查是否允许 TLS 压缩。
     *
     * @return 固定为 `false`。
     */
    public prop compressionEnabled: Bool { get() { false } }
    /**
     * 检查是否允许重新协商。
     *
     * @return 固定为 `false`。
     */
    public prop renegotiationEnabled: Bool { get() { false } }
    /**
     * 检查是否允许空或匿名密码套件。
     *
     * @return 固定为 `false`。
     */
    public prop nullOrAnonymousCiphersEnabled: Bool { get() { false } }
    /**
     * 检查是否允许 0-RTT 早期数据。
     *
     * @return 固定为 `false`。
     */
    public prop zeroRttEnabled: Bool { get() { false } }
}

/**
 * 每个提供方实例独有的不可变构建清单。构建信息相同不代表实例相同。
 */
public class TlsProviderManifest {
    /**
     * 标识提供方实现。
     *
     * @return 非空提供方标识。
     */
    public let providerId: String
    /**
     * 标识提供方版本。
     *
     * @return 非空版本文本。
     */
    public let version: String
    /**
     * 区分提供方构建。
     *
     * @return 非空构建指纹。
     */
    public let fingerprint: String
    /**
     * 标识所用的 TLS 后端。
     *
     * @return 非空后端名。
     */
    public let backend: String
    /**
     * 标识后端补丁级别。
     *
     * @return 非空补丁级别文本。
     */
    public let patchLevel: String
    private let capabilityBits: UInt64

    /**
     * 保存提供方报告的构建信息和 ABI 能力位。
     *
     * @param providerId 提供方标识。
     * @param version 版本文本。
     * @param fingerprint 构建指纹。
     * @param backend 后端名。
     * @param patchLevel 补丁级别。
     * @param capabilityBits 按提供方 ABI 编号的能力掩码，不含平台能力。
     * @throws IllegalArgumentException 任一文本字段为空。
     */
    public init(providerId: String, version: String, fingerprint: String, backend: String,
        patchLevel: String, capabilityBits: UInt64) {
        if (providerId.isEmpty() || version.isEmpty() || fingerprint.isEmpty() ||
            backend.isEmpty() || patchLevel.isEmpty()) {
            throw IllegalArgumentException("TLS provider manifest fields must not be empty")
        }
        this.providerId = providerId
        this.version = version
        this.fingerprint = fingerprint
        this.backend = backend
        this.patchLevel = patchLevel
        this.capabilityBits = capabilityBits
    }

    /**
     * 仅检查提供方声明的能力。
     *
     * @param capability 待查询的 TLS 功能。
     * @return 对应能力位置位时为 `true`；系统信任、硬件密钥和网络绑定始终为 `false`。
     */
    public func supports(capability: TlsCapability): Bool {
        let mask = providerCapabilityMask(capability)
        /* A platform-only capability is never a provider claim. */
        mask != 0u64 && (capabilityBits & mask) != 0u64
    }

    /**
     * 按清单对象身份判断是否同一实例，不比较构建字段。
     *
     * @param other 另一提供方清单。
     * @return 仅引用同一对象时为 `true`。
     */
    public func sameProviderInstance(other: TlsProviderManifest): Bool { refEq(this, other) }
}

/*
 * Provider capability bits. The values are the ones the selected provider
 * archive reports through its ABI, so no mapping table can drift. System
 * trust, hardware keys and network binding are platform facts, not provider
 * claims, and are therefore not part of this mask.
 */
func providerCapabilityMask(capability: TlsCapability): UInt64 {
    match (capability) {
        case TlsCapability.CustomRoots => 1u64 << 0
        case TlsCapability.ClientCertificate => 1u64 << 1
        case TlsCapability.ServerMode => 1u64 << 2
        case TlsCapability.Tls12 => 1u64 << 3
        case TlsCapability.Tls13 => 1u64 << 4
        case TlsCapability.Http2 => 1u64 << 5
        case TlsCapability.ExternalSigner => 1u64 << 6
        case TlsCapability.ExternalDecryptor => 1u64 << 9
        case TlsCapability.KeyLog => 1u64 << 10
        /* Platform facts and provider-internal services have no provider bit. */
        case TlsCapability.SystemTrust => 0u64
        case TlsCapability.HardwareKeys => 0u64
        case TlsCapability.NetworkBinding => 0u64
    }
}

/**
 * 提供方运行时报告的构建与功能快照，不持有原生句柄。
 */
public class TlsRuntimeSnapshot {
    /**
     * 标识报告此快照的实例。
     *
     * @return 对应的不可变提供方清单。
     */
    public let provider: TlsProviderManifest
    /**
     * 描述构建目标平台。
     *
     * @return 目标三元组文本。
     */
    public let targetTriple: String
    /**
     * 标识运行时构建。
     *
     * @return 该构建的指纹文本。
     */
    public let buildFingerprint: String
    /**
     * 标识是否需要外部 OpenSSL。
     *
     * @return 依赖外部 OpenSSL 时为 `true`。
     */
    public let externalOpenSslDependency: Bool
    /**
     * 标识信任材料所用后端。
     *
     * @return 提供方报告的信任后端名称。
     */
    public let trustBackend: String
    private let ownedTlsVersions: Array<String>
    private let ownedHttpVersions: Array<String>
    private let ownedFeatureFlags: Array<String>

    /**
     * 保存运行时信息，并分别复制版本和功能数组。
     *
     * @param provider 实例清单。
     * @param targetTriple 构建目标三元组。
     * @param buildFingerprint 构建指纹。
     * @param externalOpenSslDependency 是否依赖外部 OpenSSL。
     * @param trustBackend 信任后端名。
     * @param supportedTlsVersions 支持的 TLS 版本列表。
     * @param httpVersions 支持的 HTTP 版本列表。
     * @param featureFlags 启用的功能标志列表。
     */
    public init(provider: TlsProviderManifest, targetTriple: String, buildFingerprint: String,
        externalOpenSslDependency: Bool, trustBackend: String, supportedTlsVersions: Array<String>,
        httpVersions: Array<String>, featureFlags: Array<String>) {
        this.provider = provider
        this.targetTriple = targetTriple
        this.buildFingerprint = buildFingerprint
        this.externalOpenSslDependency = externalOpenSslDependency
        this.trustBackend = trustBackend
        this.ownedTlsVersions = supportedTlsVersions.clone()
        this.ownedHttpVersions = httpVersions.clone()
        this.ownedFeatureFlags = featureFlags.clone()
    }

    /**
     * 列出本构建支持的 TLS 版本。
     *
     * @return TLS 版本数组的独立副本。
     */
    public prop supportedTlsVersions: Array<String> { get() { ownedTlsVersions.clone() } }
    /**
     * 列出本构建支持的 HTTP 版本。
     *
     * @return HTTP 版本数组的独立副本。
     */
    public prop httpVersions: Array<String> { get() { ownedHttpVersions.clone() } }
    /**
     * 列出本构建的功能标志。
     *
     * @return 功能标志数组的独立副本。
     */
    public prop featureFlags: Array<String> { get() { ownedFeatureFlags.clone() } }
}

/**
 * 将提供方能力与已知平台能力合并，供上下文构建时检查。
 */
public class TlsCapabilities {
    /**
     * 标识能力集合所属的提供方实例。
     *
     * @return 构建该集合时使用的原清单。
     */
    public let manifest: TlsProviderManifest
    private let bits: UInt64

    private init(manifest: TlsProviderManifest, bits: UInt64) { this.manifest = manifest; this.bits = bits }

    /**
     * 从提供方清单和显式平台信息构建能力集合。
     *
     * @param manifest 提供方实例清单。
     * @param systemTrustAvailable 平台能否提供系统信任，默认 `false`，不自动加载信任根。
     * @return 合并后的能力集合，不启用硬件密钥或网络绑定。
     */
    public static func fromManifest(manifest: TlsProviderManifest,
        systemTrustAvailable!: Bool = false): TlsCapabilities {
        var value: UInt64 = 0u64
        for (capability in [
            TlsCapability.CustomRoots, TlsCapability.ClientCertificate, TlsCapability.ServerMode,
            TlsCapability.Tls12, TlsCapability.Tls13, TlsCapability.Http2,
            TlsCapability.ExternalSigner, TlsCapability.ExternalDecryptor, TlsCapability.KeyLog
        ]) {
            if (manifest.supports(capability)) { value |= providerCapabilityMask(capability) }
        }
        /*
         * Platform facts get a bit of their own outside the provider numbering;
         * a provider claim can never make system trust available.
         */
        if (systemTrustAvailable) { value |= TlsCapabilities.SystemTrustBit }
        TlsCapabilities(manifest, value)
    }

    private static let SystemTrustBit: UInt64 = 1u64 << 32
    private static let HardwareKeysBit: UInt64 = 1u64 << 33
    private static let NetworkBindingBit: UInt64 = 1u64 << 34

    /**
     * 检查当前集合是否包含所需的提供方或平台能力。
     *
     * @param capability 待检查的功能。
     * @return 该能力可用时为 `true`。
     */
    public func supports(capability: TlsCapability): Bool {
        let platform = match (capability) {
            case TlsCapability.SystemTrust => TlsCapabilities.SystemTrustBit
            case TlsCapability.HardwareKeys => TlsCapabilities.HardwareKeysBit
            case TlsCapability.NetworkBinding => TlsCapabilities.NetworkBindingBit
            case _ => 0u64
        }
        (bits & (providerCapabilityMask(capability) | platform)) != 0u64
    }
}

/* ---- shared context validation ---- */

private let NextTlsContextVersion = AtomicUInt64(1u64)

/* A checked process-unique epoch partitioning resumable state per context. */
func allocateTlsContextVersion(): UInt64 {
    var current = NextTlsContextVersion.load()
    while (true) {
        if (current == 0u64 || current == UInt64.Max) {
            throw IllegalStateException("TLS context version space is exhausted")
        }
        if (NextTlsContextVersion.compareAndSwap(current, current + 1u64)) { return current }
        current = NextTlsContextVersion.load()
    }
    throw IllegalStateException("unreachable TLS context version state")
}

func tlsVersionNumber(value: TlsVersion): Int64 {
    match (value) {
        case TlsVersion.Tls12 => 12
        case TlsVersion.Tls13 => 13
    }
}

func copyProtocolNames(values: Array<String>): Array<String> {
    Array<String>(values.size, {index => values[index]})
}

/*
 * Version rules: the range must be ordered, the profile must be respected, and
 * every version either endpoint may negotiate must be advertised by the
 * provider. Nothing is negotiated here.
 */
func validateTlsVersions(profile: TlsSecurityProfile, minimum: TlsVersion, maximum: TlsVersion,
    capabilities: TlsCapabilities): Unit {
    let lowest = tlsVersionNumber(minimum)
    let highest = tlsVersionNumber(maximum)
    if (lowest > highest) {
        throw TlsContextException(
            TlsContextErrorCode.InvalidVersionRange,
            "TLS minimum version must not exceed maximum version")
    }
    match (profile) {
        case TlsSecurityProfile.StrictTls13 =>
            if (lowest != 13 || highest != 13) {
                throw TlsContextException(TlsContextErrorCode.InvalidVersionRange,
                    "StrictTls13 only permits TLS 1.3")
            }
        case _ => ()
    }
    if (lowest <= 12) { requireTlsCapability(capabilities, TlsCapability.Tls12, "TLS 1.2") }
    if (highest >= 13) { requireTlsCapability(capabilities, TlsCapability.Tls13, "TLS 1.3") }
}

/*
 * ALPN rules: 1..255 bytes each, no duplicate, at most 4096 encoded bytes, and
 * `h2` only when the provider advertises HTTP/2.
 */
func validateTlsAlpn(values: Array<String>, capabilities: TlsCapabilities): Unit {
    var wireBytes: Int64 = 0
    for (index in 0..values.size) {
        let value = values[index]
        let encodedSize = value.toArray().size
        if (value.isEmpty() || encodedSize > 255) {
            throw TlsContextException(TlsContextErrorCode.InvalidAlpn,
                "ALPN protocol names must contain 1..255 bytes")
        }
        if (wireBytes > 4096 - encodedSize - 1) {
            throw TlsContextException(TlsContextErrorCode.InvalidAlpn,
                "ALPN protocol list must fit within 4096 encoded bytes")
        }
        wireBytes += encodedSize + 1
        for (prior in 0..index) {
            if (values[prior] == value) {
                throw TlsContextException(TlsContextErrorCode.InvalidAlpn,
                    "ALPN protocol names must not repeat")
            }
        }
        if (value == "h2") { requireTlsCapability(capabilities, TlsCapability.Http2, "HTTP/2 ALPN") }
    }
}

func requireTlsCapability(capabilities: TlsCapabilities, capability: TlsCapability,
    feature: String): Unit {
    if (!capabilities.supports(capability)) {
        throw TlsContextException(TlsContextErrorCode.UnsupportedCapability,
            "TLS capability is unavailable: ${feature}", capability: capability)
    }
}

/* ---- trust ---- */

/**
 * 指定证书信任策略，不提供无条件信任选项。
 */
@Derive[Equatable, ToString]
public enum TlsTrustPolicyKind {
    /**
     * 使用显式选定的系统根快照。
     */
    | System
    /**
     * 仅信任应用指定的根证书。
     */
    | CustomRoots
    /**
     * 合并系统快照和应用指定的信任根。
     */
    | SystemPlusCustomRoots
    /**
     * 限制可接受的公钥，仍须验证证书链。
     */
    | PinnedPublicKeys
}

/**
 * 指定证书链中可满足公钥固定要求的位置。
 */
@Derive[Equatable, ToString]
public enum TlsPinScope {
    /**
     * 仅匹配叶证书的 SubjectPublicKeyInfo 摘要。
     */
    | LeafCertificateSpki
    /**
     * 允许所出示证书链中的任一张证书匹配。
     */
    | AnyCertificateSpki
}

/**
 * 证书材料在解析前未通过结构或容量检查的原因。
 */
@Derive[Equatable, ToString]
public enum TlsCertificateErrorCode {
    /**
     * 未提供任何证书。
     */
    | EmptyChain
    /**
     * 证书张数超过限制。
     */
    | ChainTooLong
    /**
     * 单张证书为空或 DER 字节数超限。
     */
    | CertificateTooLarge
    /**
     * 整条链的 DER 总字节数超限。
     */
    | ChainTooLarge
    /**
     * 链中存在 DER 内容相同的证书。
     */
    | DuplicateCertificate
    /**
     * 至少一项证书限额不是正数。
     */
    | InvalidLimit
}

/**
 * 证书、证书链或其限额被拒绝时报告的异常。
 */
public class TlsCertificateException <: Exception {
    /**
     * 标识被违反的证书材料约束。
     *
     * @return 证书错误分类。
     */
    public let code: TlsCertificateErrorCode

    /**
     * 保存证书材料检查失败的原因。
     *
     * @param code 失败规则。
     * @param message 诊断文本。
     */
    public init(code: TlsCertificateErrorCode, message: String) {
        super(message)
        this.code = code
    }

    /**
     * 标识证书材料异常。
     *
     * @return 类名 `TlsCertificateException`。
     */
    protected override func getClassName(): String { "TlsCertificateException" }
}

/**
 * 在提供方解析内容之前限制证书数量及 DER 字节数，各上限均包含边界。
 */
public struct TlsCertificateLimits {
    /**
     * 限制一条链可容纳的证书数量。
     *
     * @return 最多允许的证书张数。
     */
    public let maximumChainLength: Int64
    /**
     * 限制每张证书的 DER 大小。
     *
     * @return 单张证书字节上限。
     */
    public let maximumCertificateBytes: Int64
    /**
     * 限制链中所有证书的 DER 大小之和。
     *
     * @return 整条链字节上限。
     */
    public let maximumChainBytes: Int64

    /**
     * 分别设置证书链的三项正数限额。
     *
     * @param maximumChainLength 最多证书张数，默认 16。
     * @param maximumCertificateBytes 单张 DER 字节上限，默认 256 KiB。
     * @param maximumChainBytes DER 总字节上限，默认 1 MiB。
     * @throws TlsCertificateException 任一限额非正。
     */
    public init(maximumChainLength!: Int64 = 16, maximumCertificateBytes!: Int64 = 256 * 1024,
        maximumChainBytes!: Int64 = 1024 * 1024) {
        if (maximumChainLength <= 0 || maximumCertificateBytes <= 0 || maximumChainBytes <= 0) {
            throw TlsCertificateException(TlsCertificateErrorCode.InvalidLimit,
                "certificate limits must be positive")
        }
        this.maximumChainLength = maximumChainLength
        this.maximumCertificateBytes = maximumCertificateBytes
        this.maximumChainBytes = maximumChainBytes
    }
}

/**
 * 一张证书的不可变 DER 副本，构造成功不表示证书内容有效或受信任。
 */
public class TlsCertificate {
    private let der: Array<Byte>

    /**
     * 检查单张大小并复制输入，不解析 DER。
     *
     * @param der 非空 DER 字节数组，仍归调用方所有。
     * @param limits 使用其中的单张证书字节上限，默认 256 KiB。
     * @throws TlsCertificateException DER 为空或超过单张上限。
     */
    public init(der: Array<Byte>, limits!: TlsCertificateLimits = TlsCertificateLimits()) {
        if (der.isEmpty() || der.size > limits.maximumCertificateBytes) {
            throw TlsCertificateException(TlsCertificateErrorCode.CertificateTooLarge,
                "certificate must contain 1..${limits.maximumCertificateBytes} DER bytes")
        }
        this.der = der.clone()
    }

    /**
     * 复制完整证书编码。
     *
     * @return 调用方可独立修改的 DER 字节数组。
     */
    public func derBytes(): Array<Byte> { der.clone() }

    /**
     * 统计证书编码长度。
     *
     * @return DER 字节数。
     */
    public prop size: Int64 { get() { der.size } }
}

/**
 * 保留输入顺序的非空证书序列。用作本地身份时应将叶证书置于首位。
 */
public class TlsCertificateChain {
    private let entries: Array<TlsCertificate>

    /**
     * 逐张检查大小和重复内容，再复制证书数组，不验证签发关系。
     *
     * @param chain 顺序已确定的证书，不得重复。
     * @param limits 默认最多 16 张、每张 256 KiB、合计 1 MiB。
     * @throws TlsCertificateException 证书链为空、超过任一限制或存在相同 DER。
     */
    public init(chain: Array<TlsCertificate>,
        limits!: TlsCertificateLimits = TlsCertificateLimits()) {
        if (chain.isEmpty()) {
            throw TlsCertificateException(TlsCertificateErrorCode.EmptyChain,
                "a certificate chain requires at least one certificate")
        }
        if (chain.size > limits.maximumChainLength) {
            throw TlsCertificateException(TlsCertificateErrorCode.ChainTooLong,
                "certificate chain exceeds ${limits.maximumChainLength} certificates")
        }
        var total: Int64 = 0
        for (index in 0..chain.size) {
            let size = chain[index].size
            if (size > limits.maximumCertificateBytes) {
                throw TlsCertificateException(TlsCertificateErrorCode.CertificateTooLarge,
                    "certificate exceeds ${limits.maximumCertificateBytes} DER bytes")
            }
            total += size
            if (total > limits.maximumChainBytes) {
                throw TlsCertificateException(TlsCertificateErrorCode.ChainTooLarge,
                    "certificate chain exceeds ${limits.maximumChainBytes} DER bytes")
            }
            for (prior in 0..index) {
                if (chain[prior].derBytes() == chain[index].derBytes()) {
                    throw TlsCertificateException(TlsCertificateErrorCode.DuplicateCertificate,
                        "a certificate chain must not repeat a certificate")
                }
            }
        }
        this.entries = chain.clone()
    }

    /**
     * 按原顺序列出链中证书。
     *
     * @return 独立数组，其中的不可变证书对象与原链共享。
     */
    public func certificates(): Array<TlsCertificate> { entries.clone() }

    func leaf(): TlsCertificate { entries[0] }

    /**
     * 统计链中的证书。
     *
     * @return 非零的证书张数。
     */
    public prop size: Int64 { get() { entries.size } }
}

/**
 * 用 SHA-256 摘要及匹配范围指定一个公钥固定项。
 */
public class TlsSubjectPublicKeyPin {
    private let digest: Array<Byte>
    /**
     * 指定哪些证书可以满足此项。
     *
     * @return 叶证书或链中任一证书的匹配范围。
     */
    public let scope: TlsPinScope

    /**
     * 复制 SubjectPublicKeyInfo 的 SHA-256 摘要。
     *
     * @param digest 32 字节二进制摘要，不是十六进制文本。
     * @param scope 匹配范围，默认仅限叶证书。
     * @throws IllegalArgumentException 摘要长度不是 32 字节。
     */
    public init(digest: Array<Byte>, scope!: TlsPinScope = TlsPinScope.LeafCertificateSpki) {
        if (digest.size != 32) {
            throw IllegalArgumentException("an SPKI SHA-256 pin requires exactly 32 bytes")
        }
        this.digest = digest.clone()
        this.scope = scope
    }

    /**
     * 复制用来匹配的公钥摘要。
     *
     * @return 独立的 32 字节数组。
     */
    public func digestBytes(): Array<Byte> { digest.clone() }
}

/**
 * 描述可接受的信任材料。系统快照的身份参与连接分区；即使路径和字节相同，重新采集也产生新分区。
 */
public class TlsTrustPolicy {
    /**
     * 区分系统根、自定义根、组合根和公钥固定策略。
     *
     * @return 当前策略的类别。
     */
    public let kind: TlsTrustPolicyKind
    private let rootChain: ?TlsCertificateChain
    private let pins: Array<TlsSubjectPublicKeyPin>
    private let systemTrust: ?TlsSystemTrustSource
    let contextIdentity: String

    private init(kind: TlsTrustPolicyKind, customRoots: ?TlsCertificateChain,
        pins: Array<TlsSubjectPublicKeyPin>, contextIdentity: String,
        systemSource!: ?TlsSystemTrustSource = None) {
        this.kind = kind
        this.rootChain = customRoots
        this.pins = pins
        this.systemTrust = systemSource
        this.contextIdentity = contextIdentity
    }

    /**
     * 查询选定的系统信任材料，不访问文件系统。
     *
     * @return 所持的不可变系统快照，未指定时为 `None`。
     */
    public func systemSource(): ?TlsSystemTrustSource { systemTrust }

    /**
     * 仅声明使用系统信任，不查找根证书。构建时无系统能力报 `UnsupportedCapability`，有能力但无快照报 `MissingTrust`。
     *
     * @return 不含快照的策略；构建可用上下文请改用 `systemSnapshot`。
     */
    public static func system(): TlsTrustPolicy {
        TlsTrustPolicy(TlsTrustPolicyKind.System, None, Array<TlsSubjectPublicKeyPin>(),
            trustIdentity("system", Array<TlsCertificate>(), Array<TlsSubjectPublicKeyPin>()))
    }

    /**
     * 只采用调用方选定的系统信任材料。
     *
     * @param source 已经采集的系统信任快照。
     * @return 绑定该快照身份的系统信任策略。
     */
    public static func systemSnapshot(source: TlsSystemTrustSource): TlsTrustPolicy {
        TlsTrustPolicy(TlsTrustPolicyKind.System, None, Array<TlsSubjectPublicKeyPin>(),
            trustIdentity("system:${source.sourceIdentity}", Array<TlsCertificate>(),
                Array<TlsSubjectPublicKeyPin>()), systemSource: Some(source))
    }

    /**
     * 限定为应用提供的信任根。
     *
     * @param chain 非空信任锚序列。
     * @return 不包含系统根的策略。
     */
    public static func customRoots(chain: TlsCertificateChain): TlsTrustPolicy {
        TlsTrustPolicy(TlsTrustPolicyKind.CustomRoots, Some(chain), Array<TlsSubjectPublicKeyPin>(),
            trustIdentity("custom", chain.certificates(), Array<TlsSubjectPublicKeyPin>()))
    }

    /**
     * 同时使用系统和应用提供的信任根。
     *
     * @param source 显式采集的系统信任快照。
     * @param chain 应用补充的信任锚序列。
     * @return 绑定两组材料的组合策略。
     */
    public static func systemPlusCustomRoots(source: TlsSystemTrustSource, chain: TlsCertificateChain): TlsTrustPolicy {
        TlsTrustPolicy(TlsTrustPolicyKind.SystemPlusCustomRoots, Some(chain),
            Array<TlsSubjectPublicKeyPin>(),
            trustIdentity("system+custom:${source.sourceIdentity}", chain.certificates(),
                Array<TlsSubjectPublicKeyPin>()), systemSource: Some(source))
    }

    /**
     * 复制公钥固定项列表，命中固定项仍不能跳过证书链验证。
     *
     * @param pins 按配置顺序排列的 1 至 32 个固定项。
     * @return 保留固定项顺序的公钥限制策略。
     * @throws IllegalArgumentException 列表为空或超过 32 项。
     */
    public static func pinnedPublicKeys(pins: Array<TlsSubjectPublicKeyPin>): TlsTrustPolicy {
        if (pins.isEmpty()) {
            throw IllegalArgumentException("public-key pinning requires at least one pin")
        }
        if (pins.size > 32) {
            throw IllegalArgumentException("at most 32 public-key pins are supported")
        }
        TlsTrustPolicy(TlsTrustPolicyKind.PinnedPublicKeys, None, pins.clone(),
            trustIdentity("pinned", Array<TlsCertificate>(), pins))
    }

    /**
     * 按配置顺序列出公钥固定项。
     *
     * @return 独立数组，未配置时为空。
     */
    public func pinsSnapshot(): Array<TlsSubjectPublicKeyPin> { pins.clone() }

    /**
     * 查询应用提供的信任锚。
     *
     * @return 共享的不可变证书链，未配置时为 `None`。
     */
    public func customRootsSnapshot(): ?TlsCertificateChain { rootChain }
}

/*
 * A stable content identity over the policy shape and its exact material. It is
 * a canonical rendering, not a digest: it needs no cryptography (this package
 * links none) and two distinct anchor sets can never produce equal text.
 */
private func trustIdentity(kind: String, chain: Array<TlsCertificate>,
    pins: Array<TlsSubjectPublicKeyPin>): String {
    var text = kind
    text += "|roots=${chain.size}"
    for (certificate in chain) {
        text += "|"
        for (value in certificate.derBytes()) { text += hexByte(value) }
    }
    text += "|pins=${pins.size}"
    for (pin in pins) {
        text += "|"
        for (value in pin.digestBytes()) { text += hexByte(value) }
    }
    text
}

private func hexByte(value: Byte): String {
    let digits = "0123456789abcdef"
    let raw = UInt64(value)
    "${digits[Int64((raw >> 4) & 0xf)]}${digits[Int64(raw & 0xf)]}"
}

/* ---- local identity ---- */

private enum TlsPrivateKeyStorage {
    | Pkcs8(Array<Byte>)
    | External(TlsExternalKey)
    | Closed
}

/**
 * 可关闭的本地 PKCS#8 或外部私钥引用。关闭仅影响此引用，不关闭外部服务。
 */
public class TlsPrivateKey <: Resource {
    private let gate = Monitor()
    private var storage: TlsPrivateKeyStorage

    private init(storage: TlsPrivateKeyStorage) { this.storage = storage }

    // The object and its monitor exist before any private bytes are copied.
    private init(bytes: Array<Byte>) { storage = TlsPrivateKeyStorage.Pkcs8(bytes.clone()) }

    /**
     * 复制本地密钥材料，原数组仍由调用方负责清理。
     *
     * @param bytes 非空 PKCS#8 字节数组。
     * @return 由调用方关闭的独立私钥引用。
     * @throws IllegalArgumentException 字节数组为空。
     */
    public static func pkcs8(bytes: Array<Byte>): TlsPrivateKey {
        if (bytes.isEmpty()) {
            throw IllegalArgumentException("a PKCS#8 private key must not be empty")
        }
        TlsPrivateKey(bytes)
    }

    /**
     * 复制公钥和算法列表，绑定调用方拥有的私钥服务。与叶证书的一致性在构造本地身份时验证。
     *
     * @param provider 拥有该绑定的引用类型提供方实例。
     * @param spkiDer 1 至 16384 字节的 SubjectPublicKeyInfo DER。
     * @param algorithms 按偏好排序的 1 至 16 个不重复签名方案。
     * @param signer 借用的线程安全签名服务。
     * @param decryptor 可选原始 RSA 服务，默认 `None`；仅允许支持 TLS 1.2 且声明 RSA 签名方案的服务端使用。
     * @return 由调用方关闭的外部密钥引用，不导出私钥。
     * @throws TlsContextException 提供方不是引用对象、公钥或算法数量越界或方案重复。
     */
    public static func external(provider: TlsProvider, spkiDer: Array<Byte>, algorithms: Array<TlsSignatureAlgorithm>,
        signer: TlsExternalSigner, decryptor!: ?TlsExternalDecryptor = None): TlsPrivateKey {
        TlsPrivateKey(TlsPrivateKeyStorage.External(TlsExternalKey(provider, spkiDer, algorithms, signer, decryptor)))
    }

    /**
     * 查询供提供方安装的公开材料，不暴露私钥服务。
     *
     * @return 不可变外部绑定，本地 PKCS#8 返回 `None`。
     * @throws IllegalStateException 引用已关闭。
     */
    public func externalBinding(): ?TlsExternalKey {
        synchronized(gate) {
            match (storage) {
                case TlsPrivateKeyStorage.External(key) => Some(key)
                case TlsPrivateKeyStorage.Pkcs8(_) => None
                case TlsPrivateKeyStorage.Closed => throw IllegalStateException("TLS private key is closed")
            }
        }
    }

    func validateExternalLeaf(leaf: TlsCertificate): Unit {
        let external = synchronized(gate) {
            if (let TlsPrivateKeyStorage.External(key) <- storage) { Some(key) } else { None<TlsExternalKey> }
        }
        if (let Some(key) <- external) { key.validateLeaf(leaf) }
    }

    /**
     * 同步借出临时 PKCS#8 副本。回调返回或抛错前后均不转移原密钥所有权，退出回调后立即清零副本。
     *
     * @param body 只在调用期间使用临时数组的提供方回调。
     * @return 回调结果，若保留临时数组引用，其内容已清零。
     * @throws IllegalStateException 引用已关闭或为外部密钥。
     */
    public func withPkcs8<T>(body: (Array<Byte>) -> T): T {
        synchronized(gate) {
            let copy = match (storage) {
                case TlsPrivateKeyStorage.Pkcs8(bytes) => bytes.clone()
                case TlsPrivateKeyStorage.External(_) => throw IllegalStateException("An external key has no PKCS#8 bytes")
                case TlsPrivateKeyStorage.Closed => throw IllegalStateException("TLS private key is closed")
            }
            try {
                body(copy)
            } finally {
                for (index in 0..copy.size) { copy[index] = 0 }
            }
        }
    }

    /**
     * 清零保留的本地密钥或释放外部绑定引用。重复关闭无影响，不关闭借用的服务。
     */
    public func close(): Unit {
        synchronized(gate) {
            if (let TlsPrivateKeyStorage.Pkcs8(bytes) <- storage) {
                for (index in 0..bytes.size) { bytes[index] = 0 }
            }
            storage = TlsPrivateKeyStorage.Closed
        }
    }

    /**
     * 查询本引用的关闭状态。
     *
     * @return 已关闭时为 `true`，不反映其他快照的状态。
     */
    public func isClosed(): Bool {
        synchronized(gate) { if (let TlsPrivateKeyStorage.Closed <- storage) { true } else { false } }
    }

    func snapshot(capabilities: TlsCapabilities, server: Bool, minimum: TlsVersion): TlsPrivateKey {
        synchronized(gate) {
            match (storage) {
                case TlsPrivateKeyStorage.Pkcs8(bytes) => TlsPrivateKey.pkcs8(bytes)
                case TlsPrivateKeyStorage.External(key) =>
                    key.checkContext(capabilities, server, minimum)
                    TlsPrivateKey(TlsPrivateKeyStorage.External(key))
                case TlsPrivateKeyStorage.Closed => throw IllegalStateException("TLS private key is closed")
            }
        }
    }
}

/**
 * 把证书链与私钥引用关联起来。外部公钥立即核对，本地 PKCS#8 由提供方配置引擎时检查；关联不证明信任或私钥持有权。
 */
public class TlsLocalIdentity {
    /**
     * 身份向对端出示的证书。
     *
     * @return 叶证书在前的不可变链。
     */
    public let certificateChain: TlsCertificateChain
    /**
     * 身份关联的私钥资源。
     *
     * @return 此身份持有的引用，不是新副本。
     */
    public let privateKey: TlsPrivateKey
    /**
     * 按证书链内容及顺序区分身份，不包含私钥字节。
     *
     * @return 由证书张数及 DER 编码生成的稳定文本。
     */
    public let contextIdentity: String

    /**
     * 保留传入的证书链和私钥引用，对外部凭据调用绑定提供方核对叶证书。
     *
     * @param certificateChain 首项为叶证书的有序链。
     * @param privateKey 与叶证书配对的私钥引用，构建上下文前须保持可用。
     * @throws TlsContextException 绑定提供方不支持外部身份校验。
     * @throws TlsException 提供方拒绝公钥关联。
     */
    public init(certificateChain: TlsCertificateChain, privateKey: TlsPrivateKey) {
        privateKey.validateExternalLeaf(certificateChain.leaf())
        this.certificateChain = certificateChain
        this.privateKey = privateKey
        var text = "chain=${certificateChain.size}"
        for (certificate in certificateChain.certificates()) {
            for (value in certificate.derBytes()) { text += hexByte(value) }
            text += "|"
        }
        contextIdentity = text
    }

    private init(source: TlsLocalIdentity, capabilities: TlsCapabilities, server: Bool, minimum: TlsVersion) {
        certificateChain = source.certificateChain
        contextIdentity = source.contextIdentity
        privateKey = source.privateKey.snapshot(capabilities, server, minimum)
    }

    /* Preserve the validated public material and snapshot the private reference. */
    func snapshot(capabilities: TlsCapabilities, server: Bool, minimum: TlsVersion): TlsLocalIdentity {
        TlsLocalIdentity(this, capabilities, server, minimum)
    }
}

/* ---- client and server contexts ---- */

/**
 * 可跨线程与连接共享的客户端配置快照，不含引擎、原生句柄或传输。使用结束后由持有者关闭身份中的私钥副本。
 */
public class TlsClientContext {
    /**
     * 构建时检查的提供方及平台功能。
     *
     * @return 绑定到该实例的能力集合。
     */
    public let capabilities: TlsCapabilities
    /**
     * 客户端实际允许的协议与安全选项。
     *
     * @return 含已配置版本范围的安全策略。
     */
    public let security: TlsSecurityPolicy
    /**
     * 验证服务端证书所依据的信任配置。
     *
     * @return 构建时选定的信任策略。
     */
    public let trust: TlsTrustPolicy
    /**
     * 用于双向 TLS 的客户端凭据。
     *
     * @return 独立的本地身份快照，未配置时为 `None`。
     */
    public let identity: ?TlsLocalIdentity
    /**
     * 用于隔离可恢复会话的上下文代次。
     *
     * @return 进程内唯一的非零版本号。
     */
    public let contextVersion: UInt64
    /**
     * 标识客户端是否启用测试密钥日志。
     *
     * @return 仅显式请求且提供方支持时为 `true`。
     */
    public let keyLogEnabled: Bool
    /**
     * 标识发出 ALPN 列表后是否接受对端未选协议。
     *
     * @return 允许无选值时为 `true`，默认 `false`。
     */
    public let alpnOptional: Bool
    private let protocolNames: Array<String>

    private init(capabilities: TlsCapabilities, security: TlsSecurityPolicy, trust: TlsTrustPolicy,
        identity: ?TlsLocalIdentity, protocolNames: Array<String>, contextVersion: UInt64,
        keyLogEnabled: Bool, alpnOptional: Bool) {
        this.capabilities = capabilities
        this.security = security
        this.trust = trust
        this.identity = identity
        this.protocolNames = copyProtocolNames(protocolNames)
        this.contextVersion = contextVersion
        this.keyLogEnabled = keyLogEnabled
        this.alpnOptional = alpnOptional
    }

    /**
     * 开始配置客户端，构建前须显式选择可用的信任材料。
     *
     * @param capabilities 指定提供方实例的能力集合。
     * @return 默认使用现代安全预设的客户端构建器。
     */
    public static func builder(capabilities: TlsCapabilities): TlsClientContextBuilder {
        TlsClientContextBuilder(capabilities)
    }

    /**
     * 按发送顺序列出 ALPN 候选。
     *
     * @return 协议名数组的独立副本，未配置时为空。
     */
    public func alpnProtocols(): Array<String> { copyProtocolNames(protocolNames) }

    /**
     * 根据服务身份和上下文生成会话分区键，包括 SNI、ALPN 顺序及是否可选、信任、身份、提供方和安全预设，不以临时 TCP 地址为键。
     *
     * @param reference 实际核验的 DNS 或 IP 身份。
     * @param serverName 要发送的 DNS 名，`None` 表示无 SNI。
     * @param port 非零服务端口，不提供端口时不能自动查找票据。
     * @return 只适用于本上下文代次和该服务的分区键。
     * @throws IllegalArgumentException 端口为 0。
     * @throws TlsIdentityException 参考 DNS 名或 SNI 无效。
     */
    public func sessionKey(reference: TlsReferenceIdentity, serverName: ?String, port: UInt16): TlsSessionKey {
        if (port == 0) { throw IllegalArgumentException("a TLS service port must be nonzero") }
        let kind = match (reference) { case TlsReferenceIdentity.Dns(_) => "dns"; case TlsReferenceIdentity.Ip(_) => "ip" }
        let host = reference.text
        let sni = match (serverName) {
            case Some(name) =>
                let canonical = TlsReferenceIdentity.Dns(name).text
                "s${canonical.size}:${canonical}"
            case None => "n"
        }
        /* Optionality is part of the negotiation profile: two contexts that
         * differ here cannot share resumable state. */
        var protocols = if (alpnOptional) { "optional|" } else { "required|" }
        for (name in protocolNames) { protocols += "${name.size}:${name}" }
        let client = match (identity) { case Some(id) => id.contextIdentity; case None => "" }
        let provider = capabilities.manifest
        TlsSessionKey("${port}:${kind}:${host.size}:${host}${sni}", protocols, trust.contextIdentity, client,
            "${provider.providerId.size}:${provider.providerId}${provider.fingerprint}",
            "${securityProfile}:${minimumVersion}:${maximumVersion}", contextVersion)
    }

    /**
     * 标识此上下文使用的安全预设。
     *
     * @return 构建时选定的预设类别。
     */
    public prop securityProfile: TlsSecurityProfile { get() { security.profile } }
    /**
     * 限制可协商版本的下界。
     *
     * @return 允许的最低 TLS 版本，包含该版本。
     */
    public prop minimumVersion: TlsVersion { get() { security.minimumVersion } }
    /**
     * 限制可协商版本的上界。
     *
     * @return 允许的最高 TLS 版本，包含该版本。
     */
    public prop maximumVersion: TlsVersion { get() { security.maximumVersion } }

    internal static func create(capabilities: TlsCapabilities, security: TlsSecurityPolicy,
        trust: TlsTrustPolicy, identity: ?TlsLocalIdentity, protocolNames: Array<String>,
        contextVersion: UInt64, keyLogEnabled: Bool, alpnOptional: Bool): TlsClientContext {
        TlsClientContext(capabilities, security, trust, identity, protocolNames, contextVersion,
            keyLogEnabled, alpnOptional)
    }
}

/**
 * 可跨线程共享的服务端配置，始终包含独立身份快照。全部使用者退出后再关闭快照中的私钥。
 */
public class TlsServerContext {
    /**
     * 创建服务端所用的提供方及平台功能。
     *
     * @return 绑定到该实例的能力集合。
     */
    public let capabilities: TlsCapabilities
    /**
     * 服务端允许协商的协议与安全选项。
     *
     * @return 含实际版本范围的安全策略。
     */
    public let security: TlsSecurityPolicy
    /**
     * 服务端出示的证书及配对密钥。
     *
     * @return 构建时创建的本地身份快照。
     */
    public let identity: TlsLocalIdentity
    /**
     * 服务端对客户端证书的要求。
     *
     * @return 不验证、可选或强制认证模式。
     */
    public let clientAuthentication: ClientAuthentication
    /**
     * 验证客户端证书所用的配置。
     *
     * @return 认证策略对应的信任材料，关闭认证时为 `None`。
     */
    public let clientTrust: ?TlsTrustPolicy
    /**
     * 用于隔离不同服务端配置的代次。
     *
     * @return 进程内唯一的非零版本号。
     */
    public let contextVersion: UInt64
    /**
     * 标识服务端是否启用测试密钥日志。
     *
     * @return 仅显式请求且提供方支持时为 `true`。
     */
    public let keyLogEnabled: Bool
    private let protocolNames: Array<String>

    private init(capabilities: TlsCapabilities, security: TlsSecurityPolicy, identity: TlsLocalIdentity,
        clientAuthentication: ClientAuthentication, clientTrust: ?TlsTrustPolicy,
        protocolNames: Array<String>, contextVersion: UInt64, keyLogEnabled: Bool) {
        this.capabilities = capabilities
        this.security = security
        this.identity = identity
        this.clientAuthentication = clientAuthentication
        this.clientTrust = clientTrust
        this.protocolNames = copyProtocolNames(protocolNames)
        this.contextVersion = contextVersion
        this.keyLogEnabled = keyLogEnabled
    }

    /**
     * 开始配置服务端，构建前须指定本地身份。
     *
     * @param capabilities 指定提供方实例的能力集合。
     * @return 默认不要求客户端证书的服务端构建器。
     */
    public static func builder(capabilities: TlsCapabilities): TlsServerContextBuilder {
        TlsServerContextBuilder(capabilities)
    }

    /**
     * 按配置顺序列出服务端 ALPN 协议。
     *
     * @return 协议名数组的独立副本，未配置时为空。
     */
    public func alpnProtocols(): Array<String> { copyProtocolNames(protocolNames) }

    /**
     * 为替换创建独立身份和新代次并离线预检，不发起传输或私钥操作。预检失败清理新密钥并传播原错误，不发布候选。
     *
     * @param provider 原实例，必须实现 `TlsServerContextPreflight`。
     * @return 已校验的候选上下文。调用方在全部关联握手退役后关闭其私钥副本。
     * @throws TlsException 实例不匹配、不支持预检或提供方拒绝候选。
     * @throws IllegalStateException 原密钥已关闭或上下文代次耗尽。
     */
    public func prepareReplacement(provider: TlsProvider): TlsServerContext {
        if (!provider.manifest().sameProviderInstance(capabilities.manifest)) {
            throw TlsException(TlsErrorCode.ProviderMismatch, "TLS server context belongs to another provider")
        }
        let validator = (provider as TlsServerContextPreflight).getOrThrow({ =>
            TlsException(TlsErrorCode.UnsupportedCapability, "TLS provider cannot validate a server context offline")
        })
        let snapshot = identity.snapshot(capabilities, true, minimumVersion)
        try {
            let prepared = TlsServerContext(capabilities, security, snapshot, clientAuthentication,
                clientTrust, protocolNames, allocateTlsContextVersion(), keyLogEnabled)
            validator.validateServerContext(prepared)
            prepared
        } catch (failure: Exception) { snapshot.privateKey.close(); throw failure }
          catch (failure: Error) { snapshot.privateKey.close(); throw failure }
    }

    /**
     * 标识此上下文使用的安全预设。
     *
     * @return 构建时选定的预设类别。
     */
    public prop securityProfile: TlsSecurityProfile { get() { security.profile } }
    /**
     * 限制可协商版本的下界。
     *
     * @return 允许的最低 TLS 版本，包含该版本。
     */
    public prop minimumVersion: TlsVersion { get() { security.minimumVersion } }
    /**
     * 限制可协商版本的上界。
     *
     * @return 允许的最高 TLS 版本，包含该版本。
     */
    public prop maximumVersion: TlsVersion { get() { security.maximumVersion } }

    internal static func create(capabilities: TlsCapabilities, security: TlsSecurityPolicy,
        identity: TlsLocalIdentity, clientAuthentication: ClientAuthentication,
        clientTrust: ?TlsTrustPolicy, protocolNames: Array<String>, contextVersion: UInt64,
        keyLogEnabled: Bool): TlsServerContext {
        TlsServerContext(capabilities, security, identity, clientAuthentication, clientTrust,
            protocolNames, contextVersion, keyLogEnabled)
    }
}

/**
 * 逐步配置客户端。构建时校验能力、版本、ALPN、信任材料和外部凭据；原生证书及密钥内容留给提供方检查。
 */
public class TlsClientContextBuilder {
    private let capabilities: TlsCapabilities
    private var profile = TlsSecurityProfile.Modern
    private var minimum = TlsVersion.Tls12
    private var maximum = TlsVersion.Tls13
    // Bare system policy preserves UnsupportedCapability when SystemTrust is
    // absent and fails MissingTrust when no caller snapshot was supplied.
    private var trustRequirement: ?TlsTrustPolicy = Some(TlsTrustPolicy.system())
    private var identityRequirement: ?TlsLocalIdentity = None
    private var keyLogger = false
    private var protocols = Array<String>()
    private var optionalAlpn = false

    internal init(capabilities: TlsCapabilities) {
        this.capabilities = capabilities
    }

    /**
     * 切换安全预设并重置此前设置的版本范围。
     *
     * @param value 默认 `Modern`；`StrictTls13` 仅允许 TLS 1.3，其余重置为 TLS 1.2 至 1.3。
     * @return 已重设版本的当前构建器。
     */
    public func securityProfile(value: TlsSecurityProfile): TlsClientContextBuilder {
        profile = value
        match (value) {
            case TlsSecurityProfile.StrictTls13 =>
                minimum = TlsVersion.Tls13
                maximum = TlsVersion.Tls13
            case _ =>
                minimum = TlsVersion.Tls12
                maximum = TlsVersion.Tls13
        }
        this
    }

    /**
     * 覆盖协议版本范围，构建时检查顺序、预设限制和每个版本的能力。
     *
     * @param minimum 允许的最低版本，含边界。
     * @param maximum 允许的最高版本，含边界。
     * @return 已记录版本范围的当前构建器。
     */
    public func versions(minimum: TlsVersion, maximum: TlsVersion): TlsClientContextBuilder {
        this.minimum = minimum
        this.maximum = maximum
        this
    }

    /**
     * 替换验证服务端证书的策略，不自动发现系统根。
     *
     * @param policy 显式选择的信任材料，使用系统根时须带快照。
     * @return 已记录该策略的当前构建器。
     */
    public func trust(policy: TlsTrustPolicy): TlsClientContextBuilder {
        trustRequirement = Some(policy)
        this
    }

    /**
     * 设置双向 TLS 的客户端身份，在 `build` 时创建独立私钥引用。
     *
     * @param identity 保持可用至构建完成的客户端凭据。
     * @return 已记录该身份的当前构建器。
     */
    public func identity(identity: TlsLocalIdentity): TlsClientContextBuilder {
        identityRequirement = Some(identity)
        this
    }

    /**
     * 请求启用仅限测试构建的密钥日志，发布版提供方会在构建上下文时被拒绝。
     *
     * @return 已请求密钥日志的当前构建器。
     */
    public func withKeyLog(): TlsClientContextBuilder {
        keyLogger = true
        this
    }

    /**
     * 按给定顺序复制 ALPN 列表，在构建时校验。
     *
     * @param protocols 默认空列表；每项 1 至 255 字节且不得重复，含每项一字节长度前缀共不超过 4096 字节，`h2` 需 HTTP/2 能力。
     * @return 已替换协议列表的当前构建器。
     */
    public func alpn(protocols: Array<String>): TlsClientContextBuilder {
        this.protocols = copyProtocolNames(protocols)
        this
    }

    /**
     * 允许对端不选择 ALPN 协议，不放宽身份验证或接受未提供的协议。仅适合能够处理全部候选和无选值的调用方。
     *
     * @return 启用可选协商的当前构建器。
     * @throws TlsContextException 调用时尚无非空候选列表。
     */
    public func optionalAlpnSelection(): TlsClientContextBuilder {
        if (protocols.isEmpty()) {
            throw TlsContextException(TlsContextErrorCode.InvalidAlpn,
                "optional ALPN selection requires a non-empty offer")
        }
        optionalAlpn = true
        this
    }

    /**
     * 校验配置并分配新的会话代次，不拨号。默认系统策略缺少系统能力时报 `UnsupportedCapability`，有能力但未给快照时报 `MissingTrust`。
     *
     * @return 持有独立身份快照的客户端上下文，原密钥仍归调用方。
     * @throws TlsContextException 版本、ALPN、能力、信任材料或外部身份配置不满足要求。
     * @throws IllegalStateException 身份密钥已关闭或上下文代次耗尽。
     */
    public func build(): TlsClientContext {
        validateTlsVersions(profile, minimum, maximum, capabilities)
        validateTlsAlpn(protocols, capabilities)
        let resolvedTrust: TlsTrustPolicy = match (trustRequirement) {
            case Some(policy) => policy
            case None => throw TlsContextException(TlsContextErrorCode.MissingTrust,
                "TLS client context requires a trust policy")
        }
        validateTlsTrust(resolvedTrust, capabilities)
        let ownedIdentity: ?TlsLocalIdentity = match (identityRequirement) {
            case Some(value) =>
                requireTlsCapability(capabilities, TlsCapability.ClientCertificate,
                    "client identity")
                Some<TlsLocalIdentity>(value.snapshot(capabilities, false, minimum))
            case None => None<TlsLocalIdentity>
        }
        try {
            if (keyLogger) {
                requireTlsCapability(capabilities, TlsCapability.KeyLog, "test-build TLS key logging")
            }
            TlsClientContext.create(capabilities, TlsSecurityPolicy(profile, minimum, maximum),
                resolvedTrust, ownedIdentity, protocols, allocateTlsContextVersion(), keyLogger, optionalAlpn)
        } catch (failure: Exception) {
            if (let Some(identity) <- ownedIdentity) { identity.privateKey.close() }
            throw failure
        } catch (failure: Error) {
            if (let Some(identity) <- ownedIdentity) { identity.privateKey.close() }
            throw failure
        }
    }
}

/**
 * 逐步配置服务端。必须指定本地身份，启用可选或强制客户端认证时还必须配置信任策略。
 */
public class TlsServerContextBuilder {
    private let capabilities: TlsCapabilities
    private var profile = TlsSecurityProfile.Modern
    private var minimum = TlsVersion.Tls12
    private var maximum = TlsVersion.Tls13
    private var identityRequirement: ?TlsLocalIdentity = None
    private var authentication = ClientAuthentication.None
    private var trustRequirement: ?TlsTrustPolicy = None
    private var keyLogger = false
    private var protocols = Array<String>()

    internal init(capabilities: TlsCapabilities) {
        this.capabilities = capabilities
    }

    /**
     * 切换安全预设并重置此前设置的版本范围。
     *
     * @param value 默认 `Modern`；`StrictTls13` 仅允许 TLS 1.3，其余重置为 TLS 1.2 至 1.3。
     * @return 已重设版本的当前构建器。
     */
    public func securityProfile(value: TlsSecurityProfile): TlsServerContextBuilder {
        profile = value
        match (value) {
            case TlsSecurityProfile.StrictTls13 =>
                minimum = TlsVersion.Tls13
                maximum = TlsVersion.Tls13
            case _ =>
                minimum = TlsVersion.Tls12
                maximum = TlsVersion.Tls13
        }
        this
    }

    /**
     * 覆盖协议版本范围，构建时检查顺序、预设限制和每个版本的能力。
     *
     * @param minimum 允许的最低版本，含边界。
     * @param maximum 允许的最高版本，含边界。
     * @return 已记录版本范围的当前构建器。
     */
    public func versions(minimum: TlsVersion, maximum: TlsVersion): TlsServerContextBuilder {
        this.minimum = minimum
        this.maximum = maximum
        this
    }

    /**
     * 指定服务端出示的身份，在 `build` 时创建独立私钥引用。
     *
     * @param identity 保持可用至构建完成的服务端凭据。
     * @return 已记录该身份的当前构建器。
     */
    public func identity(identity: TlsLocalIdentity): TlsServerContextBuilder {
        identityRequirement = Some(identity)
        this
    }

    /**
     * 设置客户端证书要求。
     *
     * @param value 认证模式，默认不要求客户端证书。
     * @return 已更新认证模式的当前构建器。
     */
    public func clientAuthentication(value: ClientAuthentication): TlsServerContextBuilder {
        authentication = value
        this
    }

    /**
     * 指定验证客户端证书的信任策略，未启用客户端认证时构建过程忽略此项。
     *
     * @param policy 客户端信任材料，使用系统根时须带快照。
     * @return 已记录该策略的当前构建器。
     */
    public func clientTrust(policy: TlsTrustPolicy): TlsServerContextBuilder {
        trustRequirement = Some(policy)
        this
    }

    /**
     * 请求启用仅限测试构建的密钥日志，发布版提供方会在构建上下文时被拒绝。
     *
     * @return 已请求密钥日志的当前构建器。
     */
    public func withKeyLog(): TlsServerContextBuilder {
        keyLogger = true
        this
    }

    /**
     * 按给定顺序复制 ALPN 列表，在构建时校验。
     *
     * @param protocols 默认空列表；每项 1 至 255 字节且不得重复，含每项一字节长度前缀共不超过 4096 字节，`h2` 需 HTTP/2 能力。
     * @return 已替换协议列表的当前构建器。
     */
    public func alpn(protocols: Array<String>): TlsServerContextBuilder {
        this.protocols = copyProtocolNames(protocols)
        this
    }

    /**
     * 检查服务端能力、身份与协议配置，并按客户端认证模式校验信任材料。
     *
     * @return 包含独立身份快照和新代次的服务端上下文。
     * @throws TlsContextException 缺身份或信任材料、能力不足、版本或 ALPN 无效、外部身份不适用。
     * @throws IllegalStateException 身份密钥已关闭或上下文代次耗尽。
     */
    public func build(): TlsServerContext {
        requireTlsCapability(capabilities, TlsCapability.ServerMode, "TLS server mode")
        validateTlsVersions(profile, minimum, maximum, capabilities)
        validateTlsAlpn(protocols, capabilities)
        let resolvedIdentity: TlsLocalIdentity = match (identityRequirement) {
            case Some(value) => value
            case None => throw TlsContextException(TlsContextErrorCode.MissingIdentity,
                "TLS server context requires a local identity")
        }
        var resolvedTrust: ?TlsTrustPolicy = None<TlsTrustPolicy>
        match (authentication) {
            case ClientAuthentication.None => ()
            case _ =>
                let policy: TlsTrustPolicy = match (trustRequirement) {
                    case Some(value) => value
                    case None => throw TlsContextException(TlsContextErrorCode.MissingTrust,
                        "TLS server client authentication requires a trust policy")
                }
                validateTlsTrust(policy, capabilities)
                requireTlsCapability(capabilities, TlsCapability.ClientCertificate,
                    "TLS client certificate authentication")
                resolvedTrust = Some(policy)
        }
        if (keyLogger) {
            requireTlsCapability(capabilities, TlsCapability.KeyLog, "test-build TLS key logging")
        }
        TlsServerContext.create(capabilities, TlsSecurityPolicy(profile, minimum, maximum),
            resolvedIdentity.snapshot(capabilities, true, minimum), authentication, resolvedTrust, protocols,
            allocateTlsContextVersion(), keyLogger)
    }
}

private func validateTlsTrust(policy: TlsTrustPolicy, capabilities: TlsCapabilities): Unit {
    match (policy.kind) {
        case TlsTrustPolicyKind.System =>
            requireTlsCapability(capabilities, TlsCapability.SystemTrust, "system trust")
            requireSystemTrustSource(policy)
        case TlsTrustPolicyKind.CustomRoots =>
            requireTlsCapability(capabilities, TlsCapability.CustomRoots, "custom roots")
        case TlsTrustPolicyKind.SystemPlusCustomRoots =>
            requireTlsCapability(capabilities, TlsCapability.SystemTrust, "system trust")
            requireTlsCapability(capabilities, TlsCapability.CustomRoots, "custom roots")
            requireSystemTrustSource(policy)
        /* A pin is not a trust bypass: the chain must still verify. */
        case TlsTrustPolicyKind.PinnedPublicKeys => ()
    }
}

private func requireSystemTrustSource(policy: TlsTrustPolicy): Unit {
    if (policy.systemSource().isNone()) {
        throw TlsContextException(TlsContextErrorCode.MissingTrust,
            "system trust requires a caller-selected CA snapshot")
    }
}
