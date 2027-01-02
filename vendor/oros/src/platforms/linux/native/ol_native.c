/*
 * Oros Linux native file provider - implementation.
 *
 * Layering (see docs/oros/native-io.md):
 *   engine    bounded pthread worker pool + command/done queues + loopback
 *             notification thread (listener, token, authentication, wake writes)
 *   file      descriptor, shared logical cursor, closed-once state
 *   request   native buffer, single authoritative arbitration block, gate probes
 *
 * Data I/O runs on workers after claim. Directory provisioning and D-044
 * metadata transactions are synchronous; neither calls into managed code.
 */

#define _GNU_SOURCE

#include "ol_native.h"
#include "ol_confined_open.h"
#include "ol_directory_private.h"

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <netinet/in.h>
#include <poll.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/random.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

/* Bounded policy: worker count, admission quota and queue depth derive here. */
#define OL_MAX_WORKERS 8
#define OL_QUOTA_PER_WORKER 8
/* One terminal slot per worker, plus one for a pending engine stop barrier. */
#define OL_CTRL_SLOTS 2
#define OL_HANDSHAKE_TIMEOUT_MS 10000
#define OL_AUTH_TIMEOUT_MS 5000
#define OL_GATE_TIMEOUT_MS 5000
#define OL_DEFER_RETRY_MS 20

/* ------------------------------------------------------------------------- */
/* Trace                                                                      */
/* ------------------------------------------------------------------------- */

static int g_trace_level;

/*
 * Test instrumentation: the trace switch has no production consumer, so it is
 * compiled only into the instrumented archive. The shipped provider always runs
 * at level 0 and never writes per-event lines.
 */
#ifdef OL_TEST_PROBES
void ol_trace_set(int level)
{
    g_trace_level = level;
}
#endif

static void ol_trace(int level, const char *fmt, ...)
{
    va_list ap;

    if (g_trace_level < level) {
        return;
    }
    flockfile(stderr);
    fputs("[ol] ", stderr);
    va_start(ap, fmt);
    vfprintf(stderr, fmt, ap);
    va_end(ap);
    fputc('\n', stderr);
    fflush(stderr);
    funlockfile(stderr);
}

/* ------------------------------------------------------------------------- */
/* Types                                                                      */
/* ------------------------------------------------------------------------- */

struct ol_engine;
struct ol_file;
struct ol_request;

/* A request is its own queue node; it is enqueued at most once in its life. */
struct ol_request {
    struct ol_engine *engine; /* set while submitted, cleared if rejected */
    struct ol_file *file;
    struct ol_request *q_next;

    int op;
    int protected_close;
    int64_t arg;
    int64_t size;
    int64_t key;
    uint8_t *buf;

    /* Single authoritative arbitration block for this request. */
    pthread_mutex_t mu;
#ifdef OL_TEST_PROBES
    pthread_cond_t gate_cv; /* CLOCK_MONOTONIC */
#endif
    int installed;
    int stop_code; /* first latched stop intent (negative) or 0 */
    int claimed;   /* commit point passed; a stop can no longer win */
    int decided;   /* final status latched exactly once */
    int status;
    int inject_status;
    int wake_error;
    int64_t count;
    int64_t value;

    /* Ownership and admission accounting. */
    int submitted;
    int taken;
    int acked;
    int free_on_ack;
    int accounted_buf_set; /* byte-buffer bytes charged at admission */
    int64_t accounted_buf; /* byte-buffer size charged at admission */
    int accounted_block;   /* arbitration block charged at admission */
    struct ol_engine *account_engine; /* engine whose budget holds this block */

    /* Bounded gate probes. */
#ifdef OL_TEST_PROBES
    int gate_mask;
    int gate_hit;
    int gate_released;
#endif
};

struct ol_rooted_request {
    struct ol_request request;
    struct ol_file *root;
    int root_fd;
};

enum ol_file_mode { OL_FILE_REGULAR, OL_FILE_DIRECTORY, OL_FILE_SNAPSHOT };

struct ol_file {
    pthread_mutex_t mu;
    int fd;
    enum ol_file_mode mode;
    int64_t pos;
    int closed;  /* the close command completed */
    int closing; /* dispose called; no new request may bind */
    int refs;    /* managed reference plus one per bound request */
#ifdef OL_TEST_PROBES
    int fail_request; /* test instrumentation: refuse this many new requests */
#endif
};

struct ol_snapshot_file {
    struct ol_file file;
    int64_t length;
};

struct ol_directory_file {
    struct ol_file file;
    struct ol_request *deferred_close;
    int leases;
    char path[];
};

struct ol_file_exit {
    _Atomic int join_outcome;
    int cause;
};

struct ol_engine {
    /* Admission and queue protocol. Held only for bounded state operations. */
    pthread_mutex_t mu;
    pthread_cond_t cv_work;
    pthread_cond_t cv_notify;
    pthread_cond_t cv_exit;

    int capacity;
    int nworkers;
    int quota;
    int ctrl_quota;
    int protected_close_quota;
    int protected_close_outstanding;

    int deferred_closes;
    /* Business queue: data requests, bounded by the shared byte/credit quota. */
    struct ol_request *cmd_head;
    struct ol_request *cmd_tail;
    int cmd_count;
    struct ol_request *done_head;
    struct ol_request *done_tail;
    int done_count;
    int unacked;
    int outstanding;

    /* Separate control lane so cancel/close never compete for business credit. */
    struct ol_request *ctrl_head;
    struct ol_request *ctrl_tail;
    int ctrl_count;
    int ctrl_outstanding;

    int stopping;
    int fatal; /* wake channel unusable: no completion can be delivered */
    int notify_errno;
    int peer_lost;
    int auth;  /* 0 pending, 1 authenticated, negative errno */
    /* Accepted candidates and token bytes consumed; 0 until the handshake runs. */
    int handshake_accepted;
    int handshake_bytes;

    int listener_fd;
    int client_fd;
    int stop_pipe[2];
    int port;
    uint8_t token[OL_TOKEN_BYTES];

    /* Wake protocol: at most one wake write in flight, armed covers the rest. */
    int armed;
    uint64_t wake_epoch;
    int wake_delivered;
    int notify_stop;
#ifdef OL_TEST_PROBES
    int break_notify; /* test instrumentation: next wake attempt fails */
    int hold_wake;    /* test instrumentation: next N wake attempts defer */
    int fail_command_wake;
#endif
    uint64_t wake_deferred;

    uint64_t submitted;
    uint64_t completed;
    uint64_t acked;
    uint64_t wakes;
    uint64_t empty_drains;
    uint64_t notify_errors;
    uint64_t gate_hits;
    uint64_t gate_timeouts;
    uint64_t inject_wins;
    uint64_t syscalls;          /* data system calls actually entered */
    uint64_t stop_before_claim; /* commands whose claim found a winning stop */
    uint64_t injected_wakes;    /* wake bytes injected by test instrumentation */
    uint64_t submitted_seek;
    uint64_t submitted_position;
    uint64_t submitted_flush;
    uint64_t submitted_close;
    uint64_t submitted_data;

    /*
     * Retained native bytes owned by admitted requests. buffer_bytes covers the
     * per-request byte buffers, request_bytes the per-request arbitration
     * blocks. Both are incremented when a request is enqueued and released when
     * its ack retires it.
     */
    int64_t buffer_bytes;
    int64_t buffer_bytes_peak;
    int64_t request_bytes;
    int64_t request_bytes_peak;
    int64_t retained_bytes_peak;
    int data_live;
    int data_peak;
    int control_live;

    pthread_t notify_thread;
    pthread_t *workers;
    int workers_started;
    int notify_started;
    struct ol_file_exit *exit;
    int stage;
    int exit_acked;

    /*
     * Engine-level test gates. They fix interleavings that no single request
     * owns: the dispatcher's empty-check/disarm window, and the wake write.
     * A gate blocks its own thread only, and holds no engine or request lock.
     */
#ifdef OL_TEST_PROBES
    pthread_cond_t cv_gate;
    int gate_mask;
    int gate_hit;
    int gate_released;
    uint64_t gate_generation;
    int hold_exit;
#endif
    uint64_t gate_wait_hits;
    uint64_t gate_wait_timeouts;
    uint64_t phantom_pushed;
    uint64_t phantom_acked;
};

/* ------------------------------------------------------------------------- */
/* Small helpers                                                              */
/* ------------------------------------------------------------------------- */

#ifdef OL_TEST_PROBES
static int ol_engine_gate_locked(struct ol_engine *e, int point);
#endif
static void ol_account_admit(struct ol_engine *e, struct ol_request *r, int control);
static void ol_account_retire_buffer(struct ol_engine *e, struct ol_request *r);
static void ol_account_retire_block(struct ol_engine *e, int64_t bytes);
static int ol_req_is_control(const struct ol_request *r);
static void ol_link_control_locked(struct ol_engine *e, struct ol_request *r);
static int ol_op_is_data(int op);

static void ol_deadline(struct timespec *ts, int ms)
{
    clock_gettime(CLOCK_MONOTONIC, ts);
    ts->tv_sec += ms / 1000;
    ts->tv_nsec += (long)(ms % 1000) * 1000000L;
    if (ts->tv_nsec >= 1000000000L) {
        ts->tv_sec++;
        ts->tv_nsec -= 1000000000L;
    }
}

static int ol_remaining_ms(const struct timespec *deadline)
{
    struct timespec now;
    int64_t ms;

    clock_gettime(CLOCK_MONOTONIC, &now);
    ms = (int64_t)(deadline->tv_sec - now.tv_sec) * 1000;
    ms += (deadline->tv_nsec - now.tv_nsec) / 1000000;
    if (ms <= 0) {
        return 0;
    }
    return ms > 60000 ? 60000 : (int)ms;
}

/* Constant-time comparison so a wrong prefix does not leak through timing. */
static int ol_token_equal(const uint8_t *a, const uint8_t *b, size_t n)
{
    uint8_t diff = 0;
    size_t i;

    for (i = 0; i < n; i++) {
        diff |= (uint8_t)(a[i] ^ b[i]);
    }
    return diff == 0;
}

static int ol_random_token(uint8_t out[OL_TOKEN_BYTES])
{
    size_t got = 0;

    while (got < OL_TOKEN_BYTES) {
        ssize_t n = getrandom(out + got, OL_TOKEN_BYTES - got, 0);

        if (n < 0) {
            if (errno == EINTR) {
                continue;
            }
            break;
        }
        got += (size_t)n;
    }
    if (got == OL_TOKEN_BYTES) {
        return 0;
    }

    {
        int fd = open("/dev/urandom", O_RDONLY | O_CLOEXEC);

        if (fd < 0) {
            return -errno;
        }
        got = 0;
        while (got < OL_TOKEN_BYTES) {
            ssize_t n = read(fd, out + got, OL_TOKEN_BYTES - got);

            if (n < 0) {
                if (errno == EINTR) {
                    continue;
                }
                {
                    int err = errno;

                    close(fd);
                    return -err;
                }
            }
            if (n == 0) {
                close(fd);
                return -EIO;
            }
            got += (size_t)n;
        }
        close(fd);
    }
    return 0;
}

