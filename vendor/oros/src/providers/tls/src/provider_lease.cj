/* Adapted for Oros from Wirestack src/internal/tls_engine/package.cj at
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; see THIRD_PARTY_NOTICES.md). */
package oros_awslc

import oros.tls.{TlsException, TlsErrorCode}
import std.sync.Monitor

/*
 * A checked handle lease. Every native call runs while the lease is held, and
 * `close` destroys the handle only after the last lease returns, so a
 * concurrent `runtimeSnapshot`/`createEngine`/`fillSecureRandom` can never use
 * a destroyed provider.
 */
class ProviderLease {
    private let gate = Monitor()
    private var handle: UInt64
    private var active = 0
    private var closed = false

    init(handle: UInt64) { this.handle = handle }

    /* Runs `body` under the lease, or refuses if the provider is closed. */
    func withHandle<T>(body: (UInt64) -> T): T {
        let value = synchronized(gate) {
            if (closed || handle == 0u64) {
                throw TlsException(TlsErrorCode.Closed, "the TLS provider is closed")
            }
            active += 1
            handle
        }
        try {
            body(value)
        } finally {
            synchronized(gate) { active -= 1; gate.notifyAll() }
        }
    }

    /* Refuses new leases, waits for in-flight ones, then destroys the handle. */
    func close(): Unit {
        let owned = synchronized(gate) {
            if (closed) { return }
            closed = true
            while (active > 0) { gate.wait() }
            let current = handle
            handle = 0u64
            current
        }
        if (owned != 0u64) { unsafe { oros_tls_provider_destroy(owned) } }
    }

    func isClosed(): Bool { synchronized(gate) { closed } }
}
