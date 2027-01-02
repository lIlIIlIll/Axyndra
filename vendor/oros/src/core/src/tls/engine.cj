/*
 * Provider-neutral TLS state machine boundary and negotiated-handshake facts.
 *
 * Adapted from the engine interface, step vocabulary and error taxonomy of
 * Wirestack `src/internal/tls_engine/engine.cj` and `src/tls_contract.cj` at
 * commit d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; see
 * THIRD_PARTY_NOTICES.md and docs/oros/wirestack-intake.md).
 *
 * Changed for Oros: the package is `oros.tls`; no `foreign` declaration, no
 * provider handle and no native archive appear here, so this contract compiles
 * and links without any TLS provider. Wirestack's `NetworkException` base is
 * replaced by `oros.io.IOException`, which is what every Oros caller already
 * observes, and the TLS error code is carried in a separate field so the
 * underlying I/O kind and progress are never replaced. The step vocabulary,
 * the "no progress is a failure" rule and the byte-oriented external-I/O
 * machine are the upstream ones.
 *
 * Nothing here does I/O: an engine is stepped by its owner, and every step is
 * a pure function of the bytes already fed.
 */

package oros.tls

import oros.bytes.ByteView
import oros.io.{IOErrorKind, IOException, IOFailureReason, IOOptions}
import oros.time.Clock
import std.deriving.Derive

/**
 * 握手的一步结果。遇到私钥请求或 SNI 选择时，先通过相应接口处理，再推进握手。
 */
public enum TlsHandshakeStep {
    /**
     * 握手已完成，交付会话前仍需排空待发密文。
     */
    | Complete
    /**
     * 握手需要更多对端密文。
     */
    | WantRead
    /**
     * 需要先送出引擎产生的握手密文。
     */
    | WantWrite
    /**
     * 暂停握手，等待外部签名或拒绝。
     */
    | NeedSignature
    /**
     * 暂停握手，等待外部原始 RSA 解密或拒绝。
     */
    | NeedDecryption
    /**
     * 暂停握手，等待按当前 ClientHello 选择服务端上下文。
     */
    | NeedServerSelection
}

/**
 * 单次明文读取的结果，区分数据、传输需求和有序结束。
 */
public enum TlsPlaintextRead {
    /**
     * 已写入目标数组的明文字节数。
     */
    | Data(Int64)
    /**
     * 需要补充密文才能继续解出明文。
     */
    | WantRead
    /**
     * 读取前需先排空待发密文。
     */
    | WantWrite
    /**
     * 收到对端 `close_notify`，应用读已到达 EOF。
     */
    | PeerClosed
}

/**
 * 单次明文写入的结果，按引擎接受的前缀计算进度。
 */
public enum TlsPlaintextWrite {
    /**
     * 已接受的源明文字节数，不代表密文已发送。
     */
    | Consumed(Int64)
    /**
     * 写入需要先接收对端密文。
     */
    | WantRead
    /**
     * 需要先排空待发密文再继续写入。
     */
    | WantWrite
    /**
     * 写完之前收到对端 `close_notify`。
     */
    | PeerClosed
}

/**
 * TLS 有序关闭的单步结果，不表示底层传输已退役。
 */
public enum TlsShutdownStep {
    /**
     * 已发送本端并收到对端的 `close_notify`。
     */
    | Complete
    /**
     * 本端 `close_notify` 已排队，仍需发送密文。
     */
    | Sent
    /**
     * 关闭握手需要继续接收密文。
     */
    | WantRead
    /**
     * 关闭握手需要先排空待发密文。
     */
    | WantWrite
}

/**
 * 与提供方原生编号无关的 TLS 失败分类。
 */
