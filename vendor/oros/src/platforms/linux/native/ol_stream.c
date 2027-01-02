/*
 * Oros Linux native stream provider - implementation.
 *
 * Layering:
 *   engine    one poll thread, a bounded command queue and a done queue
 *   stream    the non-blocking descriptor, direction state and close-once
 *   request   buffer, the single arbitration block, the permit
 *
 * All system calls happen on the poll thread. A permit is claimed on the
 * request's own mutex immediately before the call and released if the call
 * made no progress, so `EAGAIN` and a zero-progress `EINTR` never decide
 * anything and never need a second admission.
 */

#define _GNU_SOURCE

#include "ol_stream.h"
#include "ol_native.h"

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#define OL_S_POLL_MS 20


/* Statuses that are not errno values, shared with the managed taxonomy. */
#define OL_S_STATUS_WRITE_ZERO (-7)
/* Cause kind marker: an ordinary I/O error, distinct from a stop class. */
#define OL_S_CAUSE_OTHER (-5)

static int g_stream_trace;

void ol_stream_trace_set(int level) { g_stream_trace = level; }

static void ol_strace(int level, const char *fmt, ...)
{
    va_list ap;

    if (g_stream_trace < level) {
        return;
    }
    flockfile(stderr);
    fputs("[olstream] ", stderr);
    va_start(ap, fmt);
    vfprintf(stderr, fmt, ap);
    va_end(ap);
    fputc('\n', stderr);
    funlockfile(stderr);
}

struct ol_stream_engine;
struct ol_stream;

struct ol_sreq {
    struct ol_stream *stream;
    struct ol_stream_engine *engine;
    struct ol_sreq *q_next;

    int op;
    int read_shutdown_result; /* SHUT_RD outcome before stop arbitration */
    int64_t size;
    int64_t key;
    uint8_t *buf;
    int owns_buf;

    pthread_mutex_t mu;
    int installed;
    int stop_code; /* first latched stop intent (negative) or 0 */
    int claimed;   /* permit taken; only this thread may decide */
    int decided;
    int tried;
    int poll_index; /* poll thread only */
    int status;
    int failure_reason;
    int64_t count;
    int64_t value;

    int submitted;

    /*
     * This generation's causes, sealed before the record can be taken (§5.1).
     * `status` is the latched class the caller will see; `first_native` is
     * its own errno (0 for a host-side stop). Up to two later causes retain
     * their classifications, native codes, and progress independently.
     */
    int first_native;
    int later_count;
    int later_kind[2];
    int later_native[2];
    int64_t later_bytes[2];
#ifdef OL_TEST_PROBES
    int test_fd;
    int test_injected;
    int test_buffer_gets;
    int test_replayed;
    int test_ack_count;
    int test_free_refs;
    int test_hide_count;
    int test_read_attempts;
    int test_write_attempts;
#endif
};

static int ol_sengine_enter(struct ol_stream_engine *e);
static void ol_sengine_leave(struct ol_stream_engine *e);
static int ol_sengine_wake(struct ol_stream_engine *e);
/* Records the first command wake failure for the generation under e->mu and r->mu. */
static void ol_sengine_wake_request_locked(struct ol_stream_engine *e, struct ol_sreq *r);

enum ol_sread_end {
    OL_SREAD_OPEN,
    OL_SREAD_RESET_SEEN, /* another direction consumed the socket error */
    OL_SREAD_RESET_DRAINED,
    OL_SREAD_EOF,
    OL_SREAD_SHUTDOWN
};

struct ol_stream {
    struct ol_stream_engine *engine;
    pthread_mutex_t mu;
    struct ol_sreq *close_request; /* reserved before accepting endpoint ownership */
    int fd;              /* -1 once released */
    int original_flags;  /* restore on detach without close (assembly rollback) */
    int is_socket;       /* send(MSG_NOSIGNAL) instead of write(2) */
    /* 1 only for the Internet TCP profile: option requests are accepted here. */
    int tcp_profile;
    int poll_index;      /* shared by this endpoint's read/write in one poll round */
    int closing;         /* no new request may bind */
    int closed;          /* the close request completed */
    int write_shutdown;  /* half-close already performed */
    int shutdown_status; /* 0 or positive errno */
    enum ol_sread_end read_end; /* poll worker only */
    int64_t released_fd; /* the descriptor number released, or -1 */
    int refs;            /* handle reference plus one per bound request */
#ifdef OL_TEST_PROBES
    struct ol_stream *test_next;
    int64_t test_last_ack_key;
    int64_t test_live_read_key;
    int64_t test_replay_key;
#endif
};

/*
 * Connected-TCP option packet, private to this file. It is never stored inside
 * `struct ol_sreq`: `ol_stream_request_overhead()` is the ordinary request
 * header and the minimum directional reservation is derived from it, so an
 * option request reuses the header's (unused) payload pointer instead of
 * widening the shared layout.
 */
struct ol_sopt_tcp {
    int form;    /* OL_SOPT_TCP_QUERY or OL_SOPT_TCP_APPLY */
    int count;   /* 1 for a query, 0..OL_SOPT_TCP_MAX_SETTINGS for a batch */
    int tag[OL_SOPT_TCP_MAX_SETTINGS];
    int64_t value[OL_SOPT_TCP_MAX_SETTINGS];
};

/*
 * The payload pointer of an option request. A control request carries no byte
 * buffer, so `buf` is free for this and the header keeps its ordinary size.
 */
static struct ol_sopt_tcp *ol_sreq_tcp(struct ol_sreq *r)
{
    return (struct ol_sopt_tcp *)(void *)r->buf;
}

static void ol_sreq_set_tcp(struct ol_sreq *r, struct ol_sopt_tcp *tcp)
{
    r->buf = (uint8_t *)(void *)tcp;
    r->owns_buf = 0;
}

/* Native terminal storage outlives the completion socket and poll thread. */
struct ol_stream_exit {
    _Atomic int join_outcome;  /* 0 pending, 1 joined, negative errno otherwise */
    int notify_error;         /* explicit channel failure, protected by engine.mu */
};
struct ol_stream_engine {
    pthread_mutex_t mu;
    pthread_cond_t cv;

    struct ol_sreq *q_head;
    struct ol_sreq *q_tail;
    int q_count;
    int data_count;
    int data_capacity;
    struct pollfd *poll_fds;
    struct ol_sreq **poll_requests;

    struct ol_sreq *done_head;
    struct ol_sreq *done_tail;
    int done_count;

    int stopping;
    int exit_acked;
    /*
     * Exit handshake stages (§9). `stage` is monotonic so a late reader never
     * sees it move backwards, and each transition is committed under `mu`.
     */
    int stage;
    /* Records taken but not yet acked; the barrier needs this at zero too. */
    int unacked;
    int notify_observed;
    int listener_fd;
    int notify_fd;
    int notify_port;
    uint8_t notify_token[OL_TOKEN_BYTES];
    int completion_armed;
    int completion_pending;
    int dispatch_ending;
    int wake_pipe[2];
    pthread_t thread;
    struct ol_stream_exit *exit;
    /*
     * Lifetime accounting for the engine object itself. Every exported call
     * that touches `e` after dropping `mu` holds a reference; `release` sets
     * `closed` and frees only when the count reaches zero. Without this a
     * concurrent `submit` could wake a freed engine (F8).
     */
    int refs;
    int closed;
#ifdef OL_TEST_PROBES
    int probe_hold_completion;
    int probe_fail_next_command;
    int64_t probe_idle_rounds;
    int64_t probe_read_poll_rounds;
    int64_t probe_read_calls;
    int64_t probe_last_read_key;
    int64_t probe_last_read_size;
    int64_t probe_last_poll_key;
    int64_t probe_last_poll_size;
#endif
};

#ifdef OL_TEST_PROBES
static pthread_mutex_t g_stream_test_registry_mu = PTHREAD_MUTEX_INITIALIZER;
static struct ol_stream *g_stream_test_streams;
static pthread_mutex_t g_stream_test_records_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_stream_test_records_cv = PTHREAD_COND_INITIALIZER;
static int g_stream_test_refuse_allocation;
static int g_stream_test_hide_count_fd = -1;
static int g_stream_test_release_fd = -1;
static int g_stream_test_interrupt_fd = -1;
static int g_stream_test_interrupt_op;
static int g_stream_test_prefix_fd = -1;

int ol_test_stream_fail_after_prefix(int fd)
{
    pthread_mutex_lock(&g_stream_test_records_mu);
    const int rc = g_stream_test_prefix_fd < 0 && fd >= 0 ? 0 : -EINVAL;
    if (rc == 0) {
        g_stream_test_prefix_fd = fd;
    }
    pthread_mutex_unlock(&g_stream_test_records_mu);
    return rc;
}

int ol_test_stream_interrupt_next(int fd, int op)
{
    if (fd < 0 || (op != OL_SOP_READ && op != OL_SOP_WRITE)) {
        return -EINVAL;
    }
    pthread_mutex_lock(&g_stream_test_records_mu);
    const int rc = g_stream_test_interrupt_fd < 0 ? 0 : -EBUSY;
    if (rc == 0) {
        g_stream_test_interrupt_fd = fd;
        g_stream_test_interrupt_op = op;
    }
    pthread_mutex_unlock(&g_stream_test_records_mu);
    return rc;
}

static int ol_test_stream_interrupt(int fd, const struct ol_sreq *r)
{
    pthread_mutex_lock(&g_stream_test_records_mu);
    const int yes = g_stream_test_interrupt_fd == fd && g_stream_test_interrupt_op == r->op;
    if (yes) {
        g_stream_test_interrupt_fd = -1;
    }
    pthread_mutex_unlock(&g_stream_test_records_mu);
    if (yes) {
        ol_strace(3, "injected EINTR key=%lld op=%d", (long long)r->key, r->op);
    }
    return yes;
}

int ol_test_stream_fail_release(int fd)
{
    pthread_mutex_lock(&g_stream_test_records_mu);
    int rc = g_stream_test_release_fd < 0 ? 0 : -EBUSY;
    if (rc == 0) {
        g_stream_test_release_fd = fd;
    }
    pthread_mutex_unlock(&g_stream_test_records_mu);
    return rc;
}

int ol_test_stream_hide_read_count(int fd)
{
    pthread_mutex_lock(&g_stream_test_records_mu);
    int rc = g_stream_test_hide_count_fd < 0 ? 0 : -EBUSY;
    if (rc == 0) {
        g_stream_test_hide_count_fd = fd;
    }
    pthread_mutex_unlock(&g_stream_test_records_mu);
    return rc;
}

int ol_test_stream_fail_next_allocation(void)
{
    int status = 0;
    pthread_mutex_lock(&g_stream_test_records_mu);
    if (g_stream_test_refuse_allocation) {
        status = -EBUSY;
    } else {
        g_stream_test_refuse_allocation = 1;
    }
    pthread_mutex_unlock(&g_stream_test_records_mu);
    return status;
}
static int64_t g_stream_test_record_acks;
static int64_t g_stream_test_record_frees;
static int64_t g_stream_test_record_buffer_gets;
static int64_t g_stream_test_last_buffer_fd = -1;
static int64_t g_stream_test_last_buffer_gets;
static int64_t g_stream_test_live_read_fd = -1;
static int64_t g_stream_test_live_read_key = -1;
static int64_t g_stream_test_submitted_read_fd = -1;
static int64_t g_stream_test_submitted_read_key = -1;
static int64_t g_stream_test_eagain_key = -1;
static int64_t g_stream_test_replay_acks;
static int64_t g_stream_test_replay_frees;
static pthread_mutex_t g_stream_test_replay_barrier_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_stream_test_replay_barrier_cv = PTHREAD_COND_INITIALIZER;
static int g_stream_test_replay_barrier_armed;
static int g_stream_test_replay_barrier_reached;
static int g_stream_test_replay_barrier_resumed;

static void ol_test_stream_register(struct ol_stream *s)
{
    pthread_mutex_lock(&g_stream_test_registry_mu);
    s->test_next = g_stream_test_streams;
    g_stream_test_streams = s;
    pthread_mutex_unlock(&g_stream_test_registry_mu);
}

static void ol_test_stream_unregister(struct ol_stream *s)
{
    struct ol_stream **slot;

    pthread_mutex_lock(&g_stream_test_registry_mu);
    for (slot = &g_stream_test_streams; *slot != NULL; slot = &(*slot)->test_next) {
        if (*slot == s) {
            *slot = s->test_next;
            s->test_next = NULL;
            break;
        }
    }
    pthread_mutex_unlock(&g_stream_test_registry_mu);
}

int64_t ol_test_stream_injected_ack_count(void)
{
    int64_t count;

    pthread_mutex_lock(&g_stream_test_records_mu);
    count = g_stream_test_record_acks;
    pthread_mutex_unlock(&g_stream_test_records_mu);
    return count;
}

int64_t ol_test_stream_injected_free_count(void)
{
    int64_t count;

    pthread_mutex_lock(&g_stream_test_records_mu);
    count = g_stream_test_record_frees;
    pthread_mutex_unlock(&g_stream_test_records_mu);
    return count;
}

int64_t ol_test_stream_injected_buffer_get_count(void)
{
    int64_t count;

    pthread_mutex_lock(&g_stream_test_records_mu);
    count = g_stream_test_record_buffer_gets;
    pthread_mutex_unlock(&g_stream_test_records_mu);
    return count;
}

int ol_test_stream_wait_injected_records(int64_t ack_target, int64_t free_target, int timeout_ms)
{
    struct timespec deadline;
    int rc = 0;

    if (ack_target < 0 || free_target < 0 || timeout_ms < 0) {
        return -EINVAL;
    }
    if (clock_gettime(CLOCK_REALTIME, &deadline) != 0) {
        return -errno;
    }
    deadline.tv_sec += timeout_ms / 1000;
    deadline.tv_nsec += (long)(timeout_ms % 1000) * 1000000L;
    if (deadline.tv_nsec >= 1000000000L) {
        deadline.tv_sec++;
        deadline.tv_nsec -= 1000000000L;
    }
    pthread_mutex_lock(&g_stream_test_records_mu);
    while ((g_stream_test_record_acks < ack_target || g_stream_test_record_frees < free_target) && rc == 0) {
        rc = pthread_cond_timedwait(&g_stream_test_records_cv, &g_stream_test_records_mu, &deadline);
    }
    int reached = g_stream_test_record_acks >= ack_target && g_stream_test_record_frees >= free_target;
    pthread_mutex_unlock(&g_stream_test_records_mu);
    if (rc == ETIMEDOUT) {
        return reached ? 1 : 0;
    }
    return rc == 0 ? reached : -rc;
}

int64_t ol_test_stream_last_buffer_gets(int fd)
{
    int64_t count = -ENOENT;

    pthread_mutex_lock(&g_stream_test_records_mu);
    if (g_stream_test_last_buffer_fd == fd) {
        count = g_stream_test_last_buffer_gets;
    }
    pthread_mutex_unlock(&g_stream_test_records_mu);
    return count;
}
static int ol_test_stream_wait_read(int fd, int timeout_ms, int eagain)
{
    struct timespec deadline;
    int rc = 0;

    if (timeout_ms < 0) {
        return -EINVAL;
    }
    if (clock_gettime(CLOCK_REALTIME, &deadline) != 0) {
        return -errno;
    }
    deadline.tv_sec += timeout_ms / 1000;
    deadline.tv_nsec += (long)(timeout_ms % 1000) * 1000000L;
    if (deadline.tv_nsec >= 1000000000L) {
        deadline.tv_sec++;
        deadline.tv_nsec -= 1000000000L;
    }
    pthread_mutex_lock(&g_stream_test_records_mu);
    while ((g_stream_test_live_read_fd != fd || g_stream_test_live_read_key < 0 ||
            g_stream_test_submitted_read_fd != fd ||
            g_stream_test_submitted_read_key != g_stream_test_live_read_key ||
            (eagain && g_stream_test_eagain_key != g_stream_test_live_read_key)) && rc == 0) {
        rc = pthread_cond_timedwait(&g_stream_test_records_cv, &g_stream_test_records_mu, &deadline);
    }
    int reached = g_stream_test_live_read_fd == fd && g_stream_test_live_read_key >= 0 &&
        g_stream_test_submitted_read_fd == fd &&
        g_stream_test_submitted_read_key == g_stream_test_live_read_key &&
        (!eagain || g_stream_test_eagain_key == g_stream_test_live_read_key);
    pthread_mutex_unlock(&g_stream_test_records_mu);
    if (rc == ETIMEDOUT) {
        return reached ? 1 : 0;
    }
    return rc == 0 ? reached : -rc;
}

int ol_test_stream_wait_live_read(int fd, int timeout_ms)
{
    return ol_test_stream_wait_read(fd, timeout_ms, 0);
}

int ol_test_stream_wait_read_eagain(int fd, int timeout_ms)
{
    return ol_test_stream_wait_read(fd, timeout_ms, 1);
}

int ol_test_stream_replay_next_read(int fd)
{
    struct ol_stream *s;
    int result = -ENOENT;

    if (fd < 0) {
        return -EINVAL;
    }
    pthread_mutex_lock(&g_stream_test_registry_mu);
    for (s = g_stream_test_streams; s != NULL; s = s->test_next) {
        pthread_mutex_lock(&s->mu);
        if (s->fd == fd) {
            if (s->closing) {
                result = -EBADF;
            } else if (s->test_live_read_key < 0) {
                result = -EAGAIN;
            } else {
                int submitted;

                pthread_mutex_lock(&g_stream_test_records_mu);
                submitted = g_stream_test_submitted_read_fd == fd &&
                    g_stream_test_submitted_read_key == s->test_live_read_key;
                pthread_mutex_unlock(&g_stream_test_records_mu);
                if (!submitted) {
                    result = -EAGAIN;
                } else if (s->test_replay_key >= 0) {
                    result = -EBUSY;
                } else {
                    s->test_replay_key = s->test_live_read_key;
                    result = 0;
                }
            }
            pthread_mutex_unlock(&s->mu);
            break;
        }
        pthread_mutex_unlock(&s->mu);
    }
    pthread_mutex_unlock(&g_stream_test_registry_mu);
    return result;
}

