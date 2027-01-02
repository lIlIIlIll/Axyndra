package oros.crypto

/**
 * 显式提供密码学随机字节；提供方可拒绝不支持的长度，失败时不自动改用其他来源。
 */
public interface SecureRandom {
    /**
     * 向所选提供方请求随机字节，失败沿用提供方的错误。
     *
     * @param size 要求的字节数，须在提供方支持的范围内。
     * @return 恰好包含所请求字节数的新数组。
     */
    func randomBytes(size: Int64): Array<Byte>
}

/**
 * 对完整输入计算 SHA-256 摘要，空输入也参与计算。
 */
public interface Sha256Digest {
    /**
     * 同步计算输入字节的 SHA-256。
     *
     * @param input 调用结束前不得修改的借用数组。
     * @return 独立持有的 32 字节摘要。
     */
    func sha256(input: Array<Byte>): Array<Byte>
}

/**
 * 为 RFC 6455 握手提供 SHA-1 和 Base64 组合变换，不用于认证或签名。
 */
public interface Sha1Base64Digest {
    /**
     * 对输入计算 SHA-1 后以 Base64 表示摘要。
     *
     * @param input 握手输入，长度须满足所选提供方的限制。
     * @return 握手使用的 Base64 文本。
     */
    func sha1Base64(input: Array<Byte>): String
}
