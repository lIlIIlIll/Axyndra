package oros.concurrent

import std.collection.ArrayList

/**
 * 把取消状态发布和回调通知分成两步。先预留凭据，发布成功者须在子系统锁外调用 deliver。两步均不保证消费者已退役。
 */
public class CancellationPublication {
    private let source: CancellationState
    private var pending: ?ArrayList<CancellationEntry> = None
    private var won = false

    init(source: CancellationState) { this.source = source }

    // Called only by the source under the same monitor that protects its list.
    func accept(entries: ArrayList<CancellationEntry>): Unit {
        pending = Some(entries)
        won = true
    }

    func take(): ?ArrayList<CancellationEntry> {
        if (!won) { throw IllegalStateException("This ticket did not publish cancellation") }
        let claimed = pending
        pending = None
        claimed
    }

    /**
     * 尝试将来源切换为已请求取消，不执行观察者回调。
     *
     * @return 仅首次成功发布的调用返回 true，并承担通知责任。
     */
    public func publish(): Bool { source.publish(this) }

    /**
     * 交付成功发布时接管的订阅；继续通知其余回调后重抛首个失败。成功发布的凭据重复或重入交付不等待其他交付。
     *
     * @throws IllegalStateException 此凭据未成功发布取消。
     * @throws Exception 观察者的首个失败为异常。
     * @throws Error 观察者的首个失败为错误。
     */
    public func deliver(): Unit { deliverCancellation(source.take(this)) }
}

func deliverCancellation(pending: ?ArrayList<CancellationEntry>): Unit {
    if (let Some(list) <- pending) {
        // A throwing observer must not strand any later callback or waiter.
        var firstException: ?Exception = None
        var firstError: ?Error = None
        for (entry in list) {
            try { entry.deliver() }
            catch (failure: Exception) {
                if (firstException.isNone() && firstError.isNone()) { firstException = Some(failure) }
            } catch (failure: Error) {
                if (firstException.isNone() && firstError.isNone()) { firstError = Some(failure) }
            }
        }
        if (let Some(failure) <- firstException) { throw failure }
        if (let Some(failure) <- firstError) { throw failure }
    }
}