int64_t ol_test_stream_replayed_ack_count(void)
{
    int64_t count;

    pthread_mutex_lock(&g_stream_test_records_mu);
    count = g_stream_test_replay_acks;
    pthread_mutex_unlock(&g_stream_test_records_mu);
    return count;
}

int64_t ol_test_stream_replayed_free_count(void)
{
    int64_t count;

    pthread_mutex_lock(&g_stream_test_records_mu);
    count = g_stream_test_replay_frees;
    pthread_mutex_unlock(&g_stream_test_records_mu);
    return count;
}

int ol_test_stream_wait_replayed_records(int64_t ack_target, int64_t free_target, int timeout_ms)
{
    struct timespec deadline;
    int rc = 0;

    if (ack_target < 0 || free_target < 0 || timeout_ms < 0) {
        return -EINVAL;
    }
    if (clock_gettime(CLOCK_REALTIME, &deadline) != 0) {
        return -errno;
    }
    deadline.tv_sec += timeout_ms / 1000;
    deadline.tv_nsec += (long)(timeout_ms % 1000) * 1000000L;
    if (deadline.tv_nsec >= 1000000000L) {
        deadline.tv_sec++;
        deadline.tv_nsec -= 1000000000L;
    }
    pthread_mutex_lock(&g_stream_test_records_mu);
    while ((g_stream_test_replay_acks < ack_target || g_stream_test_replay_frees < free_target) && rc == 0) {
        rc = pthread_cond_timedwait(&g_stream_test_records_cv, &g_stream_test_records_mu, &deadline);
    }
    int reached = g_stream_test_replay_acks >= ack_target && g_stream_test_replay_frees >= free_target;
    pthread_mutex_unlock(&g_stream_test_records_mu);
    if (rc == ETIMEDOUT) {
        return reached ? 1 : 0;
    }
    return rc == 0 ? reached : -rc;
}

static void ol_test_stream_replay_barrier_pause(struct ol_sreq *r)
{
    pthread_mutex_lock(&g_stream_test_replay_barrier_mu);
    if (g_stream_test_replay_barrier_armed && r->test_replayed && r->test_ack_count > 0) {
        g_stream_test_replay_barrier_reached = 1;
        pthread_cond_broadcast(&g_stream_test_replay_barrier_cv);
        while (!g_stream_test_replay_barrier_resumed) {
            pthread_cond_wait(&g_stream_test_replay_barrier_cv, &g_stream_test_replay_barrier_mu);
        }
        g_stream_test_replay_barrier_armed = 0;
        g_stream_test_replay_barrier_reached = 0;
        g_stream_test_replay_barrier_resumed = 0;
        pthread_cond_broadcast(&g_stream_test_replay_barrier_cv);
    }
    pthread_mutex_unlock(&g_stream_test_replay_barrier_mu);
}

int ol_test_stream_replay_barrier_arm(void)
{
    int rc = 0;

    pthread_mutex_lock(&g_stream_test_replay_barrier_mu);
    if (g_stream_test_replay_barrier_armed) {
        rc = -EBUSY;
    } else {
        g_stream_test_replay_barrier_armed = 1;
        g_stream_test_replay_barrier_reached = 0;
        g_stream_test_replay_barrier_resumed = 0;
    }
    pthread_mutex_unlock(&g_stream_test_replay_barrier_mu);
    return rc;
}

int ol_test_stream_replay_barrier_wait(int timeout_ms)
{
    struct timespec deadline;
    int rc = 0;
    int reached;

    if (timeout_ms < 0) {
        return -EINVAL;
    }
    if (clock_gettime(CLOCK_REALTIME, &deadline) != 0) {
        return -errno;
    }
    deadline.tv_sec += timeout_ms / 1000;
    deadline.tv_nsec += (long)(timeout_ms % 1000) * 1000000L;
    if (deadline.tv_nsec >= 1000000000L) {
        deadline.tv_sec++;
        deadline.tv_nsec -= 1000000000L;
    }
    pthread_mutex_lock(&g_stream_test_replay_barrier_mu);
    while (g_stream_test_replay_barrier_armed && !g_stream_test_replay_barrier_reached && rc == 0) {
        rc = pthread_cond_timedwait(&g_stream_test_replay_barrier_cv,
            &g_stream_test_replay_barrier_mu, &deadline);
    }
    reached = g_stream_test_replay_barrier_reached;
    pthread_mutex_unlock(&g_stream_test_replay_barrier_mu);
    if (rc == ETIMEDOUT) {
        return reached ? 1 : 0;
    }
    return rc == 0 ? reached : -rc;
}

int ol_test_stream_replay_barrier_resume(void)
{
    int rc = 0;

    pthread_mutex_lock(&g_stream_test_replay_barrier_mu);
    if (!g_stream_test_replay_barrier_armed) {
        rc = -EINVAL;
    } else {
        g_stream_test_replay_barrier_resumed = 1;
        pthread_cond_broadcast(&g_stream_test_replay_barrier_cv);
        if (!g_stream_test_replay_barrier_reached) {
            g_stream_test_replay_barrier_armed = 0;
            g_stream_test_replay_barrier_resumed = 0;
            pthread_cond_broadcast(&g_stream_test_replay_barrier_cv);
        }
        while (g_stream_test_replay_barrier_armed && g_stream_test_replay_barrier_reached) {
            pthread_cond_wait(&g_stream_test_replay_barrier_cv, &g_stream_test_replay_barrier_mu);
        }
    }
    pthread_mutex_unlock(&g_stream_test_replay_barrier_mu);
    return rc;
}
#endif
#ifdef OL_TEST_PROBES
/*
 * One deterministic pause point for the standalone exit probe. It is test-only
 * and deliberately separate from the production stop contract.
 */
static pthread_mutex_t g_exit_barrier_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_exit_barrier_cv = PTHREAD_COND_INITIALIZER;
static struct ol_stream_engine *g_exit_barrier_engine;
static int g_exit_barrier_phase;
static int g_exit_barrier_armed;
static int g_exit_barrier_reached;
static int g_exit_barrier_resumed;

static void ol_test_exit_barrier_pause(struct ol_stream_engine *engine, int phase)
{
    pthread_mutex_lock(&g_exit_barrier_mu);
    if (g_exit_barrier_engine == engine && g_exit_barrier_armed && g_exit_barrier_phase == phase) {
        g_exit_barrier_reached = 1;
        pthread_cond_broadcast(&g_exit_barrier_cv);
        while (!g_exit_barrier_resumed) {
            pthread_cond_wait(&g_exit_barrier_cv, &g_exit_barrier_mu);
        }
        g_exit_barrier_engine = NULL;
        g_exit_barrier_armed = 0;
        g_exit_barrier_reached = 0;
        g_exit_barrier_resumed = 0;
        pthread_cond_broadcast(&g_exit_barrier_cv);
    }
    pthread_mutex_unlock(&g_exit_barrier_mu);
}

int ol_test_stream_lifecycle_barrier_arm(void *engine, int phase)
{
    int rc = 0;

    if (engine == NULL) {
        return -EINVAL;
    }
    pthread_mutex_lock(&g_exit_barrier_mu);
    if (g_exit_barrier_engine != NULL) {
        rc = -EBUSY;
    } else {
        g_exit_barrier_engine = engine;
        g_exit_barrier_phase = phase;
        g_exit_barrier_armed = 1;
        g_exit_barrier_reached = 0;
        g_exit_barrier_resumed = 0;
    }
    pthread_mutex_unlock(&g_exit_barrier_mu);
    return rc;
}

int ol_test_exit_barrier_arm(void *engine)
{
    return ol_test_stream_lifecycle_barrier_arm(engine, OL_TEST_STREAM_BEFORE_JOIN);
}

static void ol_test_stream_auth_progress(void *engine, int bytes)
{
    if (bytes == 0) { ol_test_exit_barrier_pause(engine, OL_TEST_STREAM_AUTH_ACCEPTED); }
}

int ol_test_exit_barrier_reached(void *engine)
{
    int reached;

    pthread_mutex_lock(&g_exit_barrier_mu);
    reached = g_exit_barrier_engine == engine && g_exit_barrier_reached;
    pthread_mutex_unlock(&g_exit_barrier_mu);
    return reached;
}

int ol_test_exit_barrier_wait(void *engine, int timeout_ms)
{
    struct timespec until;
    if (clock_gettime(CLOCK_REALTIME, &until) != 0) { return -errno; }
    until.tv_sec += timeout_ms / 1000;
    until.tv_nsec += (long)(timeout_ms % 1000) * 1000000L;
    if (until.tv_nsec >= 1000000000L) {
        until.tv_sec++;
        until.tv_nsec -= 1000000000L;
    }
    int rc = 0;
    pthread_mutex_lock(&g_exit_barrier_mu);
    while (g_exit_barrier_engine == engine && !g_exit_barrier_reached && rc == 0) {
        rc = pthread_cond_timedwait(&g_exit_barrier_cv, &g_exit_barrier_mu, &until);
    }
    int reached = g_exit_barrier_engine == engine && g_exit_barrier_reached;
    pthread_mutex_unlock(&g_exit_barrier_mu);
    return reached;
}

int ol_test_exit_barrier_resume(void *engine)
{
    int rc = 0;

    pthread_mutex_lock(&g_exit_barrier_mu);
    if (g_exit_barrier_engine != engine || !g_exit_barrier_armed) {
        rc = -EINVAL;
    } else {
        g_exit_barrier_resumed = 1;
        pthread_cond_broadcast(&g_exit_barrier_cv);
    }
    pthread_mutex_unlock(&g_exit_barrier_mu);
    return rc;
}
/*
 * Test-only barrier for a positive result before settlement or EAGAIN before
 * permit retirement, ordering a stop/reset against the real syscall outcome.
 */
static pthread_mutex_t g_write_barrier_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_write_barrier_cv = PTHREAD_COND_INITIALIZER;
static int g_write_barrier_armed;
static int g_write_barrier_reached;
static int g_write_barrier_resumed;
static int64_t g_write_barrier_bytes;
static pthread_mutex_t g_write_zero_mu = PTHREAD_MUTEX_INITIALIZER;
static int g_write_zero_armed;
static int ol_test_write_zero_take(void)
{
    int armed;

    pthread_mutex_lock(&g_write_zero_mu);
    armed = g_write_zero_armed;
    g_write_zero_armed = 0;
    pthread_mutex_unlock(&g_write_zero_mu);
    return armed;
}

int ol_test_write_zero_arm(void)
{
    int rc = 0;

    pthread_mutex_lock(&g_write_zero_mu);
    if (g_write_zero_armed) {
        rc = -EBUSY;
    } else {
        g_write_zero_armed = 1;
    }
    pthread_mutex_unlock(&g_write_zero_mu);
    return rc;
}
static pthread_mutex_t g_stream_shutdown_probe_mu = PTHREAD_MUTEX_INITIALIZER;
static int32_t g_stream_shutdown_probe_calls;
static int32_t g_stream_shutdown_read_calls;
static int g_stream_shutdown_read_fail_fd = -1;
static int g_stream_shutdown_read_error;
static int32_t g_stream_tcp_option_calls;
static pthread_mutex_t g_stream_read_barrier_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_stream_read_barrier_cv = PTHREAD_COND_INITIALIZER;
static int g_stream_read_barrier_armed;
static int g_stream_read_barrier_point;
static int g_stream_read_barrier_reached;
static int g_stream_read_barrier_resumed;
static int g_stream_half_stop;
static int64_t g_stream_read_barrier_bytes;
static pthread_mutex_t g_stream_ack_barrier_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_stream_ack_barrier_cv = PTHREAD_COND_INITIALIZER;
static int g_stream_ack_barrier_armed;
static int g_stream_ack_barrier_reached;
static int g_stream_ack_barrier_resumed;

int32_t ol_test_stream_tcp_option_calls(void)
{
    int32_t calls;

    pthread_mutex_lock(&g_stream_shutdown_probe_mu);
    calls = g_stream_tcp_option_calls;
    pthread_mutex_unlock(&g_stream_shutdown_probe_mu);
    return calls;
}

int32_t ol_test_stream_shutdown_read_calls(void)
{
    pthread_mutex_lock(&g_stream_shutdown_probe_mu);
    const int32_t calls = g_stream_shutdown_read_calls;
    pthread_mutex_unlock(&g_stream_shutdown_probe_mu);
    return calls;
}

int ol_test_stream_fail_next_shutdown_read(int fd, int err)
{
    if (fd < 0 || err <= 0) { return -EINVAL; }
    pthread_mutex_lock(&g_stream_shutdown_probe_mu);
    const int rc = g_stream_shutdown_read_fail_fd < 0 ? 0 : -EBUSY;
    if (rc == 0) {
        g_stream_shutdown_read_fail_fd = fd;
        g_stream_shutdown_read_error = err;
    }
    pthread_mutex_unlock(&g_stream_shutdown_probe_mu);
    return rc;
}

int32_t ol_test_stream_shutdown_write_calls(void)
{
    int32_t calls;

    pthread_mutex_lock(&g_stream_shutdown_probe_mu);
    calls = g_stream_shutdown_probe_calls;
    pthread_mutex_unlock(&g_stream_shutdown_probe_mu);
    return calls;
}

static void ol_test_stream_probe_idle_round_complete(struct ol_stream_engine *e)
{
    pthread_mutex_lock(&e->mu);
    e->probe_idle_rounds++;
    pthread_cond_broadcast(&e->cv);
    pthread_mutex_unlock(&e->mu);
}

static void ol_test_stream_probe_read_poll(struct ol_stream_engine *e, struct ol_sreq *r)
{
    pthread_mutex_lock(&e->mu);
    e->probe_read_poll_rounds++;
    e->probe_last_poll_key = r->key;
    e->probe_last_poll_size = r->size;
    pthread_mutex_unlock(&e->mu);
}

static void ol_test_stream_probe_read_call(struct ol_sreq *r)
{
    struct ol_stream_engine *e = r->engine;

    pthread_mutex_lock(&e->mu);
    e->probe_read_calls++;
    e->probe_last_read_key = r->key;
    e->probe_last_read_size = r->size;
    pthread_mutex_unlock(&e->mu);
}

int ol_test_stream_read_probe_snapshot(void *engine, struct ol_test_stream_read_probe *probe)
{
    struct ol_stream_engine *e = engine;

    if (e == NULL || probe == NULL) {
        return -EINVAL;
    }
    pthread_mutex_lock(&e->mu);
    probe->idle_rounds = e->probe_idle_rounds;
    probe->read_poll_rounds = e->probe_read_poll_rounds;
    probe->read_calls = e->probe_read_calls;
    probe->last_read_key = e->probe_last_read_key;
    probe->last_read_size = e->probe_last_read_size;
    probe->last_poll_key = e->probe_last_poll_key;
    probe->last_poll_size = e->probe_last_poll_size;
    pthread_mutex_unlock(&e->mu);
    return 0;
}

int ol_test_stream_wait_idle_round(void *engine, int64_t after, int timeout_ms)
{
    struct ol_stream_engine *e = engine;
    struct timespec deadline;
    int rc = 0;
    int reached;

    if (e == NULL || after < 0 || timeout_ms < 0) {
        return -EINVAL;
    }
    if (clock_gettime(CLOCK_MONOTONIC, &deadline) != 0) {
        return -errno;
    }
    deadline.tv_sec += timeout_ms / 1000;
    deadline.tv_nsec += (long)(timeout_ms % 1000) * 1000000L;
    if (deadline.tv_nsec >= 1000000000L) {
        deadline.tv_sec++;
        deadline.tv_nsec -= 1000000000L;
    }

    /* Request an idle observation; production poll has no idle timer. */
    (void)ol_sengine_wake(e);
    pthread_mutex_lock(&e->mu);
    while (e->probe_idle_rounds <= after && rc == 0) {
        rc = pthread_cond_timedwait(&e->cv, &e->mu, &deadline);
    }
    reached = e->probe_idle_rounds > after;
    pthread_mutex_unlock(&e->mu);
    if (reached) {
        return 1;
    }
    if (rc == ETIMEDOUT) {
        return 0;
    }
    return rc == 0 ? 0 : -rc;
}


static void ol_test_write_barrier_pause(int phase, int64_t value)
{
    pthread_mutex_lock(&g_write_barrier_mu);
    if (g_write_barrier_armed == phase) {
        g_write_barrier_bytes = value;
        g_write_barrier_reached = 1;
        pthread_cond_broadcast(&g_write_barrier_cv);
        while (!g_write_barrier_resumed) {
            pthread_cond_wait(&g_write_barrier_cv, &g_write_barrier_mu);
        }
        g_write_barrier_armed = 0;
        g_write_barrier_reached = 0;
        g_write_barrier_resumed = 0;
        g_write_barrier_bytes = 0;
        pthread_cond_broadcast(&g_write_barrier_cv);
    }
    pthread_mutex_unlock(&g_write_barrier_mu);
}

static int ol_test_write_barrier_arm_at(int phase)
{
    int rc = 0;

    pthread_mutex_lock(&g_write_barrier_mu);
    if (g_write_barrier_armed) {
        rc = -EBUSY;
    } else {
        g_write_barrier_armed = phase;
        g_write_barrier_reached = 0;
        g_write_barrier_resumed = 0;
        g_write_barrier_bytes = 0;
    }
    pthread_mutex_unlock(&g_write_barrier_mu);
    return rc;
}

int ol_test_write_barrier_arm(void) { return ol_test_write_barrier_arm_at(1); }