/* ------------------------------------------------------------------------- */
/* Request authority: install / offerStop / tryClaim / decide                  */
/* ------------------------------------------------------------------------- */

/*
 * Ordinary data requests can still be stopped after the commit point as long as
 * the result is not settled yet: the latched stop wins the final status while
 * the real transferred count is preserved (async behavior scenarios 05/06/40).
 * The atomic seek phase and the control requests settle as soon as they commit,
 * so a stop there does not win. Close is never cancellable: releasing the
 * descriptor must not depend on a stop.
 */
static int ol_req_stop_wins_after_claim(const struct ol_request *r)
{
    return ol_op_is_data(r->op) || r->op == OL_OP_OPEN_BENEATH;
}

/* Latches the first stop intent that can still win. Returns 1 when it won. */
static int ol_req_offer_stop(struct ol_request *r, int stop)
{
    int won;

    pthread_mutex_lock(&r->mu);
    if (r->op == OL_OP_CLOSE) {
        won = 0;
    } else if (r->decided || r->stop_code != 0) {
        won = 0;
    } else if (r->claimed && !ol_req_stop_wins_after_claim(r)) {
        won = 0;
    } else {
        r->stop_code = stop;
        won = 1;
    }
    ol_trace(3, "stop offer key=%lld status=%d won=%d", (long long)r->key, stop, won);
    pthread_mutex_unlock(&r->mu);
    return won;
}

/*
 * Commit point. Returns 1 when the request may run its own step, 0 when a stop
 * won first (the stop code becomes the settled result) or the request was
 * already decided.
 */
static int ol_req_claim(struct ol_request *r)
{
    int ok;

    pthread_mutex_lock(&r->mu);
    if (r->decided) {
        ok = 0;
    } else if (r->op == OL_OP_CLOSE) {
        /* Non-cancellable: the release always executes, a stop is ignored. */
        r->stop_code = 0;
        r->claimed = 1;
        ok = 1;
    } else if (r->stop_code != 0) {
        r->status = r->stop_code;
        r->decided = 1;
        ok = 0;
    } else {
        r->claimed = 1;
        ok = 1;
    }
    pthread_mutex_unlock(&r->mu);
    return ok;
}

/*
 * Settles the final status exactly once. A latched stop wins over the candidate;
 * an injected failure (first cause for an already committed request) wins over
 * success. The transferred count is not part of this decision.
 */
static int ol_req_decide_locked(struct ol_request *r, int candidate)
{
    if (!r->decided) {
        int status;

        if (r->stop_code != 0) {
            status = r->stop_code;
        } else if (candidate != 0) {
            status = candidate;
        } else if (r->inject_status != 0) {
            status = r->inject_status;
        } else {
            status = 0;
        }
        r->status = status;
        r->decided = 1;
    }
    return r->status;
}

static int ol_req_decide(struct ol_request *r, int candidate)
{
    pthread_mutex_lock(&r->mu);
    int out = ol_req_decide_locked(r, candidate);
    pthread_mutex_unlock(&r->mu);
    return out;
}

static void ol_req_set_progress(struct ol_request *r, int64_t count, int64_t value)
{
    pthread_mutex_lock(&r->mu);
    r->count = count;
    r->value = value;
    pthread_mutex_unlock(&r->mu);
}

/* ------------------------------------------------------------------------- */
/* File                                                                       */
/* ------------------------------------------------------------------------- */

/* Caller holds f->mu and owns the last reference. */
static void ol_file_destroy_locked(struct ol_file *f)
{
    int fd = f->fd;

    f->fd = -1;
    pthread_mutex_unlock(&f->mu);
    if (fd >= 0) {
        close(fd);
        ol_trace(2, "unbound file released fd=%d", fd);
    }
    pthread_mutex_destroy(&f->mu);
    free(f);
}

static void ol_file_unref(struct ol_file *f)
{
    int destroy;

    pthread_mutex_lock(&f->mu);
    f->refs--;
    destroy = f->refs <= 0;
    if (!destroy) {
        pthread_mutex_unlock(&f->mu);
        return;
    }
    ol_file_destroy_locked(f);
}

static struct ol_file *ol_file_new(int fd, int64_t position, enum ol_file_mode mode, size_t bytes)
{
    struct ol_file *f = calloc(1, bytes);
    if (f != NULL) {
        int cause = pthread_mutex_init(&f->mu, NULL);
        if (cause != 0) {
            free(f);
            errno = cause;
            return NULL;
        }
        f->fd = fd;
        f->mode = mode;
        f->pos = position;
        f->refs = 1;
    }
    return f;
}

void *ol_file_prepare_rooted(void)
{
    return ol_file_new(-1, 0, OL_FILE_SNAPSHOT, sizeof(struct ol_snapshot_file));
}


void *ol_file_open_status(const char *path, int64_t initial_position, int32_t *error)
{
    struct ol_file *f;
    off_t pos;
    int fd;
    int cause;

    if (path == NULL) {
        cause = EINVAL;
        goto fail;
    }
    /* Existing file, read-write, never created and never truncated. */
    fd = open(path, O_RDWR | O_CLOEXEC);
    if (fd < 0) {
        cause = errno;
        goto fail;
    }
    pos = initial_position == 0 ? lseek(fd, 0, SEEK_CUR) : lseek(fd, (off_t)initial_position, SEEK_SET);
    if (pos < 0) {
        cause = errno;
        goto close_fd;
    }
    f = ol_file_new(fd, (int64_t)pos, OL_FILE_REGULAR, sizeof(*f));
    if (f == NULL) {
        cause = errno;
        goto close_fd;
    }
    if (error != NULL) { *error = 0; }
    ol_trace(2, "file open fd=%d pos=%lld", fd, (long long)f->pos);
    return f;

close_fd:
    close(fd);
fail:
    if (error != NULL) { *error = cause; }
    errno = cause;
    return NULL;
}

void ol_file_dispose(void *file)
{
    struct ol_file *f = file;

    if (f == NULL) {
        return;
    }
    pthread_mutex_lock(&f->mu);
    f->closing = 1;
    pthread_mutex_unlock(&f->mu);
    ol_file_unref(f);
}

#include "ol_directory_lifetime.h"

int ol_request_rooted_attach(void *request, void *directory)
{
    struct ol_rooted_request *opening = request;
    if (opening == NULL || opening->request.op != OL_OP_OPEN_BENEATH ||
        opening->root != NULL || opening->request.submitted) { return EINVAL; }
    int result = ol_directory_lease(directory, &opening->root_fd);
    if (result == 0) { opening->root = directory; }
    return result;
}

void ol_request_rooted_detach(void *request)
{
    struct ol_request *r = request;
    if (r == NULL || r->op != OL_OP_OPEN_BENEATH) { return; }
    struct ol_rooted_request *opening = request;
    struct ol_file *root = opening->root;
    opening->root = NULL;
    if (root != NULL) { ol_directory_unlease(root); }
}

/* ------------------------------------------------------------------------- */
/* Request lifetime                                                           */
/* ------------------------------------------------------------------------- */

/*
 * Request gates are instrumentation only. In the shipped build there is no gate
 * condition variable, no gate point in the worker, and nothing to release.
 */
#ifdef OL_TEST_PROBES
#define OL_GATE_WAIT(e, r, point) ol_gate_wait(e, r, point)
#define OL_GATE_COND_INIT(r) ol_gate_cond_init(r)
#define OL_GATE_COND_DESTROY(r) pthread_cond_destroy(&(r)->gate_cv)
static int ol_gate_cond_init(struct ol_request *r)
{
    pthread_condattr_t ca;
    int rc;

    pthread_condattr_init(&ca);
    pthread_condattr_setclock(&ca, CLOCK_MONOTONIC);
    rc = pthread_cond_init(&r->gate_cv, &ca);
    pthread_condattr_destroy(&ca);
    return rc;
}
#else
#define OL_GATE_WAIT(e, r, point) ((void)0)
#define OL_GATE_COND_INIT(r) 0
#define OL_GATE_COND_DESTROY(r) ((void)0)
#endif /* OL_TEST_PROBES */

/*
 * Qualification-only observation of unsubmitted-request destruction.
 *
 * A request created but never submitted is destroyed exactly once, and that is
 * the only place its buffer, arbitration block and file reference are released.
 * Counting it per admission key, after those releases, separates a cleaned-up
 * preparation from a leaked one by request identity instead of by a wrapper
 * entry or a "free was requested" flag. The isolated p1-authority consumer
 * process starts with no allocations, so no arming or reset is needed and
 * nothing is inferred from unrelated read/close success.
 *
 * Compiled out of the shipped provider (`build_native.sh` omits
 * `OL_TEST_PROBES`); no provider behavior depends on it.
 */
#ifdef OL_TEST_PROBES
static _Atomic int32_t g_prep_destroyed[2];

int32_t ol_p1_preparation_destroyed(int64_t key)
{
    if (key != 1 && key != 2) {
        return 0;
    }
    return atomic_load_explicit(&g_prep_destroyed[key - 1], memory_order_relaxed);
}
#endif

static size_t ol_request_storage_bytes(int op)
{
    return op == OL_OP_OPEN_BENEATH ? sizeof(struct ol_rooted_request) : sizeof(struct ol_request);
}

int64_t ol_rooted_request_block_bytes(void)
{
    return (int64_t)ol_request_storage_bytes(OL_OP_OPEN_BENEATH);
}

static void ol_request_destroy(struct ol_request *r)
{
    struct ol_file *f = r->file;
    struct ol_engine *e = r->account_engine;
    const int accounted = r->accounted_block;
    const int64_t bytes = (int64_t)ol_request_storage_bytes(r->op);
    ol_request_rooted_detach(r);
#ifdef OL_TEST_PROBES
    const int trace_preparation = !r->submitted && r->buf != NULL;
    const int64_t key = r->key;
    const int64_t size = r->size;
#endif

    if (r->buf != NULL) {
        free(r->buf);
    }
    pthread_mutex_destroy(&r->mu);
    OL_GATE_COND_DESTROY(r);
    free(r);
    if (f != NULL) {
        ol_file_unref(f);
    }
#ifdef OL_TEST_PROBES
    /*
     * After every release: a preparation that was cleaned up is counted exactly
     * once here, and a leaked one never reaches this point.
     */
    if (trace_preparation && (key == 1 || key == 2)) {
        atomic_fetch_add_explicit(&g_prep_destroyed[key - 1], 1, memory_order_relaxed);
        ol_trace(2, "unsubmitted request destroyed key=%lld bytes=%lld", (long long)key, (long long)size);
    }
#endif
    if (accounted) {
        ol_account_retire_block(e, bytes);
    }
}

static int ol_op_is_data(int op)
{
    return op >= OL_OP_READ_SEQ && op <= OL_OP_WRITE_AT;
}

static int ol_buffered_operation(int op)
{
    return ol_op_is_data(op) || op == OL_OP_OPEN_BENEATH;
}

static int ol_file_accepts_operation(const struct ol_file *f, int op)
{
    if (op == OL_OP_CLOSE) { return 1; }
    if (f->mode == OL_FILE_DIRECTORY) { return 0; }
    if (f->mode == OL_FILE_SNAPSHOT) { return op == OL_OP_OPEN_BENEATH || op == OL_OP_READ_SEQ; }
    return op < OL_OP_OPEN_BENEATH;
}

