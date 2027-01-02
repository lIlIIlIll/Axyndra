/*
 * DNS name policy and hosts-file answers, adapted from Wirestack
 * `src/net/dns_resolver.cj` and `src/net/dns_resolver_test.cj` at commit
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; see
 * THIRD_PARTY_NOTICES.md and docs/oros/wirestack-network.md).
 *
 * Changed for Oros: this port covers the parts of the upstream resolver that
 * need no DNS transport — bounded `/etc/resolv.conf` search/ndots policy, the
 * bounded `/etc/hosts` snapshot with its family filter and result bound, the
 * ordered search-candidate generation and the explicit hosts-only resolver.
 * The upstream `DnsClient`, its UDP/TCP exchange, cache, TTL and negative
 * caching are not part of this file and no function here pretends to query a
 * nameserver. Names absent from the hosts snapshot fail; they are never sent
 * to an invented backend.
 *
 * Wire values, validation bounds, canonical lowercase-ASCII names, numeric
 * IPv6 scope handling, fail-closed file reads and the "last search/domain
 * directive wins" rule are the upstream ones.
 */
package oros.net

import oros.fs.capture.{RegularFileCapture, captureRegularFile}
import oros.io.{IOErrorKind, IOException, IOOptions}
import oros.time.{Clock, MonotonicInstant, SystemClock}
import std.collection.{ArrayList, HashMap}
import std.fs.Path
import std.net.{IPAddress, IPSocketAddress, IPv6Address}
import std.sync.AtomicInt64

private const DnsMaximumFileBytes: Int64 = 1024 * 1024
private const DnsMaximumFileLines: Int64 = 4096
private const DnsMaximumFileFields: Int64 = 128
private const DnsMaximumPathBytes: Int64 = 4096

/*
 * Identity of one immutable search policy. A cache key carries the generation
 * of the policy that produced the candidate, so a result admitted under one
 * snapshot can never be returned to, or invalidated by, another generation.
 */
let dnsPolicyGeneration = AtomicInt64(0)

/**
 * 限制 hosts 查询可返回的地址族。
 */
public enum DnsAddressFamily {
    /**
     * 同时接受 IPv4 和 IPv6，保留文件顺序。
     */
    | Any
    /**
     * 仅保留 IPv4 地址。
     */
    | Ipv4
    /**
     * 仅保留 IPv6 地址。
     */
    | Ipv6
}

/**
 * 为单次 hosts 查询指定地址族和结果上限。
 */
public struct DnsPolicyOptions {
    /**
     * 选择允许返回的 IP 地址族。
     *
     * @return 不限、仅 IPv4 或仅 IPv6。
     */
    public let family: DnsAddressFamily
    /**
     * 限制按文件顺序保留的候选数。
     *
     * @return 1 至 64 个地址。
     */
    public let maxResults: Int64

    /**
     * 设置 hosts 结果过滤和截断规则。
     *
     * @param family 允许的地址族，默认 Any。
     * @param maxResults 结果数上限，默认 16。
     * @throws IllegalArgumentException 结果上限不在 1 至 64 之间。
     */
    public init(family!: DnsAddressFamily = DnsAddressFamily.Any, maxResults!: Int64 = 16) {
        if (maxResults <= 0 || maxResults > 64) {
            throw IllegalArgumentException("maxResults must be between 1 and 64")
        }
        this.family = family
        this.maxResults = maxResults
    }
}

/*
 * Canonicalizes one parsed address the way the upstream policy did: a numeric
 * IPv6 scope of zero is the same endpoint as no scope, so it is dropped. A
 * nonnumeric zone never reaches here, because `IPAddress.tryParse` refuses it.
 */
internal func canonicalDnsPolicyAddress(address: IPAddress): IPAddress {
    if (!address.isIPv6()) { return address }
    let ipv6 = (address as IPv6Address).getOrThrow()
    let scope = match (ipv6.scopeId) {
        case Some(value) => value
        case None => return address
    }
    if (scope != 0) { return address }
    let octets = Array<Byte>(16, repeat: 0u8)
    ipv6.writeBigEndian(octets)
    let plain: IPAddress = IPv6Address.readBigEndian(octets)
    plain
}

private func dnsPolicyFamilyMatches(address: IPAddress, family: DnsAddressFamily): Bool {
    match (family) {
        case DnsAddressFamily.Any => true
        case DnsAddressFamily.Ipv4 => !address.isIPv6()
        case DnsAddressFamily.Ipv6 => address.isIPv6()
    }
}