int ol_test_write_poll_barrier_arm(void) { return ol_test_write_barrier_arm_at(2); }

int ol_test_write_barrier_wait(int timeout_ms)
{
    struct timespec deadline;
    int rc = 0;
    int reached;

    if (timeout_ms < 0) {
        return -EINVAL;
    }
    if (clock_gettime(CLOCK_REALTIME, &deadline) != 0) {
        return -errno;
    }
    deadline.tv_sec += timeout_ms / 1000;
    deadline.tv_nsec += (long)(timeout_ms % 1000) * 1000000L;
    if (deadline.tv_nsec >= 1000000000L) {
        deadline.tv_sec++;
        deadline.tv_nsec -= 1000000000L;
    }

    pthread_mutex_lock(&g_write_barrier_mu);
    while (g_write_barrier_armed && !g_write_barrier_reached && rc == 0) {
        rc = pthread_cond_timedwait(&g_write_barrier_cv, &g_write_barrier_mu, &deadline);
    }
    reached = g_write_barrier_reached;
    pthread_mutex_unlock(&g_write_barrier_mu);
    if (rc == ETIMEDOUT) {
        return reached ? 1 : 0;
    }
    return rc == 0 ? reached : -rc;
}

int64_t ol_test_write_barrier_bytes(void)
{
    int64_t bytes;

    pthread_mutex_lock(&g_write_barrier_mu);
    bytes = g_write_barrier_reached ? g_write_barrier_bytes : -EINVAL;
    pthread_mutex_unlock(&g_write_barrier_mu);
    return bytes;
}

int ol_test_write_barrier_resume(void)
{
    int rc = 0;

    pthread_mutex_lock(&g_write_barrier_mu);
    if (!g_write_barrier_armed) {
        rc = -EINVAL;
    } else {
        g_write_barrier_resumed = 1;
        pthread_cond_broadcast(&g_write_barrier_cv);
        if (!g_write_barrier_reached) {
            g_write_barrier_armed = 0;
            g_write_barrier_resumed = 0;
            g_write_barrier_bytes = 0;
            pthread_cond_broadcast(&g_write_barrier_cv);
        }
        while (g_write_barrier_armed && g_write_barrier_reached) {
            pthread_cond_wait(&g_write_barrier_cv, &g_write_barrier_mu);
        }
    }
    pthread_mutex_unlock(&g_write_barrier_mu);
    return rc;
}

static void ol_test_stream_read_barrier_pause(int point, int64_t bytes)
{
    pthread_mutex_lock(&g_stream_read_barrier_mu);
    if (g_stream_read_barrier_armed && g_stream_read_barrier_point == point) {
        g_stream_read_barrier_bytes = bytes;
        g_stream_read_barrier_reached = 1;
        pthread_cond_broadcast(&g_stream_read_barrier_cv);
        while (!g_stream_read_barrier_resumed) {
            pthread_cond_wait(&g_stream_read_barrier_cv, &g_stream_read_barrier_mu);
        }
        g_stream_read_barrier_armed = 0;
        g_stream_read_barrier_reached = 0;
        g_stream_read_barrier_resumed = 0;
        g_stream_read_barrier_bytes = 0;
        pthread_cond_broadcast(&g_stream_read_barrier_cv);
    }
    pthread_mutex_unlock(&g_stream_read_barrier_mu);
}

int ol_test_stream_read_barrier_arm_point(int point)
{
    int rc = 0;
    if (point < OL_TEST_READ_POSITIVE || point > OL_TEST_READ_SHUTDOWN_AFTER_SYSCALL) {
        return -EINVAL;
    }

    pthread_mutex_lock(&g_stream_read_barrier_mu);
    if (g_stream_read_barrier_armed) {
        rc = -EBUSY;
    } else {
        g_stream_read_barrier_armed = 1;
        g_stream_read_barrier_point = point;
        g_stream_read_barrier_reached = 0;
        g_stream_read_barrier_resumed = 0;
        g_stream_half_stop = 0;
        g_stream_read_barrier_bytes = 0;
    }
    pthread_mutex_unlock(&g_stream_read_barrier_mu);
    return rc;
}

int ol_test_stream_read_barrier_arm(void)
{
    return ol_test_stream_read_barrier_arm_point(OL_TEST_READ_POSITIVE);
}

static int ol_test_stream_barrier_wait(int timeout_ms, const int *predicate)
{
    struct timespec deadline;
    int rc = 0;
    int reached;

    if (timeout_ms < 0) {
        return -EINVAL;
    }
    if (clock_gettime(CLOCK_REALTIME, &deadline) != 0) {
        return -errno;
    }
    deadline.tv_sec += timeout_ms / 1000;
    deadline.tv_nsec += (long)(timeout_ms % 1000) * 1000000L;
    if (deadline.tv_nsec >= 1000000000L) {
        deadline.tv_sec++;
        deadline.tv_nsec -= 1000000000L;
    }

    pthread_mutex_lock(&g_stream_read_barrier_mu);
    while (g_stream_read_barrier_armed && !*predicate && rc == 0) {
        rc = pthread_cond_timedwait(&g_stream_read_barrier_cv, &g_stream_read_barrier_mu, &deadline);
    }
    reached = *predicate;
    pthread_mutex_unlock(&g_stream_read_barrier_mu);
    if (rc == ETIMEDOUT) {
        return reached ? 1 : 0;
    }
    return rc == 0 ? reached : -rc;
}

int ol_test_stream_read_barrier_wait(int timeout_ms)
{
    return ol_test_stream_barrier_wait(timeout_ms, &g_stream_read_barrier_reached);
}

int ol_test_stream_wait_half_stop(int timeout_ms)
{
    return ol_test_stream_barrier_wait(timeout_ms, &g_stream_half_stop);
}

int64_t ol_test_stream_read_barrier_bytes(void)
{
    int64_t bytes;

    pthread_mutex_lock(&g_stream_read_barrier_mu);
    bytes = g_stream_read_barrier_reached ? g_stream_read_barrier_bytes : -EINVAL;
    pthread_mutex_unlock(&g_stream_read_barrier_mu);
    return bytes;
}

int ol_test_stream_read_barrier_resume(void)
{
    int rc = 0;

    pthread_mutex_lock(&g_stream_read_barrier_mu);
    if (!g_stream_read_barrier_armed) {
        rc = -EINVAL;
    } else {
        g_stream_read_barrier_resumed = 1;
        pthread_cond_broadcast(&g_stream_read_barrier_cv);
        if (!g_stream_read_barrier_reached) {
            g_stream_read_barrier_armed = 0;
            g_stream_read_barrier_resumed = 0;
            g_stream_read_barrier_bytes = 0;
            pthread_cond_broadcast(&g_stream_read_barrier_cv);
        }
        while (g_stream_read_barrier_armed && g_stream_read_barrier_reached) {
            pthread_cond_wait(&g_stream_read_barrier_cv, &g_stream_read_barrier_mu);
        }
    }
    pthread_mutex_unlock(&g_stream_read_barrier_mu);
    return rc;
}

static void ol_test_stream_ack_barrier_pause(struct ol_sreq *r)
{
    pthread_mutex_lock(&g_stream_ack_barrier_mu);
    if (g_stream_ack_barrier_armed && ((r->op == OL_SOP_READ && r->count > 0) ||
        (r->op == OL_SOP_SHUTDOWN_READ && r->read_shutdown_result == 0))) {
        g_stream_ack_barrier_reached = 1;
        pthread_cond_broadcast(&g_stream_ack_barrier_cv);
        while (!g_stream_ack_barrier_resumed) {
            pthread_cond_wait(&g_stream_ack_barrier_cv, &g_stream_ack_barrier_mu);
        }
        g_stream_ack_barrier_armed = 0;
        g_stream_ack_barrier_reached = 0;
        g_stream_ack_barrier_resumed = 0;
        pthread_cond_broadcast(&g_stream_ack_barrier_cv);
    }
    pthread_mutex_unlock(&g_stream_ack_barrier_mu);
}

int ol_test_stream_ack_barrier_arm(void)
{
    int rc = 0;

    pthread_mutex_lock(&g_stream_ack_barrier_mu);
    if (g_stream_ack_barrier_armed) {
        rc = -EBUSY;
    } else {
        g_stream_ack_barrier_armed = 1;
        g_stream_ack_barrier_reached = 0;
        g_stream_ack_barrier_resumed = 0;
    }
    pthread_mutex_unlock(&g_stream_ack_barrier_mu);
    return rc;
}

int ol_test_stream_ack_barrier_wait(int timeout_ms)
{
    struct timespec deadline;
    int rc = 0;
    int reached;

    if (timeout_ms < 0) {
        return -EINVAL;
    }
    if (clock_gettime(CLOCK_REALTIME, &deadline) != 0) {
        return -errno;
    }
    deadline.tv_sec += timeout_ms / 1000;
    deadline.tv_nsec += (long)(timeout_ms % 1000) * 1000000L;
    if (deadline.tv_nsec >= 1000000000L) {
        deadline.tv_sec++;
        deadline.tv_nsec -= 1000000000L;
    }

    pthread_mutex_lock(&g_stream_ack_barrier_mu);
    while (g_stream_ack_barrier_armed && !g_stream_ack_barrier_reached && rc == 0) {
        rc = pthread_cond_timedwait(&g_stream_ack_barrier_cv, &g_stream_ack_barrier_mu, &deadline);
    }
    reached = g_stream_ack_barrier_reached;
    pthread_mutex_unlock(&g_stream_ack_barrier_mu);
    if (rc == ETIMEDOUT) {
        return reached ? 1 : 0;
    }
    return rc == 0 ? reached : -rc;
}

int ol_test_stream_ack_barrier_resume(void)
{
    int rc = 0;

    pthread_mutex_lock(&g_stream_ack_barrier_mu);
    if (!g_stream_ack_barrier_armed) {
        rc = -EINVAL;
    } else {
        g_stream_ack_barrier_resumed = 1;
        pthread_cond_broadcast(&g_stream_ack_barrier_cv);
        if (!g_stream_ack_barrier_reached) {
            g_stream_ack_barrier_armed = 0;
            g_stream_ack_barrier_resumed = 0;
            pthread_cond_broadcast(&g_stream_ack_barrier_cv);
        }
        while (g_stream_ack_barrier_armed && g_stream_ack_barrier_reached) {
            pthread_cond_wait(&g_stream_ack_barrier_cv, &g_stream_ack_barrier_mu);
        }
    }
    pthread_mutex_unlock(&g_stream_ack_barrier_mu);
    return rc;
}

#endif

/* ------------------------------------------------------------------------- */
/* Request                                                                    */
/* ------------------------------------------------------------------------- */

static void ol_sreq_destroy(struct ol_sreq *r)
{
    struct ol_stream *s = r->stream;

#ifdef OL_TEST_PROBES
    int was_unsubmitted = !r->submitted && s != NULL;
    int64_t key = r->key;
    int op = r->op;
#endif
    if (r->owns_buf && r->buf != NULL) {
        free(r->buf);
    }
    if (r->op == OL_SOP_TCP_OPTIONS && r->buf != NULL) {
        free(r->buf);
    }
    if (r->installed) {
        pthread_mutex_destroy(&r->mu);
    }
    free(r);
    if (s != NULL) {
        /* The handle reference is dropped separately by the ack path. */
        pthread_mutex_lock(&s->mu);
        s->refs--;
        pthread_mutex_unlock(&s->mu);
    }
#ifdef OL_TEST_PROBES
    if (was_unsubmitted) {
        ol_strace(3, "unsubmitted request destroyed key=%lld op=%d", (long long)key, op);
    }
#endif
}

static struct ol_sreq *ol_sreq_allocate(size_t bytes)
{
#ifdef OL_TEST_PROBES
    pthread_mutex_lock(&g_stream_test_records_mu);
    int refuse = g_stream_test_refuse_allocation;
    g_stream_test_refuse_allocation = 0;
    pthread_mutex_unlock(&g_stream_test_records_mu);
    if (refuse) {
        errno = ENOMEM;
        return NULL;
    }
#endif
    struct ol_sreq *r = calloc(1, bytes);
    if (r == NULL) {
        return NULL;
    }
    int status = pthread_mutex_init(&r->mu, NULL);
    if (status != 0) {
        free(r);
        errno = status;
        return NULL;
    }
    r->installed = 1;
    return r;
}

static void ol_stream_destroy(struct ol_stream *s)
{
#ifdef OL_TEST_PROBES
    ol_test_stream_unregister(s);
#endif
    if (s->close_request != NULL) {
        ol_sreq_destroy(s->close_request);
    }
    pthread_mutex_destroy(&s->mu);
    free(s);
}

static int ol_sop_is_data(int op) { return op == OL_SOP_READ || op == OL_SOP_WRITE; }

int64_t ol_stream_request_overhead(void)
{
    return (int64_t)sizeof(struct ol_sreq);
}

/*
 * Binds a new request to this endpoint and takes the handle reference. The
 * caller supplies the final opcode; everything else is allocated here so the
 * profile-specific constructors below share one refusal path.
 */
static struct ol_sreq *ol_sreq_bind(struct ol_stream *s, int op, int64_t size, int64_t key)
{
    struct ol_sreq *r;

    if (s == NULL || op < OL_SOP_READ || op > OL_SOP_SHUTDOWN_READ) {
        errno = EINVAL;
        return NULL;
    }
    if (ol_sop_is_data(op)) {
        if (size <= 0) {
            errno = EINVAL;
            return NULL;
        }
    } else if (size != 0) {
        errno = EINVAL;
        return NULL;
    }
    pthread_mutex_lock(&s->mu);
    if (s->closing || (op == OL_SOP_CLOSE ? s->close_request == NULL : s->fd < 0)) {
        pthread_mutex_unlock(&s->mu);
        errno = EBADF;
        return NULL;
    }
    if ((op == OL_SOP_TCP_OPTIONS || op == OL_SOP_SHUTDOWN_READ) && !s->tcp_profile) {
        pthread_mutex_unlock(&s->mu);
        errno = EINVAL;
        return NULL;
    }
#ifdef OL_TEST_PROBES
    const int test_fd = s->fd;
#endif
    s->refs++;
    r = op == OL_SOP_CLOSE ? s->close_request : NULL;
    if (op == OL_SOP_CLOSE) {
        s->close_request = NULL;
    }
    pthread_mutex_unlock(&s->mu);

    if (r == NULL) {
        r = ol_sreq_allocate(sizeof(*r));
        if (r == NULL) {
            const int error = errno;
            pthread_mutex_lock(&s->mu);
            s->refs--;
            pthread_mutex_unlock(&s->mu);
#ifdef OL_TEST_PROBES
            ol_strace(3, "request allocation refused key=%lld op=%d errno=%d", (long long)key, op, error);
#endif
            errno = error;
            return NULL;
        }
    }
    r->stream = s;
    r->engine = s->engine;
    r->op = op;
    r->read_shutdown_result = -1;
    r->size = size;
    r->key = key;
#ifdef OL_TEST_PROBES
    r->test_fd = test_fd;
#endif
    return r;
}

/* Undoes a bound request that never got its private payload. */
static void ol_sreq_unbind(struct ol_sreq *r)
{
    struct ol_stream *s = r->stream;

    r->stream = NULL;
    ol_sreq_destroy(r);
    /* ol_sreq_destroy drops the handle reference when `stream` is still set;
     * it is cleared above so the reference taken by `ol_sreq_bind` is the one
     * this function returns. */
    pthread_mutex_lock(&s->mu);
    s->refs--;
    pthread_mutex_unlock(&s->mu);
}

void *ol_stream_request_new(void *stream, int op, int64_t size, int64_t key)
{
    struct ol_stream *s = stream;
    struct ol_sreq *r;

    /*
     * Option batches have their own constructor: an ordinary request can never
     * smuggle a control packet through the data or half-close paths.
     */
    if (op == OL_SOP_TCP_OPTIONS) {
        errno = EINVAL;
        return NULL;
    }
    r = ol_sreq_bind(s, op, size, key);
    if (r == NULL) {
        return NULL;
    }
    if (ol_sop_is_data(op)) {
        /* One native buffer per request: the managed side copies in, or out. */
        const size_t payload_bytes = (size_t)size;
        r->buf = malloc(payload_bytes);
        if (r->buf == NULL) {
            ol_sreq_unbind(r);
            errno = ENOMEM;
            return NULL;
        }
        r->owns_buf = 1;
#ifdef OL_TEST_PROBES
    ol_strace(3, "request prepared key=%lld op=%d handle=%zu payload=%zu",
              (long long)key, op, sizeof(*r), payload_bytes);
    if (op == OL_SOP_READ) {
        pthread_mutex_lock(&s->mu);
        s->test_live_read_key = key;
        pthread_mutex_unlock(&s->mu);
        pthread_mutex_lock(&g_stream_test_records_mu);
        g_stream_test_live_read_fd = r->test_fd;
        g_stream_test_live_read_key = key;
        g_stream_test_eagain_key = -1;
        g_stream_test_submitted_read_fd = -1;
        g_stream_test_submitted_read_key = -1;
        pthread_cond_broadcast(&g_stream_test_records_cv);
        pthread_mutex_unlock(&g_stream_test_records_mu);
    }
    if (ol_sop_is_data(op)) {
        pthread_mutex_lock(&g_stream_test_records_mu);
        g_stream_test_last_buffer_fd = r->test_fd;
        g_stream_test_last_buffer_gets = 0;
        pthread_mutex_unlock(&g_stream_test_records_mu);
    }
#endif
    }
    return r;
}

/*
 * Allocates the private control-only payload. Failure releases the bound
 * request and the handle reference with it, so a refusal never strands a
 * descriptor reference.
 */
static struct ol_sopt_tcp *ol_sopt_tcp_allocate(struct ol_sreq *r)
{
    struct ol_sopt_tcp *tcp = calloc(1, sizeof(*tcp));

