package oros.http

import oros.concurrent.CancellationToken
import oros.io.{IOErrorKind, IOException, IOOptions}
import std.sync.AtomicBool

// Reads the original authorities; wake forwarding has no role in admission.
struct HttpConfigurationFence {
    private let pool: ?AtomicBool
    private let cohort: ?CancellationToken
    private let tls: ?CancellationToken
    private let closing: ?AtomicBool

    init(pool: ?AtomicBool, cohort: ?CancellationToken, tls!: ?CancellationToken = None, closing!: ?AtomicBool = None) {
        this.pool = pool
        this.cohort = cohort
        this.tls = tls
        this.closing = closing
    }

    func revoked(): Bool {
        if (let Some(pool) <- pool && pool.load()) { return true }
        if (let Some(end) <- closing && end.load()) { return true }
        if (let Some(cohort) <- cohort && cohort.isCancellationRequested) { return true }
        if (let Some(tls) <- tls && tls.isCancellationRequested) { return true }
        false
    }

    func requireOpen(): Unit { if (revoked()) { throw IOException(IOErrorKind.Closed, 0) } }

    func withWake<T>(options: IOOptions, body: (IOOptions) -> T): T {
        if (let Some(stop) <- cohort) {
            if (let Some(security) <- tls) {
                return options.withAdditionalCancellation(stop, { child => child.withAdditionalCancellation(security, body) })
            }
            return options.withAdditionalCancellation(stop, body)
        }
        if (let Some(security) <- tls) { return options.withAdditionalCancellation(security, body) }
        body(options)
    }
}
