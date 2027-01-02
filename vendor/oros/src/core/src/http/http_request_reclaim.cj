package oros.http

import oros.io.IOOptions
import oros.time.MonotonicInstant

// Owned by one pool. All accesses except batch execution are under its monitor.
class HttpRequestReclaim {
    let route: HttpRoute
    private let claim: (HttpOrigin, IOOptions, MonotonicInstant) -> ?HttpIdleBatch
    private let maximum: Int64
    private var batches = 0

    init(route: HttpRoute, claim: (HttpOrigin, IOOptions, MonotonicInstant) -> ?HttpIdleBatch, maximum: Int64) {
        this.route = route
        this.claim = claim
        this.maximum = maximum
    }

    func takePosition(): Bool {
        if (batches >= maximum) { return false }
        batches++
        true
    }

    func begin(origin: HttpOrigin, options: IOOptions, now: MonotonicInstant): ?HttpIdleBatch {
        claim(origin, options, now)
    }

    func finish(): Unit { batches-- }
}
