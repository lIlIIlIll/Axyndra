/* DNS client policy, error and result types adapted from Wirestack d496a242,
 * src/net/dns_client.cj (Apache-2.0). */
package oros.net

import oros.io.{IOErrorKind, IOException}
import oros.time.MonotonicInstant
import std.collection.ArrayList
import std.net.{IPAddress, IPSocketAddress}

/* Maximum message bytes the client will send or accept. */
private const DnsClientMaximumMessage: Int64 = 65535
/* Port every nameserver is contacted on. */
private const DnsClientServerPort: UInt16 = 53

/**
 * 为真实网络查询提供不可预测的 16 位 DNS 事务号。核心包无默认源；仅不访问真实服务器的测试可用确定序列。
 */
public interface DnsTransactionIds {
    /**
     * 为下一次 DNS 交换生成事务号。
     *
     * @return 用于核对请求和响应的 16 位无符号标识。
     */
    func next(): UInt16
}

/**
 * DNS 操作失败的原因，区别于映射后的 I/O 类别。
 */
public enum DnsResolveReason {
    /**
     * 名称不存在，对应 NXDOMAIN。
     */
    | NameNotFound
    /**
     * 没有所需类型或地址族的数据。
     */
    | NoData
    /**
     * 暂时不可用，例如接纳队列已满或服务器报告临时失败。
     */
    | TemporaryFailure
    /**
     * 名称或请求类型超出编码范围。
     */
    | InvalidName
    /**
     * 查询被取消。
     */
    | Cancelled
    /**
     * 查询期限或尝试期限已到。
     */
    | TimedOut
    /**
     * 解析器已停止接纳。
     */
    | Closed
    /**
     * 配置、传输或响应一致性检查发生故障。
     */
    | SystemFailure
}

/**
 * 保留 DNS 原因分类和当前失败尝试的地址事实，不从前一次尝试推断端点。
 */
public class DnsError <: IOException {
    /**
     * 为解析失败提供细分原因。
     *
     * @return 独立于通用 I/O 类别的 DNS 分类。
     */
    public let reason: DnsResolveReason
    /**
     * 失败交换尝试访问的名称服务器。
     *
     * @return 本地校验、负缓存命中或交换前停止时为 None。
     */
    public let nameserver: ?IPSocketAddress
    /**
     * 失败传输的本地端点。
     *
     * @return 本次 UDP 绑定地址（可为通配地址）或 TCP 本地地址，未取得时为 None。
     */
    public let localAddress: ?IPSocketAddress
    private let cachedValue: Bool
    // Only set when the DNS layer actually observed this deadline expire.
    let expiredDeadline: ?MonotonicInstant

    internal init(reason: DnsResolveReason, message: String, nameserver!: ?IPSocketAddress = None<IPSocketAddress>,
        cached!: Bool = false, causes!: Array<Exception> = [], expiredDeadline!: ?MonotonicInstant = None) {
        super(dnsReasonKind(reason), message, causes: causes)
        this.reason = reason
        this.nameserver = nameserver
        this.cachedValue = cached
        this.expiredDeadline = expiredDeadline
        localAddress = None
    }

    internal init(reason: DnsResolveReason, server: IPSocketAddress, local: ?IPSocketAddress,
        cause: IOException, expired: ?MonotonicInstant) {
        super(dnsReasonKind(reason), "DNS transport failed before a valid response was received", causes: [cause])
        this.reason = reason
        nameserver = Some(server)
        localAddress = local
        cachedValue = false
        expiredDeadline = expired
    }

    /**
     * 区分缓存的否定答案与实时故障。
     *
     * @return 仅负缓存命中时为真。
     */
    public prop servedFromCache: Bool { get() { cachedValue } }
}

/* One retained answer: positive addresses or a negative kind. */
internal enum DnsCacheValue {
    | Positive(Array<IPAddress>, String)
    | Negative(DnsResolveReason)
}

internal class DnsCacheEntry {
    let generation: Int64
    let name: String
    let typeCode: Int64
    /* Name-wide NXDOMAIN entries ignore the record type. */
    let nameWide: Bool
    let value: DnsCacheValue
    let expiresAt: MonotonicInstant
    let aliases: Array<String>

    init(generation: Int64, name: String, typeCode: Int64, nameWide: Bool,
        value: DnsCacheValue, expiresAt: MonotonicInstant, aliases!: Array<String> = []) {
        this.generation = generation
        this.name = name
        this.typeCode = typeCode
        this.nameWide = nameWide
        this.value = value
        this.expiresAt = expiresAt
        this.aliases = aliases
    }
}

