/*
 * Runtime-layer object store primitives for the plugin registry.
 *
 * These helpers only manipulate bytes, inodes and fs-verity state. They do not
 * decide whether a package is a runtime-layer package, do not mint execution
 * authority, and never treat a path alone as evidence: every identity decision
 * is taken from a held descriptor, and every cross-directory action is anchored
 * on a descriptor opened here.
 *
 * Trust boundary: the object directory is a settings-managed directory owned by
 * this user with no group/other access. A published object is a regular file
 * sealed with fs-verity before it is linked into place, so later byte changes
 * are impossible even for a writer that can add entries to the directory.
 */
#ifndef AXYNDRA_LAYER_STORE_H
#define AXYNDRA_LAYER_STORE_H

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <unistd.h>

#include <linux/fsverity.h>
#include <linux/openat2.h>

/* Negative values are -errno; the positive values are policy outcomes. */
#define AXYNDRA_LAYER_OK 0
#define AXYNDRA_LAYER_ABSENT 1
#define AXYNDRA_LAYER_UNSUPPORTED 2
#define AXYNDRA_LAYER_MISMATCH 3

#define AXYNDRA_LAYER_MAX_PATH 4096
#define AXYNDRA_LAYER_MAX_BYTES 268435456LL
#define AXYNDRA_LAYER_BLOCK_SIZE 4096

static int axyndra_layer_close(int fd) {
    if (fd < 0) return -1;
    while (close(fd) < 0 && errno == EINTR) {}
    return 0;
}

