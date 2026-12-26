/* Shared runtime-layer content measurement.
 *
 * Included exactly once by process4cj_native.c. All static helpers carry the
 * la_ prefix so this translation unit never collides with another include.
 *
 * A runtime-layer member is identified by its fs-verity file digest: the
 * SHA-256 of the 4096-byte, unsalted fsverity descriptor over the member's
 * actual bytes. In the sealed case the kernel produces that value through
 * FS_IOC_MEASURE_VERITY on the same held descriptor the caller will hand to
 * the sandbox. In the unsealed case this helper reads the real current bytes
 * and reproduces the identical Merkle/descriptor construction locally.
 */
#ifndef AXYNDRA_LAYER_MEASURE_H
#define AXYNDRA_LAYER_MEASURE_H

#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif

#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/types.h>
#include <sys/mman.h>
#include <linux/fsverity.h>
#include <linux/openat2.h>

#include "layer_sha256_bulk.h"

#define LA_BLOCK_BYTES 4096u
#define LA_DIGEST_BYTES 32u
#define LA_DESCRIPTOR_BYTES 256u
#define LA_MEMBER_LIMIT 129u /* 128 libraries + the entrypoint */
#define LA_MEMBER_PATH_BYTES 256u
#define LA_MEMBER_BYTES_LIMIT 268435456ll

/* Minimal SHA-256 (FIPS 180-4). No library dependency is added to the shared
 * object; the only callers are the bounded layer measurements below. */
struct la_sha256 {
    uint32_t state[8];
    uint64_t total;
    uint8_t block[64];
    size_t used;
};

static const uint32_t la_sha256_k[64] = {
    0x428a2f98u, 0x71374491u, 0xb5c0fbcfu, 0xe9b5dba5u,
    0x3956c25bu, 0x59f111f1u, 0x923f82a4u, 0xab1c5ed5u,
    0xd807aa98u, 0x12835b01u, 0x243185beu, 0x550c7dc3u,
    0x72be5d74u, 0x80deb1feu, 0x9bdc06a7u, 0xc19bf174u,
    0xe49b69c1u, 0xefbe4786u, 0x0fc19dc6u, 0x240ca1ccu,
    0x2de92c6fu, 0x4a7484aau, 0x5cb0a9dcu, 0x76f988dau,
    0x983e5152u, 0xa831c66du, 0xb00327c8u, 0xbf597fc7u,
    0xc6e00bf3u, 0xd5a79147u, 0x06ca6351u, 0x14292967u,
    0x27b70a85u, 0x2e1b2138u, 0x4d2c6dfcu, 0x53380d13u,
    0x650a7354u, 0x766a0abbu, 0x81c2c92eu, 0x92722c85u,
    0xa2bfe8a1u, 0xa81a664bu, 0xc24b8b70u, 0xc76c51a3u,
    0xd192e819u, 0xd6990624u, 0xf40e3585u, 0x106aa070u,
    0x19a4c116u, 0x1e376c08u, 0x2748774cu, 0x34b0bcb5u,
    0x391c0cb3u, 0x4ed8aa4au, 0x5b9cca4fu, 0x682e6ff3u,
    0x748f82eeu, 0x78a5636fu, 0x84c87814u, 0x8cc70208u,
    0x90befffau, 0xa4506cebu, 0xbef9a3f7u, 0xc67178f2u
};

static uint32_t la_rotr(uint32_t value, uint32_t count) {
    return (value >> count) | (value << (32u - count));
}

static void la_sha256_init(struct la_sha256 *ctx) {
    ctx->state[0] = 0x6a09e667u; ctx->state[1] = 0xbb67ae85u;
    ctx->state[2] = 0x3c6ef372u; ctx->state[3] = 0xa54ff53au;
    ctx->state[4] = 0x510e527fu; ctx->state[5] = 0x9b05688cu;
    ctx->state[6] = 0x1f83d9abu; ctx->state[7] = 0x5be0cd19u;
    ctx->total = 0; ctx->used = 0;
}