static int ol_request_parameters_valid(const struct ol_file *f, int op, int64_t arg, int64_t size)
{
    if (f == NULL || op < OL_OP_READ_SEQ || op > OL_OP_OPEN_BENEATH || !ol_file_accepts_operation(f, op)) {
        return 0;
    }
    if (op == OL_OP_OPEN_BENEATH) { return arg >= 0 && size > 1 && size <= OL_ROOTED_PATH_BYTES + 1; }
    if (ol_op_is_data(op)) {
        return size > 0 && size <= (int64_t)SSIZE_MAX &&
            ((op != OL_OP_READ_AT && op != OL_OP_WRITE_AT) || arg >= 0);
    }
    return size == 0;
}

void *ol_request_new(void *file, int op, int64_t arg, int64_t size, int64_t key)
{
    struct ol_file *f = file;
    struct ol_request *r;
    int bound = 0;

    if (!ol_request_parameters_valid(f, op, arg, size)) {
        errno = EINVAL;
        return NULL;
    }

#ifdef OL_TEST_PROBES
    /*
     * Test instrumentation for the post-admission native allocation failure:
     * refuse before any request state exists, so the caller settles the
     * admitted request through its reserved completion storage.
     */
    pthread_mutex_lock(&f->mu);
    if (f->fail_request > 0) {
        f->fail_request--;
        pthread_mutex_unlock(&f->mu);
        errno = ENOMEM;
        ol_trace(2, "injected request allocation failure op=%d key=%lld", op, (long long)key);
        return NULL;
    }
    pthread_mutex_unlock(&f->mu);
#endif

    r = calloc(1, ol_request_storage_bytes(op));
    if (r == NULL) {
        errno = ENOMEM;
        return NULL;
    }
    if (pthread_mutex_init(&r->mu, NULL) != 0) {
        free(r);
        errno = ENOMEM;
        return NULL;
    }
    if (OL_GATE_COND_INIT(r) != 0) {
        pthread_mutex_destroy(&r->mu);
        free(r);
        errno = ENOMEM;
        return NULL;
    }

    if (ol_buffered_operation(op)) {
        r->buf = malloc((size_t)size);
        if (r->buf == NULL) {
            OL_GATE_COND_DESTROY(r);
            pthread_mutex_destroy(&r->mu);
            free(r);
            errno = ENOMEM;
            return NULL;
        }
    }

    pthread_mutex_lock(&f->mu);
    if (!f->closing && !f->closed) {
        f->refs++;
        bound = 1;
    }
    pthread_mutex_unlock(&f->mu);
    if (!bound) {
        free(r->buf);
        OL_GATE_COND_DESTROY(r);
        pthread_mutex_destroy(&r->mu);
        free(r);
        errno = EINVAL;
        return NULL;
    }

    r->file = f;
    r->op = op;
    r->arg = arg;
    r->size = size;
    r->key = key;
    return r;
}

int ol_request_close_key(void *request, int64_t key)
{
    struct ol_request *r = request;
    if (r == NULL || r->op != OL_OP_CLOSE || r->key != 0 || r->submitted || key <= 0) { return EINVAL; }
    r->key = key;
    r->protected_close = 1;
    return 0;
}

uint8_t *ol_request_buffer(void *request)
{
    struct ol_request *r = request;

    return r == NULL ? NULL : r->buf;
}

int64_t ol_request_key(void *request)
{
    struct ol_request *r = request;

    return r == NULL ? 0 : r->key;
}

void ol_request_free(void *request)
{
    struct ol_request *r = request;
    int defer;
    int64_t key = 0;

    if (r == NULL) {
        return;
    }
    pthread_mutex_lock(&r->mu);
    defer = r->submitted && !r->acked;
    if (defer) {
        r->free_on_ack = 1;
    }
    /*
     * The key is copied before unlocking: once this request is marked free on
     * ack, the ack may destroy it on another thread while this frame unwinds.
     */
    key = r->key;
    pthread_mutex_unlock(&r->mu);
    if (defer) {
        ol_trace(3, "request %lld free deferred until ack", (long long)key);
        return;
    }
    ol_request_destroy(r);
}

/* ------------------------------------------------------------------------- */
/* Request ABI                                                                */
/* ------------------------------------------------------------------------- */

int ol_request_install(void *request, int stop)
{
    struct ol_request *r = request;
    int out;

    if (r == NULL || stop > 0) {
        return -EINVAL;
    }
    pthread_mutex_lock(&r->mu);
    if (!r->installed) {
        r->installed = 1;
        if (r->stop_code == 0 && stop < 0) {
            r->stop_code = stop;
        }
    }
    out = r->decided ? r->status : r->stop_code;
    pthread_mutex_unlock(&r->mu);
    return out;
}

int ol_request_stop(void *request, int stop)
{
    struct ol_request *r = request;

    if (r == NULL) {
        return -EINVAL;
    }
    if (stop != OL_STOP_CANCELLED && stop != OL_STOP_TIMEOUT && stop != OL_STOP_CLOSED) {
        return -EINVAL;
    }
    return ol_req_offer_stop(r, stop);
}

int ol_request_decide(void *request, int candidate)
{
    struct ol_request *r = request;

    if (r == NULL) {
        return -EINVAL;
    }
    return ol_req_decide(r, candidate);
}

#ifdef OL_TEST_PROBES
int ol_request_gate_arm(void *request, int point)
{
    struct ol_request *r = request;
    int rc = 0;

    if (r == NULL) {
        return -EINVAL;
    }
    if (point != OL_GATE_BEFORE_CLAIM && point != OL_GATE_AFTER_CLAIM &&
        point != OL_GATE_AFTER_IO) {
        return -EINVAL;
    }
    pthread_mutex_lock(&r->mu);
    if (r->gate_hit & point) {
        rc = -EBUSY; /* the worker already passed this point */
    } else {
        r->gate_mask |= point;
    }
    pthread_mutex_unlock(&r->mu);
    return rc;
}

int ol_request_gate_wait(void *request, int point, int timeout_ms)
{
    struct ol_request *r = request;
    struct timespec deadline;
    int hit = 0;

    if (r == NULL || (point != OL_GATE_BEFORE_CLAIM && point != OL_GATE_AFTER_CLAIM &&
                      point != OL_GATE_AFTER_IO)) {
        return -EINVAL;
    }
    if (timeout_ms < 0) {
        timeout_ms = 0;
    }
    ol_deadline(&deadline, timeout_ms);
    pthread_mutex_lock(&r->mu);
    for (;;) {
        if (r->gate_hit & point) {
            hit = 1;
            break;
        }
        if (pthread_cond_timedwait(&r->gate_cv, &r->mu, &deadline) == ETIMEDOUT) {
            hit = (r->gate_hit & point) != 0;
            break;
        }
    }
    pthread_mutex_unlock(&r->mu);
    return hit;
}

void ol_request_gate_release(void *request)
{
    struct ol_request *r = request;

    if (r == NULL) {
        return;
    }
    pthread_mutex_lock(&r->mu);
    r->gate_released = 1;
    pthread_cond_broadcast(&r->gate_cv);
    pthread_mutex_unlock(&r->mu);
}

int ol_request_inject_failure(void *request, int status)
{
    struct ol_request *r = request;
    struct ol_engine *e;
    int won = 0;

    if (r == NULL || status <= 0) {
        return -EINVAL;
    }
    pthread_mutex_lock(&r->mu);
    if (r->claimed && !r->decided && r->inject_status == 0) {
        r->inject_status = status;
        won = 1;
    }
    e = r->engine;
    pthread_mutex_unlock(&r->mu);

    if (won && e != NULL) {
        pthread_mutex_lock(&e->mu);
        e->inject_wins++;
        pthread_mutex_unlock(&e->mu);
    }
    return won;
}
#endif /* OL_TEST_PROBES */

/* ------------------------------------------------------------------------- */
/* Gates                                                                      */
/* ------------------------------------------------------------------------- */

/*
 * A gate point is instrumentation only: the shipped build has no gate fields
 * to touch, so the worker runs straight through.
 */
#ifdef OL_TEST_PROBES
static void ol_gate_wait(struct ol_engine *e, struct ol_request *r, int point)
{
    struct timespec deadline;
    int timed_out = 0;
    int hit = 0;

    pthread_mutex_lock(&r->mu);
    if ((r->gate_mask & point) == 0) {
        pthread_mutex_unlock(&r->mu);
        return;
    }
    r->gate_hit |= point;
    hit = 1;
    pthread_cond_broadcast(&r->gate_cv);
    ol_deadline(&deadline, OL_GATE_TIMEOUT_MS);
    while (!r->gate_released) {
        if (pthread_cond_timedwait(&r->gate_cv, &r->mu, &deadline) == ETIMEDOUT) {
            timed_out = 1;
            break;
        }
    }
    pthread_mutex_unlock(&r->mu);

    pthread_mutex_lock(&e->mu);
    if (hit) {
        e->gate_hits++;
    }
    if (timed_out) {
        e->gate_timeouts++;
    }
    pthread_mutex_unlock(&e->mu);
    if (timed_out) {
        ol_trace(2, "gate timeout point=%d key=%lld", point, (long long)r->key);
    }
}
#endif /* OL_TEST_PROBES */

/* ------------------------------------------------------------------------- */
/* Worker execution                                                           */
/* ------------------------------------------------------------------------- */

static void ol_count_syscall(struct ol_engine *e)
{
    pthread_mutex_lock(&e->mu);
    e->syscalls++;
    pthread_mutex_unlock(&e->mu);
}

#include "ol_file_publish.h"
#include "ol_file_worker.h"

static int64_t ol_io_once(struct ol_engine *e, struct ol_request *r, int fd, int64_t off, int is_write, int *err)
{
    size_t amount = ol_cursor_request_bytes(r, off);
    if (amount == 0) { return 0; }
    do {
        ol_trace(3, "syscall key=%lld op=%s offset=%lld bytes=%lld", (long long)r->key,
                 is_write ? "pwrite" : "pread", (long long)off, (long long)amount);
        ol_count_syscall(e);
        ssize_t n = is_write ? pwrite(fd, r->buf, amount, (off_t)off) : pread(fd, r->buf, amount, (off_t)off);

        if (n >= 0) {
            if (n == 0) {
                if (is_write) { *err = EIO; }
                else if (r->file->mode == OL_FILE_SNAPSHOT) { *err = OL_STATUS_ROOTED_EOF; }
            }
            return (int64_t)n;
        }
        if (errno != EINTR) {
            *err = errno;
            return 0;
        }
        /* A retry is a new action: reacquire permission from the same authority. */
    } while (ol_req_claim(r));
    return 0;
}

static int64_t ol_file_length_locked(struct ol_file *f, int *err)
{
    struct stat st;

    if (fstat(f->fd, &st) < 0) {
        *err = errno;
        return 0;
    }
    return (int64_t)st.st_size;
}

/* Linux consumes an owned descriptor even when close reports an error. */
static int ol_release_file_fd(int fd)
{
    if (fd < 0) { return 0; }
    int failure = close(fd) < 0 ? errno : 0;
    ol_trace(2, "bound file released fd=%d", fd);
    return failure;
}