@Derive[Equatable, ToString]
public enum TlsErrorCode {
    /**
     * 操作或消息违反 TLS 协议状态约束。
     */
    | ProtocolViolation
    /**
     * 对端提出或所选协议版本不受支持。
     */
    | UnsupportedVersion
    /**
     * 双方没有可共同使用的密码套件。
     */
    | NoSharedCipher
    /**
     * 未能选出策略要求的共同应用协议。
     */
    | NoSharedAlpn
    /**
     * 对端证书未通过信任验证。
     */
    | CertificateUntrusted
    /**
     * 对端证书与待验证身份不符。
     */
    | IdentityMismatch
    /**
     * 证书已超过有效期。
     */
    | CertificateExpired
    /**
     * 证书已被吊销。
     */
    | CertificateRevoked
    /**
     * 服务端要求客户端出示证书。
     */
    | ClientCertificateRequired
    /**
     * 握手达到截止时间。
     */
    | HandshakeTimeout
    /**
     * 握手被取消。
     */
    | HandshakeCancelled
    /**
     * 对端发来导致操作失败的 TLS 告警。
     */
    | PeerAlert
    /**
     * TLS 仍需要记录时传输已结束，未收到对端的 `close_notify`。
     */
    | PeerClosedWithoutCloseNotify
    /**
     * 收到无效 TLS 记录。
     */
    | InvalidRecord
    /**
     * 记录完整性校验失败。
     */
    | BadMac
    /**
     * TLS 会话处理失败。
     */
    | SessionFailure
    /**
     * 提供方执行操作失败。
     */
    | ProviderFailure
    /**
     * 配置或凭据与所选提供方不匹配。
     */
    | ProviderMismatch
    /**
     * 提供方不支持请求的能力。
     */
    | UnsupportedCapability
    /**
     * 连接或资源已关闭，拒绝当前操作。
     */
    | Closed
    /**
     * 引擎或传输在应当推进时没有产生进度。
     */
    | NoProgress
    /**
     * 传输在 TLS 操作完成前意外结束。
     */
    | UnexpectedTransportEof
    /**
     * 私钥操作失败，包括外部服务拒绝或返回无效结果。
     */
    | PrivateKeyFailure
}

/**
 * 在 I/O 失败种类和已传输进度之外记录 TLS 分类及提供方诊断。下层原生状态保留在原因异常中。
 */
public class TlsException <: IOException {
    /**
     * 对应本次失败的 TLS 分类。
     *
     * @return 独立于共享 I/O 错误种类的错误码。
     */
    public let tlsCode: TlsErrorCode
    /**
     * 证书验证的提供方诊断。
     *
     * @return 验证代码，未报告时为 `None`。
     */
    public let verificationCode: ?Int64
    /**
     * 对端发出的 TLS 告警。
     *
     * @return 告警编号，未报告时为 `None`。
     */
    public let peerAlert: ?Int32

    /**
     * TLS 提供方报告的状态，不替换下层 I/O 状态。
     *
     * @return 提供方数值状态，默认 0。
     */
    public let providerStatus: Int32

    /**
     * 按 TLS 分类确定 I/O 错误种类，并保留本层进度与下层原因。
     *
     * @param code TLS 失败分类。
     * @param message 具体失败说明。
     * @param transferred 已传输的本层字节数，默认 0。
     * @param providerStatus 提供方状态，默认 0。
     * @param verificationCode 可选证书验证代码，默认 `None`。
     * @param peerAlert 可选对端告警编号，默认 `None`。
     * @param causes 下层异常，默认空数组。
     */
    public init(code: TlsErrorCode, message: String, transferred!: Int64 = 0,
        providerStatus!: Int32 = 0, verificationCode!: ?Int64 = None,
        peerAlert!: ?Int32 = None, causes!: Array<Exception> = []) {
        super(tlsKind(code), message, transferred: transferred, causes: causes)
        this.tlsCode = code
        this.providerStatus = providerStatus
        this.verificationCode = verificationCode
        this.peerAlert = peerAlert
    }

    // An owned close can retire the application read without changing the TLS error identity.
    internal init(reason: IOFailureReason) {
        super(IOErrorKind.Closed, 0, reason)
        tlsCode = TlsErrorCode.Closed
        providerStatus = 0
        verificationCode = None
        peerAlert = None
    }

    /**
     * 标识 TLS 操作异常。
     *
     * @return 类名 `TlsException`。
     */
    protected override func getClassName(): String { "TlsException" }
}