static void la_sha256_compress(struct la_sha256 *ctx, const uint8_t *block) {
    uint32_t w[64];
    for (unsigned index = 0; index < 16; ++index) {
        w[index] = ((uint32_t)block[index * 4] << 24) |
            ((uint32_t)block[index * 4 + 1] << 16) |
            ((uint32_t)block[index * 4 + 2] << 8) |
            (uint32_t)block[index * 4 + 3];
    }
    for (unsigned index = 16; index < 64; ++index) {
        uint32_t s0 = la_rotr(w[index - 15], 7) ^ la_rotr(w[index - 15], 18) ^ (w[index - 15] >> 3);
        uint32_t s1 = la_rotr(w[index - 2], 17) ^ la_rotr(w[index - 2], 19) ^ (w[index - 2] >> 10);
        w[index] = w[index - 16] + s0 + w[index - 7] + s1;
    }
    uint32_t a = ctx->state[0], b = ctx->state[1], c = ctx->state[2], d = ctx->state[3];
    uint32_t e = ctx->state[4], f = ctx->state[5], g = ctx->state[6], h = ctx->state[7];
    for (unsigned index = 0; index < 64; ++index) {
        uint32_t s1 = la_rotr(e, 6) ^ la_rotr(e, 11) ^ la_rotr(e, 25);
        uint32_t ch = (e & f) ^ ((~e) & g);
        uint32_t temp1 = h + s1 + ch + la_sha256_k[index] + w[index];
        uint32_t s0 = la_rotr(a, 2) ^ la_rotr(a, 13) ^ la_rotr(a, 22);
        uint32_t maj = (a & b) ^ (a & c) ^ (b & c);
        uint32_t temp2 = s0 + maj;
        h = g; g = f; f = e; e = d + temp1;
        d = c; c = b; b = a; a = temp1 + temp2;
    }
    ctx->state[0] += a; ctx->state[1] += b; ctx->state[2] += c; ctx->state[3] += d;
    ctx->state[4] += e; ctx->state[5] += f; ctx->state[6] += g; ctx->state[7] += h;
}

static void la_sha256_update(struct la_sha256 *ctx, const uint8_t *bytes, size_t count) {
    ctx->total += (uint64_t)count;
    while (count > 0) {
        size_t take = 64 - ctx->used;
        if (take > count) take = count;
        memcpy(ctx->block + ctx->used, bytes, take);
        ctx->used += take; bytes += take; count -= take;
        if (ctx->used == 64) { la_sha256_compress(ctx, ctx->block); ctx->used = 0; }
    }
}

static void la_sha256_final(struct la_sha256 *ctx, uint8_t out[LA_DIGEST_BYTES]) {
    uint64_t bits = ctx->total * 8u;
    uint8_t pad = 0x80u;
    la_sha256_update(ctx, &pad, 1);
    uint8_t zero = 0;
    while (ctx->used != 56) { la_sha256_update(ctx, &zero, 1); }
    uint8_t length[8];
    for (unsigned index = 0; index < 8; ++index) {
        length[index] = (uint8_t)(bits >> (56u - index * 8u));
    }
    la_sha256_update(ctx, length, 8);
    for (unsigned index = 0; index < 8; ++index) {
        out[index * 4] = (uint8_t)(ctx->state[index] >> 24);
        out[index * 4 + 1] = (uint8_t)(ctx->state[index] >> 16);
        out[index * 4 + 2] = (uint8_t)(ctx->state[index] >> 8);
        out[index * 4 + 3] = (uint8_t)ctx->state[index];
    }
}

/* openat2 beneath an owned root descriptor, never following a link. */
static int la_open_beneath(int root, const char *relative, int flags) {
#ifdef SYS_openat2
    if (relative == NULL || relative[0] == '\0' || relative[0] == '/') return -EINVAL;
    struct open_how how;
    memset(&how, 0, sizeof(how));
    how.flags = (uint64_t)(flags | O_CLOEXEC);
    how.resolve = RESOLVE_BENEATH | RESOLVE_NO_SYMLINKS | RESOLVE_NO_MAGICLINKS;
    long fd = syscall(SYS_openat2, root, relative, &how, sizeof(how));
    return fd < 0 ? -(int)errno : (int)fd;
#else
    (void)root; (void)relative; (void)flags;
    return -ENOTSUP;
#endif
}

static int la_open_absolute(const char *path, int flags) {
    int root = open("/", O_PATH | O_DIRECTORY | O_CLOEXEC);
    if (root < 0) return -errno;
    int result = la_open_beneath(root, path[0] == '/' ? path + 1 : path, flags);
    close(root);
    return result;
}

/* Hash one 4096-byte block: salt (empty here) then the zero-padded block. */
static void la_hash_block(struct la_sha256 *ctx, const uint8_t *block, size_t used) {
    uint8_t padded[LA_BLOCK_BYTES];
    if (used < LA_BLOCK_BYTES) {
        memcpy(padded, block, used);
        memset(padded + used, 0, LA_BLOCK_BYTES - used);
        la_sha256_update(ctx, padded, LA_BLOCK_BYTES);
    } else {
        la_sha256_update(ctx, block, LA_BLOCK_BYTES);
    }
}