static void ol_execute_file(struct ol_engine *e, struct ol_request *r)
{
    struct ol_file *f = r->file;
    int candidate = 0;
    int64_t count = 0;
    int64_t value = 0;
    int released_fd = -1;
    const int directory_close = r->op == OL_OP_CLOSE && f->mode == OL_FILE_DIRECTORY;

    /*
     * Only an already claimed request reaches a syscall. The file lock keeps
     * the descriptor and logical cursor stable until its progress is known.
     */
    pthread_mutex_lock(&f->mu);
    if (r->op != OL_OP_CLOSE && (f->closed || f->fd < 0)) {
        candidate = EBADF;
    } else {
        switch (r->op) {
        case OL_OP_READ_SEQ:
        case OL_OP_READ_AT: {
            int64_t off = (r->op == OL_OP_READ_AT) ? r->arg : f->pos;

            count = ol_io_once(e, r, f->fd, off, 0, &candidate);
            if (candidate == 0 && r->op == OL_OP_READ_SEQ) {
                f->pos = off + count;
            }
            break;
        }
        case OL_OP_WRITE_SEQ:
        case OL_OP_WRITE_AT: {
            int64_t off = (r->op == OL_OP_WRITE_AT) ? r->arg : f->pos;

            count = ol_io_once(e, r, f->fd, off, 1, &candidate);
            if (candidate == 0 && r->op == OL_OP_WRITE_SEQ) {
                f->pos = off + count;
            }
            break;
        }
        case OL_OP_SEEK_SET:
        case OL_OP_SEEK_CUR:
        case OL_OP_SEEK_END: {
            int64_t base = 0;

            if (r->op == OL_OP_SEEK_CUR) {
                base = f->pos;
            } else if (r->op == OL_OP_SEEK_END) {
                base = ol_file_length_locked(f, &candidate);
                if (candidate != 0) {
                    break;
                }
            }
            if (r->arg > 0 && base > INT64_MAX - r->arg) {
                candidate = OL_STATUS_SEEK_RANGE;
                break;
            }
            int64_t target = base + r->arg;
            if (target < 0) {
                candidate = OL_STATUS_SEEK_RANGE;
                break;
            }
            f->pos = target;
            value = target;
            break;
        }
        case OL_OP_POSITION:
            value = f->pos;
            break;
        case OL_OP_LENGTH:
            value = ol_file_length_locked(f, &candidate);
            break;
        case OL_OP_FLUSH:
            /* Barrier for already-issued writes only; no durability guarantee. */
            break;
        case OL_OP_CLOSE:
            f->closed = 1;
            released_fd = f->fd;
            f->fd = -1;
            /* Ordinary native closes can overlap. Keep their original
             * serialization through the actual descriptor release. A
             * directory's sealed admission instead excludes a second close. */
            if (!directory_close) { candidate = ol_release_file_fd(released_fd); }
            break;
        default:
            candidate = EINVAL;
            break;
        }
    }
    pthread_mutex_unlock(&f->mu);
    if (directory_close) { candidate = ol_release_file_fd(released_fd); }

    /* Real progress is recorded before the decision, so a failure keeps it. */
    ol_req_set_progress(r, count, value);
#ifdef OL_TEST_PROBES
    OL_GATE_WAIT(e, r, OL_GATE_AFTER_IO);
#endif
    ol_req_decide(r, candidate);
}

static void ol_execute(struct ol_engine *e, struct ol_request *r)
{
    OL_GATE_WAIT(e, r, OL_GATE_BEFORE_CLAIM);
    if (!ol_req_claim(r)) {
        pthread_mutex_lock(&e->mu);
        e->stop_before_claim++;
        pthread_mutex_unlock(&e->mu);
        ol_request_rooted_detach(r);
    } else {
        OL_GATE_WAIT(e, r, OL_GATE_AFTER_CLAIM);
        if (r->op == OL_OP_OPEN_BENEATH) { ol_execute_rooted(e, r); }
        else { ol_execute_file(e, r); }
    }
}

/* ------------------------------------------------------------------------- */
/* Queues                                                                     */
/* ------------------------------------------------------------------------- */

static void ol_link_control_locked(struct ol_engine *e, struct ol_request *r)
{
    r->q_next = NULL;
    if (e->ctrl_tail == NULL) {
        e->ctrl_head = r;
    } else {
        e->ctrl_tail->q_next = r;
    }
    e->ctrl_tail = r;
    e->ctrl_count++;
    pthread_cond_signal(&e->cv_work);
}

static void ol_publish_done_locked(struct ol_engine *e, struct ol_request *r)
{
    r->q_next = NULL;
    if (e->done_tail == NULL) {
        e->done_head = r;
    } else {
        e->done_tail->q_next = r;
    }
    e->done_tail = r;
    e->done_count++;
    e->completed++;
    /*
     * The completion record is published before the armed bit is observed, and
     * the empty check in ol_engine_take() shares this lock, so an enqueue after
     * that check always arms and wakes again.
     */
    if (!e->armed) {
        e->armed = 1;
        e->wake_epoch++;
        if (!e->wake_delivered && !e->notify_stop) {
            pthread_cond_signal(&e->cv_notify);
        }
    }
}

static void ol_publish_done(struct ol_engine *e, struct ol_request *r)
{
    pthread_mutex_lock(&e->mu);
    ol_publish_done_locked(e, r);
    pthread_mutex_unlock(&e->mu);
}

static void *ol_worker_main(void *arg)
{
    struct ol_engine *e = arg;

    for (;;) {
        struct ol_request *r;

        pthread_mutex_lock(&e->mu);
        while (e->cmd_head == NULL && e->ctrl_head == NULL && (!e->stopping || e->deferred_closes != 0)) {
            pthread_cond_wait(&e->cv_work, &e->mu);
        }
        /*
         * Control first: a stop barrier or close must not wait behind a full
         * data queue. Business commands already queued are still drained after
         * the stop because this loop only exits on empty queues.
         */
        if (e->ctrl_head != NULL) {
            r = e->ctrl_head;
            e->ctrl_head = r->q_next;
            if (e->ctrl_head == NULL) {
                e->ctrl_tail = NULL;
            }
            e->ctrl_count--;
        } else if (e->cmd_head != NULL) {
            r = e->cmd_head;
            e->cmd_head = r->q_next;
            if (e->cmd_head == NULL) {
                e->cmd_tail = NULL;
            }
            e->cmd_count--;
        } else {
            pthread_mutex_unlock(&e->mu);
            break; /* stopping and every admitted command already drained */
        }
        r->q_next = NULL;
        pthread_mutex_unlock(&e->mu);

        ol_execute(e, r);
#ifdef OL_TEST_PROBES
        /* No further worker access to this request's read payload. */
        if (r->op == OL_OP_READ_SEQ || r->op == OL_OP_READ_AT) {
            ol_trace(3, "worker-retired key=%lld", (long long)r->key);
        }
#endif
        ol_publish_done(e, r);
    }

    return NULL;
}

/* ------------------------------------------------------------------------- */
/* Notification thread                                                        */
/* ------------------------------------------------------------------------- */


static int ol_send_byte(int fd, uint8_t byte)
{
    for (;;) {
        ssize_t n = send(fd, &byte, 1, MSG_NOSIGNAL | MSG_DONTWAIT);

        if (n == 1) {
            return 0;
        }
        if (n < 0) {
            if (errno == EINTR) {
                continue;
            }
            return -errno;
        }
        return -EPIPE;
    }
}

static void ol_publish_auth(struct ol_engine *e, int state)
{
    pthread_mutex_lock(&e->mu);
    e->auth = state;
    if (state != 1) {
        e->fatal = 1;
        if (state < 0 && !(state == -ECANCELED && e->notify_stop)) {
            e->notify_errno = -state;
        }
    }
    pthread_cond_broadcast(&e->cv_notify);
    pthread_mutex_unlock(&e->mu);
}

