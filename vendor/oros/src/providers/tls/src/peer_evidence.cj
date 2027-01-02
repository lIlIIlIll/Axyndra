package oros_awslc

import oros.tls.{TlsCertificate, TlsCertificateLimits, TlsErrorCode, TlsException, TlsPeerEvidence, TlsVerifiedPeer}

// The engine gate covers both passes. The native count and size outputs have
// one UInt64 each. Only the second call receives writable storage, pinned for
// the synchronous copy. No pointer survives either call.
private func peerChainSize(handle: UInt64, output: Array<Byte>): (UInt64, UInt64) {
    let size = [0u64]
    let count = [0u64]
    let status = withPinnedKeyData(size, { required => withPinnedKeyData(count, { entries =>
        if (output.isEmpty()) {
            unsafe { oros_tls_engine_peer_chain_der(handle, CPointer<Byte>(), 0u64, required, entries) }
        } else {
            withPinnedKeyData(output, { bytes => unsafe {
                oros_tls_engine_peer_chain_der(handle, bytes, UInt64(output.size), required, entries)
            } })
        }
    }) })
    if (status != ProviderOk) {
        throw TlsException(TlsErrorCode.ProviderFailure, "Cannot capture TLS peer certificates", providerStatus: status)
    }
    (size[0], count[0])
}

private func malformedEvidence(): Nothing {
    throw TlsException(TlsErrorCode.ProviderFailure, "Inconsistent TLS peer evidence")
}

private class PeerCertificates {
    private var at: Int64 = 0
    PeerCertificates(private let wire: Array<Byte>, private let limits: TlsCertificateLimits) {}

    private func readOne(): TlsCertificate {
        if (wire.size - at < 4) { malformedEvidence() }
        var n: Int64 = 0
        for (_ in 0..4) {
            n = n * 256 + Int64(wire[at])
            at++
        }
        if (n == 0 || n > limits.maximumCertificateBytes || n > wire.size - at) { malformedEvidence() }
        let start = at
        at += n
        TlsCertificate(wire[start..at], limits: limits)
    }

    func decode(count: Int64): Array<TlsCertificate> {
        let chain = Array<TlsCertificate>(count, { _ => readOne() })
        if (at != wire.size) { malformedEvidence() }
        chain
    }
}

// Only a fully authenticated non-resumed handshake reaches this function.
// The chain is the peer's transmitted sequence, not a reconstructed trust path.
func awsPeerEvidence(handle: UInt64, reference: ?String, pin: Int64, pins: Int64): TlsPeerEvidence {
    let (size, count) = peerChainSize(handle, [])
    if (count == 0u64) {
        if (size != 0u64 || reference.isSome() || pin != -1) { malformedEvidence() }
        return TlsPeerEvidence.NoPeerCertificate
    }
    let limits = TlsCertificateLimits()
    if (count > UInt64(limits.maximumChainLength) || size > UInt64(limits.maximumChainBytes) || size < count * 5u64) {
        malformedEvidence()
    }
    if (pin < -1 || pin >= pins || (pins > 0 && pin == -1)) { malformedEvidence() }
    let bytes = Array<Byte>(Int64(size), repeat: 0)
    let (written, entries) = peerChainSize(handle, bytes)
    if (written != size || entries != count) { malformedEvidence() }
    let certificates = PeerCertificates(bytes, limits).decode(Int64(count))
    let matched = if (pin == -1) { None<Int64> } else { Some(pin) }
    TlsPeerEvidence.Verified(TlsVerifiedPeer(certificates, reference: reference, matchedPinIndex: matched))
}
