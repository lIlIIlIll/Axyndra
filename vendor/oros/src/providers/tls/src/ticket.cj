/* Adapted from Wirestack src/internal/tls_engine/{engine,session}.cj, d496a242 (Apache-2.0).
 * No ticket or cache handle is exposed by the optional provider. */
package oros_awslc

import oros.time.MonotonicInstant
import oros.tls.{TlsErrorCode, TlsException, TlsSessionCache, TlsSessionKey}
import std.sync.Monitor

class AwsClientTicketStore {
    private let cache = TlsSessionCache()
    private let gate = Monitor()
    func now(): MonotonicInstant { cache.clock.now() }
    func bind(key: TlsSessionKey): AwsClientTicket { AwsClientTicket(this, key) }
    func take(key: TlsSessionKey): ?Array<Byte> {
        synchronized(gate) { if (cache.isClosed()) { None<Array<Byte>> } else { cache.take(key) } }
    }
    func save(key: TlsSessionKey, bytes: Array<Byte>, expiry: MonotonicInstant, single: Bool): Unit {
        synchronized(gate) { if (!cache.isClosed()) { cache.putUntil(key, bytes, expiry, singleUse: single); () } }
    }
    func close(): Unit { synchronized(gate) { cache.close() } }
}

/* The pump serializes native steps per engine. A ticket remains opaque and
 * private; single-use eviction precedes any offer. A full handshake may still
 * be selected by the peer; this is not equivalent to a local cache miss. */
class AwsClientTicket {
    private let store: AwsClientTicketStore
    private let key: TlsSessionKey
    private let size = Array<UInt64>(1, repeat: 0)
    private let lifetime = Array<UInt64>(1, repeat: 0)
    private let single = Array<Int32>(1, repeat: 0)
    private var observed: MonotonicInstant

    init(store: AwsClientTicketStore, key: TlsSessionKey) {
        this.store = store; this.key = key; observed = store.now()
    }

    func offer(handle: UInt64): Unit {
        if (let Some(bytes) <- store.take(key)) {
            try {
                let status = unsafe {
                    let raw = acquireArrayRawData(bytes)
                    try { oros_tls_engine_offer_session(handle, raw.pointer, UInt64(bytes.size)) }
                    finally { releaseArrayRawData(raw) }
                }
                check(status)
            } finally { for (i in 0..bytes.size) { bytes[i] = 0 } }
        }
    }

    // Called before the next SSL step (or after handshake/close completion).
    // Elapsed application time between reads must not refresh a ticket's TTL.
    func capture(handle: UInt64): Unit {
        unsafe { check(pending(handle, CPointer<Byte>(), 0u64)) }
        if (size[0] > UInt64(TlsSessionCache.DefaultMaximumSessionBytes)) {
            throw TlsException(TlsErrorCode.SessionFailure, "native TLS ticket exceeds the session limit")
        }
        if (size[0] > 0) {
            let bytes = Array<Byte>(Int64(size[0]), repeat: 0)
            try {
                let status = unsafe {
                    let raw = acquireArrayRawData(bytes)
                    try { pending(handle, raw.pointer, UInt64(bytes.size)) } finally { releaseArrayRawData(raw) }
                }
                check(status)
                if (size[0] != UInt64(bytes.size) || (single[0] != 0 && single[0] != 1)) {
                    throw TlsException(TlsErrorCode.SessionFailure, "inconsistent native TLS ticket")
                }
                if (lifetime[0] > 0 && lifetime[0] <= UInt64(Int64.Max / 1000000000)) {
                    store.save(key, bytes, observed + Duration.second * Int64(lifetime[0]), single[0] != 0)
                }
            } finally { for (i in 0..bytes.size) { bytes[i] = 0 } }
        }
        observed = store.now()
    }

    private unsafe func pending(handle: UInt64, output: CPointer<Byte>, capacity: UInt64): Int32 {
        let n = acquireArrayRawData(size)
        let time = acquireArrayRawData(lifetime)
        let once = acquireArrayRawData(single)
        try { oros_tls_engine_pending_session(handle, output, capacity, n.pointer, time.pointer, once.pointer) }
        finally { releaseArrayRawData(once); releaseArrayRawData(time); releaseArrayRawData(n) }
    }

    private func check(status: Int32): Unit {
        if (status != 0) { throw TlsException(TlsErrorCode.SessionFailure, "AWS-LC session exchange failed", providerStatus: status) }
    }
}