private func dnsPolicyByteIsSpace(value: Byte): Bool {
    value == b' ' || value == b'\t' || value == b'\r'
}

/* Whitespace-separated fields up to a `#` or `;` comment, bounded by count. */
internal func splitDnsPolicyFields(line: String): Array<String> {
    let fields = ArrayList<String>()
    let bytes = line.toArray()
    var start: Int64 = -1
    var index: Int64 = 0
    while (index < bytes.size && fields.size < DnsMaximumFileFields) {
        let value = bytes[index]
        if (value == b'#' || value == b';') { break }
        if (dnsPolicyByteIsSpace(value)) {
            if (start >= 0) {
                fields.add(line[start..index])
                start = -1
            }
        } else if (start < 0) {
            start = index
        }
        index++
    }
    if (start >= 0 && fields.size < DnsMaximumFileFields) { fields.add(line[start..bytes.size]) }
    fields.toArray()
}

/* Absolute, bounded, NUL-free configuration path or an argument error. */
internal func checkDnsPolicyPath(path: String, label: String): Unit {
    if (path.isEmpty() || path.size > DnsMaximumPathBytes || path.contains("\u{0}") ||
        !path.startsWith("/")) {
        throw IllegalArgumentException("${label} path must be absolute and bounded")
    }
}

/*
 * Reads at most 1 MiB / 4096 lines of UTF-8 text through the module's bounded
 * regular-file capture. A missing, unreadable, nonregular, oversized,
 * changed-during-read or non-UTF-8 file yields the empty string, which every
 * caller treats as "no settings": the upstream fail-closed rule.
 */
internal func readDnsPolicyText(path: String): String {
    let bytes = match (captureRegularFile(Path(path), 0, DnsMaximumFileBytes)) {
        case RegularFileCapture.Captured(value) => value
        /* Not regular, empty, oversized, changed during the read or unreadable. */
        case _ => return ""
    }
    /*
     * A newline is a single ASCII byte, so it never occurs inside a multi-byte
     * UTF-8 sequence: counting before decoding cannot disagree with decoding
     * first, and an over-long file is refused before any text is built.
     */
    var lines: Int64 = 0
    for (value in bytes) {
        if (value == b'\n') {
            lines++
            if (lines > DnsMaximumFileLines) { return "" }
        }
    }
    try {
        String.fromUtf8(bytes)
    } catch (_: Exception) {
        ""
    }
}

/* Parses `ndots:N`, clamping the value the way the upstream reader did. */
private func dnsPolicyNdots(field: String): Int64 {
    if (!field.startsWith("ndots:") || field.size == 6) { return -1 }
    var value: Int64 = 0
    var digits: Int64 = 0
    for (index in 6..field.size) {
        let byte = field[index]
        if (byte < b'0' || byte > b'9') { return -1 }
        /* Saturate on absurd input; anything above 15 clamps below. */
        if (value <= 15) { value = value * 10 + Int64(byte - b'0') }
        digits++
    }
    if (digits == 0) { return -1 }
    if (value > 15) { 15 } else { value }
}

/**
 * 根据搜索后缀和点号阈值生成候选名称，不发送 DNS 查询。
 */
public class DnsNamePolicy {
    /**
     * 限制搜索后缀和候选列表长度。
     *
     * @return 最多 16 项。
     */
    public static let MaximumSearchDomains: Int64 = 16

    private let ownedSearchDomains: Array<String>
    /**
     * 判断是否先尝试不带搜索后缀的名称。
     *
     * @return 0 至 15 之间的点号阈值。
     */
    public let ndots: Int64
    /* Immutable snapshot identity used by cache keys and negative scoping. */
    internal let generation: Int64

    /**
     * 规范化搜索后缀，按首次出现顺序去重并建立独立的策略快照。
     *
     * @param searchDomains 至多 16 个合法 DNS 后缀，默认为空。
     * @param ndots 先尝试原名的点号阈值，默认 1。
     * @throws IllegalArgumentException 后缀过多、名称无效或阈值不在 0 至 15 之间。
     */
    public init(searchDomains!: Array<String> = Array<String>(), ndots!: Int64 = 1) {
        if (ndots < 0 || ndots > 15) {
            throw IllegalArgumentException("ndots must be between 0 and 15")
        }
        if (searchDomains.size > MaximumSearchDomains) {
            throw IllegalArgumentException("at most ${MaximumSearchDomains} search domains are permitted")
        }
        let canonical = ArrayList<String>()
        for (suffix in searchDomains) {
            let value = try {
                dnsCanonicalName(suffix)
            } catch (_: DnsWireError) {
                throw IllegalArgumentException("search domain is not a DNS name")
            }
            if (!canonical.contains(value)) { canonical.add(value) }
        }
        this.ownedSearchDomains = canonical.toArray()
        this.ndots = ndots
        this.generation = dnsPolicyGeneration.fetchAdd(1) + 1
    }