    if (tcp == NULL) {
        ol_sreq_unbind(r);
        errno = ENOMEM;
        return NULL;
    }
    ol_sreq_set_tcp(r, tcp);
    return tcp;
}

static int ol_sopt_tcp_tag_valid(int tag)
{
    return tag >= OL_SOPT_NO_DELAY && tag <= OL_SOPT_SEND_BUFFER;
}

static int ol_sopt_tcp_buffer_valid(int64_t bytes)
{
    return bytes > 0 && bytes <= INT32_MAX;
}

void *ol_stream_tcp_query_new(void *stream, int option, int64_t key)
{
    struct ol_sreq *r;
    struct ol_sopt_tcp *tcp;

    if (!ol_sopt_tcp_tag_valid(option)) {
        errno = EINVAL;
        return NULL;
    }
    r = ol_sreq_bind(stream, OL_SOP_TCP_OPTIONS, 0, key);
    if (r == NULL) {
        return NULL;
    }
    tcp = ol_sopt_tcp_allocate(r);
    if (tcp == NULL) {
        return NULL;
    }
    tcp->form = OL_SOPT_TCP_QUERY;
    tcp->count = 1;
    tcp->tag[0] = option;
    return r;
}

void *ol_stream_tcp_apply_new(void *stream, const int *tags, const int64_t *values, int count, int64_t key)
{
    struct ol_sreq *r;
    struct ol_sopt_tcp *tcp;

    if (tags == NULL || values == NULL || count < 0 || count > OL_SOPT_TCP_MAX_SETTINGS) {
        errno = EINVAL;
        return NULL;
    }
    /*
     * The whole batch is validated before it is stored, so a refused list never
     * reaches the endpoint and no prefix of it can be applied.
     */
    for (int i = 0; i < count; i++) {
        if (!ol_sopt_tcp_tag_valid(tags[i]) ||
            ((tags[i] == OL_SOPT_RECEIVE_BUFFER || tags[i] == OL_SOPT_SEND_BUFFER) &&
             !ol_sopt_tcp_buffer_valid(values[i])) ||
            ((tags[i] == OL_SOPT_NO_DELAY || tags[i] == OL_SOPT_KEEP_ALIVE) &&
             values[i] != 0 && values[i] != 1)) {
            errno = EINVAL;
            return NULL;
        }
        for (int earlier = 0; earlier < i; earlier++) {
            if (tags[earlier] == tags[i]) {
                errno = EINVAL;
                return NULL;
            }
        }
    }
    r = ol_sreq_bind(stream, OL_SOP_TCP_OPTIONS, 0, key);
    if (r == NULL) {
        return NULL;
    }
    tcp = ol_sopt_tcp_allocate(r);
    if (tcp == NULL) {
        return NULL;
    }
    tcp->form = OL_SOPT_TCP_APPLY;
    tcp->count = count;
    for (int i = 0; i < count; i++) {
        tcp->tag[i] = tags[i];
        tcp->value[i] = values[i];
    }
    return r;
}

uint8_t *ol_stream_request_buffer(void *request)
{
    struct ol_sreq *r = request;

    if (r == NULL || r->op == OL_SOP_TCP_OPTIONS) {
        /* A control request reuses the pointer slot for its own packet. */
        return NULL;
    }
#ifdef OL_TEST_PROBES
    r->test_buffer_gets++;
    pthread_mutex_lock(&g_stream_test_records_mu);
    if (r->test_injected) {
        g_stream_test_record_buffer_gets++;
    } else {
        g_stream_test_last_buffer_fd = r->test_fd;
        g_stream_test_last_buffer_gets = r->test_buffer_gets;
    }
    pthread_mutex_unlock(&g_stream_test_records_mu);
#endif
    return r->buf;
}

/*
 * Uses a caller-owned destination for a read instead of the internal copy.
 * Only meaningful before submission; a request that already has one in flight
 * must not have its pointer swapped underneath the poll thread.
 */
int ol_stream_request_borrow(void *request, uint8_t *destination)
{
    struct ol_sreq *r = request;

    if (r == NULL || destination == NULL) {
        return -EINVAL;
    }
    if (r->submitted) {
        return -EBUSY;
    }
    if (r->op != OL_SOP_READ) {
        return -EINVAL;
    }
    if (r->owns_buf && r->buf != NULL) {
        free(r->buf);
        r->owns_buf = 0;
    }
    r->buf = destination;
    return 0;
}

int ol_stream_request_stop(void *request, int stop_code)
{
    struct ol_sreq *r = request;
    int applied = 0;
    struct ol_stream_engine *e;

    if (r == NULL) {
        return -EINVAL;
    }
    e = r->engine;
    pthread_mutex_lock(&e->mu);
    pthread_mutex_lock(&r->mu);
    if (!r->decided && r->stop_code == 0) {
        r->stop_code = stop_code;
        applied = 1;
        if (r->submitted) {
            ol_sengine_wake_request_locked(e, r);
        }
    }
    pthread_mutex_unlock(&r->mu);
    pthread_mutex_unlock(&e->mu);
#ifdef OL_TEST_PROBES
    ol_strace(3, "stop offer key=%lld status=%d won=%d", (long long)r->key, stop_code, applied);
    if (applied && (r->op == OL_SOP_SHUTDOWN_WRITE || r->op == OL_SOP_SHUTDOWN_READ)) {
        pthread_mutex_lock(&g_stream_read_barrier_mu);
        const int match = r->op == OL_SOP_SHUTDOWN_WRITE ?
            g_stream_read_barrier_point == OL_TEST_HALF_BEFORE_CLAIM :
            g_stream_read_barrier_point >= OL_TEST_READ_SHUTDOWN_BEFORE_CLAIM;
        if (g_stream_read_barrier_armed && match && g_stream_read_barrier_reached) {
            g_stream_half_stop = 1;
            pthread_cond_broadcast(&g_stream_read_barrier_cv);
        }
        pthread_mutex_unlock(&g_stream_read_barrier_mu);
    }
#endif
    return applied;
}

int ol_stream_request_status(void *request)
{
    struct ol_sreq *r = request;
    int status;

    if (r == NULL) {
        return OL_SSTATUS_NOT_DECIDED;
    }
    pthread_mutex_lock(&r->mu);
    status = r->decided ? r->status : OL_SSTATUS_NOT_DECIDED;
    pthread_mutex_unlock(&r->mu);
    return status;
}

int32_t ol_stream_request_read_shutdown_result(void *request)
{
    struct ol_sreq *r = request;
    if (r == NULL || r->op != OL_SOP_SHUTDOWN_READ) { return -2; }
    pthread_mutex_lock(&r->mu);
    const int result = r->decided ? r->read_shutdown_result : -2;
    pthread_mutex_unlock(&r->mu);
    return result;
}

static int64_t ol_sreq_read_count(void *request, int which)
{
    struct ol_sreq *r = request;
    int64_t value;

    if (r == NULL) {
        return 0;
    }
    pthread_mutex_lock(&r->mu);
    value = which == 0 ? r->count : r->value;
    pthread_mutex_unlock(&r->mu);
    return value;
}

int ol_stream_request_first_native(void *request)
{
    struct ol_sreq *r = request;
    int native;

    if (r == NULL) {
        return 0;
    }
    pthread_mutex_lock(&r->mu);
    native = r->first_native;
    pthread_mutex_unlock(&r->mu);
    return native;
}

int ol_stream_request_failure_reason(void *request)
{
    struct ol_sreq *r = request;
    if (r == NULL) { return OL_STREAM_REASON_NONE; }
    pthread_mutex_lock(&r->mu);
    const int reason = r->failure_reason;
    pthread_mutex_unlock(&r->mu);
    return reason;
}

int ol_stream_request_later_count(void *request)
{
    struct ol_sreq *r = request;
    int count;

    if (r == NULL) {
        return 0;
    }
    pthread_mutex_lock(&r->mu);
    count = r->later_count;
    pthread_mutex_unlock(&r->mu);
    return count;
}

int ol_stream_request_later(void *request, int index, int *kind, int *native, int64_t *bytes)
{
    struct ol_sreq *r = request;
    int rc = 0;

    if (r == NULL || kind == NULL || native == NULL || bytes == NULL) {
        return -EINVAL;
    }
    pthread_mutex_lock(&r->mu);
    if (index < 0 || index >= r->later_count) {
        rc = -ERANGE;
    } else {
        *kind = r->later_kind[index];
        *native = r->later_native[index];
        *bytes = r->later_bytes[index];
    }
    pthread_mutex_unlock(&r->mu);
    return rc;
}

int64_t ol_stream_request_key(void *request)
{
    struct ol_sreq *r = request;

    if (r == NULL) {
        return -1;
    }
#ifdef OL_TEST_PROBES
    ol_test_stream_replay_barrier_pause(r);
#endif
    return r->key;
}

int64_t ol_stream_request_count(void *request)
{
#ifdef OL_TEST_PROBES
    struct ol_sreq *r = request;
    if (r != NULL && r->test_hide_count) {
        ol_strace(3, "untrusted read count key=%lld", (long long)r->key);
        return -1;
    }
#endif
    return ol_sreq_read_count(request, 0);
}

int64_t ol_stream_request_value(void *request) { return ol_sreq_read_count(request, 1); }

void ol_stream_request_free(void *request)
{
    struct ol_sreq *r = request;

    if (r == NULL) {
        return;
    }
#ifdef OL_TEST_PROBES
    if (r->test_injected) {
        pthread_mutex_lock(&g_stream_test_records_mu);
        g_stream_test_record_frees++;
        pthread_cond_broadcast(&g_stream_test_records_cv);
        pthread_mutex_unlock(&g_stream_test_records_mu);
    }
    /* Keep the real request alive until both synthetic queue entries retire. */
    if (r->test_replayed && r->test_free_refs > 1) {
        r->test_free_refs--;
        return;
    }
    if (r->test_replayed) {
        pthread_mutex_lock(&g_stream_test_records_mu);
        g_stream_test_replay_frees++;
        pthread_cond_broadcast(&g_stream_test_records_cv);
        pthread_mutex_unlock(&g_stream_test_records_mu);
    }
#endif
    ol_sreq_destroy(r);
}

static int ol_sreq_uses_poll(const struct ol_sreq *r)
{
    return r->op == OL_SOP_READ || r->op == OL_SOP_WRITE;
}

#include "ol_stream_notify.h"

/* ------------------------------------------------------------------------- */
/* Queues                                                                     */
/* ------------------------------------------------------------------------- */

/*
 * Moves a decided request from the pending queue to the done queue in one
 * critical section. Unlinking afterwards was a use-after-free: the caller can
 * take, ack and free the record as soon as it is posted, while the poll thread
 * would still touch `r->q_next` to unlink it.
 */
static void ol_sengine_post(struct ol_stream_engine *e, struct ol_sreq *r)
{
    struct ol_sreq **slot;
    struct ol_sreq *previous = NULL;
#ifdef OL_TEST_PROBES
    int replay = 0;
#endif

    pthread_mutex_lock(&e->mu);
#ifdef OL_TEST_PROBES
    if (r->op == OL_SOP_READ && !r->test_injected && r->stream != NULL) {
        struct ol_stream *s = r->stream;

        pthread_mutex_lock(&s->mu);
        if (s->test_replay_key == r->key) {
            s->test_replay_key = -1;
            replay = 1;
        }
        pthread_mutex_unlock(&s->mu);
        if (replay) {
            r->test_replayed = 1;
            r->test_free_refs = 2;
        }
    }
#endif
    for (slot = &e->q_head; *slot != NULL; previous = *slot, slot = &previous->q_next) {
        if (*slot == r) {
            *slot = r->q_next;
            if (e->q_tail == r) {
                e->q_tail = previous;
            }
            e->q_count--;
            if (ol_sreq_uses_poll(r)) {
                e->data_count--;
            }
            break;
        }
    }
    r->q_next = NULL;
    if (e->done_tail == NULL) {
        e->done_head = r;
    } else {
        e->done_tail->q_next = r;
    }
    e->done_tail = r;
    e->done_count++;
    /* A same-pointer replay is test-only and intentionally makes a self-link. */
#ifdef OL_TEST_PROBES
    if (replay) {
        e->done_tail->q_next = r;
        e->done_tail = r;
        e->done_count++;
    }
#endif
    ol_sengine_arm_completion_locked(e, r);
    pthread_cond_broadcast(&e->cv);
    pthread_mutex_unlock(&e->mu);
}
#ifdef OL_TEST_PROBES
int ol_test_stream_inject_record(int fd, int mode)
{
    struct ol_stream *s;
    struct ol_stream_engine *e = NULL;
    struct ol_sreq *r = NULL;
    int64_t key = -1;
    int found = 0;
    int pinned = 0;
    int err = -ENOENT;

    if (fd < 0 || (mode != 1 && mode != 2)) {
        return -EINVAL;
    }
    pthread_mutex_lock(&g_stream_test_registry_mu);
    for (s = g_stream_test_streams; s != NULL; s = s->test_next) {
        pthread_mutex_lock(&s->mu);
        if (s->fd == fd) {
            found = 1;
            if (s->closing) {
                err = -EBADF;
            } else {
                key = mode == 1 ? s->test_last_ack_key : s->test_live_read_key;
                err = key < 0 ? -EAGAIN : 0;
                e = s->engine;
            }
            pthread_mutex_unlock(&s->mu);
            break;
        }
        pthread_mutex_unlock(&s->mu);
    }
    if (err == 0 && mode == 2) {
        pthread_mutex_lock(&g_stream_test_records_mu);
        if (g_stream_test_submitted_read_fd != fd ||
            g_stream_test_submitted_read_key != key) {
            err = -EAGAIN;
        }
        pthread_mutex_unlock(&g_stream_test_records_mu);
    }
    if (!found) {
        err = -ENOENT;
    } else if (err == 0 && !ol_sengine_enter(e)) {
        err = -EBADF;
    } else if (err == 0) {
        pinned = 1;
    }
    if (err == 0) {
        r = calloc(1, sizeof(*r));
        if (r == NULL) {
            err = -ENOMEM;
        } else if (pthread_mutex_init(&r->mu, NULL) != 0) {
            free(r);
            r = NULL;
            err = -ENOMEM;
        } else {
            r->installed = 1;
            r->op = OL_SOP_READ;
            r->size = 2;
            r->key = key;
            r->status = 0;
            r->count = 2;
            r->value = 2;
            r->decided = 1;
            r->test_fd = fd;
            r->test_injected = 1;
            r->buf = malloc(2);
            if (r->buf == NULL) {
                ol_sreq_destroy(r);
                r = NULL;
                err = -ENOMEM;
            } else {
                r->buf[0] = mode == 1 ? 'q' : 'x';
                r->buf[1] = mode == 1 ? 'q' : 'x';
                r->owns_buf = 1;
            }
        }
    }
    if (err == 0) {
        pthread_mutex_lock(&s->mu);
        if (s->closing || s->fd != fd ||
            (mode == 1 ? s->test_last_ack_key : s->test_live_read_key) != key) {
            err = -EAGAIN;
        } else {
            s->refs++;
            r->stream = s;
            r->engine = e;
        }
        pthread_mutex_unlock(&s->mu);
    }
    pthread_mutex_unlock(&g_stream_test_registry_mu);
    if (err != 0) {
        if (r != NULL) {
            ol_sreq_destroy(r);
        }
        if (pinned) {
            ol_sengine_leave(e);
        }
        return err;
    }
    ol_sengine_post(e, r);
    (void)ol_sengine_wake(e);
    ol_sengine_leave(e);
    return 0;
}
#endif

/*
 * The wake is only a hint: completions live in the queue and the poll thread
 * also re-examines it on its round timeout, so a lost wake costs one round and
 * never a record.
 *
 * It must never be able to terminate the process, though. This runs on the
 * caller's thread, not the poll thread, so the poll thread's SIGPIPE mask does
 * not apply. The channel is therefore a socketpair and the write carries
 * MSG_NOSIGNAL, which turns "reader is gone" into an EPIPE return.
 */
/*
 * The wake body. `ol_sengine_wake` takes the engine lock around it;
 * `ol_sengine_wake_locked` is for callers that already hold it — submit does,
 * because the wake's failure must be recorded on the request before the poll
 * thread can decide and seal it.
 */
static int ol_sengine_wake_locked(struct ol_stream_engine *e)
{
    uint8_t byte = 1;
    ssize_t n;
    int err;

    if (e->wake_pipe[1] < 0) {
        /*
         * The channel is gone, not "busy": this is the same fault a failed
         * send reports, so it latches the same way. Returning early here used
         * to leave the latch clear while every wake was already impossible.
         */
        ol_sengine_break_notify_locked(e, EBADF);
        return -EBADF;
    }
#ifdef OL_TEST_PROBES
    if (e->probe_fail_next_command) {
        e->probe_fail_next_command = 0;
        n = -1;
        errno = ENOBUFS;
    } else
#endif
    {
        do {
            n = send(e->wake_pipe[1], &byte, 1, MSG_NOSIGNAL);
        } while (n < 0 && errno == EINTR);
    }
    if (n >= 0) {
        return 0;
    }
    if (errno == EAGAIN || errno == EWOULDBLOCK) {
#ifdef OL_TEST_PROBES
        ol_strace(3, "command wake deferred errno=%d", errno);
#endif
        /* The channel is alive; the next round drains anyway. */
        return 0;
    }
    err = errno;
    /* Latched under the engine lock; the round timeout still drains. */
    ol_sengine_break_notify_locked(e, err);
    /* Negative like every other failure return, so callers test one sign. */
    return -err;
}

static int ol_sengine_wake(struct ol_stream_engine *e)
{
    int err;

    pthread_mutex_lock(&e->mu);
    err = ol_sengine_wake_locked(e);
    pthread_mutex_unlock(&e->mu);
    return err;
}