/* One Merkle block digest, through an already-resident accelerated backend
 * when the process has one, otherwise entirely local. Both paths hash the
 * real caller bytes; nothing is cached and no library is loaded. */
static void la_block_digest(const uint8_t *data, size_t used,
    uint8_t out[LA_DIGEST_BYTES]) {
    if (la_bulk_sha256_block(data, used, out)) return;
    struct la_sha256 ctx;
    la_sha256_init(&ctx);
    la_hash_block(&ctx, data, used);
    la_sha256_final(&ctx, out);
}

/* Compute the fsverity file digest over exactly `bytes` already-verified
 * content of `fd`. Reads the descriptor itself, never the path again. */
static int la_measure_fd(int fd, char out[LA_DIGEST_BYTES * 2 + 1]) {
    struct stat st;
    if (fstat(fd, &st) != 0) return -errno;
    if (!S_ISREG(st.st_mode) || st.st_size < 0 || st.st_size > LA_MEMBER_BYTES_LIMIT) return -EINVAL;
    uint64_t data_size = (uint64_t)st.st_size;
    if (lseek(fd, 0, SEEK_SET) != 0) return -errno;

    uint8_t root[LA_DIGEST_BYTES];
    if (data_size == 0) {
        memset(root, 0, sizeof(root));
    } else {
        /* Leaf level: every 4096-byte data block hashed in order. */
        uint64_t remaining = data_size;
        uint8_t *level = NULL;
        size_t level_bytes = 0;
        size_t level_capacity = 0;
        uint8_t buffer[LA_BLOCK_BYTES];
        while (remaining > 0) {
            size_t want = remaining >= LA_BLOCK_BYTES ? LA_BLOCK_BYTES : (size_t)remaining;
            size_t filled = 0;
            while (filled < want) {
                ssize_t got = read(fd, buffer + filled, want - filled);
                if (got < 0 && errno == EINTR) continue;
                if (got <= 0) { free(level); return got == 0 ? -ESTALE : -errno; }
                filled += (size_t)got;
            }
            remaining -= want;
            uint8_t digest[LA_DIGEST_BYTES];
            la_block_digest(buffer, want, digest);
            if (level_bytes + LA_DIGEST_BYTES > level_capacity) {
                size_t next = level_capacity == 0 ? 1024 : level_capacity * 2;
                uint8_t *grown = (uint8_t *)realloc(level, next);
                if (grown == NULL) { free(level); return -ENOMEM; }
                level = grown; level_capacity = next;
            }
            memcpy(level + level_bytes, digest, LA_DIGEST_BYTES);
            level_bytes += LA_DIGEST_BYTES;
        }
        /* Upper levels until a single root hash remains. */
        while (level_bytes > LA_DIGEST_BYTES) {
            size_t next_bytes = 0;
            for (size_t offset = 0; offset < level_bytes; offset += LA_BLOCK_BYTES) {
                size_t want = level_bytes - offset;
                if (want > LA_BLOCK_BYTES) want = LA_BLOCK_BYTES;
                uint8_t node[LA_DIGEST_BYTES];
                la_block_digest(level + offset, want, node);
                memcpy(level + next_bytes, node, LA_DIGEST_BYTES);
                next_bytes += LA_DIGEST_BYTES;
            }
            level_bytes = next_bytes;
        }
        memcpy(root, level, LA_DIGEST_BYTES);
        free(level);
    }

    uint8_t descriptor[LA_DESCRIPTOR_BYTES];
    memset(descriptor, 0, sizeof(descriptor));
    descriptor[0] = 1;                        /* version */
    descriptor[1] = FS_VERITY_HASH_ALG_SHA256;
    descriptor[2] = 12;                       /* log2(4096) */
    descriptor[3] = 0;                        /* no salt */
    for (unsigned index = 0; index < 8; ++index) {
        descriptor[8 + index] = (uint8_t)(data_size >> (index * 8u));
    }
    memcpy(descriptor + 16, root, LA_DIGEST_BYTES);
    struct la_sha256 final_hash;
    la_sha256_init(&final_hash);
    la_sha256_update(&final_hash, descriptor, sizeof(descriptor));
    uint8_t digest[LA_DIGEST_BYTES];
    la_sha256_final(&final_hash, digest);
    static const char digits[] = "0123456789abcdef";
    for (unsigned index = 0; index < LA_DIGEST_BYTES; ++index) {
        out[index * 2] = digits[digest[index] / 16];
        out[index * 2 + 1] = digits[digest[index] % 16];
    }
    out[LA_DIGEST_BYTES * 2] = '\0';
    return 0;
}

