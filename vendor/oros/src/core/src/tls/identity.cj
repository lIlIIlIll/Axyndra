/*
 * Provider-neutral certificate identity matching.
 *
 * Adapted from Wirestack `src/hostname_verifier.cj` and the SAN container of
 * `src/trust.cj` at commit d496a242fec98cc3271f8f71b5a79a3aba60feea
 * (Apache-2.0; see THIRD_PARTY_NOTICES.md and docs/oros/wirestack-intake.md).
 *
 * Changed for Oros: the package is `oros.tls`; the Wirestack `IpAddress` and
 * `HostName` value types are not copied — IP values are the standard
 * `std.net.IPAddress` and DNS names are canonical ASCII `String`s validated at
 * this boundary; the native `subjectAltName` extractor that the upstream file
 * declared is deliberately absent, so importing this package links no TLS
 * provider. A Common Name is still not representable and is never consulted:
 * matching is SAN-only. The 256-identity bound, whole-leftmost-label wildcard
 * rule, A-label profile, case folding and DNS/IP separation are the upstream
 * ones. The upstream zoned-IPv6 refusal is enforced earlier here instead: the
 * standard IP value cannot represent a zone, so `IPAddress.tryParse` and
 * `IPSocketAddress` already reject a scoped literal before this layer runs.
 *
 * Nothing here performs I/O, chooses a provider or reports a verified chain:
 * this value only answers "does this SAN set match this reference name".
 */

package oros.tls

import oros.text.{asciiLower, isAsciiAlphanumeric}
import std.deriving.Derive
import std.net.IPAddress

/**
 * 单张证书可纳入匹配的 DNS 和 IP 身份总数上限。
 *
 * @return 最多 256 项。
 */
public const TlsMaximumSubjectAltNames: Int64 = 256

/**
 * 区分参考身份无效、证书 SAN 无效及匹配失败。
 */
@Derive[Equatable, ToString]
public enum TlsIdentityErrorCode {
    /**
     * 没有 DNS 类型的 SAN 与参考名称匹配。
     */
    | NoMatchingDnsSan
    /**
     * 没有 IP 类型的 SAN 与参考地址匹配。
     */
    | NoMatchingIpSan
    /**
     * DNS 类型的 SAN 不符合 ASCII 主机名或完整最左通配标签规则。
     */
    | InvalidDnsSan
    /**
     * DNS 与 IP 两类 SAN 总数超过上限。
     */
    | TooManySubjectAlternativeNames
    /**
     * 参考名称不符合 ASCII 主机名规则。
     */
    | InvalidReferenceDnsName
}

/**
 * 参考身份校验或证书 SAN 匹配失败，使用稳定错误码区分原因。
 */
public class TlsIdentityException <: Exception {
    /**
     * 标识身份校验失败的具体规则。
     *
     * @return 身份错误分类。
     */
    public let code: TlsIdentityErrorCode

    /**
     * 记录匹配或校验失败。
     *
     * @param code 拒绝原因分类。
     * @param message 具体诊断文本。
     */
    public init(code: TlsIdentityErrorCode, message: String) {
        super(message)
        this.code = code
    }

    /**
     * 标识身份校验异常。
     *
     * @return 类名 `TlsIdentityException`。
     */
    protected override func getClassName(): String { "TlsIdentityException" }
}

/**
 * 证书必须匹配的 DNS 名或 IP 地址。推荐用 `dns` 工厂提前验证名称。
 */
public enum TlsReferenceIdentity {
    /**
     * 按 DNS 类型的 SAN 核验名称，直接构造时延迟到使用时验证。
     */
    | Dns(String)
    /**
     * 按 IP 类型的 SAN 核验地址。
     */
    | Ip(IPAddress)

    /**
     * 校验 ASCII 主机名，转为小写并去掉一个末尾根点，不进行解析或 IDNA 转换。
     *
     * @param name 去掉根点后为 1 至 253 字节，各标签为 1 至 63 字节，仅含字母、数字和内部连字符。
     * @return 规范化后的 DNS 参考身份。
     * @throws TlsIdentityException 主机名不符合规则，包括含通配符时。
     */
    public static func dns(name: String): TlsReferenceIdentity {
        TlsReferenceIdentity.Dns(canonicalDnsName(name, invalidReference))
    }