    /**
     * 按配置顺序复制已规范化的后缀。
     *
     * @return 修改后不影响策略的独立数组。
     */
    public prop searchDomains: Array<String> {
        get() { ownedSearchDomains.clone() }
    }

    /**
     * 读取最后一条 search 或 domain 指令，跳过无效后缀，ndots 最大取 15。缺失、不可读、非常规、读取中变化、超过 1 MiB 或 4096 个换行符、非 UTF-8 的文件使用默认策略。
     *
     * @param path 可信配置文件的绝对路径，默认 /etc/resolv.conf。
     * @return 仅含搜索规则、不保留服务器的名称策略。
     * @throws IllegalArgumentException 路径不是绝对路径、包含 NUL 或超过 4096 字节。
     */
    public static func fromResolvConf(path!: String = "/etc/resolv.conf"): DnsNamePolicy {
        checkDnsPolicyPath(path, "resolv.conf")
        let contents = readDnsPolicyText(path)
        var search: Array<String> = Array<String>()
        var ndots: Int64 = 1
        for (line in contents.split("\n")) {
            let fields = splitDnsPolicyFields(line)
            if (fields.isEmpty()) { continue }
            match (fields[0]) {
                case "search" | "domain" =>
                    let parsed = ArrayList<String>()
                    let domainOnly = fields[0] == "domain"
                    for (index in 1..fields.size) {
                        if (parsed.size >= MaximumSearchDomains || (domainOnly && index > 1)) { break }
                        let suffix = try {
                            dnsCanonicalName(fields[index])
                        } catch (_: DnsWireError) {
                            continue
                        }
                        if (!parsed.contains(suffix)) { parsed.add(suffix) }
                    }
                    search = parsed.toArray()
                case "options" =>
                    for (field in fields) {
                        let value = dnsPolicyNdots(field)
                        if (value >= 0) { ndots = value }
                    }
                case _ => ()
            }
        }
        DnsNamePolicy(searchDomains: search, ndots: ndots)
    }

    /**
     * 绝对名称或带末尾点号时只返回规范名。否则达到 ndots 先用原名，再按序添加搜索后缀，容量允许时补入尚未出现的原名。
     *
     * @param host 待扩展的 DNS 名称。
     * @param absolute 是否强制按绝对名称处理，默认 false。
     * @return 按尝试顺序去重的候选名称数组，最多 16 项。
     * @throws DnsWireError 输入名称不符合 DNS 名称规范。
     */
    public func candidates(host: String, absolute!: Bool = false): Array<String> {
        let canonical = dnsCanonicalName(host)
        if (absolute || (host.size > 0 && host[host.size - 1] == b'.')) {
            return [canonical]
        }
        var dots: Int64 = 0
        for (index in 0..canonical.size) {
            if (canonical[index] == b'.') { dots++ }
        }
        let result = ArrayList<String>()
        if (dots >= ndots) { result.add(canonical) }
        for (suffix in ownedSearchDomains) {
            if (result.size >= MaximumSearchDomains) { break }
            if (suffix == canonical) { continue }
            let candidate = canonical + "." + suffix
            if (!result.contains(candidate)) { result.add(candidate) }
        }
        if (!result.contains(canonical) && result.size < MaximumSearchDomains) { result.add(canonical) }
        result.toArray()
    }
}

/**
 * 保留 hosts 文件中首次出现的规范名称和地址配对。
 */
public struct DnsHostsEntry {
    /**
     * 条目所属主机。
     *
     * @return 规范化后的 DNS 名称。
     */
    public let name: String
    /**
     * 条目指向的网络地址。
     *
     * @return 已规范化的 IPv4 或 IPv6 地址。
     */
    public let address: IPAddress

    internal let duplicates: Int64

    internal init(name: String, address: IPAddress, duplicates!: Int64 = 0) {
        this.name = name
        this.address = address
        this.duplicates = duplicates
    }
}

private class HostsCapture {
    let entries = ArrayList<DnsHostsEntry>()
    private let positions = HashMap<String, Int64>()