/* Open one file by path without following a symlink in any component. */
static int axyndra_layer_open_no_symlinks(const char *path) {
    if (path == NULL || path[0] == '\0' || strlen(path) >= AXYNDRA_LAYER_MAX_PATH) return -EINVAL;
#ifdef SYS_openat2
    const char *relative = path;
    const char *anchor = ".";
    if (path[0] == '/') { relative = path + 1; anchor = "/"; }
    if (relative[0] == '\0') return -EINVAL;
    int anchor_fd = open(anchor, O_PATH | O_DIRECTORY | O_CLOEXEC);
    if (anchor_fd < 0) return -errno;
    struct open_how how = {
        .flags = O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK,
        .resolve = RESOLVE_BENEATH | RESOLVE_NO_SYMLINKS | RESOLVE_NO_MAGICLINKS
    };
    int fd = (int)syscall(SYS_openat2, anchor_fd, relative, &how, sizeof(how));
    int error = fd < 0 ? errno : 0;
    axyndra_layer_close(anchor_fd);
    return fd < 0 ? -error : fd;
#else
    char *copy = strdup(path);
    if (copy == NULL) return -ENOMEM;
    int current = open(path[0] == '/' ? "/" : ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (current < 0) { int error = -errno; free(copy); return error; }
    char *cursor = NULL;
    for (char *part = strtok_r(copy, "/", &cursor); part != NULL; part = strtok_r(NULL, "/", &cursor)) {
        int next = openat(current, part, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
        int error = next < 0 ? errno : 0;
        axyndra_layer_close(current);
        if (next < 0) { free(copy); return -error; }
        struct stat info;
        if (fstat(next, &info) < 0) { error = errno; axyndra_layer_close(next); free(copy); return -error; }
        if (S_ISDIR(info.st_mode)) {
            int reopened = openat(next, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
            error = reopened < 0 ? errno : 0;
            axyndra_layer_close(next);
            if (reopened < 0) { free(copy); return -error; }
            current = reopened;
            continue;
        }
        free(copy);
        return next;
    }
    free(copy);
    axyndra_layer_close(current);
    return -EINVAL;
#endif
}

static int axyndra_layer_split_path(const char *path, char *parent, size_t capacity,
    const char **name) {
    if (path == NULL || path[0] == '\0' || strlen(path) >= capacity) return -EINVAL;
    const char *separator = strrchr(path, '/');
    if (separator == NULL) return -EINVAL;
    size_t length = (size_t)(separator - path);
    if (length == 0) { parent[0] = '/'; parent[1] = '\0'; }
    else {
        memcpy(parent, path, length);
        parent[length] = '\0';
    }
    if (separator[1] == '\0' || strcmp(separator + 1, ".") == 0 ||
        strcmp(separator + 1, "..") == 0) {
        return -EINVAL;
    }
    *name = separator + 1;
    return 0;
}

/* Open a managed store directory: real directory, owned by us, no group/other
 * access. Permission bits are tightened to 0700 by the prepare entry point. */
static int axyndra_layer_open_owned_directory(const char *path) {
    int fd = axyndra_layer_open_no_symlinks(path);
    if (fd < 0) return fd;
    struct stat info;
    if (fstat(fd, &info) < 0) { int error = -errno; axyndra_layer_close(fd); return error; }
    if (!S_ISDIR(info.st_mode) || info.st_uid != geteuid() || (info.st_mode & 0077) != 0) {
        axyndra_layer_close(fd);
        return -EPERM;
    }
    return fd;
}

/* Measure the kernel fs-verity file digest of a held descriptor. Returns
 * AXYNDRA_LAYER_OK with 64 lower-case hex bytes, or AXYNDRA_LAYER_UNSUPPORTED
 * when the descriptor is not a verity file. Any other failure (including a
 * permission denial) is returned as -errno and never as "unsupported". */
static int axyndra_layer_measure_fd(int fd, char *output) {
    char *buffer = malloc(sizeof(struct fsverity_digest) + 64);
    if (buffer == NULL) return -ENOMEM;
    struct fsverity_digest *digest = (struct fsverity_digest *)buffer;
    digest->digest_algorithm = FS_VERITY_HASH_ALG_SHA256;
    digest->digest_size = 32;
    int result = ioctl(fd, FS_IOC_MEASURE_VERITY, digest);
    if (result < 0) {
        int error = errno;
        free(buffer);
        if (error == ENODATA) return AXYNDRA_LAYER_UNSUPPORTED;
        return -error;
    }
    if (digest->digest_algorithm != FS_VERITY_HASH_ALG_SHA256 || digest->digest_size != 32) {
        free(buffer);
        return -ENOTSUP;
    }
    static const char hex[] = "0123456789abcdef";
    for (int index = 0; index < 32; ++index) {
        output[index * 2] = hex[digest->digest[index] / 16];
        output[index * 2 + 1] = hex[digest->digest[index] % 16];
    }
    output[64] = '\0';
    free(buffer);
    return AXYNDRA_LAYER_OK;
}

/* Compare a held descriptor with one accepted runtime-layer row. */
static int axyndra_layer_check_fd(int fd, int64_t bytes, int32_t executable,
    const char *expected_digest, char *measured) {
    struct stat info;
    if (fstat(fd, &info) < 0) return -errno;
    if (!S_ISREG(info.st_mode) || info.st_size != bytes ||
        ((info.st_mode & 0111) != 0) != (executable != 0)) {
        return AXYNDRA_LAYER_MISMATCH;
    }
    int measured_result = axyndra_layer_measure_fd(fd, measured);
    if (measured_result == AXYNDRA_LAYER_UNSUPPORTED) return AXYNDRA_LAYER_UNSUPPORTED;
    if (measured_result != AXYNDRA_LAYER_OK) return measured_result;
    if (strcmp(measured, expected_digest) != 0) return AXYNDRA_LAYER_MISMATCH;
    return AXYNDRA_LAYER_OK;
}

/* Enable fs-verity on a held descriptor with the accepted parameters. Only a
 * filesystem that cannot implement fs-verity is reported as unsupported. */
static int axyndra_layer_seal_fd(int fd) {
    struct fsverity_enable_arg argument;
    memset(&argument, 0, sizeof(argument));
    argument.version = 1;
    argument.hash_algorithm = FS_VERITY_HASH_ALG_SHA256;
    argument.block_size = AXYNDRA_LAYER_BLOCK_SIZE;
    argument.salt_size = 0;
    argument.sig_size = 0;
    if (ioctl(fd, FS_IOC_ENABLE_VERITY, &argument) < 0) {
        int error = errno;
        if (error == ENOTTY || error == EOPNOTSUPP || error == ENOSYS) {
            return AXYNDRA_LAYER_UNSUPPORTED;
        }
        return -error;
    }
    return AXYNDRA_LAYER_OK;
}

/* Normalize a private staged file to the exact accepted owner-only mode. */
static int axyndra_layer_normalize_mode(int fd, int32_t executable) {
    struct stat info;
    if (fstat(fd, &info) < 0) return -errno;
    /* Executable shared objects are owner-executable only: never 0777, and
     * never group/other access inside a shared store. */
    mode_t desired = 0600 | (executable != 0 ? 0100 : 0);
    if ((info.st_mode & 0777) == (mode_t)desired) return AXYNDRA_LAYER_OK;
    if (fchmod(fd, desired) < 0) return -errno;
    if (fstat(fd, &info) < 0) return -errno;
    if ((info.st_mode & 0777) != (mode_t)desired) return -EPERM;
    return AXYNDRA_LAYER_OK;
}

static long axyndra_layer_counter = 0;

static int axyndra_layer_temp_name(char *buffer, size_t capacity) {
    long sequence = __atomic_add_fetch(&axyndra_layer_counter, 1, __ATOMIC_RELAXED);
    int length = snprintf(buffer, capacity, ".layer-%d-%ld", (int)getpid(), sequence);
    return length <= 0 || (size_t)length >= capacity ? -EINVAL : 0;
}

/* Link the exact inode held by `source_fd` into an opened directory. */
static int axyndra_layer_link_held(int source_fd, int destination_fd, const char *name) {
    char held[64];
    int length = snprintf(held, sizeof(held), "/proc/self/fd/%d", (int)source_fd);
    if (length <= 0 || (size_t)length >= sizeof(held)) return -EINVAL;
    if (syscall(SYS_linkat, AT_FDCWD, held, destination_fd, name, AT_SYMLINK_FOLLOW) < 0) {
        return -errno;
    }
    return AXYNDRA_LAYER_OK;
}

/* Replace `destination_path` with a link to the exact inode held by
 * `source_fd`, then verify that the destination entry is that inode. The
 * rename is atomic and never leaves a partially linked entry behind. */
static int axyndra_layer_replace_from_fd(int source_fd, const char *destination_path,
    int64_t bytes, int32_t executable, const char *expected_digest) {
    char parent[AXYNDRA_LAYER_MAX_PATH];
    const char *name = NULL;
    int split = axyndra_layer_split_path(destination_path, parent, sizeof(parent), &name);
    if (split != 0) return split;
    /* The destination is a private staging directory owned by this caller, not
     * the shared store, so only the no-symlink requirement applies here. */
    int directory = axyndra_layer_open_no_symlinks(parent);
    if (directory < 0) return directory;
    char temporary[64];
    int named = axyndra_layer_temp_name(temporary, sizeof(temporary));
    if (named != 0) { axyndra_layer_close(directory); return named; }
    int linked = axyndra_layer_link_held(source_fd, directory, temporary);
    if (linked == AXYNDRA_LAYER_OK) {
        if (renameat(directory, temporary, directory, name) < 0) linked = -errno;
        if (linked != AXYNDRA_LAYER_OK) unlinkat(directory, temporary, 0);
    }
    if (linked == AXYNDRA_LAYER_OK) {
        int published = openat(directory, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
        if (published < 0) linked = -errno;
        else {
            struct stat source_info;
            struct stat published_info;
            if (fstat(source_fd, &source_info) < 0 || fstat(published, &published_info) < 0) {
                linked = -errno;
            } else if (source_info.st_dev != published_info.st_dev ||
                source_info.st_ino != published_info.st_ino) {
                linked = -ESTALE;
            } else {
                char measured[65];
                linked = axyndra_layer_check_fd(published, bytes, executable, expected_digest, measured);
            }
            axyndra_layer_close(published);
        }
    }
    axyndra_layer_close(directory);
    return linked;
}

/* Create (if absent) the managed object directory and tighten it to 0700. */
int32_t axyndra_layer_prepare_directory(const char *path) {
    if (path == NULL || path[0] == '\0' || strlen(path) >= AXYNDRA_LAYER_MAX_PATH) return -EINVAL;
    int fd = axyndra_layer_open_no_symlinks(path);
    if (fd < 0) return fd;
    struct stat info;
    if (fstat(fd, &info) < 0) { int error = -errno; axyndra_layer_close(fd); return error; }
    if (!S_ISDIR(info.st_mode)) { axyndra_layer_close(fd); return -ENOTDIR; }
    if (info.st_uid != geteuid()) { axyndra_layer_close(fd); return -EPERM; }
    if ((info.st_mode & 0077) != 0) {
        if (fchmod(fd, 0700) < 0) { int error = -errno; axyndra_layer_close(fd); return error; }
        if (fstat(fd, &info) < 0) { int error = -errno; axyndra_layer_close(fd); return error; }
        if (!S_ISDIR(info.st_mode) || info.st_uid != geteuid() || (info.st_mode & 0077) != 0) {
            axyndra_layer_close(fd);
            return -EPERM;
        }
    }
    axyndra_layer_close(fd);
    return AXYNDRA_LAYER_OK;
}

int32_t axyndra_layer_same_device(const char *left, const char *right) {
    int left_fd = axyndra_layer_open_no_symlinks(left);
    if (left_fd < 0) return left_fd;
    int right_fd = axyndra_layer_open_no_symlinks(right);
    if (right_fd < 0) { int error = right_fd; axyndra_layer_close(left_fd); return error; }
    struct stat left_info;
    struct stat right_info;
    int result = AXYNDRA_LAYER_OK;
    if (fstat(left_fd, &left_info) < 0 || fstat(right_fd, &right_info) < 0) result = -errno;
    else if (!S_ISDIR(left_info.st_mode) || !S_ISDIR(right_info.st_mode)) result = -ENOTDIR;
    else result = left_info.st_dev == right_info.st_dev ? 1 : 0;
    axyndra_layer_close(right_fd);
    axyndra_layer_close(left_fd);
    return result;
}

/* Probe whether this filesystem can seal a file. The probe file is created,
 * sealed and removed inside the caller's private staging directory. */
int32_t axyndra_layer_probe_directory(const char *path) {
    int directory = axyndra_layer_open_no_symlinks(path);
    if (directory < 0) return directory;
    struct stat info;
    if (fstat(directory, &info) < 0 || !S_ISDIR(info.st_mode)) {
        int error = fstat(directory, &info) < 0 ? -errno : -ENOTDIR;
        axyndra_layer_close(directory);
        return error;
    }
    char name[64];
    int named = axyndra_layer_temp_name(name, sizeof(name));
    if (named != 0) { axyndra_layer_close(directory); return named; }
    int fd = openat(directory, name, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0600);
    if (fd < 0) { int error = -errno; axyndra_layer_close(directory); return error; }
    char probe = 'p';
    int result = write(fd, &probe, 1) == 1 ? AXYNDRA_LAYER_OK : -errno;
    axyndra_layer_close(fd);
    if (result == AXYNDRA_LAYER_OK) {
        /* fs-verity cannot be enabled while any writable descriptor is open. */
        int sealed = openat(directory, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
        if (sealed < 0) result = -errno;
        else { result = axyndra_layer_seal_fd(sealed); axyndra_layer_close(sealed); }
    }
    unlinkat(directory, name, 0);
    axyndra_layer_close(directory);
    return result;
}

/* Verify one private staged file, seal it when it is not sealed yet, and
 * require its measured digest to match the accepted row. */
int32_t axyndra_layer_seal_staged(const char *path, int64_t bytes, int32_t executable,
    const char *expected_digest) {
    if (path == NULL || expected_digest == NULL ||
        strlen(expected_digest) != 64 || bytes < 0 || bytes > AXYNDRA_LAYER_MAX_BYTES) {
        return -EINVAL;
    }
    int fd = axyndra_layer_open_no_symlinks(path);
    if (fd < 0) return fd;
    struct stat info;
    if (fstat(fd, &info) < 0) { int error = -errno; axyndra_layer_close(fd); return error; }
    if (!S_ISREG(info.st_mode) || info.st_size != bytes ||
        ((info.st_mode & 0111) != 0) != (executable != 0)) {
        axyndra_layer_close(fd);
        return AXYNDRA_LAYER_MISMATCH;
    }
    int result = axyndra_layer_normalize_mode(fd, executable);
    char measured[65];
    if (result == AXYNDRA_LAYER_OK) {
        result = axyndra_layer_measure_fd(fd, measured);
        if (result == AXYNDRA_LAYER_OK) {
            result = strcmp(measured, expected_digest) == 0
                ? AXYNDRA_LAYER_OK : AXYNDRA_LAYER_MISMATCH;
        }
    }
    axyndra_layer_close(fd);
    if (result != AXYNDRA_LAYER_UNSUPPORTED) return result;
    /* Sealing needs a writable descriptor. The staged file is private and not
     * yet published, so reopening it cannot affect a published object. */
    int writable = axyndra_layer_open_no_symlinks(path);
    if (writable < 0) return writable;
    struct stat reopened;
    if (fstat(writable, &reopened) < 0) {
        int error = -errno; axyndra_layer_close(writable); return error;
    }
    if (reopened.st_dev != info.st_dev || reopened.st_ino != info.st_ino ||
        reopened.st_size != bytes) {
        axyndra_layer_close(writable);
        return -ESTALE;
    }
    result = axyndra_layer_seal_fd(writable);
    if (result == AXYNDRA_LAYER_OK) {
        result = axyndra_layer_measure_fd(writable, measured);
        if (result == AXYNDRA_LAYER_OK) {
            result = strcmp(measured, expected_digest) == 0
                ? AXYNDRA_LAYER_OK : AXYNDRA_LAYER_MISMATCH;
        }
    }
    axyndra_layer_close(writable);
    return result;
}

/* Publish one verified staged member as the content-addressed object `name`.
 * The staged file is sealed first, then linked by its held descriptor and the
 * published entry is proved to be that same inode. When another snapshot
 * already published the identical object, the verified existing object
 * replaces the staged copy and is shared. */
int32_t axyndra_layer_store_object(const char *staged_path, const char *object_directory,
    const char *name, int64_t bytes, int32_t executable, const char *expected_digest) {
    if (staged_path == NULL || object_directory == NULL || name == NULL ||
        name[0] == '\0' || name[0] == '.' || strchr(name, '/') != NULL ||
        expected_digest == NULL || strlen(expected_digest) != 64 ||
        bytes < 0 || bytes > AXYNDRA_LAYER_MAX_BYTES) {
        return -EINVAL;
    }
    int sealed = axyndra_layer_seal_staged(staged_path, bytes, executable, expected_digest);
    if (sealed != AXYNDRA_LAYER_OK) return sealed;
    int directory = axyndra_layer_open_owned_directory(object_directory);
    if (directory < 0) return directory;
    int staged = axyndra_layer_open_no_symlinks(staged_path);
    if (staged < 0) { axyndra_layer_close(directory); return staged; }
    char measured[65];
    struct stat staged_info;
    int result = fstat(staged, &staged_info) < 0 ? -errno : AXYNDRA_LAYER_OK;
    if (result == AXYNDRA_LAYER_OK) {
        result = axyndra_layer_link_held(staged, directory, name);
    }
    if (result == AXYNDRA_LAYER_OK) {
        int published = openat(directory, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
        if (published < 0) result = -errno;
        else {
            struct stat published_info;
            if (fstat(published, &published_info) < 0) result = -errno;
            else if (published_info.st_dev != staged_info.st_dev ||
                published_info.st_ino != staged_info.st_ino) result = -ESTALE;
            else result = axyndra_layer_check_fd(published, bytes, executable,
                expected_digest, measured);
            axyndra_layer_close(published);
        }
        if (result != AXYNDRA_LAYER_OK) {
            /* Only the entry this call created is removed. */
            unlinkat(directory, name, 0);
        }
    } else if (result == -EEXIST) {
        /* The content address already holds a verified object. Reuse exactly
         * that inode inside this snapshot instead of keeping a private copy,
         * so two snapshots really share one sealed object. */
        int existing = openat(directory, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
        if (existing < 0) result = -errno;
        else {
            result = axyndra_layer_check_fd(existing, bytes, executable,
                expected_digest, measured);
            if (result == AXYNDRA_LAYER_OK) {
                result = axyndra_layer_replace_from_fd(existing, staged_path, bytes,
                    executable, expected_digest);
            }
            axyndra_layer_close(existing);
        }
    }
    axyndra_layer_close(staged);
    axyndra_layer_close(directory);
    return result;
}

/* Whether two paths name one inode. Install uses this to prove a snapshot
 * member really is the shared sealed object and not a private copy. */
int32_t axyndra_layer_same_file(const char *left, const char *right) {
    int left_fd = axyndra_layer_open_no_symlinks(left);
    if (left_fd < 0) return left_fd;
    int right_fd = axyndra_layer_open_no_symlinks(right);
    if (right_fd < 0) { int error = right_fd; axyndra_layer_close(left_fd); return error; }
    struct stat left_info;
    struct stat right_info;
    int result = AXYNDRA_LAYER_OK;
    if (fstat(left_fd, &left_info) < 0 || fstat(right_fd, &right_info) < 0) result = -errno;
    else result = left_info.st_dev == right_info.st_dev &&
        left_info.st_ino == right_info.st_ino ? 1 : 0;
    axyndra_layer_close(right_fd);
    axyndra_layer_close(left_fd);
    return result;
}

/* A --ro-bind-data executable has an unlinked backing file. Only accept
 * the mounted path if it still names the running image, never a replacement. */
int32_t axyndra_layer_running_image(const char *path) {
    int fd = axyndra_layer_open_no_symlinks(path);
    if (fd < 0) return fd;
    struct stat image;
    struct stat mounted;
    int result = 0;
    if (stat("/proc/self/exe", &image) < 0 || fstat(fd, &mounted) < 0) result = -errno;
    else if (S_ISREG(image.st_mode) && image.st_dev == mounted.st_dev &&
             image.st_ino == mounted.st_ino) result = 1;
    axyndra_layer_close(fd);
    return result;
}

#endif /* AXYNDRA_LAYER_STORE_H */