int ol_stream_pending(void *engine)
{
    struct ol_stream_engine *e = engine;
    int count;

    if (e == NULL) {
        return -1;
    }
    pthread_mutex_lock(&e->mu);
    count = e->q_count;
    pthread_mutex_unlock(&e->mu);
    return count;
}

int ol_stream_pending_done(void *engine)
{
    struct ol_stream_engine *e = engine;
    int count;

    if (e == NULL) {
        return -1;
    }
    pthread_mutex_lock(&e->mu);
    count = e->done_count;
    pthread_mutex_unlock(&e->mu);
    return count;
}

int ol_stream_take_notify_fault(void *engine)
{
    struct ol_stream_engine *e = engine;
    pthread_mutex_lock(&e->mu);
    const int unseen = e->exit != NULL && e->exit->notify_error && !e->notify_observed;
    if (unseen) {
        e->notify_observed = 1;
    }
    pthread_mutex_unlock(&e->mu);
    return unseen;
}

int ol_stream_notify_error(void *engine)
{
    struct ol_stream_engine *e = engine;
    pthread_mutex_lock(&e->mu);
    const int error = e->exit == NULL ? 0 : e->exit->notify_error;
    pthread_mutex_unlock(&e->mu);
    return error;
}

void ol_stream_end_dispatch(void *engine)
{
    struct ol_stream_engine *e = engine;
    pthread_mutex_lock(&e->mu);
    if (e->closed) {
        pthread_mutex_unlock(&e->mu);
        return;
    }
    e->dispatch_ending = 1;
    if (e->notify_fd >= 0) {
        (void)shutdown(e->notify_fd, SHUT_WR);
    }
    pthread_mutex_unlock(&e->mu);
}

#ifdef OL_TEST_PROBES
int ol_test_stream_fail_next_command(void *engine)
{
    struct ol_stream_engine *e = engine;
    pthread_mutex_lock(&e->mu);
    const int open = e->wake_pipe[1] >= 0 && fcntl(e->wake_pipe[1], F_GETFD) >= 0;
    e->probe_fail_next_command = open;
    pthread_mutex_unlock(&e->mu);
    return open;
}

int ol_test_stream_completion_fd(void *engine)
{
    struct ol_stream_engine *e = engine;
    pthread_mutex_lock(&e->mu);
    int fd = e->notify_fd;
    pthread_mutex_unlock(&e->mu);
    return fd;
}
#endif

#ifdef OL_TEST_PROBES
int ol_test_stream_break_completion(void *engine)
{
    struct ol_stream_engine *e = engine;
    pthread_mutex_lock(&e->mu);
    int rc = e->notify_fd < 0 ? -EBADF : (shutdown(e->notify_fd, SHUT_RDWR) == 0 ? 0 : -errno);
    pthread_mutex_unlock(&e->mu);
    return rc;
}

void ol_test_stream_hold_completion(void *engine, int hold)
{
    struct ol_stream_engine *e = engine;
    pthread_mutex_lock(&e->mu);
    e->probe_hold_completion = hold;
    if (!hold) {
        (void)ol_sengine_wake_locked(e);
    }
    pthread_mutex_unlock(&e->mu);
}
#endif

static void *ol_sengine_take(void *engine, int prioritize_fault)
{
    struct ol_stream_engine *e = engine;
    struct ol_sreq *r;

    if (e == NULL) {
        return NULL;
    }
    pthread_mutex_lock(&e->mu);
    if (prioritize_fault && e->exit != NULL && e->exit->notify_error && !e->notify_observed) {
        pthread_mutex_unlock(&e->mu);
        return NULL;
    }
    r = e->done_head;
    if (r != NULL) {
        e->done_head = r->q_next;
        if (e->done_head == NULL) {
            e->done_tail = NULL;
        }
        e->done_count--;
        e->unacked++;
        r->q_next = NULL;
    } else {
        /* The empty observation and producer's next arm share this lock. */
        e->completion_armed = 0;
        e->completion_pending = 0;
    }
    pthread_mutex_unlock(&e->mu);
    return r;
}

void *ol_stream_take(void *engine) { return ol_sengine_take(engine, 0); }

void *ol_stream_take_dispatch(void *engine) { return ol_sengine_take(engine, 1); }

/*
 * Pins the engine for the duration of one call. Returns 1 on success; 0 when
 * the engine is already closed, in which case the caller must not touch it.
 */
static int ol_sengine_enter(struct ol_stream_engine *e)
{
    int ok;

    pthread_mutex_lock(&e->mu);
    ok = !e->closed;
    if (ok) {
        e->refs++;
    }
    pthread_mutex_unlock(&e->mu);
    return ok;
}

static void ol_sengine_free_storage(struct ol_stream_engine *e)
{
    free(e->poll_requests);
    free(e->poll_fds);
    free(e);
}

/* Drops a reference, but never frees the caller's control handle. */
static void ol_sengine_leave(struct ol_stream_engine *e)
{
    pthread_mutex_lock(&e->mu);
    e->refs--;
    pthread_mutex_unlock(&e->mu);
}

int ol_stream_submit(void *engine, void *request)
{
    struct ol_stream_engine *e = engine;
    struct ol_sreq *r = request;

    if (e == NULL || r == NULL) {
        return -EINVAL;
    }
    if (!ol_sengine_enter(e)) {
        return -EBADF;
    }
    pthread_mutex_lock(&e->mu);
    if (e->stopping) {
        pthread_mutex_unlock(&e->mu);
        ol_sengine_leave(e);
        return -ECANCELED;
    }
    const int poll_request = ol_sreq_uses_poll(r);
    if (poll_request && e->data_count == e->data_capacity) {
        /* A raw caller exceeded the capacity reserved at startup. The host
         * bounds managed data admissions before calling this function. */
        pthread_mutex_unlock(&e->mu);
        ol_sengine_leave(e);
        return -EOVERFLOW;
    }
    pthread_mutex_lock(&r->mu);
    if (r->submitted) {
        pthread_mutex_unlock(&r->mu);
        pthread_mutex_unlock(&e->mu);
        ol_sengine_leave(e);
        return -EBUSY;
    }
    r->submitted = 1;

    r->q_next = NULL;
    if (e->q_tail == NULL) {
        e->q_head = r;
    } else {
        e->q_tail->q_next = r;
    }
    e->q_tail = r;
    e->q_count++;
    e->data_count += poll_request;
#ifdef OL_TEST_PROBES
    ol_strace(3, "submit key=%lld op=%d", (long long)r->key, r->op);
#endif
    /*
     * The wake and its attribution happen while the engine lock is still held.
     * Releasing it first would let the poll thread take and decide this request
     * before the wake error was recorded, and a cause appended after the record
     * is sealed would be lost — exactly the unprotected post-enqueue write
     * §5.1 forbids. The send is non-blocking, so holding `mu` here is bounded.
     */
    ol_sengine_wake_request_locked(e, r);
    pthread_mutex_unlock(&r->mu);
#ifdef OL_TEST_PROBES
    if (r->op == OL_SOP_READ) {
        pthread_mutex_lock(&g_stream_test_records_mu);
        g_stream_test_submitted_read_fd = r->test_fd;
        g_stream_test_submitted_read_key = r->key;
        pthread_cond_broadcast(&g_stream_test_records_cv);
        pthread_mutex_unlock(&g_stream_test_records_mu);
    }
#endif
    pthread_mutex_unlock(&e->mu);
    ol_sengine_leave(e);
    return 0;
}

void ol_stream_ack(void *engine, void *request)
{
    struct ol_stream_engine *e = engine;
    struct ol_sreq *r = request;
    struct ol_stream *s;

    if (r == NULL) {
        return;
    }
#ifdef OL_TEST_PROBES
    ol_strace(3, "ack key=%lld op=%d", (long long)r->key, r->op);
    if (r->test_injected) {
        pthread_mutex_lock(&g_stream_test_records_mu);
        g_stream_test_record_acks++;
        pthread_cond_broadcast(&g_stream_test_records_cv);
        pthread_mutex_unlock(&g_stream_test_records_mu);
    }
    if (r->test_replayed) {
        if (r->test_ack_count > 0) {
            pthread_mutex_lock(&g_stream_test_records_mu);
            g_stream_test_replay_acks++;
            pthread_cond_broadcast(&g_stream_test_records_cv);
            pthread_mutex_unlock(&g_stream_test_records_mu);
        }
        r->test_ack_count++;
    }
#endif
    s = r->stream;
    if (s != NULL) {
        int refs;
        int closing;
#ifdef OL_TEST_PROBES
        int live_read = 0;
#endif

        pthread_mutex_lock(&s->mu);
#ifdef OL_TEST_PROBES
        if (!r->test_injected && r->op == OL_SOP_READ) {
            s->test_last_ack_key = r->key;
            if (s->test_live_read_key == r->key) {
                s->test_live_read_key = -1;
            }
            live_read = 1;
        }
#endif
        s->refs--;
        refs = s->refs;
        closing = s->closing;
        pthread_mutex_unlock(&s->mu);
        r->stream = NULL;
#ifdef OL_TEST_PROBES
        if (live_read) {
            pthread_mutex_lock(&g_stream_test_records_mu);
            if (g_stream_test_live_read_fd == r->test_fd &&
                g_stream_test_live_read_key == r->key) {
                g_stream_test_live_read_key = -1;
                pthread_cond_broadcast(&g_stream_test_records_cv);
            }
            pthread_mutex_unlock(&g_stream_test_records_mu);
        }
#endif
        /* The handle was already released: this ack is the last owner. */
        if (refs == 0 && closing) {
            ol_stream_destroy(s);
        }
    }
    if (e != NULL) {
        pthread_mutex_lock(&e->mu);
        if (e->unacked > 0) {
            e->unacked--;
        }
        pthread_cond_broadcast(&e->cv);
        pthread_mutex_unlock(&e->mu);
    }
#ifdef OL_TEST_PROBES
    ol_test_stream_ack_barrier_pause(r);
#endif
}

/* ------------------------------------------------------------------------- */
/* Poll thread                                                                */
/* ------------------------------------------------------------------------- */

/*
 * The permit. A stop and a claim compete on the request's own mutex, so a
 * stop that wins leaves no system call behind and a claim that wins is the
 * only thing that can decide.
 */
static int ol_sreq_try_claim(struct ol_sreq *r)
{
    int granted;

    pthread_mutex_lock(&r->mu);
    granted = (!r->decided && !r->claimed && r->stop_code == 0);
    if (granted) {
        r->claimed = 1;
    }
    pthread_mutex_unlock(&r->mu);
    return granted;
}

static void ol_sreq_unclaim(struct ol_sreq *r)
{
    pthread_mutex_lock(&r->mu);
    r->claimed = 0;
    pthread_mutex_unlock(&r->mu);
}

/* A stop that arrives after the claim but before the decision still counts. */
static int ol_sreq_take_stop(struct ol_sreq *r)
{
    int code;

    pthread_mutex_lock(&r->mu);
    code = r->stop_code;
    pthread_mutex_unlock(&r->mu);
    return code;
}

/* Caller holds r->mu; commits the chosen result fields without posting. */
static void ol_sreq_store_result_locked(struct ol_sreq *r, int status, int64_t count)
{
    /*
     * A success that latched first keeps success and carries no causes.
     * Causes recorded earlier are dropped rather than attached to success.
     */
    if (status == 0) {
        r->later_count = 0;
    }
    r->status = status;
    r->count = count;
    r->value = count;
    /*
     * The first cause's own errno: a host-side stop has none, so it stays 0.
     * A positive status is an errno and is reported as its own native code.
     */
    r->first_native = (status > 0) ? status : 0;
    r->decided = 1;
}

/* Appends one real later cause while the request is still undecided. */
static void ol_sreq_add_later_locked(struct ol_sreq *r, int kind, int native, int64_t bytes)
{
    if (!r->decided && r->later_count < 2) {
        r->later_kind[r->later_count] = kind;
        r->later_native[r->later_count] = native;
        r->later_bytes[r->later_count] = bytes;
        r->later_count++;
    }
}

static int ol_sreq_select_status_locked(struct ol_sreq *r, int status, int64_t count)
{
    if (r->stop_code == 0) { return status; }
    if (status != 0 && status != r->stop_code) {
        ol_sreq_add_later_locked(r, status > 0 ? OL_S_CAUSE_OTHER : status, status > 0 ? status : 0, count);
    }
    return r->stop_code;
}

int ol_stream_request_decide(void *request, int status, int64_t count)
{
    struct ol_sreq *r = request;

    if (r == NULL) {
        return -EINVAL;
    }
    pthread_mutex_lock(&r->mu);
    if (r->decided || r->claimed) {
        pthread_mutex_unlock(&r->mu);
        return -EBUSY;
    }
    if (r->op == OL_SOP_SHUTDOWN_READ) {
        /* Submission failed: no syscall, but a stop may already have won. */
        ol_sreq_store_result_locked(r, ol_sreq_select_status_locked(r, status, 0), 0);
    } else {
        r->status = status;
        r->count = count;
        r->value = count;
        r->decided = 1;
    }
    pthread_mutex_unlock(&r->mu);
    return 0;
}

/*
 * Seals the record: stop selection, exact amount and ordered later causes are
 * committed under the request lock before the record is posted. `value` is the
 * completion's own result field; every lane but the TCP query sets it to the
 * same amount.
 */
static void ol_sreq_finish_full(struct ol_sreq *r, int status, int64_t count, int64_t value, int reason)
{
    struct ol_stream_engine *e = r->engine;

    pthread_mutex_lock(&r->mu);
    if (r->decided) {
        pthread_mutex_unlock(&r->mu);
        return;
    }
    status = ol_sreq_select_status_locked(r, status, count);
    r->failure_reason = status > 0 ? reason : OL_STREAM_REASON_NONE;
    ol_sreq_store_result_locked(r, status, count);
    if (status == 0) {
        r->value = value;
    }
    pthread_mutex_unlock(&r->mu);
    ol_sengine_post(e, r);
}

static void ol_sreq_finish_with_reason(struct ol_sreq *r, int status, int64_t count, int reason)
{
    ol_sreq_finish_full(r, status, count, count, reason);
}

static void ol_sreq_finish(struct ol_sreq *r, int status, int64_t count)
{
    ol_sreq_finish_with_reason(r, status, count, OL_STREAM_REASON_NONE);
}

static void ol_sengine_wake_request_locked(struct ol_stream_engine *e, struct ol_sreq *r)
{
    const int failure = ol_sengine_wake_locked(e);
    if (r->op == OL_SOP_CLOSE) {
#ifdef OL_TEST_PROBES
        if (failure < 0) { ol_strace(3, "terminal wake failed key=%lld errno=%d", (long long)r->key, -failure); }
#endif
        return; /* Release has the host's separate stop/termination policy. */
    }
    if (failure < 0 && r->later_count == 0) {
        /* Submit and stop use the same channel. Retain its first failure once. */
#ifdef OL_TEST_PROBES
        ol_strace(3, "command wake failed key=%lld errno=%d", (long long)r->key, -failure);
#endif
        ol_sreq_add_later_locked(r, OL_S_CAUSE_OTHER, -failure, 0);
    }
}

/*
 * Only data-path outcomes may carry a socket reason. The endpoint type is
 * fixed at adoption; the request itself retains the endpoint until retirement.
 */
static void ol_sreq_finish_data(struct ol_sreq *r, int status, int64_t count)
{
    int reason = OL_STREAM_REASON_NONE;
    if (r->stream->is_socket) {
        if (status == ECONNRESET) { reason = OL_STREAM_REASON_SOCKET_RESET; }
        if (status == EPIPE) { reason = OL_STREAM_REASON_SOCKET_BROKEN_PIPE; }
    }
    ol_sreq_finish_with_reason(r, status, count, reason);
}

/*
 * Reads once. Returns 1 when the request was decided, 0 when it must be
 * retried later, and leaves the request undecided otherwise.
 */
