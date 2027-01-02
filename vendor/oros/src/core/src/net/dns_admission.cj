package oros.net

import oros.concurrent.CancellationSource
import std.collection.ArrayList
import std.sync.Monitor

/* One monitor owns query admission and the cache. A clock may sample this
 * same resolver, so revalidate a revision rather than calling it under gate. */
class DnsAdmission {
    let gate = Monitor()
    let stop = CancellationSource()
    let cache = ArrayList<DnsCacheEntry>()
    private let observation = ResolverObservation()
    private let workers: Int64
    private let queueCapacity: Int64
    private var active = 0i64
    private var waiting = 0i64
    private var revision = 0u64
    private var historical: ?ResolverResourceSnapshot = None
    var closed = false

    init(workers: Int64, queueCapacity: Int64) {
        this.workers = workers
        this.queueCapacity = queueCapacity
    }

    func snapshot(): ResolverResourceSnapshot {
        synchronized(gate) {
            if (let Some(last) <- historical) { return last }
            observation.sample(active + waiting, waiting, active, cache.size)
        }
    }

    func wake(): Unit { synchronized(gate) { signalLocked() } }

    private func signalLocked(): Unit {
        revision++
        gate.notifyAll()
    }

    func enter(check: () -> Unit): Unit {
        var queued = false
        try {
            while (true) {
                let before = synchronized(gate) {
                    requireOpen()
                    if (!queued && active >= workers) {
                        if (waiting >= queueCapacity) {
                            observation.recordRejection()
                            throw DnsError(DnsResolveReason.TemporaryFailure, "DNS queue full")
                        }
                        waiting++
                        queued = true
                    }
                    revision
                }
                try { check() } catch (failure: DnsError) {
                    // A queued caller belongs to the admission queue, not to
                    // the active lookup cancelled by the same close.
                    synchronized(gate) { if (queued) { requireOpen() } }
                    throw failure
                }
                synchronized(gate) {
                    requireOpen()
                    if (revision != before) { continue }
                    if (active < workers) {
                        if (queued) { waiting--; queued = false }
                        active++
                        revision++
                        return
                    }
                    if (queued) { gate.wait() }
                }
            }
        } finally {
            if (queued) { synchronized(gate) { waiting--; signalLocked() } }
        }
    }

    func requireOpen(): Unit {
        if (closed) { throw DnsError(DnsResolveReason.Closed, "DNS client is closed") }
    }

    func leave(): Unit { synchronized(gate) { active--; signalLocked() } }

    func close(): Unit {
        synchronized(gate) {
            if (closed) {
                while (historical.isNone()) { gate.wait() }
                return
            }
            closed = true
            signalLocked()
        }
        try { stop.cancel() } finally {
            synchronized(gate) {
                while (active != 0 || waiting != 0) { gate.wait() }
                cache.clear()
                historical = Some(observation.sample(active + waiting, waiting, active, cache.size, live: false))
                gate.notifyAll()
            }
        }
    }
}