    /**
     * 将地址直接用作参考身份，无需名称解析。
     *
     * @param address 不含区域标识的 IP 地址。
     * @return 只与 IP 类型 SAN 比较的参考身份。
     */
    public static func ip(address: IPAddress): TlsReferenceIdentity {
        TlsReferenceIdentity.Ip(address)
    }

    /**
     * 生成用于比较的身份文本，直接构造的 DNS 项也会校验。
     *
     * @return 规范化 DNS 名或带 `ip:` 前缀的地址。
     * @throws TlsIdentityException DNS 名无效。
     */
    public prop text: String {
        get() {
            match (this) {
                case TlsReferenceIdentity.Dns(name) => canonicalDnsName(name, invalidReference)
                case TlsReferenceIdentity.Ip(address) => "ip:${address}"
            }
        }
    }
}

/**
 * 记录参考身份及首个匹配的 SAN，不代表证书链已获信任。
 */
public struct TlsIdentityEvidence {
    /**
     * 实际用于匹配的身份。
     *
     * @return 规范化名称或带 `ip:` 前缀的地址。
     */
    public let referenceIdentity: String
    /**
     * 命中参考身份的证书项。
     *
     * @return 规范化的 SAN 文本，保留匹配时使用的通配符。
     */
    public let matchedSubjectAlternativeName: String
    /**
     * 标识匹配是否依赖 DNS 通配符。
     *
     * @return 仅命中完整最左通配标签时为 `true`。
     */
    public let wildcard: Bool

    /**
     * 保存匹配结果，不重新校验身份。
     *
     * @param referenceIdentity 参与比较的参考身份。
     * @param matchedSubjectAlternativeName 命中的 SAN 文本。
     * @param wildcard 是否使用通配符匹配。
     */
    public init(referenceIdentity: String, matchedSubjectAlternativeName: String, wildcard: Bool) {
        this.referenceIdentity = referenceIdentity
        this.matchedSubjectAlternativeName = matchedSubjectAlternativeName
        this.wildcard = wildcard
    }
}

/**
 * 单张证书的不可变 SAN 集合。构造时校验全部 DNS 项，匹配时不回退到证书通用名。
 */
public class TlsSubjectAltNames {
    private let dnsNames: Array<String>
    private let ipAddresses: Array<IPAddress>

    /**
     * 规范化 DNS 名并复制 IP 列表。两类合计最多 256 项。
     *
     * @param dnsNames 证书中的 ASCII 名称，可用 `*.` 匹配一个最左标签，后缀至少两个标签。
     * @param ipAddresses 证书中的 IP 地址。
     * @throws TlsIdentityException 条目总数超限或任一 DNS 项无效。
     */
    public init(dnsNames: Array<String>, ipAddresses: Array<IPAddress>) {
        if (dnsNames.size + ipAddresses.size > TlsMaximumSubjectAltNames) {
            throw TlsIdentityException(
                TlsIdentityErrorCode.TooManySubjectAlternativeNames,
                "certificate exceeds the subjectAltName identity limit")
        }
        let canonical = Array<String>(dnsNames.size, {index => canonicalDnsSan(dnsNames[index])})
        this.dnsNames = canonical
        this.ipAddresses = ipAddresses.clone()
    }

    /**
     * 按输入顺序列出 DNS 身份。
     *
     * @return 规范化名称数组的独立副本。
     */
    public func dnsSubjectAlternativeNames(): Array<String> { dnsNames.clone() }

    /**
     * 按输入顺序列出 IP 身份。
     *
     * @return IP 地址数组的独立副本。
     */
    public func ipSubjectAlternativeNames(): Array<IPAddress> { ipAddresses.clone() }