/* Measure one member through its own O_RDONLY descriptor. When the file is
 * sealed the kernel digest of the actual descriptor is used and its own
 * descriptor hash is read back for comparison; when it is unsealed (or the
 * filesystem cannot measure) the Merkle construction above is used. The
 * caller-supplied expected bytes/mode are already validated by Cangjie. */
static int la_measure_member_report(int fd, const char *expected_hex,
    char out[LA_DIGEST_BYTES * 2 + 1], int *unsealed) {
    if (expected_hex == NULL || strlen(expected_hex) != LA_DIGEST_BYTES * 2) return -EINVAL;
    struct fsverity_digest *measured = (struct fsverity_digest *)calloc(1, 4 + 64);
    if (measured == NULL) return -ENOMEM;
    measured->digest_algorithm = 0;
    measured->digest_size = 64;
    int result = ioctl(fd, FS_IOC_MEASURE_VERITY, measured) == 0 ? 0 : -errno;
    if (result == 0) {
        if (unsealed != NULL) *unsealed = 0;
        if (measured->digest_algorithm != FS_VERITY_HASH_ALG_SHA256 || measured->digest_size != LA_DIGEST_BYTES) {
            free(measured);
            return -EPROTO;
        }
        static const char digits[] = "0123456789abcdef";
        for (unsigned index = 0; index < LA_DIGEST_BYTES; ++index) {
            out[index * 2] = digits[measured->digest[index] / 16];
            out[index * 2 + 1] = digits[measured->digest[index] % 16];
        }
        out[LA_DIGEST_BYTES * 2] = '\0';
        free(measured);
        return strcmp(out, expected_hex) == 0 ? 0 : -ESTALE;
    }
    free(measured);
    /* ENODATA: not a verity file. ENOTTY/EOPNOTSUPP/ENOSYS: no fs-verity
     * support for this file or filesystem. Both fall back to the measured
     * Merkle construction over current bytes. */
    if (result != -ENODATA && result != -ENOTTY && result != -EOPNOTSUPP && result != -ENOSYS) {
        return result;
    }
    if (unsealed != NULL) *unsealed = 1;
    result = la_measure_fd(fd, out);
    if (result != 0) return result;
    return strcmp(out, expected_hex) == 0 ? 0 : -ESTALE;
}

static int la_measure_member(int fd, const char *expected_hex, char out[LA_DIGEST_BYTES * 2 + 1]) {
    return la_measure_member_report(fd, expected_hex, out, NULL);
}

static int fseal_all(int fd) {
    if (fcntl(fd, F_ADD_SEALS, F_SEAL_WRITE | F_SEAL_GROW | F_SEAL_SHRINK | F_SEAL_SEAL) != 0) {
        return -1;
    }
    return 0;
}

/* Mode check with the same real-uid semantics as the Cangjie canExecute()
 * predicate, falling back to any execute bit when the kernel cannot answer. */
static int la_mode_executable(int fd, const struct stat *st, int expected) {
    int executable;
#ifdef AT_EMPTY_PATH
    if (faccessat(fd, "", X_OK, AT_EMPTY_PATH) == 0) executable = 1;
    else if (errno == EACCES || errno == EPERM) executable = 0;
    else executable = (st->st_mode & (S_IXUSR | S_IXGRP | S_IXOTH)) != 0;
#else
    executable = (st->st_mode & (S_IXUSR | S_IXGRP | S_IXOTH)) != 0;
#endif
    return executable == (expected != 0) ? 0 : -EPERM;
}

/* A path must still name the held inode after measurement: this binds the
 * measured descriptor to the current directory entry, so a replacement during
 * the measure window is refused instead of being described by a stale hash. */
static int la_path_still_bound(int directory, const char *relative, const struct stat *held) {
    int again = la_open_beneath(directory, relative, O_PATH);
    if (again < 0) return again;
    struct stat current;
    int result = fstat(again, &current) == 0 ? 0 : -errno;
    close(again);
    if (result != 0) return result;
    return current.st_dev == held->st_dev && current.st_ino == held->st_ino ? 0 : -ESTALE;
}

struct la_measure_range {
    int root_fd;
    const char *const *paths;
    const int64_t *bytes;
    const char *const *expected;
    char *output;
    int32_t first, end, result;
};