    func record(name: String, address: IPAddress): Unit {
        let identity = name + "\u{0}" + address.toString()
        if (let Some(index) <- positions.get(identity)) {
            let first = entries[index]
            entries[index] = DnsHostsEntry(first.name, first.address, duplicates: first.duplicates + 1)
        } else {
            positions[identity] = entries.size
            entries.add(DnsHostsEntry(name, address))
        }
    }
}

/**
 * 仅由 hosts 快照产生的不可变答案，不经过 DNS 或系统名称服务。
 */
public struct HostsLookupResult {
    /**
     * 标识本地查询的目标。
     *
     * @return 规范化的输入名，不是反查结果或 CNAME。
     */
    public let canonicalHost: String
    private let owned: Array<IPAddress>
    /**
     * 统计本次返回的名称地址对的重复项。
     *
     * @return 采集截止前移除的重复次数。
     */
    public let duplicatesRemoved: Int64

    internal init(name: String, addresses: Array<IPAddress>, duplicates: Int64) {
        canonicalHost = name
        owned = addresses
        duplicatesRemoved = duplicates
    }

    /**
     * 按文件顺序复制地址，耗时与候选数成正比。
     *
     * @return 独立的 IP 地址数组。
     */
    public prop addresses: Array<IPAddress> { get() { owned.clone() } }
    /**
     * 报告过滤和截断后的结果规模。
     *
     * @return 实际返回的地址数。
     */
    public prop candidateCount: Int64 { get() { owned.size } }
    /**
     * 静态条目没有 TTL，刷新须替换快照。
     *
     * @return 始终为 None。
     */
    public prop expiresAt: ?MonotonicInstant { get() { None } }
}

/**
 * 只读的 hosts 文件快照。按首次出现保留名称地址对，文件变化后须重新加载。
 */
public class DnsHostsFile {
    /**
     * 限制保留的不同名称地址对。
     *
     * @return 最多 4096 项。
     */
    public static let MaximumEntries: Int64 = 4096

    private let entries: Array<DnsHostsEntry>

    /**
     * 一次读取 hosts，跳过无效名称和地址。缺失、不可读、非常规、读取中变化、超过 1 MiB 或 4096 个换行符、非 UTF-8 的文件产生空快照。
     *
     * @param path 可信 hosts 文件的绝对路径，默认 /etc/hosts。
     * @return 按文件顺序去重并截断的不可变快照。
     * @throws IllegalArgumentException 路径不是绝对路径、包含 NUL 或超过 4096 字节。
     */
    public static func load(path!: String = "/etc/hosts"): DnsHostsFile {
        checkDnsPolicyPath(path, "hosts")
        let contents = readDnsPolicyText(path)
        let capture = HostsCapture()
        for (line in contents.split("\n")) {
            let fields = splitDnsPolicyFields(line)
            if (fields.size < 2) { continue }
            let address = match (IPAddress.tryParse(fields[0])) {
                case Some(value) => canonicalDnsPolicyAddress(value)
                case None => continue
            }
            for (index in 1..fields.size) {
                if (capture.entries.size >= MaximumEntries) {
                    return DnsHostsFile(capture.entries.toArray())
                }
                let name = try {
                    dnsCanonicalName(fields[index])
                } catch (_: DnsWireError) {
                    continue
                }
                capture.record(name, address)
            }
        }
        DnsHostsFile(capture.entries.toArray())
    }

    private init(entries: Array<DnsHostsEntry>) {
        this.entries = entries
    }

    /**
     * 统计当前快照保留的不同名称地址对。
     *
     * @return 零至 4096 之间的条目数。
     */
    public prop entryCount: Int64 {
        get() { entries.size }
    }

    /**
     * 按文件顺序筛选地址，重复配对只保留首次出现的位置。
     *
     * @param host 按规范名精确匹配的主机名。
     * @param options 族筛选和数量上限，默认不限族且最多 16 项。
     * @return 符合名称、地址族和数量限制的数组，无匹配时为空。
     * @throws IllegalArgumentException 主机名不符合 DNS 名称规范。
     */
    public func addresses(host: String, options!: DnsPolicyOptions = DnsPolicyOptions()): Array<IPAddress> {
        let (values, _, _) = select(checkedName(host), options)
        values
    }

