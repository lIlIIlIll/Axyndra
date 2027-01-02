/*
 * Linux DNS transaction identifiers for `oros.net.DnsClient`.
 *
 * `oros.net` has no platform entropy of its own: a pure consumer cannot query
 * DNS until it selects a provider. This class is that selection for Linux and
 * is the only place the client's identifier source touches the operating
 * system. It reads two bytes from `/dev/urandom` per identifier and fails the
 * query when the device cannot supply them, so a predictable fallback never
 * exists. Importing this package starts no thread and opens no descriptor.
 */
package oros_linux.net

import oros.binary.getU16BE
import oros.bytes.ByteView
import oros.crypto.SecureRandom
import oros.net.DnsTransactionIds
import std.fs.{File, OpenMode}

/**
 * 为 DNS 查询提供随机的 16 位事务标识。每次请求独立打开、读取并关闭设备，不使用可预测的后备值。
 */
public class LinuxDnsTransactionIds <: DnsTransactionIds {
    /**
     * 指定生成事务标识时读取的设备。
     *
     * @return 构造时选定的绝对路径。
     */
    public let path: String
    private let entropy: SecureRandom

    /**
     * 检查设备路径，首次生成标识时才打开设备。
     *
     * @param path 可信随机源的绝对路径，默认 `/dev/urandom`。
     * @throws IllegalArgumentException 路径为空、非绝对、超过 4096 字节或含 NUL。
     */
    public init(path!: String = "/dev/urandom") {
        if (path.isEmpty() || path.size > 4096 || !path.startsWith("/") || path.contains("\u{0}")) {
            throw IllegalArgumentException("DNS entropy path must be absolute and bounded")
        }
        this.path = path
        entropy = LinuxSecureRandom(path)
    }

    /**
     * 从设备同步读取两个字节，按大端顺序组装标识。
     *
     * @return 本次生成的无符号 16 位事务标识，不保证唯一。
     * @throws IllegalStateException 设备返回不足两个字节。
     * @throws Exception 打开、读取或关闭随机源失败，原异常向外传播。
     */
    public func next(): UInt16 {
        getU16BE(ByteView(entropy.randomBytes(2)), 0)
    }
}

/**
 * 从 Linux 内核随机源同步读取小块随机数据，不在两次调用之间保留打开的文件。
 */
public class LinuxSecureRandom <: SecureRandom {
    private let path: String

    /**
     * 选用 `/dev/urandom`，构造时不打开设备。
     */
    public init() { this("/dev/urandom") }

    // Only the existing DNS device selection may substitute a path.
    internal init(path: String) { this.path = path }

    /**
     * 一次读取全部所需字节，短读失败且不交付部分数据。
     *
     * @param size 字节数，范围为 0 至 256；零长度不访问设备。
     * @return 调用方独占的等长随机字节数组。
     * @throws IllegalArgumentException 请求长度越界。
     * @throws IllegalStateException 设备返回的字节数不足。
     * @throws Exception 设备打开、读取或关闭失败，原异常向外传播。
     */
    public func randomBytes(size: Int64): Array<Byte> {
        if (size < 0 || size > 256) { throw IllegalArgumentException("entropy request must be 0..256 bytes") }
        let bytes = Array<Byte>(size, repeat: 0u8)
        if (size == 0) { return bytes }
        let source = File(path, OpenMode.Read)
        try {
            if (source.read(bytes) != size) {
                throw IllegalStateException("entropy source returned an incomplete value")
            }
            bytes
        } finally {
            source.close()
        }
    }
}