static int ol_stream_read_once(struct ol_sreq *r)
{
    struct ol_stream *s = r->stream;
    int fd;
    ssize_t n;

#ifdef OL_TEST_PROBES
    if (r->test_read_attempts == 0) {
        ol_test_stream_read_barrier_pause(OL_TEST_READ_BEFORE_CLAIM, 0);
    }
#endif
    if (!ol_sreq_try_claim(r)) {
        int stop = ol_sreq_take_stop(r);
        if (stop != 0) {
#ifdef OL_TEST_PROBES
            ol_strace(3, "read denied key=%lld attempts=%d stop=%d",
                     (long long)r->key, r->test_read_attempts, stop);
#endif
            ol_sreq_finish(r, stop, 0);
            return 1;
        }
        return 0;
    }
    pthread_mutex_lock(&s->mu);
    fd = s->fd;
    pthread_mutex_unlock(&s->mu);
    if (fd < 0) {
        ol_sreq_finish(r, EBADF, 0);
        return 1;
    }
    if (s->read_end == OL_SREAD_SHUTDOWN) {
        ol_sreq_finish(r, OL_SSTOP_CLOSED, 0);
        return 1;
    }
    if (s->read_end == OL_SREAD_EOF || s->read_end == OL_SREAD_RESET_DRAINED) {
        ol_sreq_finish_data(r, s->read_end == OL_SREAD_EOF ? 0 : ECONNRESET, 0);
        return 1;
    }
#ifdef OL_TEST_PROBES
    if (r->test_read_attempts == 1) {
        ol_test_stream_read_barrier_pause(OL_TEST_READ_RETRY_CLAIMED, 1);
    }
    r->test_read_attempts++;
    ol_strace(3, "read attempt key=%lld number=%d", (long long)r->key, r->test_read_attempts);
    ol_test_stream_probe_read_call(r);
#endif
#ifdef OL_TEST_PROBES
    if (ol_test_stream_interrupt(fd, r)) {
        n = -1;
        errno = EINTR;
    } else
#endif
    n = read(fd, r->buf, (size_t)r->size);
    if (n > 0) {
#ifdef OL_TEST_PROBES
        pthread_mutex_lock(&g_stream_test_records_mu);
        const int delivery_error = g_stream_test_prefix_fd == fd ? EIO : 0;
        if (delivery_error) g_stream_test_prefix_fd = -1;
        if (g_stream_test_hide_count_fd == fd) {
            g_stream_test_hide_count_fd = -1;
            r->test_hide_count = 1;
        }
        pthread_mutex_unlock(&g_stream_test_records_mu);
        ol_test_stream_read_barrier_pause(OL_TEST_READ_POSITIVE, (int64_t)n);
        if (delivery_error) {
            ol_strace(3, "injected read delivery EIO fd=%d key=%lld bytes=%lld", fd, (long long)r->key, (long long)n);
            ol_sreq_finish(r, delivery_error, (int64_t)n);
            return 1;
        }
#endif
        ol_strace(3, "read fd=%d key=%lld bytes=%lld", fd, (long long)r->key, (long long)n);
        ol_sreq_finish(r, 0, (int64_t)n);
        return 1;
    }
    if (n == 0) {
        /* A reset consumed by send can leave a kernel zero after the
         * queued read prefix; only a connection with no reset reports EOF. */
        const int status = s->read_end == OL_SREAD_RESET_SEEN ? ECONNRESET : 0;
        s->read_end = status == 0 ? OL_SREAD_EOF : OL_SREAD_RESET_DRAINED;
        ol_sreq_finish_data(r, status, 0);
        return 1;
    }
    if (errno == EAGAIN || errno == EWOULDBLOCK) {
        ol_sreq_unclaim(r);
#ifdef OL_TEST_PROBES
        pthread_mutex_lock(&g_stream_test_records_mu);
        if (fd == g_stream_test_live_read_fd && r->key == g_stream_test_live_read_key &&
            g_stream_test_eagain_key != r->key) {
            ol_strace(3, "read would block fd=%d key=%lld", fd, (long long)r->key);
            g_stream_test_eagain_key = r->key;
            pthread_cond_broadcast(&g_stream_test_records_cv);
        }
        pthread_mutex_unlock(&g_stream_test_records_mu);
        if (r->test_read_attempts == 1) {
            ol_test_stream_read_barrier_pause(OL_TEST_READ_NO_PROGRESS, -EAGAIN);
        }
#endif
        return 0;
    }
    if (errno == EINTR) {
        /* Zero progress: the permit is spent, a retry needs a new one. */
        ol_sreq_unclaim(r);
#ifdef OL_TEST_PROBES
        if (r->test_read_attempts == 1) {
            ol_test_stream_read_barrier_pause(OL_TEST_READ_NO_PROGRESS, -EINTR);
        }
#endif
        return 0;
    }
    const int error = errno;
    if (error == ECONNRESET) {
        s->read_end = OL_SREAD_RESET_DRAINED;
    }
    ol_sreq_finish_data(r, error, 0);
    return 1;
}

static int ol_stream_write_once(struct ol_sreq *r)
{
    struct ol_stream *s = r->stream;
    int fd;
    int is_socket;
    ssize_t n;

    if (!ol_sreq_try_claim(r)) {
        int stop = ol_sreq_take_stop(r);
        if (stop != 0) {
#ifdef OL_TEST_PROBES
            ol_strace(3, "write denied key=%lld attempts=%d stop=%d",
                      (long long)r->key, r->test_write_attempts, stop);
#endif
            ol_sreq_finish(r, stop, 0);
            return 1;
        }
        return 0;
    }
    pthread_mutex_lock(&s->mu);
    fd = s->fd;
    is_socket = s->is_socket;
    pthread_mutex_unlock(&s->mu);
    if (fd < 0) {
        ol_sreq_finish(r, EBADF, 0);
        return 1;
    }
#ifdef OL_TEST_PROBES
    r->test_write_attempts++;
    ol_strace(3, "write attempt key=%lld number=%d", (long long)r->key, r->test_write_attempts);
    if (ol_test_stream_interrupt(fd, r)) {
        n = -1;
        errno = EINTR;
    } else if (ol_test_write_zero_take()) {
        n = 0;
    } else
#endif
    if (is_socket) {
        /* MSG_NOSIGNAL: a peer reset is an error, never a process signal. */
        n = send(fd, r->buf, (size_t)r->size, MSG_NOSIGNAL);
    } else {
        n = write(fd, r->buf, (size_t)r->size);
    }
    if (n > 0) {
#ifdef OL_TEST_PROBES
        ol_strace(3, "write fd=%d key=%lld bytes=%lld", fd, (long long)r->key, (long long)n);
        ol_test_write_barrier_pause(1, (int64_t)n);
#endif
        ol_sreq_finish(r, 0, (int64_t)n);
        return 1;
    }
    if (n == 0) {
        /* A non-empty write that accepted nothing is a failure, not success. */
        ol_sreq_finish(r, OL_S_STATUS_WRITE_ZERO, 0);
        return 1;
    }
    if (errno == EAGAIN || errno == EWOULDBLOCK) {
#ifdef OL_TEST_PROBES
        ol_test_write_barrier_pause(1, -EAGAIN);
#endif
        ol_sreq_unclaim(r);
        return 0;
    }
    if (errno == EINTR) {
        ol_sreq_unclaim(r);
#ifdef OL_TEST_PROBES
        ol_test_write_barrier_pause(1, -EINTR);
#endif
        return 0;
    }
    const int error = errno;
    if (error == ECONNRESET && s->read_end == OL_SREAD_OPEN) {
        s->read_end = OL_SREAD_RESET_SEEN;
    }
#ifdef OL_TEST_PROBES
    ol_test_write_barrier_pause(1, -error);
#endif
    ol_sreq_finish_data(r, error, 0);
    return 1;
}

/* Caller owns s->mu. Linux consumes the descriptor even on a late close error. */
static int ol_stream_release_fd(struct ol_stream *s)
{
    int fd = s->fd;
    s->fd = -1;
    int status = close(fd) == 0 ? 0 : errno;
    s->released_fd = fd;
#ifdef OL_TEST_PROBES
    pthread_mutex_lock(&g_stream_test_records_mu);
    if (g_stream_test_release_fd == fd) {
        g_stream_test_release_fd = -1;
        if (status == 0) {
            status = EIO;
        }
    }
    pthread_mutex_unlock(&g_stream_test_records_mu);
#endif
    return status;
}

static void ol_stream_shutdown_read(struct ol_sreq *r)
{
    struct ol_stream *s = r->stream;
#ifdef OL_TEST_PROBES
    ol_test_stream_read_barrier_pause(OL_TEST_READ_SHUTDOWN_BEFORE_CLAIM, 0);
#endif
    if (!ol_sreq_try_claim(r)) {
        const int stop = ol_sreq_take_stop(r);
        ol_sreq_finish(r, stop != 0 ? stop : EBUSY, 0);
        return;
    }
    /* This poll worker also owns close and read_end. Never hold the endpoint
     * lock across a barrier: independent writes must still be able to bind. */
    pthread_mutex_lock(&s->mu);
    const int fd = s->fd;
    pthread_mutex_unlock(&s->mu);
    if (fd < 0 || s->read_end == OL_SREAD_SHUTDOWN) {
        ol_sreq_finish(r, fd < 0 ? EBADF : 0, 0);
        return;
    }
    int status = 0;
#ifdef OL_TEST_PROBES
    ol_test_stream_read_barrier_pause(OL_TEST_READ_SHUTDOWN_AFTER_CLAIM, 0);
    pthread_mutex_lock(&g_stream_shutdown_probe_mu);
    if (g_stream_shutdown_read_fail_fd == fd) {
        status = g_stream_shutdown_read_error;
        g_stream_shutdown_read_fail_fd = -1;
    } else {
        g_stream_shutdown_read_calls++;
    }
    pthread_mutex_unlock(&g_stream_shutdown_probe_mu);
    if (status == 0)
#endif
    {
        status = shutdown(fd, SHUT_RD) == 0 ? 0 : errno;
    }
    /* Only the worker writes this field; finish publishes it with decided. */
    r->read_shutdown_result = status;
    if (status == 0) { s->read_end = OL_SREAD_SHUTDOWN; }
#ifdef OL_TEST_PROBES
    ol_test_stream_read_barrier_pause(OL_TEST_READ_SHUTDOWN_AFTER_SYSCALL, 0);
#endif
    ol_sreq_finish(r, status, 0);
}

static void ol_stream_shutdown_write(struct ol_sreq *r)
{
    struct ol_stream *s = r->stream;
    int fd;
    int status = 0;

#ifdef OL_TEST_PROBES
    ol_test_stream_read_barrier_pause(OL_TEST_HALF_BEFORE_CLAIM, 0);
#endif
    if (!ol_sreq_try_claim(r)) {
        int stop = ol_sreq_take_stop(r);
        if (stop != 0) {
            ol_sreq_finish(r, stop, 0);
            return;
        }
        ol_sreq_finish(r, EBUSY, 0);
        return;
    }
    pthread_mutex_lock(&s->mu);
    fd = s->fd;
    if (fd < 0) {
        pthread_mutex_unlock(&s->mu);
        ol_sreq_finish(r, EBADF, 0);
        return;
    }
    if (!s->write_shutdown) {
        if (s->is_socket) {
#ifdef OL_TEST_PROBES
            pthread_mutex_lock(&g_stream_shutdown_probe_mu);
            g_stream_shutdown_probe_calls++;
            pthread_mutex_unlock(&g_stream_shutdown_probe_mu);
#endif
            status = shutdown(fd, SHUT_WR) == 0 ? 0 : errno;
            if (status == 0) {
                s->write_shutdown = 1;
            }
        } else {
            /*
             * A pipe has no half-close syscall: releasing the write end this
             * binding owns is the half-close. The descriptor is released once,
             * by whichever of shutdown or close runs first.
             */
            status = ol_stream_release_fd(s);
#ifdef OL_TEST_PROBES
            ol_strace(3, "endpoint half close fd=%d status=%d", fd, status);
#endif
            s->write_shutdown = 1;
        }
        s->shutdown_status = status;
    } else {
        /* Repeating the half-close must not repeat the syscall. */
        status = s->shutdown_status;
    }
    pthread_mutex_unlock(&s->mu);
    ol_sreq_finish(r, status, 0);
}

static void ol_stream_close(struct ol_sreq *r)
{
    struct ol_stream *s = r->stream;
    int status = 0;

    pthread_mutex_lock(&s->mu);
    s->closing = 1;
    if (!s->closed) {
        if (s->fd >= 0) {
            status = ol_stream_release_fd(s);
#ifdef OL_TEST_PROBES
            ol_strace(3, "endpoint close fd=%d status=%d", (int)s->released_fd, status);
#endif
        }
        s->closed = 1;
    }
    pthread_mutex_unlock(&s->mu);
    ol_sreq_finish(r, status, 0);
}

#ifdef OL_TEST_PROBES
/* Qualify the real send on a full TCP socket while two records remain queued. */
int ol_test_stream_saturate_completion(void *engine)
{
    struct ol_stream_engine *e = engine;
    uint8_t filler[4096];
    memset(filler, 0x7f, sizeof(filler));
    int written = 0;
    int result = -ENOBUFS;
    pthread_mutex_lock(&e->mu);
    if (!e->probe_hold_completion || e->notify_fd < 0 || !e->completion_pending) {
        result = -EINVAL;
    } else {
        while (written < 8 * 1024 * 1024) {
            const ssize_t n = send(e->notify_fd, filler, sizeof(filler), MSG_DONTWAIT | MSG_NOSIGNAL);
            if (n > 0) {
                written += (int)n;
            } else if (n < 0 && errno == EAGAIN) {
                result = ol_sengine_send_completion_locked(e) == -EAGAIN ? written : -EIO;
                break;
            } else if (n == 0 || errno != EINTR) {
                result = n == 0 ? -EPIPE : -errno;
                break;
            }
        }
    }
    pthread_mutex_unlock(&e->mu);
    return result;
}
#endif

static void ol_stream_attempt(struct ol_sreq *r)
{
    r->tried = 1;
    /* Posting the result may immediately free r. */
    if (r->op == OL_SOP_READ) {
        (void)ol_stream_read_once(r);
    } else {
        (void)ol_stream_write_once(r);
    }
}

/* Only this worker removes pending requests. An idle wake can therefore
 * spend the first attempt without rebuilding a zero-timeout poll set. */
static void ol_stream_try_woken_tcp(struct ol_stream_engine *e)
{
    pthread_mutex_lock(&e->mu);
    struct ol_sreq *r = e->q_head;
    const int attempt = r != NULL && r == e->q_tail && ol_sreq_uses_poll(r) &&
        !r->tried && r->stream->tcp_profile && !e->stopping && !e->exit->notify_error &&
        !e->dispatch_ending && !e->completion_pending;
    pthread_mutex_unlock(&e->mu);
    if (attempt) {
        ol_stream_attempt(r);
    }
}

/* Readiness only says "try"; each syscall still needs its own permit. */
static void ol_sengine_round(struct ol_stream_engine *e)
{
    struct pollfd *fds = e->poll_fds;
    struct ol_sreq **pending = e->poll_requests;
    int ndata = 0;

    /* Producers only append. This worker alone unlinks undecided requests;
     * each copied pointer stays owned here until its own dispatch below. */
    pthread_mutex_lock(&e->mu);
    if (e->stopping && e->q_count == 0) {
        pthread_mutex_unlock(&e->mu);
        return;
    }
    int timeout = e->exit->notify_error ? OL_S_POLL_MS : -1;
    for (struct ol_sreq *r = e->q_head; r != NULL; r = r->q_next) {
        if (ol_sreq_uses_poll(r)) {
            pending[ndata++] = r;
        }
    }
    const int wake_fd = e->exit->notify_error ? -1 : e->wake_pipe[0];
    struct pollfd completion = {
        .fd = e->exit->notify_error || e->dispatch_ending ? -1 : e->notify_fd,
        .events = POLLIN | (e->completion_pending ? POLLOUT : 0),
    };
#ifdef OL_TEST_PROBES
    if (e->probe_hold_completion) {
        completion.events &= ~POLLOUT;
    }
#endif
    pthread_mutex_unlock(&e->mu);
    int nfds = 0;

    for (int i = 0; i < ndata; i++) {
        struct ol_sreq *r = pending[i];
        struct ol_stream *stream = r->stream;
        if (stream->poll_index < 0) {
            stream->poll_index = nfds++;
            pthread_mutex_lock(&stream->mu);
            fds[stream->poll_index] = (struct pollfd){.fd = stream->fd};
            pthread_mutex_unlock(&stream->mu);
        }
        r->poll_index = stream->poll_index;
        fds[r->poll_index].events |= r->op == OL_SOP_READ ? POLLIN : POLLOUT;
        if (!r->tried) {
            timeout = 0;
        }
#ifdef OL_TEST_PROBES
        if (r->op == OL_SOP_READ) {
            ol_test_stream_probe_read_poll(e, r);
        }
#endif
    }
    /* One entry per endpoint keeps duplex descriptors within poll's fd cap. */
    const int wake_index = nfds++;
    fds[wake_index] = (struct pollfd){.fd = wake_fd, .events = POLLIN};
    const int completion_index = nfds;
    if (completion.fd >= 0) {
        fds[nfds++] = completion;
    }
#ifdef OL_TEST_PROBES
    if (timeout < 0 && (completion.events & POLLOUT) == 0) {
        /* No timers; qualification can stop here without relying on wall time. */
        for (int i = 0; i < ndata; i++) {
            if (pending[i]->op == OL_SOP_WRITE) {
                ol_test_write_barrier_pause(2, pending[i]->key);
                break;
            }
        }
    }
#endif
#ifdef OL_TEST_PROBES
    if (timeout < 0 && completion.fd < 0 && ndata == 0) {
        ol_test_exit_barrier_pause(e, OL_TEST_STREAM_DISPATCH_ENDED_PARK);
    }
#endif
    const int polled = poll(fds, (nfds_t)nfds, timeout);
    const int poll_failed = polled < 0 && errno != EINTR;
    if (poll_failed) {
        /* A hard poll error is not an I/O result for any request. Retain
         * the nonblocking fallback but never spin on EINVAL or ENOMEM. */
        (void)poll(NULL, 0, OL_S_POLL_MS);
    }

    /* Drain the wake pipe; its byte is only a hint. */
    if (fds[wake_index].revents != 0) {
        uint8_t drain[32];
        ssize_t n;
        do {
            n = read(fds[wake_index].fd, drain, sizeof(drain));
        } while (n > 0 || (n < 0 && errno == EINTR));
        if (n == 0 || (errno != EAGAIN && errno != EWOULDBLOCK)) {
            int error = n == 0 ? EPIPE : errno;
            pthread_mutex_lock(&e->mu);
            ol_sengine_break_notify_locked(e, error);
            pthread_mutex_unlock(&e->mu);
        }
    }
    if (completion.fd >= 0) {
        const short events = poll_failed ? POLLIN | POLLOUT : fds[completion_index].revents;
        if (events != 0) {
            ol_sengine_notify_ready(e, events);
        }
    }
#ifdef OL_TEST_PROBES
    if (ndata == 0) {
        ol_test_stream_probe_idle_round_complete(e);
    }
#endif

    if (ndata == 0 && polled > 0 && fds[wake_index].revents == POLLIN) {
        ol_stream_try_woken_tcp(e);
    }
    for (int i = 0; i < ndata; i++) {
        struct ol_sreq *r = pending[i];
        r->stream->poll_index = -1;
        const short events = r->op == OL_SOP_READ ? (POLLIN | POLLERR | POLLHUP | POLLNVAL) :
            (POLLOUT | POLLERR | POLLHUP | POLLNVAL);
        /* The first attempt, a ready descriptor, or a latched stop needs
         * attention. Idle requests do not stall unrelated directions. */
        if (r->tried && !poll_failed && (fds[r->poll_index].revents & events) == 0 && ol_sreq_take_stop(r) == 0) {
            continue;
        }
        ol_stream_attempt(r);
    }
}