static void *la_measure_range_run(void *arg) {
    struct la_measure_range *range = arg;
    int root_fd = range->root_fd;
    const char *const *paths = range->paths;
    const int64_t *bytes = range->bytes;
    const char *const *expected = range->expected;
    char *output = range->output;
    int32_t result = 0;
    char measured[LA_DIGEST_BYTES * 2 + 1];
    for (int32_t index = range->first; index < range->end && result == 0; ++index) {
        if (paths[index] == NULL || expected[index] == NULL) { result = -EINVAL; break; }
        size_t length = strlen(paths[index]);
        if (length == 0 || length > LA_MEMBER_PATH_BYTES || paths[index][0] == '/') { result = -EINVAL; break; }
        int held = la_open_beneath(root_fd, paths[index], O_RDONLY);
        if (held < 0) { result = held; break; }
        struct stat st;
        if (fstat(held, &st) != 0) result = -errno;
        else if (!S_ISREG(st.st_mode)) result = -EPERM;
        else if ((int64_t)st.st_size != bytes[index]) result = -ESTALE;
        if (result == 0) result = la_measure_member(held, expected[index], measured);
        if (result == 0) result = la_path_still_bound(root_fd, paths[index], &st);
        close(held);
        if (result == 0 && output != NULL) {
            memcpy(output + (int64_t)index * LA_DIGEST_BYTES * 2, measured, LA_DIGEST_BYTES * 2);
        }
    }
    range->result = result;
    return NULL;
}

/* Keep one directory descriptor and disjoint output slots. Only overlap
 * substantial ranges; the first range still has error precedence. */
int32_t axyndra_layer_measure_members(const char *root, const char *const *paths,
    const int64_t *bytes, const char *const *expected, int32_t count,
    char *output, int64_t capacity) {
    if (root == NULL || root[0] != '/' || paths == NULL || bytes == NULL ||
        expected == NULL || count < 0 || (uint32_t)count > LA_MEMBER_LIMIT) return -EINVAL;
    if (output != NULL && capacity < (int64_t)count * (LA_DIGEST_BYTES * 2)) return -EINVAL;
    int64_t total = 0;
    for (int32_t i = 0; i < count; ++i) {
        if (bytes[i] < 0 || bytes[i] > LA_MEMBER_BYTES_LIMIT - total) return -EINVAL;
        total += bytes[i];
    }
    int root_fd = open(root, O_PATH | O_DIRECTORY | O_CLOEXEC);
    if (root_fd < 0) return -errno;
    struct la_measure_range left = {root_fd, paths, bytes, expected, output, 0, count, 0};
    struct la_measure_range right = left;
    int64_t prefix = 0;
    while (right.first < count && prefix + bytes[right.first] / 2 < total / 2) {
        prefix += bytes[right.first++];
    }
    pthread_t worker;
    if (prefix >= 1048576 && total - prefix >= 1048576 &&
        pthread_create(&worker, NULL, la_measure_range_run, &right) == 0) {
        left.end = right.first;
        la_measure_range_run(&left);
        if (pthread_join(worker, NULL) != 0) abort(); /* Cannot return borrowed arrays to the caller. */
    } else {
        la_measure_range_run(&left);
    }
    close(root_fd);
    return left.result != 0 ? left.result : right.result;
}

/* Local Merkle digest for a single unsealed file, used by tests to derive the
 * expected 64 lower-hex value without fs-verity tooling. */
int32_t axyndra_layer_merkle_path(const char *path, char out[65]) {
    if (path == NULL || path[0] != '/' || out == NULL) return -EINVAL;
    int fd = la_open_absolute(path, O_RDONLY);
    if (fd < 0) return fd;
    int result = la_measure_fd(fd, out);
    close(fd);
    return result;
}

/* Launch retention. Members are opened beneath the package root, measured
 * again, and their descriptors are handed to the caller. Unsealed members are
 * reported through `copied` so the caller can copy them into a sealed memfd
 * using axyndra_layer_launch_copy. */
