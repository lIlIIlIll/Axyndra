#ifndef OROS_LINUX_OL_CONFINED_OPEN_H
#define OROS_LINUX_OL_CONFINED_OPEN_H

#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/syscall.h>
#include <unistd.h>

#if defined(SYS_openat2)
#include <linux/openat2.h>
#endif

#define OL_ROOTED_PATH_BYTES 4096

/* `end` excludes the caller's final NUL; embedded NUL is invalid. */
static inline int ol_confined_name_valid(const char *name, size_t end, int single_component)
{
    size_t cursor = 0;
    while (cursor < end) {
        size_t start = cursor;
        while (cursor < end && name[cursor] != '/') {
            unsigned char byte = (unsigned char)name[cursor++];
            if (byte < 0x20 || byte == 0x7f || byte == '\\') { return 0; }
        }
        size_t size = cursor - start;
        if (size == 0 || (name[start] == '.' && (size == 1 || (size == 2 && name[start + 1] == '.')))) {
            return 0;
        }
        if (cursor == end) { return 1; }
        if (single_component) { return 0; }
        cursor++;
    }
    return 0;
}

/* Adapted from Wirestack native/http_files/wirestack_http_files.c,
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; THIRD_PARTY_NOTICES.md).
 * Never stage under the final name, even if it predicts our next sequence. */
#define OL_TEMP_NAME_BYTES 96
static inline int ol_confined_create(int directory, const char *target, char *name, int access_mode)
{
    static uint64_t sequence = 1;
    for (unsigned attempt = 0; attempt < 128; ++attempt) {
        uint64_t next = __atomic_fetch_add(&sequence, 1, __ATOMIC_RELAXED);
        int length = snprintf(name, OL_TEMP_NAME_BYTES, ".oros-upload-%ld-%llu",
            (long)getpid(), (unsigned long long)next);
        if (length <= 0 || length >= OL_TEMP_NAME_BYTES) { errno = EINVAL; return -1; }
        if (!strcmp(name, target)) { continue; }
        int fd;
        do {
            fd = openat(directory, name, access_mode | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0600);
        } while (fd < 0 && errno == EINTR);
        if (fd >= 0 || errno != EEXIST) { return fd; }
    }
    errno = EEXIST;
    return -1;
}

/* A link/unlink fallback could fail after making the destination visible. */
static inline int ol_rename_without_replace(int directory, const char *source, const char *destination)
{
#if defined(SYS_renameat2)
    if (syscall(SYS_renameat2, directory, source, directory, destination, 1u) == 0) { return 0; }
    if (errno == ENOSYS || errno == EINVAL) { errno = EOPNOTSUPP; }
#else
    (void)directory;
    (void)source;
    (void)destination;
    errno = ENOSYS;
#endif
    return -1;
}

/* One lookup; the caller owns permission to retry and the live directory lease. */
static inline int ol_confined_open_once(int root, const char *name)
{
#if defined(SYS_openat2)
    const struct open_how how = {
        .flags = O_RDONLY | O_CLOEXEC | O_NONBLOCK,
        .resolve = RESOLVE_BENEATH | RESOLVE_NO_SYMLINKS
    };
    return (int)syscall(SYS_openat2, root, name, &how, sizeof(how));
#else
    (void)root;
    (void)name;
    errno = ENOSYS;
    return -1;
#endif
}

#endif