/* One permit per system call, including each keepalive sub-step. */
static int ol_sopt_tcp_claim(struct ol_sreq *r)
{
    if (ol_sreq_try_claim(r)) {
        return 1;
    }
    const int stop = ol_sreq_take_stop(r);
    if (stop != 0) {
        ol_sreq_finish(r, stop, 0);
    } else {
        /* A permit is transient here; unclaimed means it was withdrawn. */
        ol_sreq_finish(r, EBUSY, 0);
    }
    return 0;
}

static int ol_sopt_tcp_set_step(struct ol_sreq *r, int level, int name, int value)
{
    int fd;
    int status;

    if (!ol_sopt_tcp_claim(r)) {
        return 0;
    }
    pthread_mutex_lock(&r->stream->mu);
    fd = r->stream->fd;
    pthread_mutex_unlock(&r->stream->mu);
#ifdef OL_TEST_PROBES
    pthread_mutex_lock(&g_stream_shutdown_probe_mu);
    g_stream_tcp_option_calls++;
    pthread_mutex_unlock(&g_stream_shutdown_probe_mu);
#endif
    status = fd < 0 ? EBADF : (setsockopt(fd, level, name, &value, (socklen_t)sizeof(value)) == 0 ? 0 : errno);
    ol_sreq_unclaim(r);
    if (status != 0) {
        ol_sreq_finish(r, status, 0);
        return 0;
    }
    return 1;
}

/*
 * Applies one stored setting. Keepalive enable uses the same 45/5/5 policy as
 * creation, and every sub-step is its own claim and its own syscall. A stop or
 * failure after an earlier setting keeps that applied prefix and reports the
 * real class, which the host preserves.
 */
static int ol_sopt_tcp_apply_one(struct ol_sreq *r, int tag, int64_t value)
{
    const int on = value != 0 ? 1 : 0;

    switch (tag) {
        case OL_SOPT_NO_DELAY:
            return ol_sopt_tcp_set_step(r, IPPROTO_TCP, TCP_NODELAY, on);
        case OL_SOPT_KEEP_ALIVE:
            if (on != 0 &&
                (!ol_sopt_tcp_set_step(r, IPPROTO_TCP, TCP_KEEPIDLE, 45) ||
                 !ol_sopt_tcp_set_step(r, IPPROTO_TCP, TCP_KEEPINTVL, 5) ||
                 !ol_sopt_tcp_set_step(r, IPPROTO_TCP, TCP_KEEPCNT, 5))) {
                return 0;
            }
            return ol_sopt_tcp_set_step(r, SOL_SOCKET, SO_KEEPALIVE, on);
        case OL_SOPT_RECEIVE_BUFFER:
            return ol_sopt_tcp_set_step(r, SOL_SOCKET, SO_RCVBUF, (int)value);
        case OL_SOPT_SEND_BUFFER:
            return ol_sopt_tcp_set_step(r, SOL_SOCKET, SO_SNDBUF, (int)value);
        default:
            ol_sreq_finish(r, EINVAL, 0);
            return 0;
    }
}

/* Reads one effective kernel value; the value is the host-visible result. */
static void ol_sopt_tcp_query(struct ol_sreq *r, int tag)
{
    int fd;
    int level;
    int name;
    int value = 0;
    socklen_t length = (socklen_t)sizeof(value);
    int status;

    switch (tag) {
        case OL_SOPT_NO_DELAY:
            level = IPPROTO_TCP;
            name = TCP_NODELAY;
            break;
        case OL_SOPT_KEEP_ALIVE:
            level = SOL_SOCKET;
            name = SO_KEEPALIVE;
            break;
        case OL_SOPT_RECEIVE_BUFFER:
            level = SOL_SOCKET;
            name = SO_RCVBUF;
            break;
        case OL_SOPT_SEND_BUFFER:
            level = SOL_SOCKET;
            name = SO_SNDBUF;
            break;
        default:
            ol_sreq_finish(r, EINVAL, 0);
            return;
    }
    if (!ol_sopt_tcp_claim(r)) {
        return;
    }
    pthread_mutex_lock(&r->stream->mu);
    fd = r->stream->fd;
    pthread_mutex_unlock(&r->stream->mu);
#ifdef OL_TEST_PROBES
    pthread_mutex_lock(&g_stream_shutdown_probe_mu);
    g_stream_tcp_option_calls++;
    pthread_mutex_unlock(&g_stream_shutdown_probe_mu);
#endif
    status = fd < 0 ? EBADF : (getsockopt(fd, level, name, &value, &length) == 0 ? 0 : errno);
    ol_sreq_unclaim(r);
    if (status != 0) {
        ol_sreq_finish(r, status, 0);
        return;
    }
    ol_sreq_finish_full(r, 0, 0, (int64_t)value, OL_STREAM_REASON_NONE);
}

static void ol_sopt_tcp_run(struct ol_sreq *r)
{
    struct ol_sopt_tcp *tcp = ol_sreq_tcp(r);

    if (tcp == NULL || !r->stream->tcp_profile || tcp->count < 0 || tcp->count > OL_SOPT_TCP_MAX_SETTINGS) {
        ol_sreq_finish(r, EINVAL, 0);
        return;
    }
    if (tcp->form == OL_SOPT_TCP_QUERY) {
        if (tcp->count != 1) {
            ol_sreq_finish(r, EINVAL, 0);
            return;
        }
        ol_sopt_tcp_query(r, tcp->tag[0]);
        return;
    }
    if (tcp->form != OL_SOPT_TCP_APPLY) {
        ol_sreq_finish(r, EINVAL, 0);
        return;
    }
    /*
     * Snapshot before the first system call: the stored batch is the whole
     * decision, so a later change to it cannot apply half of a different list.
     */
    for (int i = 0; i < tcp->count; i++) {
        if (!ol_sopt_tcp_apply_one(r, tcp->tag[i], tcp->value[i])) {
            return;
        }
    }
    ol_sreq_finish(r, 0, 0);
}

/* Control operations run once, in submission order. */
static void ol_sengine_control(struct ol_stream_engine *e)
{
    struct ol_sreq *r;

    for (;;) {
        pthread_mutex_lock(&e->mu);
        for (r = e->q_head; r != NULL; r = r->q_next) {
            if (!ol_sreq_uses_poll(r)) {
                break;
            }
        }
        pthread_mutex_unlock(&e->mu);
        if (r == NULL) {
            return;
        }
        if (r->op == OL_SOP_SHUTDOWN_WRITE) {
            ol_stream_shutdown_write(r);
        } else if (r->op == OL_SOP_SHUTDOWN_READ) {
            ol_stream_shutdown_read(r);
        } else if (r->op == OL_SOP_TCP_OPTIONS) {
            ol_sopt_tcp_run(r);
        } else {
            ol_stream_close(r);
        }
    }
}

static void *ol_stream_poll_main(void *arg)
{
    struct ol_stream_engine *e = arg;
    sigset_t block;

    /*
     * Keep SIGPIPE blocked until this thread exits. A pipe write can leave
     * it pending even after returning EPIPE; unblocking it later would
     * deliver the signal when the worker stops. Do not change disposition.
     */
    sigemptyset(&block);
    sigaddset(&block, SIGPIPE);
    pthread_sigmask(SIG_BLOCK, &block, NULL);
    if (e->listener_fd >= 0) {
#ifdef OL_TEST_PROBES
        const int client = ol_notify_authenticate(e->listener_fd, e->wake_pipe[0], e->notify_token,
                                                   ol_test_stream_auth_progress, e);
        if (client >= 0) { ol_test_exit_barrier_pause(e, OL_TEST_STREAM_AUTH_ACKNOWLEDGED); }
#else
        const int client = ol_notify_authenticate(e->listener_fd, e->wake_pipe[0], e->notify_token, NULL, NULL);
#endif
        close(e->listener_fd);
        pthread_mutex_lock(&e->mu);
        e->listener_fd = -1;
        if (client >= 0) {
            e->notify_fd = client;
            /* Managed startup may already have received 'A' and closed. */
            if (e->exit->notify_error) {
                (void)shutdown(client, SHUT_RDWR);
            } else if (e->dispatch_ending) {
                (void)shutdown(client, SHUT_WR);
            }
        } else {
            ol_sengine_break_notify_locked(e, -client);
        }
        pthread_mutex_unlock(&e->mu);
    }

    for (;;) {
        pthread_mutex_lock(&e->mu);
        if (e->stopping && e->q_count == 0) {
            pthread_mutex_unlock(&e->mu);
            break;
        }
        pthread_mutex_unlock(&e->mu);
        ol_sengine_control(e);
        ol_sengine_round(e);
    }
    ol_sengine_wake(e);
    return NULL;
}

/* ------------------------------------------------------------------------- */
/* Engine                                                                     */
/* ------------------------------------------------------------------------- */

static void *ol_stream_reap_main(void *arg)
{
    struct ol_stream_engine *e = arg;
    pthread_mutex_lock(&e->mu);
    while (!e->stopping || e->q_count != 0 || e->done_count != 0 || e->unacked != 0) {
#ifdef OL_TEST_PROBES
        if (e->stopping && e->done_count > 0 && e->q_count == 0) {
            pthread_mutex_unlock(&e->mu);
            ol_test_exit_barrier_pause(e, OL_TEST_STREAM_JOIN_WAITING_RECORD);
            pthread_mutex_lock(&e->mu);
            if (e->done_count == 0 && e->unacked == 0) { continue; }
        }
#endif
        pthread_cond_wait(&e->cv, &e->mu);
    }
    e->stage = OL_STREAM_EXIT_QUIESCENT;
    pthread_mutex_unlock(&e->mu);
#ifdef OL_TEST_PROBES
    ol_test_exit_barrier_pause(e, OL_TEST_STREAM_BEFORE_JOIN);
#endif
    int err = pthread_join(e->thread, NULL);
#ifdef OL_TEST_PROBES
    if (err == 0) { ol_strace(3, "engine joined"); }
#endif
    pthread_mutex_lock(&e->mu);
    if (err == 0) { e->stage = OL_STREAM_EXIT_JOINED; }
    atomic_store_explicit(&e->exit->join_outcome, err == 0 ? 1 : -err, memory_order_release);
    if (err == 0) {
        while (!e->exit_acked) { pthread_cond_wait(&e->cv, &e->mu); }
        free(e->exit);
        e->exit = NULL;
        e->stage = OL_STREAM_EXIT_DESTROYABLE;
#ifdef OL_TEST_PROBES
        ol_strace(3, "exit control retired");
#endif
        pthread_cond_broadcast(&e->cv);
    }
    pthread_mutex_unlock(&e->mu);
    /* The native manager has returned its last control reference. */
    return NULL;
}

static int ol_sengine_start_reaper(struct ol_stream_engine *e)
{
    pthread_attr_t attrs;
    pthread_t reaper;
    int rc = pthread_attr_init(&attrs);
    if (rc == 0) {
        rc = pthread_attr_setdetachstate(&attrs, PTHREAD_CREATE_DETACHED);
        if (rc == 0) { rc = pthread_create(&reaper, &attrs, ol_stream_reap_main, e); }
        pthread_attr_destroy(&attrs);
    }
    return rc;
}

static void *ol_sengine_new(int64_t data_capacity, int bridged)
{
    struct ol_stream_engine *e;

    if (data_capacity <= 0 || data_capacity > INT_MAX - 2) {
        errno = EINVAL;
        return NULL;
    }

    e = calloc(1, sizeof(*e));
    if (e == NULL) {
        return NULL;
    }
    if (pthread_mutex_init(&e->mu, NULL) != 0) {
        free(e);
        errno = ENOMEM;
        return NULL;
    }
    pthread_condattr_t attr;
    int status = pthread_condattr_init(&attr);
    if (status == 0) {
        status = pthread_condattr_setclock(&attr, CLOCK_MONOTONIC);
        if (status == 0) {
            status = pthread_cond_init(&e->cv, &attr);
        }
        pthread_condattr_destroy(&attr);
    }
    if (status != 0) {
        pthread_mutex_destroy(&e->mu);
        free(e);
        errno = status;
        return NULL;
    }
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, e->wake_pipe) != 0) {
        pthread_cond_destroy(&e->cv);
        pthread_mutex_destroy(&e->mu);
        free(e);
        return NULL;
    }
    for (int i = 0; i < 2; i++) {
        int flags = fcntl(e->wake_pipe[i], F_GETFD, 0);

        (void)fcntl(e->wake_pipe[i], F_SETFD, flags | FD_CLOEXEC);
        flags = fcntl(e->wake_pipe[i], F_GETFL, 0);
        (void)fcntl(e->wake_pipe[i], F_SETFL, flags | O_NONBLOCK);
    }
    e->listener_fd = bridged ? ol_notify_listener(e->notify_token, &e->notify_port) : -1;
    e->notify_fd = -1;
    e->data_capacity = (int)data_capacity;
    e->poll_fds = calloc((size_t)e->data_capacity + 2, sizeof(*e->poll_fds));
    e->poll_requests = calloc((size_t)e->data_capacity, sizeof(*e->poll_requests));
    e->exit = calloc(1, sizeof(*e->exit));
    if (bridged && e->listener_fd < 0) {
        status = -e->listener_fd;
    } else if (e->poll_fds == NULL || e->poll_requests == NULL || e->exit == NULL) {
        status = ENOMEM;
    } else {
        atomic_init(&e->exit->join_outcome, 0);
        status = pthread_create(&e->thread, NULL, ol_stream_poll_main, e);
        if (status == 0) {
            status = ol_sengine_start_reaper(e);
            if (status != 0) {
                /* Startup rollback: never published and no business work. */
                (void)ol_stream_engine_request_shutdown(e);
                pthread_join(e->thread, NULL);
            }
        }
    }
    if (status != 0) {
        if (e->listener_fd >= 0) {
            close(e->listener_fd);
        }
        close(e->wake_pipe[0]);
        close(e->wake_pipe[1]);
        pthread_cond_destroy(&e->cv);
        pthread_mutex_destroy(&e->mu);
        free(e->exit);
        ol_sengine_free_storage(e);
        errno = status;
        return NULL;
    }
#ifdef OL_TEST_PROBES
    ol_strace(3, "engine poll started wake-read=%d wake-write=%d", e->wake_pipe[0], e->wake_pipe[1]);
#endif
    return e;
}

void *ol_stream_engine_new(int64_t data_capacity) { return ol_sengine_new(data_capacity, 1); }

#ifdef OL_TEST_PROBES
/* Raw C queue probes own their drains; managed qualification always bridges. */
void *ol_test_stream_engine_new(int64_t data_capacity) { return ol_sengine_new(data_capacity, 0); }
#endif

int ol_stream_engine_port(void *engine) { return ((struct ol_stream_engine *)engine)->notify_port; }

int ol_stream_engine_token(void *engine, int index)
{
    if (index < 0 || index >= OL_TOKEN_BYTES) {
        return -EINVAL;
    }
    return ((struct ol_stream_engine *)engine)->notify_token[index];
}

/*
 * Checked adoption. Every failure reports its own cause through *error, so the
 * managed layer never has to read a later errno or invent a class:
 *   -EINVAL  NULL engine, negative descriptor, or a socket whose SO_LINGER
 *            would make close wait for the peer;
 *   -EBADF   F_GETFL failed: the descriptor itself is not usable;
 *   any errno observed for the remaining socket/flag calls;
 *   -ENOMEM  provisional storage refused;
 *   -rc      a pthread primitive returned rc.
 */
static void *ol_stream_from_fd_profile(void *engine, int fd, int require_tcp, int32_t *error);

void *ol_stream_from_fd_tcp(void *engine, int fd, int32_t *error)
{
    return ol_stream_from_fd_profile(engine, fd, 1 /* exact Internet TCP profile */, error);
}

void *ol_stream_from_fd(void *engine, int fd, int32_t *error)
{
    return ol_stream_from_fd_profile(engine, fd, 0, error);
}

/*
 * `require_tcp` is a profile requirement, not a hint: when set, the socket
 * identity must be IPv4/IPv6 + SOCK_STREAM + IPPROTO_TCP or the adoption is
 * refused with EINVAL before any storage or flag change.
 */