int ol_notify_listener(uint8_t token[OL_TOKEN_BYTES], int *port)
{
    int rc = ol_random_token(token);
    if (rc != 0) {
        return rc;
    }
    int fd = socket(AF_INET, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    if (fd < 0) {
        return -errno;
    }
    struct sockaddr_in address = {
        .sin_family = AF_INET,
        .sin_addr.s_addr = htonl(INADDR_LOOPBACK),
    };
    socklen_t size = sizeof(address);
    if (bind(fd, (struct sockaddr *)&address, size) != 0 || listen(fd, 1) != 0 ||
        getsockname(fd, (struct sockaddr *)&address, &size) != 0) {
        rc = -errno;
        close(fd);
        return rc;
    }
    *port = (int)ntohs(address.sin_port);
    return fd;
}

static int ol_notify_ready(int fd, int stop_read, const struct timespec *deadline)
{
    for (;;) {
        int remaining = ol_remaining_ms(deadline);
        if (remaining <= 0) {
            return -ETIMEDOUT;
        }
        struct pollfd interests[2] = {{.fd = fd, .events = POLLIN}, {.fd = stop_read, .events = POLLIN}};
        int rc = poll(interests, 2, remaining);
        if (rc < 0) {
            if (errno == EINTR) {
                continue;
            }
            return -errno;
        }
        if (rc == 0) {
            return -ETIMEDOUT;
        }
        if (interests[1].revents != 0) {
            return -ECANCELED;
        }
        return 0;
    }
}

int ol_notify_authenticate(int listener, int stop_read, const uint8_t token[OL_TOKEN_BYTES],
                           void (*progress)(void *, int), void *context)
{
    struct timespec deadline;
    int client;

    ol_deadline(&deadline, OL_HANDSHAKE_TIMEOUT_MS);
    for (;;) {
        int rc = ol_notify_ready(listener, stop_read, &deadline);
        if (rc != 0) {
            return rc;
        }
        client = accept4(listener, NULL, NULL, SOCK_NONBLOCK | SOCK_CLOEXEC);
        if (client >= 0) {
            break;
        }
        if (errno != EINTR && errno != EAGAIN) {
            return -errno;
        }
    }
    if (progress != NULL) {
        progress(context, 0);
    }

    uint8_t received[OL_TOKEN_BYTES];
    size_t size = 0;
    int rc = 0;
    ol_deadline(&deadline, OL_AUTH_TIMEOUT_MS);
    while (size < sizeof(received)) {
        rc = ol_notify_ready(client, stop_read, &deadline);
        if (rc != 0) {
            break;
        }
        ssize_t n = recv(client, received + size, sizeof(received) - size, MSG_DONTWAIT);
        if (n < 0) {
            if (errno == EINTR || errno == EAGAIN) {
                continue;
            }
            rc = -errno;
            break;
        }
        if (n == 0) {
            rc = -EPIPE;
            break;
        }
        size += (size_t)n;
        if (progress != NULL) {
            progress(context, (int)size);
        }
    }
    if (rc == 0) {
        rc = ol_token_equal(received, token, sizeof(received)) ? ol_send_byte(client, 'A') : -EACCES;
    }
    if (rc != 0) {
        close(client);
        return rc;
    }
    return client;
}

static void ol_file_handshake_progress(void *context, int bytes)
{
    struct ol_engine *e = context;
    pthread_mutex_lock(&e->mu);
    e->handshake_accepted = 1;
    e->handshake_bytes = bytes;
#ifdef OL_TEST_PROBES
    pthread_cond_broadcast(&e->cv_gate);
#endif
    pthread_mutex_unlock(&e->mu);
}

static int ol_handshake(struct ol_engine *e)
{
    pthread_mutex_lock(&e->mu);
    const int listener = e->listener_fd;
    pthread_mutex_unlock(&e->mu);
    if (listener < 0) {
        return -ECANCELED;
    }
    int client = ol_notify_authenticate(listener, e->stop_pipe[0], e->token, ol_file_handshake_progress, e);
    if (client < 0) {
        return client;
    }
    pthread_mutex_lock(&e->mu);
    e->client_fd = client;
    e->listener_fd = -1;
    pthread_mutex_unlock(&e->mu);
    close(listener);
    return 0;
}

/*
 * One wake write. Returns 0 on success, -ECANCELED when notification stops,
 * or a negative errno when the channel is unusable.
 */
static int ol_wake_write(struct ol_engine *e, int fd)
{
    uint8_t byte = 1;

    if (fd < 0) {
        return -EPIPE;
    }
    for (;;) {
        ssize_t n = send(fd, &byte, 1, MSG_NOSIGNAL | MSG_DONTWAIT);

        if (n == 1) {
            return 0;
        }
        if (n == 0) {
            return -EPIPE;
        }
        if (errno == EINTR) {
            continue;
        }
        if (errno == EAGAIN || errno == EWOULDBLOCK) {
            struct pollfd p[2];
            int rc;

            p[0].fd = fd;
            p[0].events = POLLOUT;
            p[0].revents = 0;
            p[1].fd = e->stop_pipe[0];
            p[1].events = POLLIN;
            p[1].revents = 0;
            rc = poll(p, 2, -1);
            if (rc < 0) {
                if (errno == EINTR) {
                    continue;
                }
                return -errno;
            }
            if (p[1].revents != 0) {
                return -ECANCELED;
            }
            if (p[0].revents & (POLLERR | POLLHUP | POLLNVAL)) {
                return -EPIPE;
            }
            continue;
        }
        return -errno;
    }
}

static void ol_notify_closed(struct ol_engine *e)
{
    int cfd;
    int lfd;

    pthread_mutex_lock(&e->mu);
    cfd = e->client_fd;
    lfd = e->listener_fd;
    e->client_fd = -1;
    e->listener_fd = -1;
    pthread_mutex_unlock(&e->mu);

    if (cfd >= 0) {
        /* Releases a managed reader blocked on this socket. */
        shutdown(cfd, SHUT_RDWR);
        close(cfd);
    }
    if (lfd >= 0) {
        close(lfd);
    }
}

static void *ol_notify_main(void *arg)
{
    struct ol_engine *e = arg;
    int rc;

    rc = ol_handshake(e);
    if (rc != 0) {
        ol_trace(1, "auth failed rc=%d", rc);
        ol_publish_auth(e, rc);
        pthread_mutex_lock(&e->mu);
        e->notify_stop = 1;
        pthread_mutex_unlock(&e->mu);
        ol_notify_closed(e);
        return NULL;
    }
    ol_publish_auth(e, 1);
    ol_trace(1, "auth ok port=%d", e->port);

    for (;;) {
        int fd;
        int broken = 0;
        uint64_t wake_epoch;

        pthread_mutex_lock(&e->mu);
        while (!e->notify_stop && !(e->armed && !e->wake_delivered)) {
            pthread_cond_wait(&e->cv_notify, &e->mu);
        }
        if (e->notify_stop) {
            pthread_mutex_unlock(&e->mu);
            break;
        }
        fd = e->client_fd;
        wake_epoch = e->wake_epoch;
#ifdef OL_TEST_PROBES
        if (e->hold_wake > 0) {
            /*
             * Test instrumentation: the channel is momentarily not writable, so
             * this wake is deferred. The pending bit (armed && !wake_delivered)
             * stays set and the record stays queued; the retry below is bounded
             * and drives nothing but this retry, since a producer cannot wake a
             * channel that is already armed-and-undelivered. Never used as the
             * production path, which reacts to real POLLOUT/EOF instead.
             */
            struct timespec retry_at;

            e->hold_wake--;
            e->wake_deferred++;
            pthread_cond_broadcast(&e->cv_gate);
            ol_deadline(&retry_at, OL_DEFER_RETRY_MS);
            while (!e->stopping && !e->notify_stop &&
                   pthread_cond_timedwait(&e->cv_notify, &e->mu, &retry_at) == 0) {
                /* Spurious wakeups do not shorten this qualification window. */
            }
            pthread_mutex_unlock(&e->mu);
            continue;
        }
#endif
#ifdef OL_TEST_PROBES
        if (e->break_notify) {
            e->break_notify = 0;
            pthread_mutex_unlock(&e->mu);
            rc = -EPIPE;
        } else {
            (void)ol_engine_gate_locked(e, OL_ENGINE_GATE_BEFORE_WAKE);
            pthread_mutex_unlock(&e->mu);
            rc = ol_wake_write(e, fd);
        }
#else
        pthread_mutex_unlock(&e->mu);
        rc = ol_wake_write(e, fd);
#endif

        pthread_mutex_lock(&e->mu);
        if (rc == 0) {
            /* Records stay queued; this byte only says "look at the queue". */
            e->wakes++;
            if (e->wake_epoch == wake_epoch) {
                e->wake_delivered = e->armed;
            }
        } else if (rc == -ECANCELED && e->notify_stop) {
            /* Planned notification stop interrupted the wake poll. */
        } else {
            e->notify_errors++;
            e->fatal = 1;
            e->notify_errno = -rc;
            e->notify_stop = 1;
            broken = 1;
        }
        pthread_mutex_unlock(&e->mu);
        if (rc == 0) {
            ol_trace(3, "wake epoch=%llu", (unsigned long long)wake_epoch);
        }
        if (broken) {
            ol_trace(1, "wake channel broken rc=%d", rc);
            break;
        }
    }

    ol_notify_closed(e);
    return NULL;
}

/* ------------------------------------------------------------------------- */
/* Engine                                                                     */
/* ------------------------------------------------------------------------- */

/* Called under e->mu. The pipe interrupts both auth reads and wake writes. */
static void ol_stop_notifier_locked(struct ol_engine *e)
{
    if (e->notify_stop) { return; }
    e->notify_stop = 1;
    pthread_cond_broadcast(&e->cv_notify);
    if (e->stop_pipe[1] >= 0) {
        const uint8_t byte = 1;
        ssize_t written;
        do { written = write(e->stop_pipe[1], &byte, 1); }
        while (written < 0 && errno == EINTR);
    }
}

/* Seals commands but keeps the authenticated wake path alive for final records. */
static void ol_engine_request_stop(struct ol_engine *e)
{
    pthread_mutex_lock(&e->mu);
    if (e->stopping) {
        pthread_mutex_unlock(&e->mu);
        return;
    }
    e->stopping = 1;
    // The full-token progress callback precedes the acknowledgement byte.
    // Only an incomplete startup can still be parked in accept/auth poll.
    if (e->auth == 0 && e->handshake_bytes < OL_TOKEN_BYTES) {
        ol_stop_notifier_locked(e);
    }
    /*
     * Release any armed test gate as well: a thread parked in the dispatcher's
     * empty-check window would otherwise sit out its full bound before shutdown
     * could proceed. A test gate is instrumentation, never a reason to delay
     * retirement.
     */
#ifdef OL_TEST_PROBES
    e->gate_mask = 0;
    e->gate_released = 1;
    e->hold_wake = 0;
#endif
    pthread_cond_broadcast(&e->cv_work);
    pthread_cond_broadcast(&e->cv_notify);
    pthread_cond_broadcast(&e->cv_exit);
#ifdef OL_TEST_PROBES
    pthread_cond_broadcast(&e->cv_gate);
#endif
    pthread_mutex_unlock(&e->mu);

    ol_trace(1, "engine stop");
}

/* Returns the first real join failure, even if another join succeeds. */
static int ol_engine_join(struct ol_engine *e)
{
    int first = 0;
    if (e->notify_started) {
        first = pthread_join(e->notify_thread, NULL);
        e->notify_started = 0;
    }
    for (int i = 0; i < e->workers_started; i++) {
        int error = pthread_join(e->workers[i], NULL);
        if (first == 0) { first = error; }
    }
    e->workers_started = 0;
    return first;
}

static int ol_file_records_retired(const struct ol_engine *e)
{
    return e->cmd_count == 0 && e->ctrl_count == 0 && e->done_count == 0 && e->unacked == 0 &&
           e->outstanding == 0 && e->ctrl_outstanding == 0 && e->request_bytes == 0;
}

static void *ol_reap_main(void *arg)
{
    struct ol_engine *e = arg;

    pthread_mutex_lock(&e->mu);
    while (!e->stopping || !ol_file_records_retired(e)) {
        pthread_cond_wait(&e->cv_exit, &e->mu);
    }
    e->stage = OL_FILE_EXIT_QUIESCENT;
    ol_trace(3, "file engine quiescent");
    ol_stop_notifier_locked(e);
#ifdef OL_TEST_PROBES
    while (e->hold_exit) { pthread_cond_wait(&e->cv_exit, &e->mu); }
#endif
    pthread_mutex_unlock(&e->mu);

    int error = ol_engine_join(e);
    pthread_mutex_lock(&e->mu);
    e->exit->cause = e->notify_errno != 0 ? e->notify_errno : (e->peer_lost ? EPIPE : 0);
    if (error == 0) {
        e->stage = OL_FILE_EXIT_JOINED;
        ol_trace(3, "file engine joined cause=%d", e->exit->cause);
    }
    atomic_store_explicit(&e->exit->join_outcome, error == 0 ? 1 : -error, memory_order_release);
    if (error == 0) {
        while (!e->exit_acked) { pthread_cond_wait(&e->cv_exit, &e->mu); }
        free(e->exit);
        e->exit = NULL;
        e->stage = OL_FILE_EXIT_DESTROYABLE;
        ol_trace(3, "file exit control retired");
    }
    pthread_mutex_unlock(&e->mu);
    return NULL;
}

void *ol_engine_new_with_file_closes(int capacity, int protected_closes)
{
    struct ol_engine *e;
    int lfd;
    int rc;
    int i;
    pthread_t reaper;
    pthread_attr_t attrs;
    int mu_ok = 0;
    int cv_work_ok = 0;
    int cv_notify_ok = 0;
    int cv_exit_ok = 0;
#ifdef OL_TEST_PROBES
    int cv_gate_ok = 0;
#endif
    if (protected_closes < 0 || protected_closes > OL_QUOTA_PER_WORKER) {
        errno = EINVAL;
        return NULL;
    }

    if (capacity < 1) {
        capacity = 1;
    }
    if (capacity > OL_MAX_WORKERS) {
        capacity = OL_MAX_WORKERS;
    }
    e = calloc(1, sizeof(*e));
    if (e == NULL) {
        errno = ENOMEM;
        return NULL;
    }
    e->listener_fd = -1;
    e->client_fd = -1;
    e->stop_pipe[0] = -1;
    e->stop_pipe[1] = -1;
    e->capacity = capacity;
    e->nworkers = capacity;
    e->quota = capacity * OL_QUOTA_PER_WORKER;
    e->ctrl_quota = capacity * OL_CTRL_SLOTS;
    e->protected_close_quota = protected_closes;

    if (pthread_mutex_init(&e->mu, NULL) != 0) {
        errno = ENOMEM;
        goto fail;
    }
    mu_ok = 1;
    if (pthread_cond_init(&e->cv_work, NULL) != 0) {
        errno = ENOMEM;
        goto fail;
    }
    cv_work_ok = 1;
    rc = pthread_cond_init(&e->cv_exit, NULL);
    if (rc != 0) {
        errno = rc;
        goto fail;
    }
    cv_exit_ok = 1;
    e->exit = calloc(1, sizeof(*e->exit));
    if (e->exit == NULL) { goto fail; }
    atomic_init(&e->exit->join_outcome, 0);
#ifdef OL_TEST_PROBES
    {
        pthread_condattr_t ca;

        rc = pthread_condattr_init(&ca);
        if (rc != 0) {
            errno = rc;
            goto fail;
        }
        rc = pthread_condattr_setclock(&ca, CLOCK_MONOTONIC);
        if (rc == 0) {
            rc = pthread_cond_init(&e->cv_notify, &ca);
        }
        if (rc == 0) {
            cv_notify_ok = 1;
            rc = pthread_cond_init(&e->cv_gate, &ca);
        }
        pthread_condattr_destroy(&ca);
        if (rc != 0) {
            errno = rc;
            goto fail;
        }
        cv_gate_ok = 1;
    }
#else
    rc = pthread_cond_init(&e->cv_notify, NULL);
    if (rc != 0) {
        errno = rc;
        goto fail;
    }
    cv_notify_ok = 1;
#endif
    if (pipe2(e->stop_pipe, O_NONBLOCK | O_CLOEXEC) < 0) {
        goto fail;
    }

    /*
     * The listener is bound before this function returns, so the port is known
     * before the managed client connects; authentication itself happens on the
     * notification thread, never inside an FFI call.
     */
    lfd = ol_notify_listener(e->token, &e->port);
    if (lfd < 0) {
        errno = -lfd;
        goto fail;
    }
    e->listener_fd = lfd;

    e->workers = calloc((size_t)e->nworkers, sizeof(*e->workers));
    if (e->workers == NULL) {
        errno = ENOMEM;
        goto fail;
    }
    for (i = 0; i < e->nworkers; i++) {
        if (pthread_create(&e->workers[i], NULL, ol_worker_main, e) != 0) {
            errno = EAGAIN;
            goto fail;
        }
        e->workers_started++;
    }
    if (pthread_create(&e->notify_thread, NULL, ol_notify_main, e) != 0) {
        errno = EAGAIN;
        goto fail;
    }
    e->notify_started = 1;
    rc = pthread_attr_init(&attrs);
    if (rc != 0) {
        errno = rc;
        goto fail;
    }
    rc = pthread_attr_setdetachstate(&attrs, PTHREAD_CREATE_DETACHED);
    if (rc == 0) {
        rc = pthread_create(&reaper, &attrs, ol_reap_main, e);
    }
    pthread_attr_destroy(&attrs);
    if (rc != 0) {
        errno = rc;
        goto fail;
    }
    ol_trace(1, "engine new capacity=%d quota=%d port=%d", capacity, e->quota, e->port);
    return e;

fail:
    {
        int saved = errno;

        if (e->workers_started != 0 || e->notify_started) {
            ol_engine_request_stop(e);
            /* No reaper was started for this unpublished engine. */
            pthread_mutex_lock(&e->mu);
            ol_stop_notifier_locked(e);
            pthread_mutex_unlock(&e->mu);
            ol_engine_join(e);
        }
        if (e->stop_pipe[0] >= 0) {
            close(e->stop_pipe[0]);
        }
        if (e->stop_pipe[1] >= 0) {
            close(e->stop_pipe[1]);
        }
        if (e->listener_fd >= 0) {
            close(e->listener_fd);
        }
        if (e->client_fd >= 0) {
            close(e->client_fd);
        }
        free(e->workers);
        free(e->exit);
        if (cv_exit_ok) { pthread_cond_destroy(&e->cv_exit); }
#ifdef OL_TEST_PROBES
        if (cv_gate_ok) {
            pthread_cond_destroy(&e->cv_gate);
        }
#endif
        if (cv_notify_ok) {
            pthread_cond_destroy(&e->cv_notify);
        }
        if (cv_work_ok) {
            pthread_cond_destroy(&e->cv_work);
        }
        if (mu_ok) {
            pthread_mutex_destroy(&e->mu);
        }
        free(e);
        errno = saved;
        return NULL;
    }
}

void *ol_engine_new(int capacity)
{
    return ol_engine_new_with_file_closes(capacity, 0);
}

int ol_engine_port(void *engine)
{
    struct ol_engine *e = engine;

    return e == NULL ? -1 : e->port;
}

int ol_engine_token(void *engine, int index)
{
    struct ol_engine *e = engine;

    if (e == NULL || index < 0 || index >= OL_TOKEN_BYTES) {
        return -1;
    }
    return (int)e->token[index];
}

#ifdef OL_TEST_PROBES
/*
 * Test-visible handshake progress: 0 before a candidate is accepted, then the
 * number of token bytes this side has consumed (1..OL_TOKEN_BYTES).
 *
 * Compiled only into the instrumented archive. The release archive must not
 * export it: a test-only reader on the public native surface is exactly the
 * kind of leak P0-02 forbids, and `oros_linux` does not reference it, so
 * omitting the definition cannot break a production link.
 */
int ol_engine_handshake_bytes(void *engine)
{
    struct ol_engine *e = engine;
    int value;

    if (e == NULL) {
        return -1;
    }
    pthread_mutex_lock(&e->mu);
    value = e->handshake_accepted ? e->handshake_bytes : 0;
    pthread_mutex_unlock(&e->mu);
    return value;
}
#endif /* OL_TEST_PROBES */

int ol_engine_ready(void *engine)
{
    struct ol_engine *e = engine;
    int state;

    if (e == NULL) {
        return -EINVAL;
    }
    pthread_mutex_lock(&e->mu);
    state = e->auth;
    pthread_mutex_unlock(&e->mu);
    return state;
}

int ol_engine_capacity(void *engine)
{
    struct ol_engine *e = engine;

    return e == NULL ? 0 : e->capacity;
}

int ol_engine_pending_commands(void *engine)
{
    struct ol_engine *e = engine;
    int n;

    if (e == NULL) {
        return 0;
    }
    pthread_mutex_lock(&e->mu);
    n = e->cmd_count;
    pthread_mutex_unlock(&e->mu);
    return n;
}

int ol_engine_notify_broken(void *engine)
{
    struct ol_engine *e = engine;
    int broken;

    if (e == NULL) {
        return 1;
    }
    pthread_mutex_lock(&e->mu);
    broken = e->fatal;
    pthread_mutex_unlock(&e->mu);
    return broken;
}

void *ol_engine_take(void *engine)
{
    struct ol_engine *e = engine;
    struct ol_request *r;

    if (e == NULL) {
        return NULL;
    }
    pthread_mutex_lock(&e->mu);
#ifdef OL_TEST_PROBES
    (void)ol_engine_gate_locked(e, OL_ENGINE_GATE_BEFORE_TAKE);
#endif
    r = e->done_head;
    if (r == NULL) {
        /*
         * Empty check and disarm share this lock with the producers, so an
         * enqueue after this point re-arms and wakes again, while an enqueue
         * before it is already visible to this drain round.
         */
        e->armed = 0;
        e->wake_delivered = 0;
        e->empty_drains++;
#ifdef OL_TEST_PROBES
        (void)ol_engine_gate_locked(e, OL_ENGINE_GATE_AFTER_TAKE);
#endif
    } else {
        e->done_head = r->q_next;
        if (e->done_head == NULL) {
            e->done_tail = NULL;
            /*
             * Disarm here too: a dispatcher that drains the last record without
             * a following NULL round must not leave the engine armed, or the
             * next producer would find armed already set and never wake.
             */
            e->armed = 0;
            e->wake_delivered = 0;
        }
        r->q_next = NULL;
        e->done_count--;
        e->unacked++;
        r->taken = 1;
    }
    pthread_mutex_unlock(&e->mu);
    return r;
}

static int ol_req_is_control(const struct ol_request *r)
{
    return r->op >= OL_OP_SEEK_SET && r->op <= OL_OP_CLOSE;
}

/*
 * Engine-level gate. Caller holds e->mu and keeps holding it on return; the
 * wait itself releases the mutex, so producers keep making progress while the
 * gated thread is parked. Returns 1 when the gate was hit.
 * Compiled only into the instrumented archive.
 */
#ifdef OL_TEST_PROBES
static int ol_engine_gate_locked(struct ol_engine *e, int point)
{
    struct timespec deadline;
    uint64_t generation;

    if ((e->gate_mask & point) == 0) {
        return 0;
    }
    generation = e->gate_generation;
    e->gate_hit |= point;
    e->gate_wait_hits++;
    pthread_cond_broadcast(&e->cv_gate);
    ol_deadline(&deadline, OL_GATE_TIMEOUT_MS);
    while (!e->gate_released && e->gate_generation == generation) {
        if (pthread_cond_timedwait(&e->cv_gate, &e->mu, &deadline) == ETIMEDOUT) {
            e->gate_wait_timeouts++;
            break;
        }
    }
    return 1;
}

int ol_engine_gate_arm(void *engine, int point)
{
    struct ol_engine *e = engine;

    if (e == NULL) {
        return -EINVAL;
    }
    if (point != OL_ENGINE_GATE_BEFORE_TAKE && point != OL_ENGINE_GATE_AFTER_TAKE &&
        point != OL_ENGINE_GATE_BEFORE_WAKE) {
        return -EINVAL;
    }
    pthread_mutex_lock(&e->mu);
    if (e->gate_mask != 0) {
        pthread_mutex_unlock(&e->mu);
        return -EBUSY;
    }
    /*
     * Re-arms a fresh round: the previous round's hit is cleared so the next
     * wait cannot be satisfied by an event from the previous window.
     */
    e->gate_mask = point;
    e->gate_hit = 0;
    e->gate_released = 0;
    e->gate_generation++;
    pthread_mutex_unlock(&e->mu);
    return 0;
}

int ol_engine_gate_wait(void *engine)
{
    struct ol_engine *e = engine;
    int hit;

    if (e == NULL) {
        return -EINVAL;
    }
    pthread_mutex_lock(&e->mu);
    hit = e->gate_hit;
    pthread_mutex_unlock(&e->mu);
    return hit != 0 ? 1 : 0;
}

void ol_engine_gate_release(void *engine)
{
    struct ol_engine *e = engine;

    if (e == NULL) {
        return;
    }
    pthread_mutex_lock(&e->mu);
    e->gate_released = 1;
    e->gate_mask = 0;
    pthread_cond_broadcast(&e->cv_gate);
    pthread_mutex_unlock(&e->mu);
}
#endif /* OL_TEST_PROBES */

/*
 * Retained-byte accounting. Called after the request was enqueued, so the ack
 * that releases the request is exactly the point where the bytes go away.
 * `sizeof(*r)` includes the arbitration block, both condvars and the inline
 * counters of this request; the byte buffer is counted separately.
 */
static void ol_account_admit(struct ol_engine *e, struct ol_request *r, int control)
{
    int64_t buf = (r->buf != NULL) ? r->size : 0;
    int peak;

    r->accounted_buf_set = 1;
    r->accounted_buf = buf;
    r->accounted_block = 1;
    r->account_engine = e;
    e->buffer_bytes += buf;
    if (e->buffer_bytes > e->buffer_bytes_peak) {
        e->buffer_bytes_peak = e->buffer_bytes;
    }
    e->request_bytes += (int64_t)ol_request_storage_bytes(r->op);
    if (e->request_bytes > e->request_bytes_peak) {
        e->request_bytes_peak = e->request_bytes;
    }
    if (e->buffer_bytes + e->request_bytes > e->retained_bytes_peak) {
        e->retained_bytes_peak = e->buffer_bytes + e->request_bytes;
    }
    if (control) {
        e->control_live++;
        e->submitted_close += (r->op == OL_OP_CLOSE);
        e->submitted_seek += (r->op >= OL_OP_SEEK_SET && r->op <= OL_OP_SEEK_END);
        e->submitted_position += (r->op == OL_OP_POSITION);
        e->submitted_flush += (r->op == OL_OP_FLUSH);
    } else {
        e->data_live++;
        e->submitted_data++;
        peak = e->data_live;
        if (peak > e->data_peak) {
            e->data_peak = peak;
        }
    }
}

/*
 * Retires the byte-buffer bytes of an acked request. The arbitration block of
 * the same request stays counted until the request object is destroyed, so the
 * post-ack / pre-retirement window keeps showing the authority it still holds.
 * Caller holds no lock.
 */
static void ol_account_retire_buffer(struct ol_engine *e, struct ol_request *r)
{
    int64_t buf;

    pthread_mutex_lock(&e->mu);
    if (!r->accounted_buf_set) {
        pthread_mutex_unlock(&e->mu);
        return;
    }
    r->accounted_buf_set = 0;
    buf = r->accounted_buf;
    r->accounted_buf = 0;
    e->buffer_bytes -= buf;
    if (ol_req_is_control(r)) {
        if (e->control_live > 0) {
            e->control_live--;
        }
    } else if (e->data_live > 0) {
        e->data_live--;
    }
    pthread_mutex_unlock(&e->mu);
}

/* Retires the arbitration-block bytes when the request object is destroyed. */
static void ol_account_retire_block(struct ol_engine *e, int64_t bytes)
{
    pthread_mutex_lock(&e->mu);
    e->request_bytes -= bytes;
    if (e->stopping) { pthread_cond_signal(&e->cv_exit); }
    pthread_mutex_unlock(&e->mu);
}

/* The directory lock is held for a root Close; e->mu is held in every case.
 * Deferred work keeps its original protected credit and is not runnable yet. */
static int ol_submit_control_locked(struct ol_engine *e, struct ol_request *r, int directory_close)
{
    if (r->protected_close) {
        if (e->protected_close_outstanding == e->protected_close_quota) { return EAGAIN; }
        e->protected_close_outstanding++;
    } else if (e->ctrl_outstanding - e->protected_close_outstanding >= e->ctrl_quota) {
        return EAGAIN;
    }
    struct ol_directory_file *directory = directory_close ? (struct ol_directory_file *)r->file : NULL;
    if (directory != NULL) { directory->file.closing = 1; }
    if (directory != NULL && directory->leases != 0) {
        directory->deferred_close = r;
        e->deferred_closes++;
    } else {
        ol_link_control_locked(e, r);
    }
    e->ctrl_outstanding++;
    e->submitted++;
    ol_account_admit(e, r, 1);
    ol_trace(3, "submit key=%lld op=%d control=1", (long long)r->key, r->op);
    return 0;
}

int ol_request_submit(void *engine, void *request)
{
    struct ol_engine *e = engine;
    struct ol_request *r = request;
    int control;
    int rc = 0;

    if (e == NULL || r == NULL) {
        return EINVAL;
    }
    struct ol_file *file = r->file;
    int directory_close = r->op == OL_OP_CLOSE && file->mode == OL_FILE_DIRECTORY;
    control = ol_req_is_control(r);

    pthread_mutex_lock(&r->mu);
    if (r->engine != NULL) {
        pthread_mutex_unlock(&r->mu);
        return EBUSY;
    }
    if (r->decided) {
        pthread_mutex_unlock(&r->mu);
        return ECANCELED; /* settled before submission, e.g. admission failure */
    }
    if (r->op == OL_OP_OPEN_BENEATH && ((struct ol_rooted_request *)r)->root == NULL) {
        pthread_mutex_unlock(&r->mu);
        return EINVAL;
    }
    r->engine = e;
    r->submitted = 1;
    pthread_mutex_unlock(&r->mu);

    pthread_mutex_lock(&file->mu);
    if (file->closing || file->closed) {
        pthread_mutex_unlock(&file->mu);
        pthread_mutex_lock(&r->mu);
        r->engine = NULL;
        r->submitted = 0;
        pthread_mutex_unlock(&r->mu);
        return EINVAL;
    }
    if (!directory_close) { pthread_mutex_unlock(&file->mu); }

    pthread_mutex_lock(&e->mu);
    if (e->stopping) {
        rc = OL_STOP_CLOSED;
    } else if (control) {
        /* Host retirement still uses these slots after a hard wake error. */
        rc = ol_submit_control_locked(e, r, directory_close);
    } else if (e->fatal) {
        /* Do not wait for the managed dispatcher to consume notification EOF. */
        rc = OL_STOP_CLOSED;
    } else if (e->outstanding >= e->quota || e->cmd_count >= e->quota) {
        rc = EAGAIN; /* bounded admission quota; no effect on the request */
    } else {
        r->q_next = NULL;
        if (e->cmd_tail == NULL) {
            e->cmd_head = r;
        } else {
            e->cmd_tail->q_next = r;
        }
        e->cmd_tail = r;
        e->cmd_count++;
        e->outstanding++;
        e->submitted++;
        ol_account_admit(e, r, control);
        ol_trace(3, "submit key=%lld op=%d control=0", (long long)r->key, r->op);
#ifdef OL_TEST_PROBES
        if (e->fail_command_wake) {
            e->fail_command_wake = 0;
            r->wake_error = EIO;
        } else
#endif
        {
            r->wake_error = pthread_cond_signal(&e->cv_work);
        }
        if (r->wake_error != 0) {
            ol_trace(2, "command wake failed key=%lld status=%d ownership=queue", (long long)r->key, r->wake_error);
            pthread_cond_broadcast(&e->cv_work);
        }
    }
    if (directory_close) { pthread_mutex_unlock(&file->mu); }
    pthread_mutex_unlock(&e->mu);

    if (rc != 0) {
        /* Rejected: the caller still owns the request and may retry or free it. */
        pthread_mutex_lock(&r->mu);
        r->engine = NULL;
        r->submitted = 0;
        pthread_mutex_unlock(&r->mu);
        return rc;
    }
    return 0;
}

int ol_request_status(void *request)
{
    struct ol_request *r = request;
    int status;

    if (r == NULL) {
        return -EINVAL;
    }
    pthread_mutex_lock(&r->mu);
    status = r->decided ? r->status : OL_STATUS_NOT_DECIDED;
    pthread_mutex_unlock(&r->mu);
    return status;
}

int64_t ol_request_count(void *request)
{
    struct ol_request *r = request;
    int64_t count;

    if (r == NULL) {
        return 0;
    }
    pthread_mutex_lock(&r->mu);
    count = r->count;
    pthread_mutex_unlock(&r->mu);
    return count;
}

int64_t ol_request_value(void *request)
{
    struct ol_request *r = request;
    int64_t value;

    if (r == NULL) {
        return 0;
    }
    pthread_mutex_lock(&r->mu);
    value = r->value;
    pthread_mutex_unlock(&r->mu);
    return value;
}

void ol_request_ack(void *engine, void *request)
{
    struct ol_engine *e = engine;
    struct ol_request *r = request;
    int destroy = 0;
    int control;
    int admitted;

    if (e == NULL || r == NULL) {
        return;
    }
    control = ol_req_is_control(r);

    pthread_mutex_lock(&r->mu);
    if (!r->taken || r->acked) {
        pthread_mutex_unlock(&r->mu);
        return;
    }
    r->acked = 1;
    destroy = r->free_on_ack;
    admitted = r->accounted_buf_set;
    if (r->buf != NULL) {
        free(r->buf);
        r->buf = NULL;
    }
    pthread_mutex_unlock(&r->mu);

    ol_account_retire_buffer(e, r);

    pthread_mutex_lock(&e->mu);
    if (admitted) {
        /*
         * Only a request this engine actually admitted holds a business or
         * control lane slot; a synthetic record used to exercise a stale
         * identity must not move any admission accounting.
         */
        if (control) {
            if (e->ctrl_outstanding > 0) {
                e->ctrl_outstanding--;
                e->protected_close_outstanding -= r->protected_close;
            }
        } else if (e->outstanding > 0) {
            e->outstanding--;
        }
        e->acked++;
    } else {
        e->phantom_acked++;
    }
    pthread_mutex_unlock(&e->mu);

    ol_trace(3, "ack key=%lld status=%d count=%lld", (long long)r->key, r->status,
             (long long)r->count);
    if (destroy) {
        ol_request_destroy(r);
    }
    pthread_mutex_lock(&e->mu);
    e->unacked--;
    if (e->stopping) { pthread_cond_signal(&e->cv_exit); }
    pthread_mutex_unlock(&e->mu);
}

void *ol_engine_stop(void *engine)
{
    struct ol_engine *e = engine;
    if (e == NULL) { return NULL; }
    ol_engine_request_stop(e);
    pthread_mutex_lock(&e->mu);
    struct ol_file_exit *result = e->exit;
    pthread_mutex_unlock(&e->mu);
    return result;
}

int ol_engine_note_peer_lost(void *engine)
{
    struct ol_engine *e = engine;
    pthread_mutex_lock(&e->mu);
    if (!e->notify_stop) {
        e->peer_lost = 1;
        e->fatal = 1;
    }
    int failed = e->peer_lost || e->notify_errno != 0;
    pthread_mutex_unlock(&e->mu);
    return failed;
}

int ol_file_exit_outcome(void *control)
{
    struct ol_file_exit *exit = control;
    return exit == NULL ? -EINVAL : atomic_load_explicit(&exit->join_outcome, memory_order_acquire);
}

int ol_file_exit_cause(void *control)
{
    int outcome = ol_file_exit_outcome(control);
    if (outcome != 1) { return outcome < 0 ? outcome : -EBUSY; }
    return ((struct ol_file_exit *)control)->cause;
}

int ol_engine_ack_exit(void *engine)
{
    struct ol_engine *e = engine;
    pthread_mutex_lock(&e->mu);
    int result = EBUSY;
    if (e->stage == OL_FILE_EXIT_JOINED && !e->exit_acked) {
        e->exit_acked = 1;
        pthread_cond_signal(&e->cv_exit);
        ol_trace(3, "file exit acknowledged");
        result = 0;
    }
    pthread_mutex_unlock(&e->mu);
    return result;
}

int ol_engine_exit_stage(void *engine)
{
    struct ol_engine *e = engine;
    pthread_mutex_lock(&e->mu);
    int stage = e->stage;
    pthread_mutex_unlock(&e->mu);
    return stage;
}

#ifdef OL_TEST_PROBES
void ol_test_file_hold_exit(void *engine, int hold)
{
    struct ol_engine *e = engine;
    pthread_mutex_lock(&e->mu);
    e->hold_exit = hold;
    if (!hold) { pthread_cond_signal(&e->cv_exit); }
    pthread_mutex_unlock(&e->mu);
}
#endif

int ol_engine_free(void *engine)
{
    struct ol_engine *e = engine;

    if (e == NULL) {
        return 0;
    }
    pthread_mutex_lock(&e->mu);
    int ready = e->stage == OL_FILE_EXIT_DESTROYABLE;
    pthread_mutex_unlock(&e->mu);
    if (!ready) {
        return EBUSY;
    }

    if (e->stop_pipe[0] >= 0) {
        close(e->stop_pipe[0]);
    }
    if (e->stop_pipe[1] >= 0) {
        close(e->stop_pipe[1]);
    }
    if (e->listener_fd >= 0) {
        close(e->listener_fd);
    }
    if (e->client_fd >= 0) {
        close(e->client_fd);
    }
    free(e->workers);
    pthread_mutex_destroy(&e->mu);
    pthread_cond_destroy(&e->cv_work);
    pthread_cond_destroy(&e->cv_notify);
    pthread_cond_destroy(&e->cv_exit);
#ifdef OL_TEST_PROBES
    pthread_cond_destroy(&e->cv_gate);
#endif
    free(e);
    ol_trace(1, "engine freed");
    return 0;
}

int ol_engine_snapshot(void *engine, ol_engine_stats *out)
{
    struct ol_engine *e = engine;

    if (e == NULL || out == NULL) {
        return -EINVAL;
    }
    pthread_mutex_lock(&e->mu);
    out->submitted = e->submitted;
    out->completed = e->completed;
    out->acked = e->acked;
    out->wakes = e->wakes;
    out->empty_drains = e->empty_drains;
    out->notify_errors = e->notify_errors;
    out->gate_hits = e->gate_hits;
    out->gate_timeouts = e->gate_timeouts;
    out->inject_wins = e->inject_wins;
    out->syscalls = e->syscalls;
    out->stop_before_claim = e->stop_before_claim;
    out->wake_deferred = e->wake_deferred;
    out->gate_wait_hits = e->gate_wait_hits;
    out->buffer_bytes = e->buffer_bytes;
    out->buffer_bytes_peak = e->buffer_bytes_peak;
    out->request_bytes = e->request_bytes;
    out->request_bytes_peak = e->request_bytes_peak;
    out->capacity = e->capacity;
    out->pending_commands = e->cmd_count;
    out->pending_control = e->ctrl_count;
    out->pending_done = e->done_count;
    out->outstanding = e->outstanding;
    out->outstanding_control = e->ctrl_outstanding;
    out->data_live = e->data_live;
    out->data_peak = e->data_peak;
    out->control_live = e->control_live;
    pthread_mutex_unlock(&e->mu);
    return 0;
}

int64_t ol_engine_metric(void *engine, int metric)
{
    struct ol_engine *e = engine;
    int64_t value;

    if (e == NULL) {
        return -EINVAL;
    }
    pthread_mutex_lock(&e->mu);
    switch (metric) {
    case OL_METRIC_SUBMITTED: value = (int64_t)e->submitted; break;
    case OL_METRIC_COMPLETED: value = (int64_t)e->completed; break;
    case OL_METRIC_ACKED: value = (int64_t)e->acked; break;
    case OL_METRIC_WAKES: value = (int64_t)e->wakes; break;
    case OL_METRIC_EMPTY_DRAINS: value = (int64_t)e->empty_drains; break;
    case OL_METRIC_NOTIFY_ERRORS: value = (int64_t)e->notify_errors; break;
    case OL_METRIC_PENDING_DONE: value = e->done_count; break;
    case OL_METRIC_OUTSTANDING: value = e->outstanding; break;
    case OL_METRIC_OUTSTANDING_CONTROL: value = e->ctrl_outstanding; break;
    case OL_METRIC_FATAL: value = e->fatal; break;
    case OL_METRIC_JOINED: value = e->stage >= OL_FILE_EXIT_JOINED; break;
    case OL_METRIC_STOPPING: value = e->stopping; break;
    case OL_METRIC_BUFFER_BYTES: value = e->buffer_bytes; break;
    case OL_METRIC_BUFFER_BYTES_PEAK: value = e->buffer_bytes_peak; break;
    case OL_METRIC_REQUEST_BYTES: value = e->request_bytes; break;
    case OL_METRIC_REQUEST_BYTES_PEAK: value = e->request_bytes_peak; break;
    case OL_METRIC_DATA_LIVE: value = e->data_live; break;
    case OL_METRIC_DATA_PEAK: value = e->data_peak; break;
    case OL_METRIC_CONTROL_LIVE: value = e->control_live; break;
    case OL_METRIC_RETAINED_BYTES: value = e->buffer_bytes + e->request_bytes; break;
    case OL_METRIC_RETAINED_BYTES_PEAK: value = e->retained_bytes_peak; break;
    case OL_METRIC_CAPACITY: value = e->capacity; break;
    case OL_METRIC_QUOTA: value = e->quota; break;
    case OL_METRIC_BLOCK_BYTES: value = (int64_t)sizeof(struct ol_request); break;
    default:
        pthread_mutex_unlock(&e->mu);
        return -EINVAL;
    }
    pthread_mutex_unlock(&e->mu);
    return value;
}

/*
 * Test instrumentation for stale/duplicate completion records: settles this
 * request from the given values and publishes it to the done queue without
 * executing any system call. The request is a real native request with a real
 * lifetime, so the dispatcher sees a genuine record whose key it must reject
 * (duplicate of a live request, or an identity it no longer holds) before it
 * touches any destination buffer or releases any live buffer.
 *
 * Refused unless the request is unsubmitted and undecided, so it can never
 * disturb a request that owns real state. Compiled only into the instrumented
 * archive.
 */
#ifdef OL_TEST_PROBES
int ol_request_synthesise(void *engine, void *request, int status, int64_t count)
{
    struct ol_engine *e = engine;
    struct ol_request *r = request;
    int64_t key = 0;

    if (e == NULL || r == NULL || count < 0) {
        return EINVAL;
    }
    pthread_mutex_lock(&e->mu);
    if (e->stopping) {
        pthread_mutex_unlock(&e->mu);
        return OL_STOP_CLOSED;
    }
    pthread_mutex_lock(&r->mu);
    if (r->submitted || r->decided || r->claimed || r->acked || r->taken) {
        pthread_mutex_unlock(&r->mu);
        pthread_mutex_unlock(&e->mu);
        return EBUSY;
    }
    r->engine = e;
    r->submitted = 1;
    r->claimed = 1;
    r->decided = 1;
    r->status = status;
    r->count = count;
    /*
     * Ownership is handed to the completion path here: the ack that retires
     * this record destroys it. The caller must not free it afterwards, so a
     * single owner exists at every instant.
     */
    r->free_on_ack = 1;
    key = r->key;
    pthread_mutex_unlock(&r->mu);

    e->phantom_pushed++;
    ol_publish_done_locked(e, r);
    pthread_mutex_unlock(&e->mu);
    ol_trace(2, "synthesised record key=%lld status=%d count=%lld", (long long)key, status,
             (long long)count);
    return 0;
}

int ol_engine_break_notify(void *engine)
{
    struct ol_engine *e = engine;

    if (e == NULL) {
        return -EINVAL;
    }
    pthread_mutex_lock(&e->mu);
    e->break_notify = 1;
    pthread_mutex_unlock(&e->mu);
    return 0;
}

int ol_engine_hold_wake(void *engine, int times)
{
    struct ol_engine *e = engine;

    if (e == NULL || times < 0) {
        return -EINVAL;
    }
    pthread_mutex_lock(&e->mu);
    e->hold_wake += times;
    pthread_mutex_unlock(&e->mu);
    return 0;
}
#endif /* OL_TEST_PROBES */

int64_t ol_engine_counter(void *engine, int which)
{
    struct ol_engine *e = engine;
    int64_t value;

    if (e == NULL) {
        return -EINVAL;
    }
    pthread_mutex_lock(&e->mu);
    switch (which) {
    case OL_COUNTER_SYSCALLS: value = (int64_t)e->syscalls; break;
    case OL_COUNTER_STOP_BEFORE_CLAIM: value = (int64_t)e->stop_before_claim; break;
    case OL_COUNTER_WAKE_DEFERRED: value = (int64_t)e->wake_deferred; break;
    case OL_COUNTER_GATE_HITS: value = (int64_t)e->gate_wait_hits; break;
    case OL_COUNTER_SUBMITTED_DATA: value = (int64_t)e->submitted_data; break;
    case OL_COUNTER_SUBMITTED_SEEK: value = (int64_t)e->submitted_seek; break;
    case OL_COUNTER_SUBMITTED_POSITION: value = (int64_t)e->submitted_position; break;
    case OL_COUNTER_SUBMITTED_FLUSH: value = (int64_t)e->submitted_flush; break;
    case OL_COUNTER_SUBMITTED_CLOSE: value = (int64_t)e->submitted_close; break;
    case OL_COUNTER_REJECTED_TEST_RECORDS: value = (int64_t)e->phantom_acked; break;
    default:
        pthread_mutex_unlock(&e->mu);
        return -EINVAL;
    }
    pthread_mutex_unlock(&e->mu);
    return value;
}

#ifdef OL_TEST_PROBES
int ol_file_fail_next_request(void *file, int times)
{
    struct ol_file *f = file;

    if (f == NULL || times < 0) {
        return -EINVAL;
    }
    pthread_mutex_lock(&f->mu);
    f->fail_request += times;
    pthread_mutex_unlock(&f->mu);
    return 0;
}
#endif

int ol_pointer_equal(void *left, void *right)
{
    return left == right ? 1 : 0;
}

void ol_engine_nudge_stop(void *engine)
{
    struct ol_engine *e = engine;
    pthread_mutex_lock(&e->mu);
    pthread_cond_signal(&e->cv_work);
    pthread_mutex_unlock(&e->mu);
}

#ifdef OL_TEST_PROBES
void ol_engine_fail_command_wake(void *engine)
{
    struct ol_engine *e = engine;
    pthread_mutex_lock(&e->mu);
    e->fail_command_wake = 1;
    pthread_mutex_unlock(&e->mu);
}
#endif

int ol_request_wake_error(void *request)
{
    struct ol_request *r = request;
    return r->wake_error;
}