/* TLS classification mapped onto the shared I/O kind; never the reverse. */
func tlsKind(code: TlsErrorCode): IOErrorKind {
    match (code) {
        case TlsErrorCode.HandshakeCancelled => IOErrorKind.Cancelled
        case TlsErrorCode.HandshakeTimeout => IOErrorKind.TimedOut
        case TlsErrorCode.Closed => IOErrorKind.Closed
        case TlsErrorCode.PeerClosedWithoutCloseNotify => IOErrorKind.UnexpectedEof
        case TlsErrorCode.UnexpectedTransportEof => IOErrorKind.UnexpectedEof
        case TlsErrorCode.ProtocolViolation => IOErrorKind.InvalidData
        case TlsErrorCode.InvalidRecord => IOErrorKind.InvalidData
        case TlsErrorCode.BadMac => IOErrorKind.InvalidData
        case TlsErrorCode.CertificateUntrusted => IOErrorKind.InvalidData
        case TlsErrorCode.IdentityMismatch => IOErrorKind.InvalidData
        case TlsErrorCode.CertificateExpired => IOErrorKind.InvalidData
        case TlsErrorCode.CertificateRevoked => IOErrorKind.InvalidData
        case TlsErrorCode.ClientCertificateRequired => IOErrorKind.InvalidData
        case TlsErrorCode.NoSharedAlpn => IOErrorKind.InvalidData
        case TlsErrorCode.NoSharedCipher => IOErrorKind.InvalidData
        case TlsErrorCode.UnsupportedVersion => IOErrorKind.InvalidData
        case TlsErrorCode.UnsupportedCapability => IOErrorKind.Other
        case TlsErrorCode.ProviderMismatch => IOErrorKind.Other
        case TlsErrorCode.NoProgress => IOErrorKind.Faulted
        case TlsErrorCode.ProviderFailure => IOErrorKind.Faulted
        case TlsErrorCode.PrivateKeyFailure => IOErrorKind.Faulted
        case TlsErrorCode.SessionFailure => IOErrorKind.InvalidData
        case TlsErrorCode.PeerAlert => IOErrorKind.Other
    }
}

/**
 * 握手协商结果的不可变快照。释放引擎后仍可读取，不能用独立 SAN 匹配改写提供方的验证结论。
 */
public class TlsHandshakeInfo {
    /**
     * 双方协商使用的 TLS 版本。
     *
     * @return 本连接的协议版本。
     */
    public let version: TlsVersion
    /**
     * 握手选中的密码套件。
     *
     * @return 非空套件名。
     */
    public let cipherSuite: String
    /**
     * ALPN 协商结果。
     *
     * @return 选中的协议名，未选中时为 `None`。
     */
    public let negotiatedAlpn: ?String
    /**
     * 标识本次是否复用了已有会话。
     *
     * @return 恢复会话时为 `true`，不证明本次重新交换证书。
     */
    public let resumed: Bool
    /**
     * 记录执行握手的提供方。
     *
     * @return 提供方构建与能力清单。
     */
    public let provider: TlsProviderManifest
    /**
     * 握手中请求的服务端名称。
     *
     * @return SNI 名称，未报告时为 `None`。
     */
    public let requestedServerName: ?String
    /**
     * 提供方实际验证的参考身份，不从 SNI 推断。
     *
     * @return 身份文本，未报告时为 `None`。
     */
    public let verifiedReferenceIdentity: ?String

    /**
     * 保存提供方报告的协商结果。
     *
     * @param version 协商版本。
     * @param cipherSuite 非空密码套件名。
     * @param negotiatedAlpn 选中的应用协议，未选中时为 `None`。
     * @param resumed 是否恢复会话。
     * @param provider 执行握手的提供方清单。
     * @param requestedServerName 请求的 SNI，默认 `None`。
     * @param verifiedReferenceIdentity 实际验证的身份，默认 `None`。
     * @throws IllegalArgumentException 密码套件名为空。
     */
    public init(version: TlsVersion, cipherSuite: String, negotiatedAlpn: ?String,
        resumed: Bool, provider: TlsProviderManifest, requestedServerName!: ?String = None,
        verifiedReferenceIdentity!: ?String = None) {
        if (cipherSuite.isEmpty()) {
            throw IllegalArgumentException("a negotiated TLS cipher suite must not be empty")
        }
        this.version = version
        this.cipherSuite = cipherSuite
        this.negotiatedAlpn = negotiatedAlpn
        this.resumed = resumed
        this.provider = provider
        this.requestedServerName = requestedServerName
        this.verifiedReferenceIdentity = verifiedReferenceIdentity
    }
}

/**
 * 可在握手完成后报告协商结果的引擎能力。
 */
public interface TlsHandshakeReporting {
    /**
     * 读取本次握手结果，不要求复制对端证书。
     *
     * @return 脱离引擎生命周期的协商快照。
     */
    func handshakeInfo(): TlsHandshakeInfo
}

/**
 * 处理 `NeedSignature` 的可选引擎接口。所有者须将签名服务异常转换为拒绝，不能让异常跨越原生边界。
 */
