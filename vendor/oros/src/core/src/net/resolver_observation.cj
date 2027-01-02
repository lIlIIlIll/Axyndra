/* Adapted from Wirestack d496a242, src/internal/resolver/resolver_observation_test.cj
 * and src/net/dns_observation_test.cj (Apache-2.0). Counts never confer ownership. */
package oros.net

import oros.time.{MonotonicInstant, SystemClock}
import std.sync.Mutex

private let identityGate = Mutex()
private var lastResolverId = 0i64

private func allocateResolverId(): Int64 {
    synchronized(identityGate) {
        if (lastResolverId == Int64.Max) { throw IllegalStateException("Resolver identity space exhausted") }
        lastResolverId++
        lastResolverId
    }
}

/**
 * 单个解析器在一个时刻的资源快照，不保留主机名。活动数可包含正在准备或等待退役的查询。
 */
public struct ResolverResourceSnapshot {
    /**
     * 在进程内区分解析器实例。
     *
     * @return 该实例稳定的正整数标识。
     */
    public let ownerId: Int64
    /**
     * 尚未退账的查询。
     *
     * @return 包含排队和运行中工作的活动总数。
     */
    public let activeQueries: Int64
    /**
     * 等待被调度的查询。
     *
     * @return 不含正在运行的排队数。
     */
    public let queuedQueries: Int64
    /**
     * 正在占用执行资源的工作。
     *
     * @return 解析器当前运行的工作数。
     */
    public let runningWork: Int64
    /**
     * 解析器保留的缓存条目。
     *
     * @return 含可能已过期条目的数量。
     */
    public let cacheEntries: Int64
    /**
     * 累计因接纳容量不足而拒绝的查询。
     *
     * @return 饱和于 Int64.Max 的拒绝次数。
     */
    public let rejectedQueries: Int64
    /**
     * 资源样本的时间基准。
     *
     * @return 系统单调时钟上的采样时刻，不能用来延长查询期限。
     */
    public let sampledAt: MonotonicInstant
    /**
     * 样本是否来自仍存活的解析器。
     *
     * @return 关闭排空后的最终样本为假。
     */
    public let isLive: Bool

    init(source: ResolverObservation, active: Int64, queued: Int64, running: Int64, cached: Int64, live: Bool) {
        ownerId = source.identity
        activeQueries = active
        queuedQueries = queued
        runningWork = running
        cacheEntries = cached
        rejectedQueries = source.rejections
        sampledAt = source.time.now()
        isLive = live
    }
}

/**
 * 每个解析器独有的观察源，须在该解析器的接纳锁内串行使用，不创建工作任务、不执行 I/O 或回调。
 */
public class ResolverObservation {
    let identity = allocateResolverId()
    let time = SystemClock()
    var rejections = 0i64

    /**
     * 分配进程内的解析器标识并将拒绝计数置零。
     *
     * @throws IllegalStateException 解析器标识空间耗尽。
     */
    public init() {}

    /**
     * 在接纳锁内累计一次容量拒绝，达到 Int64.Max 后保持不变。
     */
    public func recordRejection(): Unit {
        if (rejections < Int64.Max) { rejections++ }
    }

    /**
     * 在接纳锁内记录当前占用；提供方应保存并原样重放关闭后的最终样本。
     *
     * @param active 尚未退役的活动查询总数。
     * @param queued 排队等待的查询数。
     * @param running 运行中的工作数。
     * @param cached 保留的缓存条目数。
     * @param live 解析器是否仍存活，默认 true。
     * @return 附带实例标识、累计拒绝数和系统单调时刻的样本。
     * @throws IllegalArgumentException 任一计数为负或排队与运行之和超过活动总数。
     */
    public func sample(active: Int64, queued: Int64, running: Int64, cached: Int64,
        live!: Bool = true): ResolverResourceSnapshot {
        if (queued < 0 || running < 0 || cached < 0 || active < queued || running > active - queued) {
            throw IllegalArgumentException("Inconsistent resolver resource counts")
        }
        ResolverResourceSnapshot(this, active, queued, running, cached, live)
    }
}
