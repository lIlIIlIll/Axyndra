/*
 * Stable RFC 8305-style connection-candidate plan, adapted from Wirestack
 * `src/internal/connector/package.cj` at commit
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; see
 * THIRD_PARTY_NOTICES.md and docs/oros/wirestack-network.md).
 *
 * Changed for Oros: the plan is built from already-resolved Oros endpoints
 * (`IPSocketAddress`, which already carries family, address octets, an IPv6
 * zone and a port) instead of the upstream `IpAddress` plus a separate port;
 * the candidate count is bounded by an explicit positive limit and the output
 * is exactly the prefix of the complete interleaved sequence; duplicate removal
 * is one ordered pass. Family preference, alternation, family order and
 * `ordinal`/`familyOrdinal` numbering are unchanged. Building a plan neither
 * resolves a name nor dials, and the plan starts nothing.
 */
package oros.net

import std.collection.{ArrayList, HashSet}
import std.net.IPSocketAddress

/**
 * 交错拨号计划中的一个目标，同时记录全局和同地址族内的位置。
 */
public struct ConnectCandidate {
    /**
     * 保留输入中的拨号目标。
     *
     * @return 未改写的 IP 地址和端口。
     */
    public let endpoint: IPSocketAddress
    /**
     * 在交错计划中的序号。
     *
     * @return 从零开始的位置。
     */
    public let ordinal: Int64
    /**
     * 在同一地址族内的序号。
     *
     * @return 从零开始的去重后位置。
     */
    public let familyOrdinal: Int64

    /*
     * Package-internal so every candidate is produced by `buildAttemptPlan`;
     * a candidate always belongs to a validated, bounded plan.
     */
    internal init(endpoint: IPSocketAddress, ordinal: Int64, familyOrdinal: Int64) {
        this.endpoint = endpoint
        this.ordinal = ordinal
        this.familyOrdinal = familyOrdinal
    }
}

/**
 * 持有非空、不可变的拨号候选序列；计划本身不发起连接或等待。
 */
public struct AttemptPlan {
    /**
     * 默认候选数上限。
     *
     * @return 32 个目标。
     */
    public static let DefaultLimit: Int64 = 32
    /**
     * 允许指定的候选数上限。
     *
     * @return 64 个目标。
     */
    public static let MaximumLimit: Int64 = 64

    private let ownedCandidates: Array<ConnectCandidate>
    /**
     * 相邻拨号的计划启动间隔。
     *
     * @return 非负时长，零表示可立即启动。
     */
    public let attemptDelay: Duration

    /*
     * Package-internal: the caller passes an array it built and does not
     * retain, so ownership is transferred without a second copy. Validation
     * still runs here, because this is the only stored-plan constructor.
     */
    internal init(candidates: Array<ConnectCandidate>, attemptDelay: Duration) {
        if (candidates.isEmpty()) {
            throw IllegalArgumentException("attempt plan requires at least one candidate")
        }
        if (candidates.size > AttemptPlan.MaximumLimit) {
            throw IllegalArgumentException(
                "attempt plan cannot hold more than ${AttemptPlan.MaximumLimit} candidates")
        }
        if (attemptDelay < Duration.Zero) {
            throw IllegalArgumentException("attemptDelay must be non-negative")
        }
        this.ownedCandidates = candidates
        this.attemptDelay = attemptDelay
    }

    /**
     * 按计划顺序复制所有候选。
     *
     * @return 独立数组，修改它不影响计划。
     */
    public prop candidates: Array<ConnectCandidate> {
        get() { ownedCandidates.clone() }
    }
}

/**
 * 为已经解析的目标启用 RFC 8305 风格的双栈交错拨号。
 */
public struct TcpRacePolicy {
    /**
     * 相邻拨号的计划间隔。
     *
     * @return 零允许立即启动，否则按指定时长错开。
     */
    public let attemptDelay: Duration
    /**
     * 限制去重交错后的尝试总数，不单独限制并发数。
     *
     * @return 1 至 64 个目标。
     */
    public let maximumAttempts: Int64