static void *ol_stream_from_fd_profile(void *engine, int fd, int require_tcp, int32_t *error)
{
    struct ol_stream_engine *e = engine;
    struct ol_stream *s;
    int type = 0;
    int domain = 0;
    int protocol = 0;
    socklen_t length;
    int flags;
    int rc;

    if (error != NULL) {
        *error = 0;
    }
    if (e == NULL || fd < 0) {
        goto fail_einval;
    }
    flags = fcntl(fd, F_GETFL, 0);
    if (flags < 0) {
        goto fail_errno;
    }
    length = sizeof(type);
    const int is_socket = getsockopt(fd, SOL_SOCKET, SO_TYPE, &type, &length) == 0;
    if (is_socket) {
        struct linger linger;

        length = sizeof(linger);
        if (getsockopt(fd, SOL_SOCKET, SO_LINGER, &linger, &length) != 0) {
            goto fail_errno;
        }
        if (linger.l_onoff && linger.l_linger != 0) {
            goto fail_einval; /* close must not wait for the peer */
        }
    }
    /*
     * An exact profile is read from the socket identity only. SO_ERROR is not
     * consumed here: a connection attempt that has not resolved yet must still
     * report its own failure to the acquisition that started it.
     */
    if (require_tcp) {
        /* Not a socket at all is a profile mismatch, not a syscall failure. */
        if (!is_socket) {
            goto fail_einval;
        }
        length = sizeof(domain);
        if (getsockopt(fd, SOL_SOCKET, SO_DOMAIN, &domain, &length) != 0) {
            goto fail_errno;
        }
        length = sizeof(protocol);
        if (getsockopt(fd, SOL_SOCKET, SO_PROTOCOL, &protocol, &length) != 0) {
            goto fail_errno;
        }
        if ((domain != AF_INET && domain != AF_INET6) || type != SOCK_STREAM || protocol != IPPROTO_TCP) {
            goto fail_einval;
        }
    }
    s = calloc(1, sizeof(*s));
    if (s == NULL) {
        goto fail_enomem;
    }
    rc = pthread_mutex_init(&s->mu, NULL);
    if (rc != 0) {
        free(s);
        goto fail_rc;
    }
    s->close_request = ol_sreq_allocate(sizeof(*s->close_request));
    if (s->close_request == NULL) {
        /* The allocator's own refusal is the cause; keep it verbatim. */
        const int cause = errno;
        if (error != NULL) {
            *error = -cause;
        }
        errno = cause;
        pthread_mutex_destroy(&s->mu);
        free(s);
        return NULL;
    }
    /* Do not change the caller's flags until provisional storage exists. */
    if ((flags & O_NONBLOCK) == 0 && fcntl(fd, F_SETFL, flags | O_NONBLOCK) < 0) {
        const int cause = errno;
        if (error != NULL) {
            *error = -cause;
        }
        errno = cause;
        ol_sreq_destroy(s->close_request);
        pthread_mutex_destroy(&s->mu);
        free(s);
        return NULL;
    }
    s->engine = e;
    s->fd = fd;
    s->poll_index = -1;
    s->original_flags = flags;
    s->released_fd = -1;
    s->refs = 1;
    s->is_socket = is_socket;
    s->tcp_profile = is_socket && type == SOCK_STREAM &&
        (domain == AF_INET || domain == AF_INET6) && protocol == IPPROTO_TCP;
#ifdef OL_TEST_PROBES
    s->test_last_ack_key = -1;
    s->test_live_read_key = -1;
    s->test_replay_key = -1;
    ol_test_stream_register(s);
    pthread_mutex_lock(&g_stream_test_records_mu);
    g_stream_test_live_read_fd = fd;
    g_stream_test_live_read_key = -1;
    pthread_mutex_unlock(&g_stream_test_records_mu);
#endif
#ifdef OL_TEST_PROBES
    ol_strace(3, "endpoint prepared fd=%d", fd);
#endif
    return s;

fail_einval:
    if (error != NULL) {
        *error = -EINVAL;
    }
    errno = EINVAL;
    return NULL;
fail_errno:
    /* errno already holds the real cause and stays set for a NULL out. */
    if (error != NULL) {
        *error = -errno;
    }
    return NULL;
fail_enomem:
    if (error != NULL) {
        *error = -ENOMEM;
    }
    errno = ENOMEM;
    return NULL;
fail_rc:
    if (error != NULL) {
        *error = -rc;
    }
    errno = rc;
    return NULL;
}


/*
 * Drops the handle reference. The object survives until every request that was
 * created against it has been acked, so a close that runs first cannot free the
 * descriptor state out from under a request that is still retiring.
 */
int ol_stream_release(void *stream)
{
    struct ol_stream *s = stream;
    int refs;
    int status = 0;

    if (s == NULL) {
        return 0;
    }
    pthread_mutex_lock(&s->mu);
    s->closing = 1;
    if (s->refs > 0) { s->refs--; }
    refs = s->refs;
    if (refs == 0 && s->fd >= 0 && (s->original_flags & O_NONBLOCK) == 0 &&
        fcntl(s->fd, F_SETFL, s->original_flags) < 0) {
        status = -errno;
    }
#ifdef OL_TEST_PROBES
    if (refs == 0 && s->fd >= 0) {
        ol_strace(3, "endpoint detach caller-fd=%d status=%d", s->fd, status);
    }
#endif
    pthread_mutex_unlock(&s->mu);
    if (refs != 0) {
        /* Requests still hold it; each ack drops one and the last frees it. */
        return -EBUSY;
    }
    ol_stream_destroy(s);
    return status;
}

int ol_stream_shutdown_result(void *stream)
{
    struct ol_stream *s = stream;
    int status;

    if (s == NULL) {
        return -EINVAL;
    }
    pthread_mutex_lock(&s->mu);
    status = s->shutdown_status;
    pthread_mutex_unlock(&s->mu);
    return status;
}

int64_t ol_stream_released_fd(void *stream)
{
    struct ol_stream *s = stream;
    int64_t released;

    if (s == NULL) {
        return -1;
    }
    pthread_mutex_lock(&s->mu);
    released = s->released_fd;
    pthread_mutex_unlock(&s->mu);
    return released;
}

int ol_stream_exit_stage(void *engine)
{
    struct ol_stream_engine *e = engine;
    int stage;

    if (e == NULL) {
        return OL_STREAM_EXIT_RUNNING;
    }
    pthread_mutex_lock(&e->mu);
    stage = e->stage;
    pthread_mutex_unlock(&e->mu);
    return stage;
}

int ol_stream_quiescent(void *engine)
{
    struct ol_stream_engine *e = engine;
    int ready;

    if (e == NULL) {
        return 0;
    }
    /*
     * A predicate, not a transition: a caller may observe a quiet instant and
     * then submit again, so latching a monotonic stage here would report
     * QUIESCENT for an engine that is busy. The stage is published by `stop`,
     * which is the point where the engine has actually stopped admitting.
     */
    pthread_mutex_lock(&e->mu);
    ready = (e->q_count == 0 && e->done_count == 0 && e->unacked == 0);
    pthread_mutex_unlock(&e->mu);
    return ready;
}

void *ol_stream_engine_request_shutdown(void *engine)
{
    struct ol_stream_engine *e = engine;
    pthread_mutex_lock(&e->mu);
    if (!e->stopping) {
        e->stopping = 1;
        (void)ol_sengine_wake_locked(e);
        pthread_cond_broadcast(&e->cv);
    }
    void *exit_control = e->exit;
    pthread_mutex_unlock(&e->mu);
    return exit_control;
}

int ol_stream_exit_outcome(void *exit_control)
{
    struct ol_stream_exit *state = exit_control;
    return atomic_load_explicit(&state->join_outcome, memory_order_acquire);
}

int ol_stream_ack_exit(void *engine)
{
    struct ol_stream_engine *e = engine;
    pthread_mutex_lock(&e->mu);
    if (e->stage != OL_STREAM_EXIT_JOINED || e->exit_acked ||
        e->q_count != 0 || e->done_count != 0 || e->unacked != 0 || e->refs != 0) {
        pthread_mutex_unlock(&e->mu);
        return -EBUSY;
    }
    e->exit_acked = 1;
#ifdef OL_TEST_PROBES
    ol_strace(3, "exit confirmation acknowledged");
#endif
    pthread_cond_broadcast(&e->cv);
    pthread_mutex_unlock(&e->mu);
    return 0;
}

#ifdef OL_TEST_PROBES
int ol_stream_engine_joined(void *engine)
{
    return engine != NULL && ol_stream_exit_stage(engine) >= OL_STREAM_EXIT_JOINED;
}

int ol_stream_engine_stop(void *engine)
{
    if (engine == NULL) { return 0; }
    void *exit_control = ol_stream_engine_request_shutdown(engine);
    int outcome;
    while ((outcome = ol_stream_exit_outcome(exit_control)) == 0) { usleep(1000); }
    return outcome == 1 ? 0 : outcome;
}
#endif

int ol_stream_engine_ready_to_release(void *engine)
{
    struct ol_stream_engine *e = engine;
    int ready;

    if (e == NULL) {
        return 0;
    }
    /* Observing join alone does not acknowledge a record or a control ref. */
    pthread_mutex_lock(&e->mu);
    ready = e->stage >= OL_STREAM_EXIT_DESTROYABLE && e->refs == 0;
    pthread_mutex_unlock(&e->mu);
    return ready;
}

int ol_stream_engine_release(void *engine)
{
    struct ol_stream_engine *e = engine;

    if (e == NULL) {
        return 0;
    }
    pthread_mutex_lock(&e->mu);
    /* Lock out new raw calls before closing descriptor numbers. */
    if (e->stage < OL_STREAM_EXIT_DESTROYABLE || e->refs != 0 ||
        e->done_count != 0 || e->unacked != 0) {
        pthread_mutex_unlock(&e->mu);
        return -EBUSY;
    }
    if (e->closed) {
        pthread_mutex_unlock(&e->mu);
        return 0;
    }
#ifdef OL_TEST_PROBES
    int wake_read = e->wake_pipe[0];
    int wake_write = e->wake_pipe[1];
#endif
    /* The read end may already be gone: the wake-break fixture closes it. */
    if (e->wake_pipe[0] >= 0) {
        close(e->wake_pipe[0]);
        e->wake_pipe[0] = -1;
    }
    if (e->wake_pipe[1] >= 0) {
        close(e->wake_pipe[1]);
        e->wake_pipe[1] = -1;
    }
    if (e->notify_fd >= 0) {
        close(e->notify_fd);
        e->notify_fd = -1;
    }
#ifdef OL_TEST_PROBES
    if (g_stream_trace >= 3 && wake_read >= 0 && wake_write >= 0) {
        ol_strace(3, "wake retired read=%d open=%d write=%d open=%d",
                  wake_read, ol_test_fd_is_open(wake_read), wake_write, ol_test_fd_is_open(wake_write));
    }
#endif
    /* The handle and independent join outcome live until explicit destroy. */
    e->closed = 1;
    pthread_mutex_unlock(&e->mu);
    return 0;
}

int ol_stream_engine_destroy(void *engine)
{
    struct ol_stream_engine *e = engine;
    int closed;
    int refs;

    if (e == NULL) {
        return 0;
    }
    pthread_mutex_lock(&e->mu);
    closed = e->closed;
    refs = e->refs;
    pthread_mutex_unlock(&e->mu);
    /*
     * Destroy is the caller's promise that no other thread can still reach this
     * pointer. It still refuses while a call is in flight, so a caller that
     * breaks that promise gets an error instead of a use-after-free.
     */
    if (!closed || refs != 0) {
        return -EBUSY;
    }
    pthread_cond_destroy(&e->cv);
    pthread_mutex_destroy(&e->mu);
    ol_sengine_free_storage(e);
#ifdef OL_TEST_PROBES
    ol_strace(3, "engine destroyed");
#endif
    return 0;
}

#ifdef OL_TEST_PROBES
int ol_test_stream_ack_exit_and_wait(void *engine)
{
    struct ol_stream_engine *e = engine;
    int rc = ol_stream_ack_exit(engine);
    if (rc != 0) { return rc; }
    pthread_mutex_lock(&e->mu);
    while (e->stage != OL_STREAM_EXIT_DESTROYABLE) { pthread_cond_wait(&e->cv, &e->mu); }
    pthread_mutex_unlock(&e->mu);
    return 0;
}

/*
 * Stop, confirm, release. The confirmation is performed here rather than left
 * to the caller: this entry has always meant "run the whole handshake", and a
 * caller that wants to observe the stages calls the three steps itself.
 */
int ol_stream_engine_free(void *engine)
{
    int rc = ol_stream_engine_stop(engine);

    if (rc != 0) {
        return rc;
    }
    rc = ol_test_stream_ack_exit_and_wait(engine);
    if (rc != 0) { return rc; }
    rc = ol_stream_engine_release(engine);
    if (rc != 0) {
        return rc;
    }
    return ol_stream_engine_destroy(engine);
}
#endif

/* ------------------------------------------------------------------------- */
/* Fixture TCP helpers (instrumented builds only)                             */
/* ------------------------------------------------------------------------- */

#ifdef OL_TEST_PROBES
int ol_test_tcp_listen(int *out_port)
{
    struct sockaddr_in address;
    socklen_t length = sizeof(address);
    int fd;
    int one = 1;

    if (out_port == NULL) {
        return -1;
    }
    fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) {
        return -1;
    }
    (void)setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
    memset(&address, 0, sizeof(address));
    address.sin_family = AF_INET;
    address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    address.sin_port = 0;
    if (bind(fd, (struct sockaddr *)&address, sizeof(address)) != 0) {
        close(fd);
        return -1;
    }
    if (listen(fd, 1) != 0) {
        close(fd);
        return -1;
    }
    if (getsockname(fd, (struct sockaddr *)&address, &length) != 0) {
        close(fd);
        return -1;
    }
    *out_port = (int)ntohs(address.sin_port);
    return fd;
}

int ol_test_tcp_accept(int listen_fd)
{
    int fd;

    do {
        fd = accept(listen_fd, NULL, NULL);
    } while (fd < 0 && errno == EINTR);
    if (fd < 0) {
        return -1;
    }
    (void)fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) | O_NONBLOCK);
    return fd;
}

int ol_test_pipe(int fds[2])
{
    int raw[2];

    if (fds == NULL) {
        return -EINVAL;
    }
    if (pipe2(raw, O_CLOEXEC | O_NONBLOCK) != 0) {
        return -errno;
    }
    fds[0] = raw[0];
    fds[1] = raw[1];
    return 0;
}

int ol_test_pipe_buf(void) { return PIPE_BUF; }

int ol_test_pipe_one_block(int fd)
{
    return fcntl(fd, F_SETPIPE_SZ, PIPE_BUF);
}

int ol_test_stream_saturate_wake(void *engine)
{
    struct ol_stream_engine *e = engine;
    const uint8_t hint = 1;
    int count = 0;
    int result = -ENOBUFS;

    pthread_mutex_lock(&e->mu);
    while (count < (1 << 20)) {
        if (send(e->wake_pipe[1], &hint, 1, MSG_NOSIGNAL) == 1) {
            count++;
        } else if (errno != EINTR) {
            result = errno == EAGAIN ? count : -errno;
            break;
        }
    }
    pthread_mutex_unlock(&e->mu);
    return result;
}

int ol_test_break_wake(void *engine)
{
    struct ol_stream_engine *e = engine;
    int write_fd;

    if (e == NULL) {
        return -EINVAL;
    }
    /*
     * Only the write end goes away. Closing the read end as well would race the
     * poll thread, which reads `wake_pipe[0]` outside the engine lock: the
     * descriptor could be closed while `poll` still holds the number. Removing
     * the writer is enough to make every wake fail deterministically, and the
     * reader stays valid until `release`, where nothing else can be polling it.
     */
    pthread_mutex_lock(&e->mu);
    write_fd = e->wake_pipe[1];
    e->wake_pipe[1] = -1;
    pthread_mutex_unlock(&e->mu);
    if (write_fd < 0) {
        return -EALREADY;
    }
    close(write_fd);
    return 0;
}

int ol_test_notify_broken(void *engine)
{
    struct ol_stream_engine *e = engine;
    int broken;

    if (e == NULL) {
        return -EINVAL;
    }
    pthread_mutex_lock(&e->mu);
    broken = e->exit->notify_error != 0;
    pthread_mutex_unlock(&e->mu);
    return broken;
}

int ol_test_stream_wait_queue(void *engine, int queued, int broken, int timeout_ms)
{
    struct ol_stream_engine *e = engine;
    struct timespec until;
    if (e == NULL || queued < 0 || timeout_ms < 0) {
        return -EINVAL;
    }
    if (clock_gettime(CLOCK_MONOTONIC, &until) != 0) {
        return -errno;
    }
    until.tv_sec += timeout_ms / 1000;
    until.tv_nsec += (long)(timeout_ms % 1000) * 1000000L;
    if (until.tv_nsec >= 1000000000L) {
        until.tv_sec++;
        until.tv_nsec -= 1000000000L;
    }
    int rc = 0;
    pthread_mutex_lock(&e->mu);
    while ((e->done_count < queued || (broken && !e->exit->notify_error)) && rc == 0) {
        rc = pthread_cond_timedwait(&e->cv, &e->mu, &until);
    }
    int ready = e->done_count >= queued && (!broken || e->exit->notify_error);
    pthread_mutex_unlock(&e->mu);
    return rc == ETIMEDOUT || rc == 0 ? ready : -rc;
}

int ol_test_stream_fd_kind(int fd)
{
    struct stat info;
    int family;
    int protocol;
    socklen_t length;

    if (fstat(fd, &info) != 0) {
        return -errno;
    }
    if (S_ISFIFO(info.st_mode)) {
        return 1;
    }
    if (!S_ISSOCK(info.st_mode)) {
        return 0;
    }
    length = sizeof(family);
    if (getsockopt(fd, SOL_SOCKET, SO_DOMAIN, &family, &length) != 0) {
        return -errno;
    }
    length = sizeof(protocol);
    if (getsockopt(fd, SOL_SOCKET, SO_PROTOCOL, &protocol, &length) != 0) {
        return -errno;
    }
    return (family == AF_INET || family == AF_INET6) && protocol == IPPROTO_TCP ? 2 : 0;
}

int ol_test_fd_is_open(int fd)
{
    if (fd < 0) {
        return -EINVAL;
    }
    if (fcntl(fd, F_GETFD) >= 0) {
        return 1;
    }
    return errno == EBADF ? 0 : -errno;
}

int ol_test_stream_status_flags(int fd, int make_blocking)
{
    const int flags = fcntl(fd, F_GETFL, 0);
    if (flags < 0) {
        return -errno;
    }
    if (!make_blocking) {
        return flags;
    }
    if (fcntl(fd, F_SETFL, flags & ~O_NONBLOCK) < 0) {
        return -errno;
    }
    const int updated = fcntl(fd, F_GETFL, 0);
    return updated < 0 ? -errno : updated;
}
#endif /* OL_TEST_PROBES */
