package oros_awslc

import oros.tls.{TlsErrorCode, TlsException, TlsExternalKey, TlsSignatureAlgorithm}

/* The borrowed pointers are pinned only for a single bounded C call. Native
 * configuration and result acceptance synchronously copy all retained bytes. */
func withPinnedKeyData<T, R>(bytes: Array<T>, call: (CPointer<T>) -> R): R where T <: CType {
    unsafe {
        let raw = acquireArrayRawData(bytes)
        try { call(raw.pointer) } finally { releaseArrayRawData(raw) }
    }
}

func validateExternalLeaf(leaf: Array<Byte>, key: TlsExternalKey): Unit {
    let spki = key.subjectPublicKeyInfoDer()
    withPinnedKeyData(leaf, { certificate =>
        let result = withPinnedKeyData(spki, { raw => unsafe {
            oros_tls_identity_validate_spki(certificate, UInt64(leaf.size), raw, UInt64(spki.size))
        } })
        checkExternalIdentity(result, "Invalid or mismatched external key and TLS leaf")
        if (key.hasDecryptor) {
            let eligible = unsafe { oros_tls_identity_validate_external_rsa(certificate, UInt64(leaf.size)) }
            checkExternalIdentity(eligible, "External decryptor requires a bounded RSA leaf key")
        }
    })
}

private func checkExternalIdentity(status: Int32, reason: String): Unit {
    if (status != ProviderOk) {
        let code = if (status == ProviderCertificateInvalid) { TlsErrorCode.IdentityMismatch }
            else { TlsErrorCode.ProviderFailure }
        throw TlsException(code, reason, providerStatus: status)
    }
}

func configureExternalKey(handle: UInt64, leaf: Array<Byte>, key: TlsExternalKey): Unit {
    let schemes = key.signatureAlgorithms()
    let native = Array<UInt16>(schemes.size, { index => UInt16(schemes[index].code) })
    withPinnedKeyData(leaf, { certificate =>
        let configured = withPinnedKeyData(native, { codes => unsafe {
            oros_tls_engine_set_external_signer(handle, certificate, UInt64(leaf.size), codes, UInt64(native.size))
        } })
        checkKeyStatus("could not install the external signing key", configured)
    })
    if (key.hasDecryptor) {
        checkKeyStatus("could not install the raw RSA service", unsafe { oros_tls_engine_enable_external_decryptor(handle) })
    }
}

func checkKeyStatus(reason: String, status: Int32): Unit {
    if (status != ProviderOk) { throw TlsException(TlsErrorCode.PrivateKeyFailure, reason, providerStatus: status) }
}

func nativeSignatureAlgorithm(handle: UInt64): TlsSignatureAlgorithm {
    let code = Array<UInt16>(1, repeat: 0u16)
    let _ = inspectNativeKeyRequest([], code, { algorithm, data, capacity, size =>
        unsafe { oros_tls_engine_external_signature_request(handle, algorithm, data, capacity, size) }
    })
    TlsSignatureAlgorithm.fromCode(Int32(code[0])).getOrThrow({ =>
        TlsException(TlsErrorCode.PrivateKeyFailure, "Provider requested an unsupported signature scheme")
    })
}

private func inspectNativeKeyRequest(output: Array<Byte>, code: Array<UInt16>,
    query: (CPointer<UInt16>, CPointer<UInt8>, UInt64, CPointer<UInt64>) -> Int32): UInt64 {
    let count = Array<UInt64>(1, repeat: 0u64)
    let status = withPinnedKeyData(code, { scheme => withPinnedKeyData(count, { size =>
        if (output.isEmpty()) { query(scheme, CPointer<UInt8>(), 0u64, size) }
        else { withPinnedKeyData(output, { data => query(scheme, data, UInt64(output.size), size) }) }
    }) })
    checkKeyStatus("could not read the pending TLS private key request", status)
    count[0]
}

/* Caller holds the engine gate across both native reads of the same request. */
func nativeKeyInput(handle: UInt64, signing: Bool): Array<Byte> {
    let query = { scheme: CPointer<UInt16>, data: CPointer<UInt8>, capacity: UInt64, size: CPointer<UInt64> =>
        unsafe {
            if (signing) { oros_tls_engine_external_signature_request(handle, scheme, data, capacity, size) }
            else { oros_tls_engine_external_decryption_request(handle, data, capacity, size) }
        }
    }
    let code = Array<UInt16>(1, repeat: 0u16)
    let count = inspectNativeKeyRequest([], code, query)
    let maximum = if (signing) { 65536u64 } else { 1024u64 }
    if (count == 0u64 || count > maximum) {
        throw TlsException(TlsErrorCode.PrivateKeyFailure, "Pending TLS private key input exceeds its bound")
    }
    let input = Array<Byte>(Int64(count), repeat: 0u8)
    if (inspectNativeKeyRequest(input, code, query) != count) {
        throw TlsException(TlsErrorCode.PrivateKeyFailure, "Pending TLS private key input size changed")
    }
    input
}

func finishNativeKey(handle: UInt64, result: Array<Byte>, signing: Bool): Unit {
    let status = withPinnedKeyData(result, { bytes => unsafe {
        if (signing) { oros_tls_engine_complete_external_signature(handle, bytes, UInt64(result.size)) }
        else { oros_tls_engine_complete_external_decryption(handle, bytes, UInt64(result.size)) }
    } })
    checkKeyStatus("provider refused the external TLS private key result", status)
}