int32_t axyndra_layer_launch_open(const char *root, const char *const *paths,
    const int64_t *bytes, const int32_t *executable, const char *const *expected,
    int32_t count, int32_t *descriptors, int32_t *copied) {
    if (root == NULL || root[0] != '/' || paths == NULL || bytes == NULL ||
        executable == NULL || expected == NULL || descriptors == NULL || copied == NULL ||
        count <= 0 || (uint32_t)count > LA_MEMBER_LIMIT) return -EINVAL;
    int root_fd = open(root, O_PATH | O_DIRECTORY | O_CLOEXEC);
    if (root_fd < 0) return -errno;
    int32_t result = 0;
    for (int32_t index = 0; index < count; ++index) { descriptors[index] = -1; copied[index] = 0; }
    char measured[LA_DIGEST_BYTES * 2 + 1];
    for (int32_t index = 0; index < count && result == 0; ++index) {
        if (paths[index] == NULL || expected[index] == NULL) { result = -EINVAL; break; }
        size_t length = strlen(paths[index]);
        if (length == 0 || length > LA_MEMBER_PATH_BYTES || paths[index][0] == '/') { result = -EINVAL; break; }
        int held = la_open_beneath(root_fd, paths[index], O_RDONLY);
        if (held < 0) { result = held; break; }
        struct stat st;
        if (fstat(held, &st) != 0) result = -errno;
        else if (!S_ISREG(st.st_mode)) result = -EPERM;
        else if ((int64_t)st.st_size != bytes[index]) result = -ESTALE;
        if (result == 0) result = la_mode_executable(held, &st, executable[index]);
        if (result == 0) {
            int unsealed = 0;
            result = la_measure_member_report(held, expected[index], measured, &unsealed);
            /* No fs-verity: the caller copies these bytes into a sealed memfd
             * before mounting them. */
            if (result == 0 && unsealed) copied[index] = 1;
        }
        if (result == 0) result = la_path_still_bound(root_fd, paths[index], &st);
        if (result != 0) { close(held); break; }
        if (lseek(held, 0, SEEK_SET) != 0) { close(held); result = -errno; break; }
        descriptors[index] = held;
    }
    if (result != 0) {
        for (int32_t index = 0; index < count; ++index) {
            if (descriptors[index] >= 0) { close(descriptors[index]); descriptors[index] = -1; }
        }
    }
    close(root_fd);
    return result;
}

/* Copy an already verified member into an anonymous sealed memfd and prove
 * the copy reproduces the pinned digest. The source descriptor stays owned by
 * the caller; the returned descriptor is owned by the caller too. */
int32_t axyndra_layer_launch_copy(int32_t descriptor, const char *expected, int64_t bytes,
    int32_t *copied) {
    if (descriptor < 0 || expected == NULL || expected[0] == '\0' || bytes < 0 ||
        bytes > LA_MEMBER_BYTES_LIMIT || copied == NULL) return -EINVAL;
    int target = memfd_create("axyndra-layer", MFD_CLOEXEC | MFD_ALLOW_SEALING);
    if (target < 0) return -errno;
    int64_t offset = 0;
    uint8_t buffer[LA_BLOCK_BYTES];
    while (offset < bytes) {
        int64_t want = bytes - offset;
        if (want > (int64_t)LA_BLOCK_BYTES) want = (int64_t)LA_BLOCK_BYTES;
        ssize_t got = pread(descriptor, buffer, (size_t)want, (off_t)offset);
        if (got < 0 && errno == EINTR) continue;
        if (got <= 0) { close(target); return got == 0 ? -ESTALE : -errno; }
        ssize_t written = 0;
        while (written < got) {
            ssize_t step = write(target, buffer + written, (size_t)(got - written));
            if (step < 0 && errno == EINTR) continue;
            if (step <= 0) { close(target); return step == 0 ? -EIO : -errno; }
            written += step;
        }
        offset += got;
    }
    /* Match the declared executable bit on the private copy only. */
    struct stat source;
    if (fstat(descriptor, &source) != 0) { close(target); return -errno; }
    if (fchmod(target, (source.st_mode & (S_IXUSR | S_IXGRP | S_IXOTH)) != 0 ? 0555 : 0444) != 0) {
        close(target); return -errno;
    }
    if (fseal_all(target) != 0) { int error = -errno; close(target); return error; }
    char measured[LA_DIGEST_BYTES * 2 + 1];
    int result = la_measure_fd(target, measured);
    if (result == 0 && strcmp(measured, expected) != 0) result = -ESTALE;
    if (result != 0) { close(target); return result; }
    if (lseek(target, 0, SEEK_SET) != 0) { int error = -errno; close(target); return error; }
    *copied = target;
    return 0;
}

int32_t axyndra_layer_close_descriptor(int32_t descriptor) {
    if (descriptor < 0) return -EINVAL;
    return close(descriptor) == 0 ? 0 : -errno;
}

#endif /* AXYNDRA_LAYER_MEASURE_H */
