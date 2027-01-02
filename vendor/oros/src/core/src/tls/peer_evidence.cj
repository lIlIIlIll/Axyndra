package oros.tls

/**
 * 仅描述本次握手的对端证书证据，区分会话恢复、未出示证书和已验证证书。
 */
public enum TlsPeerEvidence {
    /**
     * 本次恢复了旧会话，不证明重新交换或验证了证书。
     */
    | Resumed
    /**
     * 对端没有提供证书，例如服务端接受匿名客户端。
     */
    | NoPeerCertificate
    /**
     * 本次已验证对端证书，携带提供方报告的证据快照。
     */
    | Verified(TlsVerifiedPeer)
}

/**
 * 提供方按接收顺序保存的证书快照，不等于构造出的信任路径。关闭引擎或会话后仍可读取。
 */
public class TlsVerifiedPeer {
    private let received: Array<TlsCertificate>
    /**
     * 证书验证时实际核对的身份，不是 SNI。
     *
     * @return 已核验的 DNS 名或 IP，验证客户端证书时为 `None`。
     */
    public let verifiedReferenceIdentity: ?String
    /**
     * 标识命中的公钥固定项，不表示证书链位置。
     *
     * @return 固定项配置列表中的零基下标，未命中时为 `None`。
     */
    public let matchedPinIndex: ?Int64

    /**
     * 复制证书数组，保留原顺序及重复项。验证结论由提供方负责。
     *
     * @param certificates 按接收顺序排列的非空证书序列，叶证书在首位。
     * @param reference 已核验的非空身份，默认 `None`。
     * @param matchedPinIndex 命中的非负固定项下标，默认 `None`。
     * @throws IllegalArgumentException 序列为空、指定空身份或下标为负。
     */
    public init(certificates: Array<TlsCertificate>, reference!: ?String = None, matchedPinIndex!: ?Int64 = None) {
        if (certificates.isEmpty() || reference == Some("")) {
            throw IllegalArgumentException("Invalid verified peer evidence")
        }
        if (let Some(index) <- matchedPinIndex && index < 0) {
            throw IllegalArgumentException("Negative matched TLS pin index")
        }
        received = certificates.clone()
        verifiedReferenceIdentity = reference
        this.matchedPinIndex = matchedPinIndex
    }

    /**
     * 统计收到的证书，重复项分别计数。
     *
     * @return 快照中的证书张数。
     */
    public prop size: Int64 { get() { received.size } }
    /**
     * 按接收顺序读取证书。
     *
     * @param index 从 0 开始的下标，0 对应叶证书。
     * @return 该位置的不可变证书。
     * @throws IndexOutOfBoundsException 下标为负或不小于 `size`。
     */
    public operator func [](index: Int64): TlsCertificate { received[index] }
}

/**
 * 可在握手成功后、关闭前查询对端证据的引擎能力。
 */
public interface TlsPeerEvidenceReporting {
    /**
     * 读取本次握手的证据，不推进引擎、不调用应用服务、不执行 I/O。
     *
     * @return 会话恢复、未收到证书或已验证证书的完整证据。
     * @throws TlsException 握手状态不允许查询或无法提取完整证据。
     */
    func peerEvidence(): TlsPeerEvidence
}
