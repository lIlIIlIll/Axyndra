/*
 * Oros TLS provider module: the AWS-LC static provider selected explicitly.
 *
 * Source: Wirestack `src/internal/tls_engine/{package,engine}.cj` at commit
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; see
 * THIRD_PARTY_NOTICES.md and docs/oros/wirestack-tls.md).
 *
 * Changed for Oros: this is a separate CJPM module (`oros_awslc`), not a
 * package inside `oros`; the foreign symbols carry the `oros_tls_` prefix of
 * `native/aws_lc/oros_tls_provider.c`; the module implements only the sealed
 * `oros.tls.TlsProvider`/`TlsEngine` contracts and never exposes a handle,
 * a `CString` or a native status as an Oros type. Sessions, SNI selection and
 * external signers are wired through this module; the test key-log hook is
 * disabled in release builds and refused rather than faked.
 *
 * Importing this module links no archive by itself: the manifest declares no
 * `[target.*.ffi.c]` entry. A consumer that wants the provider links
 * `liboros_tls_awslc_provider.a` explicitly, which is what keeps `oros`,
 * `oros.http` and a plain consumer free of TLS.
 */

package oros_awslc


/* ---- C ABI ---- */

let ProviderOk: Int32 = 0
let ProviderCertificateInvalid: Int32 = 6
/* Bumped with `oros_tls_engine_set_optional_alpn_protocols`: an archive from
 * before it must be refused rather than linked against half of this header. */
let ProviderAbiVersion: UInt32 = 2u32
let EngineClient: Int32 = 0
let EngineServer: Int32 = 1

foreign func oros_tls_provider_abi_version(): UInt32
foreign func oros_tls_provider_create(outHandle: CPointer<UInt64>): Int32
foreign func oros_tls_provider_destroy(handle: UInt64): Unit
foreign func oros_tls_provider_id(handle: UInt64): CString
foreign func oros_tls_provider_version(handle: UInt64): CString
foreign func oros_tls_provider_fingerprint(handle: UInt64): CString
foreign func oros_tls_provider_build_fingerprint(handle: UInt64): CString
foreign func oros_tls_provider_backend(handle: UInt64): CString
foreign func oros_tls_provider_patch_level(handle: UInt64): CString
foreign func oros_tls_provider_target_triple(handle: UInt64): CString
foreign func oros_tls_provider_external_openssl_dependency(handle: UInt64): Int32
foreign func oros_tls_provider_capabilities(handle: UInt64): UInt64
foreign func oros_tls_provider_random(handle: UInt64, output: CPointer<UInt8>, size: UInt64): Int32
foreign func oros_tls_sha256(input: CPointer<UInt8>, size: UInt64, output: CPointer<UInt8>): Int32

foreign func oros_tls_engine_create(providerHandle: UInt64, role: Int32, minimumTlsVersion: Int32,
    maximumTlsVersion: Int32, outEngineHandle: CPointer<UInt64>): Int32
foreign func oros_tls_engine_create_server_preflight(providerHandle: UInt64, minimumTlsVersion: Int32,
    maximumTlsVersion: Int32, outEngineHandle: CPointer<UInt64>): Int32
foreign func oros_tls_engine_destroy(engineHandle: UInt64): Unit
foreign func oros_tls_engine_add_trust_anchor_der(engineHandle: UInt64, input: CPointer<UInt8>,
    size: UInt64): Int32
foreign func oros_tls_engine_add_spki_sha256_pin(engineHandle: UInt64, digest: CPointer<UInt8>,
    scope: Int32): Int32
foreign func oros_tls_engine_set_server_name(engineHandle: UInt64, serverName: CString): Int32
foreign func oros_tls_engine_set_dns_reference_identity(engineHandle: UInt64,
    dnsName: CString): Int32
foreign func oros_tls_engine_set_ip_reference_identity(engineHandle: UInt64,
    address: CPointer<UInt8>, size: UInt64): Int32
foreign func oros_tls_engine_enable_peer_verification(engineHandle: UInt64): Int32
foreign func oros_tls_engine_configure_client_authentication(engineHandle: UInt64,
    required: Int32): Int32
foreign func oros_tls_engine_set_alpn_protocols(engineHandle: UInt64, protocols: CPointer<UInt8>,
    protocolsSize: UInt64): Int32
foreign func oros_tls_engine_set_optional_alpn_protocols(engineHandle: UInt64, protocols: CPointer<UInt8>,
    size: UInt64): Int32
foreign func oros_tls_engine_set_protocol_versions(engineHandle: UInt64, minimum: Int32, maximum: Int32): Int32
foreign func oros_tls_engine_set_identity_pkcs8(engineHandle: UInt64,
    leafCertificate: CPointer<UInt8>, leafCertificateSize: UInt64, privateKey: CPointer<UInt8>,
    privateKeySize: UInt64): Int32
foreign func oros_tls_engine_add_identity_chain_certificate_der(engineHandle: UInt64,
    certificate: CPointer<UInt8>, certificateSize: UInt64): Int32