    /**
     * 指定竞速拨号的间隔与尝试总数。
     *
     * @param attemptDelay 相邻尝试的非负启动间隔，默认 250 毫秒。
     * @param maximumAttempts 交错后的候选数上限，默认 32。
     * @throws IllegalArgumentException 上限不在 1 至 64 之间或间隔为负。
     */
    public init(attemptDelay!: Duration = 250 * Duration.millisecond, maximumAttempts!: Int64 = AttemptPlan.DefaultLimit) {
        checkAttemptPlanBounds(maximumAttempts, attemptDelay)
        this.attemptDelay = attemptDelay
        this.maximumAttempts = maximumAttempts
    }
}

private func checkAttemptPlanBounds(limit: Int64, delay: Duration): Unit {
    if (limit <= 0 || limit > AttemptPlan.MaximumLimit) {
        throw IllegalArgumentException("attempt plan limit must be between 1 and ${AttemptPlan.MaximumLimit}")
    }
    if (delay < Duration.Zero) { throw IllegalArgumentException("attemptDelay must be non-negative") }
}

/**
 * 按首次出现去重，从首个地址所属族开始交替选择 IPv4 和 IPv6；一族耗尽后按原序追加另一族，再取限额内的前缀。不同 IPv6 区域视为不同端点。
 *
 * @param endpoints 非空的已解析目标数组。
 * @param limit 交错后的候选数上限，默认 32。
 * @param attemptDelay 相邻尝试的非负启动间隔，默认 250 毫秒。
 * @return 独立持有候选序列的拨号计划。
 * @throws IllegalArgumentException 上限不在 1 至 64 之间或间隔为负，或目标数组为空。
 */
public func buildAttemptPlan(endpoints: Array<IPSocketAddress>,
    limit!: Int64 = AttemptPlan.DefaultLimit,
    attemptDelay!: Duration = 250 * Duration.millisecond): AttemptPlan {
    if (endpoints.isEmpty()) {
        throw IllegalArgumentException("cannot build an attempt plan without endpoints")
    }
    checkAttemptPlanBounds(limit, attemptDelay)

    /*
     * One ordered pass with bounded storage: each family retains at most
     * `limit` unique endpoints, later entries of a full family are skipped, and
     * the pass stops once both families are full. Less than the full input is
     * retained because the emitted plan is at most `limit` candidates long, so
     * no candidate of the first `limit` interleaved positions can be lost: the
     * interleaving consumes at most `limit` entries of either family.
     */
    let seen = HashSet<IPSocketAddress>()
    let ipv4 = ArrayList<IPSocketAddress>()
    let ipv6 = ArrayList<IPSocketAddress>()
    for (endpoint in endpoints) {
        if (ipv4.size >= limit && ipv6.size >= limit) { break }
        let v6 = endpoint.isIPv6()
        if (if (v6) { ipv6.size >= limit } else { ipv4.size >= limit }) { continue }
        if (!seen.add(endpoint)) { continue }
        if (v6) { ipv6.add(endpoint) } else { ipv4.add(endpoint) }
    }

    let preferIpv6 = endpoints[0].isIPv6()
    let result = ArrayList<ConnectCandidate>()
    var v4Index: Int64 = 0
    var v6Index: Int64 = 0
    var chooseIpv6 = preferIpv6
    /*
     * Scanning stops at `limit`, which is the prefix of the complete
     * interleaving: the decision at each step only depends on the two indices,
     * not on how many candidates would follow.
     */
    while (result.size < limit && (v4Index < ipv4.size || v6Index < ipv6.size)) {
        let takeIpv6 = if (chooseIpv6) { v6Index < ipv6.size } else {
            if (v4Index < ipv4.size) { false } else { true }
        }
        if (takeIpv6) {
            result.add(ConnectCandidate(ipv6[v6Index], result.size, v6Index))
            v6Index++
        } else {
            result.add(ConnectCandidate(ipv4[v4Index], result.size, v4Index))
            v4Index++
        }
        chooseIpv6 = !chooseIpv6
    }
    AttemptPlan(result.toArray(), attemptDelay)
}