public interface TlsExternalSigningEngine {
    /**
     * 查询当前签名请求选用的方案。
     *
     * @return 协商选中的签名算法。
     */
    func pendingSignatureAlgorithm(): TlsSignatureAlgorithm
    /**
     * 复制当前请求的确切待签数据。
     *
     * @return 调用方拥有的 1 至 65536 字节输入副本。
     */
    func pendingSignatureInput(): Array<Byte>
    /**
     * 提交当前签名。若抛出异常，请求必须保持未接受，以便调用 `failSignature`。
     *
     * @param signature 外部服务产生的 1 至 16384 字节签名。
     * @throws TlsException 提供方拒绝提交。
     */
    func completeSignature(signature: Array<Byte>): Unit
    /**
     * 拒绝当前尚未接受的签名请求。
     */
    func failSignature(): Unit
}

/**
 * 处理 `NeedDecryption` 的可选引擎接口，仅支持原始 RSA 私钥操作。
 */
public interface TlsExternalDecryptingEngine {
    /**
     * 复制当前请求的 RSA 密文。
     *
     * @return 调用方拥有的 1 至 1024 字节密文副本。
     */
    func pendingDecryptionCiphertext(): Array<Byte>
    /**
     * 同步消费或复制解密块，返回后调用方立即覆盖数组。抛错时保留请求供 `failDecryption` 拒绝。
     *
     * @param block 与密文等长、尚未去除填充的模数块。
     * @throws TlsException 提供方拒绝提交。
     */
    func completeDecryption(block: Array<Byte>): Unit
    /**
     * 拒绝当前尚未接受的解密请求。
     */
    func failDecryption(): Unit
}

/**
 * 提供当前引擎安装的外部凭据，包括通过 SNI 选择的凭据。
 */
public interface TlsBoundExternalKeyEngine {
    /**
     * 仅在私钥请求待决期间查询已安装的绑定。
     *
     * @return 外部密钥绑定，未安装时为 `None`。
     */
    func pendingExternalKey(): ?TlsExternalKey
}

/**
 * 处理 `NeedServerSelection` 的可选服务端引擎接口。
 */
public interface TlsServerNameSelectingEngine {
    /**
     * 用创建时的路由表解析当前 ClientHello，不允许另传名称或回退上下文。
     *
     * @throws TlsException 提供方无法完成上下文选择。
     */
    func selectServerContext(): Unit
}

/**
 * 由所有者串行驱动的同步非阻塞 TLS 引擎。引擎不执行传输 I/O，所有者按步骤结果送入或排出密文；应有进度时停滞视为失败。
 */
public interface TlsEngine <: Resource {
    /**
     * 使用已有输入推进一步握手。
     *
     * @return 完成状态或继续所需的传输、私钥或路由操作。
     * @throws TlsException 握手或验证失败。
     */
    func handshakeStep(): TlsHandshakeStep
    /**
     * 查询已产生但尚未取走的输出量。
     *
     * @return 待排出的密文字节数。
     */
    func pendingCiphertext(): Int64
    /**
     * 取走待发送的密文，最多填满目标数组。
     *
     * @param destination 接收密文的可写数组。
     * @return 从数组开头写入的密文字节数。
     */
    func drainCiphertext(destination: Array<Byte>): Int64
    /**
     * 将收到的传输数据交给引擎，保留未接受的后缀供后续提交。
     *
     * @param source 本次借用的密文视图。
     * @return 引擎接受的密文前缀字节数。
     */
    func feedCiphertext(source: ByteView): Int64
    /**
     * 尝试解出一次应用数据。
     *
     * @param destination 从下标 0 开始接收明文的数组。
     * @return 明文进度、传输需求或对端有序结束。
     * @throws TlsException 记录处理失败。
     */
    func readPlaintext(destination: Array<Byte>): TlsPlaintextRead
    /**
     * 尝试接受应用数据，不等待密文送达。
     *
     * @param source 本次借用的明文视图。
     * @return 已接受的明文进度、传输需求或对端有序结束。
     * @throws TlsException 明文写入失败。
     */
    func writePlaintext(source: ByteView): TlsPlaintextWrite
    /**
     * 推进一步双向关闭握手。
     *
     * @return 关闭进度或下一步所需的传输操作。
     * @throws TlsException 关闭握手失败。
     */
    func shutdownStep(): TlsShutdownStep
    /**
     * 释放引擎资源，不代替关闭握手或底层传输的终结。
     */
    func close(): Unit
}

/* ---- shared step helpers ---- */

/* Every engine step must make progress; a stall is a fault, not a retry hint. */
func tlsNoProgress(what: String): TlsException {
    TlsException(TlsErrorCode.NoProgress, "TLS engine reported no progress during ${what}")
}

/* A caller stop is reported before any new provider or transport call. */
func checkTlsOptions(options: IOOptions, clock: Clock): Unit {
    options.checkActive(clock)
}
