package oros.tls

/* Lives only through establishment. The engine may choose a route, but does
 * not obtain executable access to the chosen credential. */
class TlsKeyDispatch {
    private let provider: TlsProvider
    private let legacySigner: ?TlsExternalSigner
    private let legacyDecryptor: ?TlsExternalDecryptor
    private let routed: Bool
    private var fixed: ?TlsExternalKey = None

    init(provider: TlsProvider, signer: ?TlsExternalSigner, decryptor: ?TlsExternalDecryptor,
        routed!: Bool = false) {
        this.provider = provider
        legacySigner = signer
        legacyDecryptor = decryptor
        this.routed = routed
    }

    func bind(key: TlsPrivateKey): Unit {
        if (let Some(binding) <- key.externalBinding()) {
            binding.requireProvider(provider)
            if (legacySigner.isSome() || legacyDecryptor.isSome()) {
                throw IllegalArgumentException("Handshake callbacks cannot override a bound external TLS key")
            }
            fixed = Some(binding)
        }
    }

    func signer(engine: TlsEngine, algorithm: TlsSignatureAlgorithm): TlsExternalSigner {
        if (let Some(key) <- binding(engine)) {
            key.requireAlgorithm(algorithm)
            return key.signer
        }
        legacySigner.getOrThrow({ => missingKeyService("signature") })
    }

    func decryptor(engine: TlsEngine): TlsExternalDecryptor {
        let service = if (let Some(key) <- binding(engine)) { key.decryptor } else { legacyDecryptor }
        service.getOrThrow({ => missingKeyService("decryption") })
    }

    private func binding(engine: TlsEngine): ?TlsExternalKey {
        let selected = if (let Some(bound) <- (engine as TlsBoundExternalKeyEngine)) {
            bound.pendingExternalKey()
        } else { None<TlsExternalKey> }
        if (let Some(key) <- selected) {
            key.requireProvider(provider)
            if (!routed) {
                if (let Some(expected) <- fixed && refEq(key, expected)) { return selected }
                throw TlsException(TlsErrorCode.ProviderMismatch, "Engine requested a different TLS private key")
            }
        } else if (fixed.isSome() || routed) {
            throw missingKeyService("credential binding")
        }
        selected
    }
}

private func missingKeyService(operation: String): TlsException {
    TlsException(TlsErrorCode.UnsupportedCapability, "The pending TLS request has no ${operation} service")
}