/**
 * 不可变的 DNS 客户端策略，创建时校验限额并快照服务器列表。
 */
public struct DnsClientConfig {
    /* Up to eight nameservers with nonzero numeric ports, in attempt order. */
    private let servers: Array<IPSocketAddress>
    /**
     * 按访问顺序复制名称服务器列表。
     *
     * @return 至多 8 个端点组成的独立数组。
     */
    public prop nameservers: Array<IPSocketAddress> { get() { servers.clone() } }
    internal prop count: Int64 { get() { servers.size } }
    internal func serverAt(index: Int64): IPSocketAddress { servers[index] }
    /**
     * 搜索扩展及缓存标识所用的策略。
     *
     * @return 搜索后缀和 ndots 的不可变快照。
     */
    public let namePolicy: DnsNamePolicy
    /**
     * 单次逻辑查询的总预算。
     *
     * @return 覆盖重试和两个地址族的正时长。
     */
    public let queryTimeout: Duration
    /**
     * 遍历整份服务器列表的轮数。
     *
     * @return 1 至 4 轮。
     */
    public let attempts: Int64
    /**
     * 正负答案共享的缓存容量。
     *
     * @return 可保留的条目数，零表示禁用。
     */
    public let cacheCapacity: Int64
    /**
     * 为所有缓存条目限制 TTL。
     *
     * @return 允许保留的最长时长。
     */
    public let maximumCacheTtl: Duration
    /**
     * 同时限制单次响应解析和 UDP 接收缓冲区。
     *
     * @return 最大消息字节数。
     */
    public let maximumMessageBytes: Int64

    /**
     * 指定有界查询策略；保留服务器顺序和重复项，将数值区域为零的 IPv6 地址规范化为无区域地址。
     *
     * @param nameservers 至多 8 个非零端口的服务器，默认为空。
     * @param namePolicy 名称扩展策略，默认无搜索后缀且 ndots 为 1。
     * @param queryTimeout 查询总时长，大于零且不超过 300 秒，默认 5 秒。
     * @param attempts 遍历服务器列表 1 至 4 轮，默认 2。
     * @param cacheCapacity 0 至 4096 个缓存条目，默认 256，零禁用。
     * @param maximumCacheTtl 缓存时长上限 0 至 86400 秒，默认 300 秒。
     * @param maximumMessageBytes 每条消息 512 至 65535 字节，默认 65535。
     * @throws IllegalArgumentException 任一限额越界或服务器端口为零。
     */
    public init(nameservers!: Array<IPSocketAddress> = Array<IPSocketAddress>(),
        namePolicy!: DnsNamePolicy = DnsNamePolicy(),
        queryTimeout!: Duration = 5 * Duration.second,
        attempts!: Int64 = 2,
        cacheCapacity!: Int64 = 256,
        maximumCacheTtl!: Duration = 300 * Duration.second,
        maximumMessageBytes!: Int64 = DnsClientMaximumMessage) {
        if (nameservers.size > 8 || queryTimeout <= Duration.Zero || queryTimeout > 300 * Duration.second ||
            attempts < 1 || attempts > 4 || cacheCapacity < 0 || cacheCapacity > 4096 ||
            maximumCacheTtl < Duration.Zero || maximumCacheTtl > 86400 * Duration.second ||
            maximumMessageBytes < 512 || maximumMessageBytes > DnsClientMaximumMessage) {
            throw IllegalArgumentException("DNS client settings exceed their bounds")
        }
        this.servers = Array<IPSocketAddress>(nameservers.size, { index =>
            let server = nameservers[index]
            if (server.port == 0) { throw IllegalArgumentException("DNS server port must be nonzero") }
            // Preserve ordering and retries; use the same scope identity as DNS policy.
            let address = canonicalDnsPolicyAddress(server.address)
            if (address == server.address) { server } else { IPSocketAddress(address, server.port) }
        })
        this.namePolicy = namePolicy
        this.queryTimeout = queryTimeout
        this.attempts = attempts
        this.cacheCapacity = cacheCapacity
        this.maximumCacheTtl = maximumCacheTtl
        this.maximumMessageBytes = maximumMessageBytes
    }