    /**
     * 线性扫描快照，不进行 I/O、缓存查询或搜索扩展，仅对返回的配对统计重复项。
     *
     * @param host 按规范名精确匹配的主机名。
     * @param options 族筛选和数量上限，默认不限族且最多 16 项。
     * @return 带有规范查询名和去重计数的非空答案。
     * @throws IllegalArgumentException 主机名不符合 DNS 名称规范。
     * @throws DnsError 名称不存在时报 NameNotFound，存在但地址族不匹配时报 NoData。
     */
    public func lookup(host: String, options!: DnsPolicyOptions = DnsPolicyOptions()): HostsLookupResult {
        let name = checkedName(host)
        let (values, found, duplicates) = select(name, options)
        if (!found) { throw DnsError(DnsResolveReason.NameNotFound, "Name absent from hosts snapshot") }
        if (values.isEmpty()) { throw DnsError(DnsResolveReason.NoData, "No matching address family in hosts") }
        HostsLookupResult(name, values, duplicates)
    }

    /**
     * 优先按数字地址或 hosts 精确解析，仅在未命中时转交原始主机名、端口和选项。
     *
     * @param client 借用其时钟和策略的 DNS 客户端，由调用方关闭。
     * @return 先查本地快照再使用 DNS 的解析器。
     */
    public func withDns(client: DnsClient): Resolver { HostsThenDns(this, client) }

    private func checkedName(host: String): String {
        try {
            dnsCanonicalName(host)
        } catch (_: DnsWireError) {
            throw IllegalArgumentException("hosts lookup needs a DNS name")
        }
    }

    private func select(name: String, options: DnsPolicyOptions): (Array<IPAddress>, Bool, Int64) {
        let result = ArrayList<IPAddress>()
        var found = false
        var duplicates = 0i64
        for (entry in entries) {
            if (entry.name != name) { continue }
            found = true
            if (!dnsPolicyFamilyMatches(entry.address, options.family)) { continue }
            result.add(entry.address)
            duplicates += entry.duplicates
            if (result.size == options.maxResults) { break }
        }
        (result.toArray(), found, duplicates)
    }
}

/**
 * 仅使用指定 hosts 快照的解析器，未命中时不转向 DNS 或系统解析服务。
 */
public class HostsFileResolver <: Resolver {
    private let hosts: DnsHostsFile
    private let clockValue: Clock

    /**
     * 固定解析器使用的快照和时钟。
     *
     * @param hosts 已采集的 hosts 快照。
     * @param clock 检查调用方期限的时钟，默认系统时钟。
     */
    public init(hosts: DnsHostsFile, clock!: Clock = SystemClock()) {
        this.hosts = hosts
        this.clockValue = clock
    }

    /**
     * 为 hosts 查询提供期限基准。
     *
     * @return 创建解析器时指定的时钟。
     */
    public prop clock: Clock { get() { clockValue } }

    /**
     * 检查停止后直接使用数字地址或在固定快照中精确查找。
     *
     * @param host 目标主机名或数字 IP 地址。
     * @param port 目标服务端口。
     * @param options 本次调用的取消和绝对截止选项。
     * @return 附带指定端口的数字端点或最多 16 个匹配端点。
     * @throws IllegalArgumentException 主机名不符合 DNS 名称规范。
     * @throws IOException 操作停止，或快照未命中时报告 Other 并附原因。
     */

    public func resolve(host: String, port: UInt16, options!: IOOptions): Array<IPSocketAddress> {
        if (let Some(answer) <- exact(host, port, options)) { return answer }
        throw IOException(IOErrorKind.Other, 0, causes: [
            IllegalStateException("The hosts snapshot holds no address for the requested name")
        ])
    }

    internal func exact(host: String, port: UInt16, options: IOOptions): ?Array<IPSocketAddress> {
        if (host.isEmpty() || host.contains("\u{0}")) {
            throw IllegalArgumentException("A hosts lookup requires a nonempty host without NUL")
        }
        options.checkActive(clockValue)
        if (let Some(address) <- IPAddress.tryParse(host)) {
            return Some([IPSocketAddress(canonicalDnsPolicyAddress(address), port)])
        }
        let addresses = hosts.addresses(host)
        if (addresses.isEmpty()) { return None }
        Some(Array<IPSocketAddress>(addresses.size, { index => IPSocketAddress(addresses[index], port) }))
    }
}

private class HostsThenDns <: Resolver {
    private let localResolver: HostsFileResolver
    private let client: DnsClient

    init(hosts: DnsHostsFile, client: DnsClient) {
        localResolver = HostsFileResolver(hosts, clock: client.clock)
        this.client = client
    }

    public prop clock: Clock { get() { client.clock } }

    public func resolve(host: String, port: UInt16, options!: IOOptions): Array<IPSocketAddress> {
        if (let Some(answer) <- localResolver.exact(host, port, options)) { return answer }
        client.resolve(host, port, options: options)
    }
}