    /**
     * 在同类 SAN 中依次匹配。`*.example.test` 只覆盖一层子域，不匹配根域或多层子域。
     *
     * @param reference 待核验的 DNS 名或 IP 地址。
     * @return 首个匹配项及其通配符使用情况。
     * @throws TlsIdentityException 参考名称无效或同类 SAN 均不匹配。
     */
    public func verify(reference: TlsReferenceIdentity): TlsIdentityEvidence {
        match (reference) {
            /* A reference is canonicalised here as well, because the enum case
             * is constructible; matching never depends on the caller's spelling. */
            case TlsReferenceIdentity.Dns(name) =>
                verifyDns(canonicalDnsName(name, invalidReference))
            case TlsReferenceIdentity.Ip(address) => verifyIp(address)
        }
    }

    private func verifyDns(reference: String): TlsIdentityEvidence {
        for (pattern in dnsNames) {
            if (dnsPatternMatches(pattern, reference)) {
                return TlsIdentityEvidence(reference, pattern, pattern.startsWith("*."))
            }
        }
        throw TlsIdentityException(
            TlsIdentityErrorCode.NoMatchingDnsSan,
            "reference DNS identity does not match any DNS subjectAltName")
    }

    private func verifyIp(reference: IPAddress): TlsIdentityEvidence {
        for (candidate in ipAddresses) {
            if (candidate == reference) {
                return TlsIdentityEvidence("ip:${reference}", "ip:${candidate}", false)
            }
        }
        throw TlsIdentityException(
            TlsIdentityErrorCode.NoMatchingIpSan,
            "reference IP identity does not match any IP subjectAltName")
    }
}

/* A certificate DNS SAN is either an A-label set or one whole left wildcard. */
private func canonicalDnsSan(value: String): String {
    let canonical = asciiLower(value)
    if (canonical.startsWith("*.")) {
        let suffix = canonical[2..]
        let validated = try {
            canonicalDnsName(suffix, invalidSan)
        } catch (_: TlsIdentityException) {
            throw invalidSan()
        }
        if (validated.split(".").size < 2) {
            throw invalidSan()
        }
        return "*.${validated}"
    }
    if (canonical.contains("*")) { throw invalidSan() }
    try {
        canonicalDnsName(canonical, invalidSan)
    } catch (_: TlsIdentityException) {
        throw invalidSan()
    }
}

/*
 * Canonical ASCII host-name validation: 1..253 bytes, labels of 1..63 bytes
 * starting and ending with an ASCII letter or digit. A trailing root dot is
 * removed. Nothing is resolved and no IDNA conversion is attempted; an A-label
 * is accepted only when the caller wrote it.
 */
private func canonicalDnsName(value: String, failure: () -> TlsIdentityException): String {
    if (value.isEmpty()) { throw failure() }
    let withoutRoot = if (value.size > 1 && value.endsWith(".")) {
        value[..value.size - 1]
    } else {
        value
    }
    if (withoutRoot.isEmpty() || withoutRoot.size > 253 || withoutRoot.endsWith(".")) { throw failure() }
    let canonical = asciiLower(withoutRoot)
    for (label in canonical.split(".")) {
        if (!isDnsLabel(label)) { throw failure() }
    }
    canonical
}

private func isDnsLabel(label: String): Bool {
    if (label.isEmpty() || label.size > 63) { return false }
    if (!isAsciiAlphanumeric(label[0]) || !isAsciiAlphanumeric(label[label.size - 1])) { return false }
    for (i in 0..label.size) {
        if (label[i] != b'-' && !isAsciiAlphanumeric(label[i])) { return false }
    }
    true
}

/*
 * A wildcard covers exactly one additional left-most label: "*.example.org"
 * matches "api.example.org" and not "example.org" or "a.b.example.org".
 */
private func dnsPatternMatches(pattern: String, reference: String): Bool {
    if (!pattern.startsWith("*.")) { return pattern == reference }
    let suffix = pattern[2..]
    if (reference.split(".").size != suffix.split(".").size + 1) { return false }
    reference.endsWith(".${suffix}")
}

private func invalidSan(): TlsIdentityException {
    TlsIdentityException(
        TlsIdentityErrorCode.InvalidDnsSan,
        "DNS subjectAltName must be an ASCII A-label or a whole left-most wildcard")
}

private func invalidReference(): TlsIdentityException {
    TlsIdentityException(
        TlsIdentityErrorCode.InvalidReferenceDnsName,
        "reference DNS identity must be a canonical ASCII host name")
}