foreign func oros_tls_engine_import_system_pem(engine: UInt64, pem: CPointer<UInt8>, size: UInt64,
    kind: Int32, hash: UInt32, anchors: CPointer<UInt32>): Int32
foreign func oros_tls_engine_set_session_id_context(engine: UInt64, partition: CPointer<UInt8>,
    partitionSize: UInt64): Int32
foreign func oros_tls_engine_offer_session(engineHandle: UInt64, session: CPointer<UInt8>,
    sessionSize: UInt64): Int32
foreign func oros_tls_engine_pending_session(engineHandle: UInt64, output: CPointer<UInt8>,
    outputCapacity: UInt64, outRequiredSize: CPointer<UInt64>,
    outLifetimeSeconds: CPointer<UInt64>, outSingleUse: CPointer<Int32>): Int32
foreign func oros_tls_engine_enable_server_name_selection(engineHandle: UInt64): Int32
foreign func oros_tls_engine_server_name_selection_request(engineHandle: UInt64,
    output: CPointer<UInt8>, outputCapacity: UInt64, outRequiredSize: CPointer<UInt64>): Int32
foreign func oros_tls_engine_complete_server_name_selection(engineHandle: UInt64): Int32
foreign func oros_tls_engine_fail_server_name_selection(engineHandle: UInt64): Int32
foreign func oros_tls_identity_validate_spki(leaf: CPointer<UInt8>, leafSize: UInt64,
    spki: CPointer<UInt8>, spkiSize: UInt64): Int32
foreign func oros_tls_identity_validate_external_rsa(leaf: CPointer<UInt8>, leafSize: UInt64): Int32
foreign func oros_tls_engine_set_external_signer(engineHandle: UInt64,
    leafCertificate: CPointer<UInt8>, leafCertificateSize: UInt64,
    signatureAlgorithms: CPointer<UInt16>, signatureAlgorithmCount: UInt64): Int32
foreign func oros_tls_engine_external_signature_request(engineHandle: UInt64,
    outSignatureAlgorithm: CPointer<UInt16>, output: CPointer<UInt8>, outputCapacity: UInt64,
    outRequiredSize: CPointer<UInt64>): Int32
foreign func oros_tls_engine_complete_external_signature(engineHandle: UInt64,
    signature: CPointer<UInt8>, signatureSize: UInt64): Int32
foreign func oros_tls_engine_fail_external_signature(engineHandle: UInt64): Int32
foreign func oros_tls_engine_enable_external_decryptor(engineHandle: UInt64): Int32
foreign func oros_tls_engine_external_decryption_request(engineHandle: UInt64,
    output: CPointer<UInt8>, outputCapacity: UInt64, outRequiredSize: CPointer<UInt64>): Int32
foreign func oros_tls_engine_complete_external_decryption(engineHandle: UInt64,
    input: CPointer<UInt8>, size: UInt64): Int32
foreign func oros_tls_engine_fail_external_decryption(engineHandle: UInt64): Int32
foreign func oros_tls_engine_handshake_step(engineHandle: UInt64, outStep: CPointer<Int32>): Int32
foreign func oros_tls_engine_last_error(engineHandle: UInt64, outErrorClass: CPointer<Int32>,
    outNativeReason: CPointer<Int64>, outVerifyResult: CPointer<Int64>,
    outPeerAlert: CPointer<Int32>): Int32
foreign func oros_tls_engine_handshake_info(engineHandle: UInt64, outTlsVersion: CPointer<Int32>,
    cipherName: CPointer<UInt8>, cipherNameCapacity: UInt64, outCipherNameSize: CPointer<UInt64>,
    negotiatedAlpn: CPointer<UInt8>, negotiatedAlpnCapacity: UInt64,
    outNegotiatedAlpnSize: CPointer<UInt64>, outSessionReused: CPointer<Int32>,
    outMatchedPinIndex: CPointer<Int64>): Int32
foreign func oros_tls_engine_peer_chain_der(engineHandle: UInt64, output: CPointer<UInt8>,
    outputCapacity: UInt64, outRequiredSize: CPointer<UInt64>,
    outCertificateCount: CPointer<UInt64>): Int32
foreign func oros_tls_engine_pending_ciphertext(engineHandle: UInt64,
    outSize: CPointer<UInt64>): Int32
foreign func oros_tls_engine_drain_ciphertext(engineHandle: UInt64, output: CPointer<UInt8>,
    size: UInt64, outRead: CPointer<UInt64>): Int32
foreign func oros_tls_engine_feed_ciphertext(engineHandle: UInt64, input: CPointer<UInt8>,
    size: UInt64, outWritten: CPointer<UInt64>): Int32
foreign func oros_tls_engine_read_plaintext(engineHandle: UInt64, output: CPointer<UInt8>,
    size: UInt64, outRead: CPointer<UInt64>, outStep: CPointer<Int32>): Int32
foreign func oros_tls_engine_write_plaintext(engineHandle: UInt64, input: CPointer<UInt8>,
    size: UInt64, outWritten: CPointer<UInt64>, outStep: CPointer<Int32>): Int32
foreign func oros_tls_engine_shutdown_step(engineHandle: UInt64, outStep: CPointer<Int32>): Int32