    /**
     * 按文件顺序选取最多 8 个不同的有效 nameserver，端口固定为 53。缺失、不可读、非常规、读取中变化、超过 1 MiB 或 4096 个换行符、非 UTF-8 的文件视为未配置服务器。
     *
     * @param path 可信配置文件的绝对路径，默认 /etc/resolv.conf。
     * @param namePolicy 搜索策略，默认从同一路径读取。
     * @return 服务器和搜索策略来自指定来源，其余字段使用默认值的配置。
     * @throws IllegalArgumentException 路径不是绝对路径、包含 NUL 或超过 4096 字节。
     */
    public static func fromResolvConf(path!: String = "/etc/resolv.conf",
        namePolicy!: DnsNamePolicy = DnsNamePolicy.fromResolvConf(path: path)): DnsClientConfig {
        checkDnsPolicyPath(path, "resolv.conf")
        let servers = ArrayList<IPSocketAddress>()
        for (line in readDnsPolicyText(path).split("\n")) {
            let fields = splitDnsPolicyFields(line)
            if (fields.isEmpty() || fields[0] != "nameserver" || fields.size < 2) { continue }
            if (servers.size >= 8) { break }
            let address = match (IPAddress.tryParse(fields[1])) {
                case Some(value) => canonicalDnsPolicyAddress(value)
                case None => continue
            }
            let endpoint = IPSocketAddress(address, DnsClientServerPort)
            if (!servers.contains(endpoint)) { servers.add(endpoint) }
        }
        DnsClientConfig(nameservers: servers.toArray(), namePolicy: namePolicy)
    }
}

/**
 * 一次成功的地址查询结果，可区分数字地址、缓存和实际网络应答。
 */
public struct DnsLookupResult {
    /**
     * 保留本次查询的地址次序。
     *
     * @return 去重的结果数组，修改不更新缓存。
     */
    public let addresses: Array<IPAddress>
    /**
     * 标明别名解析的最终目标。
     *
     * @return CNAME 链终点或数字地址的文本。
     */
    public let canonicalHost: String
    /**
     * 记录已知的最早到期时间。
     *
     * @return 客户端单调时钟上的绝对时刻，无过期信息时为 None。
     */
    public let expiresAt: ?MonotonicInstant
    /**
     * 标明地址查询是否完全来自缓存。
     *
     * @return 仅缓存提供全部所用结果时为真，数字地址为假。
     */
    public let servedFromCache: Bool
    /**
     * 标明 UDP 截断后的重试。
     *
     * @return 至少一个成功的地址族结果使用 TCP 时为真。
     */
    public let usedTcpFallback: Bool
    /**
     * 记录实际提供地址答案的名称服务器。
     *
     * @return 无实时地址应答时为 None。
     */
    public let nameserver: ?IPSocketAddress

    internal init(addresses: Array<IPAddress>, canonicalHost: String,
        expiresAt!: ?MonotonicInstant = None<MonotonicInstant>, servedFromCache!: Bool = false,
        usedTcpFallback!: Bool = false, nameserver!: ?IPSocketAddress = None<IPSocketAddress>) {
        this.addresses = addresses
        this.canonicalHost = canonicalHost
        this.expiresAt = expiresAt
        this.servedFromCache = servedFromCache
        this.usedTcpFallback = usedTcpFallback
        this.nameserver = nameserver
    }
}


/* One validated exchange plus the peer that answered it. */
internal struct DnsWireExchange {
    let summary: DnsMessageSummary
    let peer: ?IPSocketAddress
    let framed: Bool

    init(summary: DnsMessageSummary, peer: ?IPSocketAddress, framed!: Bool = false) {
        this.summary = summary
        this.peer = peer
        this.framed = framed
    }
}

/* The three shapes one answer section can take for the queried owner. */
internal enum DnsAddressAnswerDecomposition {
    | Addresses(Array<IPAddress>, String, UInt32)
    | Alias(String, UInt32)
    | NoData
}

private func dnsReasonKind(reason: DnsResolveReason): IOErrorKind {
    match (reason) {
        case DnsResolveReason.Cancelled => IOErrorKind.Cancelled
        case DnsResolveReason.TimedOut => IOErrorKind.TimedOut
        case DnsResolveReason.Closed => IOErrorKind.Closed
        case DnsResolveReason.InvalidName => IOErrorKind.InvalidData
        case DnsResolveReason.NameNotFound | DnsResolveReason.NoData => IOErrorKind.Other
        case DnsResolveReason.TemporaryFailure => IOErrorKind.Other
        case DnsResolveReason.SystemFailure => IOErrorKind.Faulted
    }
}
