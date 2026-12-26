/* Private accelerated SHA-256 backend for runtime-layer bulk measurement.
 *
 * The fs-verity Merkle construction hashes one 4096-byte leaf per data block.
 * That is the hot path when an unsealed package is measured (97 ms median on
 * a 9.8 MB native library), while a sealed file costs a single kernel ioctl.
 * This header reuses a SHA-256 implementation that is already resident in the
 * process, if one is: OpenSSL's libcrypto is mapped by the Cangjie runtime in
 * real hosts, and its SHA-256 uses the vetted vectorised code paths.
 *
 * Safety rules:
 *  - No library is ever loaded. Only already-loaded libcrypto sonames are
 *    looked up with RTLD_NOLOAD; nothing is chosen by path, glob or search.
 *  - Only the single, public, stable `SHA256(data, len, out)` entry point is
 *    resolved. Its behaviour is validated here against known answer vectors
 *    before first use, so an ABI or symbol mismatch can never produce a wrong
 *    digest.
 *  - Resolving is done exactly once per process; there is no digest cache and
 *    every call still hashes the real caller-provided bytes.
 *  - If no libcrypto is resident, or validation fails, the caller's own local
 *    SHA-256 stays authoritative. No caller gains a dependency on OpenSSL and
 *    this translation unit still links against libc alone.
 *
 * `SHA256` is present in libcrypto 1.1, 3.x and 4.x with the same signature,
 * and unlike the deprecated SHA256_Init/Update/Final trio it needs no public
 * context struct layout to be assumed here.
 */
#ifndef AXYNDRA_LAYER_SHA256_BULK_H
#define AXYNDRA_LAYER_SHA256_BULK_H

#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif

#include <dlfcn.h>
#include <pthread.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

#define LA_BULK_BLOCK_BYTES 4096u
#define LA_BULK_DIGEST_BYTES 32u

typedef int (*la_bulk_sha256_fn)(const unsigned char *, size_t, unsigned char *);

static la_bulk_sha256_fn la_bulk_sha256_symbol;
static void *la_bulk_sha256_handle; /* kept resident for the pointer's lifetime */
static int la_bulk_sha256_state; /* 0 = untried, 1 = available, -1 = local only */
static pthread_once_t la_bulk_sha256_once = PTHREAD_ONCE_INIT;

static int la_bulk_sha256_matches(la_bulk_sha256_fn function,
    const unsigned char *message, size_t length, const char *expected_hex) {
    static const char digits[] = "0123456789abcdef";
    unsigned char digest[LA_BULK_DIGEST_BYTES];
    memset(digest, 0, sizeof(digest));
    function(message, length, digest);
    for (size_t index = 0; index < LA_BULK_DIGEST_BYTES; ++index) {
        if (digits[digest[index] / 16] != expected_hex[index * 2] ||
            digits[digest[index] % 16] != expected_hex[index * 2 + 1]) {
            return 0;
        }
    }
    return 1;
}

/* Resolve once. Only already-loaded libraries are consulted. */
static void la_bulk_sha256_resolve(void) {
    static const char *const sonames[] = {
        "libcrypto.so.3", "libcrypto.so.4", "libcrypto.so.1.1", "libcrypto.so"
    };
    static const char *const abc =
        "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad";
    static const char *const zeros4096 =
        "ad7facb2586fc6e966c004d7d1d16b024f5805ff7cb47c7a85dabd8b48892ca7";
    unsigned char block[LA_BULK_BLOCK_BYTES];
    la_bulk_sha256_state = -1;
    for (size_t index = 0; index < sizeof(sonames) / sizeof(sonames[0]); ++index) {
        void *handle = dlopen(sonames[index], RTLD_NOW | RTLD_LOCAL | RTLD_NOLOAD);
        if (handle == NULL) continue;
        la_bulk_sha256_fn function = (la_bulk_sha256_fn)dlsym(handle, "SHA256");
        if (function == NULL) continue;
        /* Known-answer validation before any caller bytes are trusted. */
        if (!la_bulk_sha256_matches(function, (const unsigned char *)"abc", 3, abc)) continue;
        memset(block, 0, sizeof(block));
        if (!la_bulk_sha256_matches(function, block, sizeof(block), zeros4096)) continue;
        la_bulk_sha256_symbol = function;
        /* Deliberately never dlclose: the resolved pointer stays valid for
         * the whole process lifetime. The handle is stored to make that
         * ownership explicit instead of an implicit leak. */
        la_bulk_sha256_handle = handle;
        la_bulk_sha256_state = 1;
        return;
    }
}

/* Hash one Merkle block: the caller's `used` bytes followed by zero padding to
 * a full 4096-byte block. Returns 1 when OpenSSL produced `out`, 0 when the
 * caller must fall back to the local implementation. `used` may be 0..4096. */
static int la_bulk_sha256_block(const uint8_t *data, size_t used,
    uint8_t out[LA_BULK_DIGEST_BYTES]) {
    if (used > LA_BULK_BLOCK_BYTES) return 0;
    pthread_once(&la_bulk_sha256_once, la_bulk_sha256_resolve);
    if (la_bulk_sha256_state != 1) return 0;
    if (used == LA_BULK_BLOCK_BYTES) {
        la_bulk_sha256_symbol(data, LA_BULK_BLOCK_BYTES, out);
        return 1;
    }
    uint8_t padded[LA_BULK_BLOCK_BYTES];
    if (used > 0) memcpy(padded, data, used);
    memset(padded + used, 0, LA_BULK_BLOCK_BYTES - used);
    la_bulk_sha256_symbol(padded, LA_BULK_BLOCK_BYTES, out);
    return 1;
}

#endif /* AXYNDRA_LAYER_SHA256_BULK_H */
