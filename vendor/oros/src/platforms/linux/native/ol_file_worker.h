#ifndef OROS_LINUX_OL_FILE_WORKER_H
#define OROS_LINUX_OL_FILE_WORKER_H

/* Included once by ol_native.c: the syscall interposition and authority
 * machinery must be identical in normal and qualification builds. */

static int ol_lookup_rooted(struct ol_engine *e, struct ol_rooted_request *opening, int *failure)
{
    struct ol_request *r = &opening->request;
    size_t length = (size_t)r->size - 1u;
    if (r->buf[length] != '\0' || !ol_confined_name_valid((const char *)r->buf, length, 0)) {
        *failure = EINVAL;
        return -1;
    }
    while (ol_req_claim(r)) {
        ol_count_syscall(e);
        int fd = ol_confined_open_once(opening->root_fd, (const char *)r->buf);
        if (fd >= 0) { return fd; }
        if (errno != EINTR) {
            *failure = errno;
            return -1;
        }
    }
    return -1;
}

static int ol_inspect_rooted(struct ol_engine *e, struct ol_request *r, int fd, int64_t *length)
{
    struct stat st;
    while (ol_req_claim(r)) {
        ol_count_syscall(e);
        if (fstat(fd, &st) == 0) {
            if (!S_ISREG(st.st_mode)) { return OL_STATUS_ROOTED_KIND; }
            if (st.st_size < 0 || st.st_size > r->arg) { return OL_STATUS_ROOTED_LIMIT; }
            *length = (int64_t)st.st_size;
            return 0;
        }
        if (errno != EINTR) { return errno; }
    }
    return 0;
}

static void ol_commit_rooted(struct ol_request *r, int fd, int64_t length, int candidate)
{
    struct ol_file *f = r->file;
    pthread_mutex_lock(&f->mu);
    pthread_mutex_lock(&r->mu);
    if (candidate == 0 && (fd < 0 || f->closed || f->fd >= 0)) { candidate = EBADF; }
    if (ol_req_decide_locked(r, candidate) == 0) {
        f->fd = fd;
        ((struct ol_snapshot_file *)f)->length = length;
        r->value = length;
        fd = -1;
    }
    pthread_mutex_unlock(&r->mu);
    pthread_mutex_unlock(&f->mu);
    if (fd >= 0) { close(fd); }
}

static void ol_execute_rooted(struct ol_engine *e, struct ol_request *r)
{
    struct ol_rooted_request *opening = (struct ol_rooted_request *)r;
    int candidate = 0;
    int64_t length = 0;
    int fd = ol_lookup_rooted(e, opening, &candidate);
    /* The candidate fd, not the root, owns the following fstat and cleanup. */
    ol_request_rooted_detach(r);
    if (fd >= 0) { candidate = ol_inspect_rooted(e, r, fd, &length); }
    OL_GATE_WAIT(e, r, OL_GATE_AFTER_IO);
    ol_commit_rooted(r, fd, length, candidate);
}

static size_t ol_cursor_request_bytes(const struct ol_request *r, int64_t off)
{
    if (r->file->mode == OL_FILE_SNAPSHOT) {
        int64_t left = ((const struct ol_snapshot_file *)r->file)->length - off;
        if (left < r->size) { return (size_t)left; }
    }
    return (size_t)r->size;
}

#endif
