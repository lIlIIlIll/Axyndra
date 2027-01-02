/* Links against the single delivered static provider, not system SSL. */
#include "oros_tls_provider.h"
#include <string.h>

int main(int argc, char **argv) {
    uint64_t provider = 0, engine = 0, drained = 0;
    uint64_t plaintext = 0;
    unsigned char hello[8192], random[32];
    int32_t step = -1;
    int status = 1;
    if (argc != 3 || oros_tls_provider_abi_version() != 2 || oros_tls_provider_create(&provider)) return 1;
    if (strcmp(oros_tls_provider_id(provider), "aws-lc") || strcmp(oros_tls_provider_version(provider), "5.5.0") ||
        strcmp(oros_tls_provider_backend(provider), "aws-lc-static") ||
        strcmp(oros_tls_provider_fingerprint(provider), argv[1]) ||
        strcmp(oros_tls_provider_build_fingerprint(provider), argv[2]) ||
        strcmp(oros_tls_provider_target_triple(provider), "x86_64-unknown-linux-gnu") ||
        oros_tls_provider_external_openssl_dependency(provider) != 0) goto done;
    uint64_t caps = oros_tls_provider_capabilities(provider);
    if ((caps & OROS_TLS_CAP_SECURE_RANDOM) == 0 || (caps & OROS_TLS_CAP_KEY_LOG) != 0 ||
        oros_tls_provider_random(provider, random, sizeof(random))) goto done;
    if (oros_tls_engine_create_server_preflight(provider, 12, 13, &engine) ||
        oros_tls_engine_handshake_step(engine, &step) != OROS_TLS_PROVIDER_INVALID_ARGUMENT ||
        oros_tls_engine_read_plaintext(engine, hello, sizeof(hello), &plaintext, &step) !=
            OROS_TLS_PROVIDER_INVALID_ARGUMENT ||
        oros_tls_engine_write_plaintext(engine, random, sizeof(random), &plaintext, &step) !=
            OROS_TLS_PROVIDER_INVALID_ARGUMENT ||
        oros_tls_engine_shutdown_step(engine, &step) != OROS_TLS_PROVIDER_INVALID_ARGUMENT ||
        oros_tls_engine_pending_ciphertext(engine, &drained) || drained != 0) goto done;
    oros_tls_engine_destroy(engine);
    engine = 0;
    if (oros_tls_engine_create(provider, OROS_TLS_ENGINE_CLIENT, 12, 13, &engine) ||
        oros_tls_engine_handshake_step(engine, &step) || step != OROS_TLS_ENGINE_WANT_READ ||
        oros_tls_engine_drain_ciphertext(engine, hello, sizeof(hello), &drained)) goto done;
    if (drained < 11 || hello[0] != 22 || hello[1] != 3 || hello[5] != 1 ||
        ((uint64_t)hello[3] * 256 + hello[4] + 5 > drained)) goto done;
    status = 0;
done:
    if (engine != 0) oros_tls_engine_destroy(engine);
    oros_tls_provider_destroy(provider);
    return status;
}
