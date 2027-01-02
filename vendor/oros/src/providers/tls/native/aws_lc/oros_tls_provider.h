#ifndef OROS_TLS_PROVIDER_H
#define OROS_TLS_PROVIDER_H

/*
 * Oros TLS provider ABI, version 2.
 *
 * Version 2 adds `oros_tls_engine_set_optional_alpn_protocols`: it offers the
 * same wire list but lets a peer select nothing, which an adaptive HTTP caller
 * that can honour either protocol needs. Version 1 behaviour is unchanged.
 *
 * Source: Wirestack `native/tls/aws_lc/wirestack_tls_provider.h` at commit
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; see
 * THIRD_PARTY_NOTICES.md and docs/oros/wirestack-tls.md).
 *
 * Oros prefixes the provider ABI with oros_tls_/OROS_TLS_. The static
 * archive also contains AWS-LC; do not combine competing SSL archives in
 * one link. Key logging is disabled in production builds. The optional
 * WebSocket helpers remain native functions, not a dependency of HTTP.
 */

#include <stddef.h>
#include <stdint.h>

#if defined(__cplusplus)
extern "C" {
#endif

enum oros_tls_provider_status {
    OROS_TLS_PROVIDER_OK = 0,
    OROS_TLS_PROVIDER_INVALID_ARGUMENT = 1,
    OROS_TLS_PROVIDER_OUT_OF_MEMORY = 2,
    OROS_TLS_PROVIDER_CLOSED = 3,
    OROS_TLS_PROVIDER_RANDOM_FAILED = 4,
    OROS_TLS_PROVIDER_ENGINE_FAILED = 5,
    OROS_TLS_PROVIDER_CERTIFICATE_INVALID = 6,
    OROS_TLS_PROVIDER_LIMIT_EXCEEDED = 7
};

enum oros_tls_engine_role {
    OROS_TLS_ENGINE_CLIENT = 0,
    OROS_TLS_ENGINE_SERVER = 1
};

enum oros_tls_engine_step {
    OROS_TLS_ENGINE_COMPLETE = 0,
    OROS_TLS_ENGINE_WANT_READ = 1,
    OROS_TLS_ENGINE_WANT_WRITE = 2,
    OROS_TLS_ENGINE_NEED_SIGNATURE = 3,
    OROS_TLS_ENGINE_NEED_SERVER_SELECTION = 4,
    OROS_TLS_ENGINE_NEED_DECRYPTION = 5
};

enum oros_tls_engine_io_step {
    OROS_TLS_ENGINE_IO_COMPLETE = 0,
    OROS_TLS_ENGINE_IO_WANT_READ = 1,
    OROS_TLS_ENGINE_IO_WANT_WRITE = 2,
    OROS_TLS_ENGINE_IO_CLOSED = 3,
    OROS_TLS_ENGINE_IO_SHUTDOWN_SENT = 4
};

/* Provider-neutral diagnostic classes. Values are part of the C ABI. */
enum oros_tls_error_class {
    OROS_TLS_ERROR_PROVIDER_FAILURE = 0,
    OROS_TLS_ERROR_PROTOCOL_VIOLATION = 1,
    OROS_TLS_ERROR_UNSUPPORTED_VERSION = 2,
    OROS_TLS_ERROR_NO_SHARED_CIPHER = 3,
    OROS_TLS_ERROR_NO_SHARED_ALPN = 4,
    OROS_TLS_ERROR_CERTIFICATE_UNTRUSTED = 5,
    OROS_TLS_ERROR_IDENTITY_MISMATCH = 6,
    OROS_TLS_ERROR_CERTIFICATE_EXPIRED = 7,
    OROS_TLS_ERROR_CERTIFICATE_REVOKED = 8,
    OROS_TLS_ERROR_CLIENT_CERTIFICATE_REQUIRED = 9,
    OROS_TLS_ERROR_PRIVATE_KEY_FAILURE = 10,
    OROS_TLS_ERROR_PEER_ALERT = 11,
    OROS_TLS_ERROR_INVALID_RECORD = 12,
    OROS_TLS_ERROR_BAD_MAC = 13,
    OROS_TLS_ERROR_SESSION_FAILURE = 14
};

enum oros_tls_provider_capability {
    OROS_TLS_CAP_CUSTOM_ROOTS = UINT64_C(1) << 0,
    OROS_TLS_CAP_CLIENT_CERT = UINT64_C(1) << 1,
    OROS_TLS_CAP_SERVER = UINT64_C(1) << 2,
    OROS_TLS_CAP_TLS12 = UINT64_C(1) << 3,
    OROS_TLS_CAP_TLS13 = UINT64_C(1) << 4,
    OROS_TLS_CAP_HTTP2 = UINT64_C(1) << 5,
    OROS_TLS_CAP_EXTERNAL_SIGNER = UINT64_C(1) << 6,
    OROS_TLS_CAP_SESSION_RESUMPTION = UINT64_C(1) << 7,
    OROS_TLS_CAP_SECURE_RANDOM = UINT64_C(1) << 8,
    OROS_TLS_CAP_EXTERNAL_DECRYPTOR = UINT64_C(1) << 9,
    OROS_TLS_CAP_KEY_LOG = UINT64_C(1) << 10
};

uint32_t oros_tls_provider_abi_version(void);
int32_t oros_tls_provider_create(uint64_t *out_handle);
void oros_tls_provider_destroy(uint64_t handle);
const char *oros_tls_provider_id(uint64_t handle);
const char *oros_tls_provider_version(uint64_t handle);
const char *oros_tls_provider_fingerprint(uint64_t handle);
const char *oros_tls_provider_build_fingerprint(uint64_t handle);
const char *oros_tls_provider_backend(uint64_t handle);
const char *oros_tls_provider_patch_level(uint64_t handle);
const char *oros_tls_provider_target_triple(uint64_t handle);
int32_t oros_tls_provider_external_openssl_dependency(uint64_t handle);
uint64_t oros_tls_provider_capabilities(uint64_t handle);
int32_t oros_tls_provider_random(uint64_t handle, uint8_t *output, uint64_t size);
int32_t oros_tls_sha256(
    const uint8_t *input,
    uint64_t size,
    uint8_t out_digest[32]
);
/* Explicit provider helpers; importing plaintext HTTP does not select them. */
int32_t oros_tls_websocket_random(uint8_t *output, uint64_t size);
int32_t oros_tls_websocket_base64(
    const uint8_t *input,
    uint64_t size,
    uint8_t *output,
    uint64_t output_capacity,
    uint64_t *out_size
);
int32_t oros_tls_websocket_sha1_base64(
    const uint8_t *input,
    uint64_t size,
    uint8_t *output,
    uint64_t output_capacity,
    uint64_t *out_size
);
int32_t oros_tls_certificate_validate_der(
    const uint8_t *input,
    uint64_t size,
    uint64_t maximum_extensions,
    uint64_t *out_extension_count
);
int32_t oros_tls_certificate_subject_alt_names(
    const uint8_t *input,
    uint64_t size,
    uint8_t *output,
    uint64_t output_capacity,
    uint64_t *out_required_size,
    uint64_t *out_dns_count,
    uint64_t *out_ip_count
);
int32_t oros_tls_private_key_validate_pkcs8(
    const uint8_t *input,
    uint64_t size
);
int32_t oros_tls_identity_validate_pkcs8(
    const uint8_t *leaf_certificate,
    uint64_t leaf_certificate_size,
    const uint8_t *private_key,
    uint64_t private_key_size
);
int32_t oros_tls_identity_validate_spki(
    const uint8_t *leaf_certificate,
    uint64_t leaf_certificate_size,
    const uint8_t *subject_public_key_info,
    uint64_t subject_public_key_info_size
);
int32_t oros_tls_identity_validate_external_rsa(
    const uint8_t *leaf_certificate,
    uint64_t leaf_certificate_size
);

int32_t oros_tls_engine_create(
    uint64_t provider_handle,
    int32_t role,
    int32_t minimum_tls_version,
    int32_t maximum_tls_version,
    uint64_t *out_engine_handle
);
/* Configurable as a server, but this handle cannot handshake or access the
 * provider's ticket key. Destroy it after installing the candidate inputs. */
int32_t oros_tls_engine_create_server_preflight(
    uint64_t provider_handle,
    int32_t minimum_tls_version,
    int32_t maximum_tls_version,
    uint64_t *out_engine_handle
);
void oros_tls_engine_destroy(uint64_t engine_handle);
int32_t oros_tls_engine_add_trust_anchor_der(
    uint64_t engine_handle,
    const uint8_t *input,
    uint64_t size
);
int32_t oros_tls_engine_add_spki_sha256_pin(
    uint64_t engine_handle,
    const uint8_t digest[32],
    int32_t scope
);
/* Import immutable PEM before handshake. kind: 0 bundle, 1 indexed cert,
 * 2 indexed CRL. Destroy the unpublished engine on any configuration failure. */
int32_t oros_tls_engine_import_system_pem(uint64_t engine_handle, const uint8_t *pem,
    uint64_t size, int32_t kind, uint32_t hash, uint32_t *out_anchors);
int32_t oros_tls_engine_load_verify_locations(
    uint64_t engine_handle,
    const char *certificate_bundle,
    const char *hashed_certificate_directory
);
int32_t oros_tls_engine_load_verify_bundle(
    uint64_t engine_handle,
    const char *certificate_bundle
);
int32_t oros_tls_engine_load_verify_directory(
    uint64_t engine_handle,
    const char *hashed_certificate_directory
);
int32_t oros_tls_engine_set_server_name(
    uint64_t engine_handle,
    const char *server_name
);
int32_t oros_tls_engine_set_dns_reference_identity(
    uint64_t engine_handle,
    const char *dns_name
);
int32_t oros_tls_engine_set_ip_reference_identity(
    uint64_t engine_handle,
    const uint8_t *address,
    uint64_t size
);
int32_t oros_tls_engine_enable_peer_verification(uint64_t engine_handle);
int32_t oros_tls_engine_configure_client_authentication(
    uint64_t engine_handle,
    int32_t required
);
int32_t oros_tls_engine_set_alpn_protocols(
    uint64_t engine_handle,
    const uint8_t *protocols,
    uint64_t protocols_size
);
/*
 * Same offer as `set_alpn_protocols`, but a peer that selects nothing is not a
 * failure. Client role only: a server must still select from its own list, so
 * the call refuses a server engine instead of silently weakening it.
 */
int32_t oros_tls_engine_set_optional_alpn_protocols(
    uint64_t engine_handle,
    const uint8_t *protocols,
    uint64_t protocols_size
);
int32_t oros_tls_engine_set_protocol_versions(
    uint64_t engine_handle,
    int32_t minimum_tls_version,
    int32_t maximum_tls_version
);
int32_t oros_tls_engine_set_session_id_context(
    uint64_t engine_handle,
    const uint8_t *context,
    uint64_t context_size
);
int32_t oros_tls_engine_offer_session(
    uint64_t engine_handle,
    const uint8_t *session,
    uint64_t session_size
);
int32_t oros_tls_engine_pending_session(
    uint64_t engine_handle,
    uint8_t *output,
    uint64_t output_capacity,
    uint64_t *out_required_size,
    uint64_t *out_lifetime_seconds,
    int32_t *out_single_use
);
int32_t oros_tls_engine_enable_server_name_selection(uint64_t engine_handle);
int32_t oros_tls_engine_server_name_selection_request(
    uint64_t engine_handle,
    uint8_t *output,
    uint64_t output_capacity,
    uint64_t *out_required_size
);
int32_t oros_tls_engine_complete_server_name_selection(uint64_t engine_handle);
int32_t oros_tls_engine_fail_server_name_selection(uint64_t engine_handle);
int32_t oros_tls_engine_set_identity_pkcs8(
    uint64_t engine_handle,
    const uint8_t *leaf_certificate,
    uint64_t leaf_certificate_size,
    const uint8_t *private_key,
    uint64_t private_key_size
);
int32_t oros_tls_engine_add_identity_chain_certificate_der(
    uint64_t engine_handle,
    const uint8_t *certificate,
    uint64_t certificate_size
);
int32_t oros_tls_engine_set_external_signer(
    uint64_t engine_handle,
    const uint8_t *leaf_certificate,
    uint64_t leaf_certificate_size,
    const uint16_t *signature_algorithms,
    uint64_t signature_algorithm_count
);
int32_t oros_tls_engine_external_signature_request(
    uint64_t engine_handle,
    uint16_t *out_signature_algorithm,
    uint8_t *output,
    uint64_t output_capacity,
    uint64_t *out_required_size
);
int32_t oros_tls_engine_complete_external_signature(
    uint64_t engine_handle,
    const uint8_t *signature,
    uint64_t signature_size
);
int32_t oros_tls_engine_fail_external_signature(uint64_t engine_handle);
int32_t oros_tls_engine_enable_external_decryptor(uint64_t engine_handle);
int32_t oros_tls_engine_external_decryption_request(
    uint64_t engine_handle,
    uint8_t *output,
    uint64_t output_capacity,
    uint64_t *out_required_size
);
int32_t oros_tls_engine_complete_external_decryption(
    uint64_t engine_handle,
    const uint8_t *input,
    uint64_t size
);
int32_t oros_tls_engine_fail_external_decryption(uint64_t engine_handle);
int32_t oros_tls_engine_enable_key_log(uint64_t engine_handle);
int32_t oros_tls_engine_pending_key_log(
    uint64_t engine_handle,
    uint8_t *output,
    uint64_t output_capacity,
    uint64_t *out_required_size
);
int32_t oros_tls_engine_disable_key_log(uint64_t engine_handle);
int32_t oros_tls_engine_handshake_step(
    uint64_t engine_handle,
    int32_t *out_step
);
int32_t oros_tls_engine_last_error(
    uint64_t engine_handle,
    int32_t *out_error_class,
    int64_t *out_native_reason,
    int64_t *out_verify_result,
    int32_t *out_peer_alert
);
int32_t oros_tls_engine_handshake_info(
    uint64_t engine_handle,
    int32_t *out_tls_version,
    uint8_t *cipher_name,
    uint64_t cipher_name_capacity,
    uint64_t *out_cipher_name_size,
    uint8_t *negotiated_alpn,
    uint64_t negotiated_alpn_capacity,
    uint64_t *out_negotiated_alpn_size,
    int32_t *out_session_reused,
    int64_t *out_matched_pin_index
);
int32_t oros_tls_engine_peer_chain_der(
    uint64_t engine_handle,
    uint8_t *output,
    uint64_t output_capacity,
    uint64_t *out_required_size,
    uint64_t *out_certificate_count
);
int32_t oros_tls_engine_pending_ciphertext(
    uint64_t engine_handle,
    uint64_t *out_size
);
int32_t oros_tls_engine_drain_ciphertext(
    uint64_t engine_handle,
    uint8_t *output,
    uint64_t size,
    uint64_t *out_read
);
int32_t oros_tls_engine_feed_ciphertext(
    uint64_t engine_handle,
    const uint8_t *input,
    uint64_t size,
    uint64_t *out_written
);
int32_t oros_tls_engine_read_plaintext(
    uint64_t engine_handle,
    uint8_t *output,
    uint64_t size,
    uint64_t *out_read,
    int32_t *out_step
);
int32_t oros_tls_engine_write_plaintext(
    uint64_t engine_handle,
    const uint8_t *input,
    uint64_t size,
    uint64_t *out_written,
    int32_t *out_step
);
int32_t oros_tls_engine_shutdown_step(
    uint64_t engine_handle,
    int32_t *out_step
);

#if defined(__cplusplus)
}
#endif

#endif
