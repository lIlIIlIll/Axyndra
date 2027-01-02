/*
 * Oros Linux native system resolver - implementation.
 *
 * One engine owns a fixed private worker pool and a completion channel. A
 * worker copies nothing from the caller: the request's host bytes were copied
 * in by ol_resolver_request_host() before submission, and no managed address is
 * ever consulted afterwards.
 *
 * Arbitration mirrors ol_network: a permit (the claim) is taken under the
 * request's own mutex immediately before the `getaddrinfo` call, and stop and
 * result are sealed under that same mutex. A stop that latches before the claim
 * therefore performs no system call at all, while one that latches after the
 * call discards the addresses it produced and preserves the stop class.
 */

#define _GNU_SOURCE

#include "ol_resolver_internal.h"

#include <errno.h>
#include <netdb.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>


static _Atomic int g_resolver_trace;
#ifdef OL_TEST_PROBES
static _Atomic int test_break_next_hint;
static _Atomic int64_t test_completed_destroys;
int64_t ol_resolver_test_completed_destroys(void) { return atomic_load(&test_completed_destroys); }

void ol_resolver_test_break_next_hint(void) { atomic_store(&test_break_next_hint, 1); }
#endif

void ol_resolver_trace_set(int level) { g_resolver_trace = level; }

static void ol_rtrace(int level, const char *fmt, ...)
{
    va_list ap;

    if (g_resolver_trace < level) {
        return;
    }
    flockfile(stderr);
    fputs("[olresolver] ", stderr);
    va_start(ap, fmt);
    vfprintf(stderr, fmt, ap);
    va_end(ap);
    fputc('\n', stderr);
    funlockfile(stderr);
}

/* ------------------------------------------------------------------------- */
/* Helpers                                                                   */
/* ------------------------------------------------------------------------- */


static int ol_resolver_make_channel(int fds[2])
{
    if (socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC | SOCK_NONBLOCK, 0, fds) != 0) {
        return -errno;
    }
    return 0;
}

static void ol_resolver_latch_fault_locked(struct ol_resolver_engine *e, int error)
{
    if (error == 0 || e->fault != 0) {
        return;
    }
    e->fault = error;
    e->stopping = 1;
    ol_rtrace(3, "channel fault errno=%d", error);
    if (e->out[1] >= 0) {
        (void)shutdown(e->out[1], SHUT_WR);
    }
    pthread_cond_broadcast(&e->cv);
}

static int ol_resolver_write_hint_locked(struct ol_resolver_engine *e, int fd)
{
    const uint8_t hint = 1;
    ssize_t n;

    if (fd < 0) {
        ol_resolver_latch_fault_locked(e, EBADF);
        return -EBADF;
    }
#ifdef OL_TEST_PROBES
    if (atomic_exchange(&test_break_next_hint, 0)) { (void)shutdown(fd, SHUT_WR); }
#endif
    do {
        n = send(fd, &hint, 1, MSG_NOSIGNAL | MSG_DONTWAIT);
    } while (n < 0 && errno == EINTR);
    if (n == 1) {
        return 0;
    }
    {
        const int error = n == 0 ? EPIPE : errno;

        if (error == EAGAIN || error == EWOULDBLOCK) {
            return 0;
        }
        ol_resolver_latch_fault_locked(e, error);
        return -error;
    }
}

static void ol_resolver_arm_locked(struct ol_resolver_engine *e)
{
    if (e->armed) {
        return;
    }
    e->armed = 1;
    if (e->out[1] < 0) {
        return;
    }
    (void)ol_resolver_write_hint_locked(e, e->out[1]);
}



uint64_t ol_resolver_work_snapshot(void *engine)
{
    struct ol_resolver_engine *e = engine;

    if (e == NULL) {
        return UINT64_MAX;
    }
    return atomic_load_explicit(&e->work_snapshot, memory_order_acquire);
}

/* Only the worker that dequeued the request can publish it. */
static void ol_resolver_post(struct ol_resolver_engine *e, struct ol_resolver_request *r)
{
    pthread_mutex_lock(&e->mu);
    if (e->done_tail == NULL) {
        e->done_head = r;
    } else {
        e->done_tail->q_next = r;
    }
    e->done_tail = r;
    e->done_count++;
    e->running--;
    ol_resolver_publish_work_locked(e);
    ol_resolver_arm_locked(e);
    pthread_cond_broadcast(&e->cv);
    pthread_mutex_unlock(&e->mu);
}

/*
 * Decides a request the worker holds. A latched stop wins the class and the
 * address list is dropped; otherwise the real lookup result is published.
 */
static void ol_resolver_seal(struct ol_resolver_request *r, int status, int native, int64_t count, int system_errno)
{
    struct ol_resolver_engine *e = r->engine;

    pthread_mutex_lock(&r->mu);
    if (r->decided) {
        pthread_mutex_unlock(&r->mu);
        return;
    }
    if (r->stop_code != 0) {
        status = r->stop_code;
        count = 0;
    }
    r->status = status;
    r->native = native;
    r->system_errno = system_errno;
    r->count = count;
    r->claimed = 0;
    r->decided = 1;
    pthread_mutex_unlock(&r->mu);
    ol_resolver_post(e, r);
}

static void ol_resolver_seal_closed(struct ol_resolver_request *r)
{
    ol_resolver_seal(r, OL_RESOLVER_CLOSED, 0, 0, 0);
}

/* ------------------------------------------------------------------------- */
/* Lookup                                                                    */
/* ------------------------------------------------------------------------- */

#ifdef OL_TEST_PROBES
static int64_t ol_resolver_lookup_calls;
int64_t ol_resolver_test_lookup_calls(void) { return __atomic_load_n(&ol_resolver_lookup_calls, __ATOMIC_RELAXED); }
#endif

static int ol_resolver_decode_address(const struct addrinfo *ai, struct ol_resolver_addr *dst)
{
    if (ai->ai_addr == NULL) { return 0; }
    if (ai->ai_family == AF_INET && ai->ai_addrlen >= (socklen_t)sizeof(struct sockaddr_in)) {
        const struct sockaddr_in *sa = (const struct sockaddr_in *)ai->ai_addr;

        dst->family = OL_RESOLVER_FAMILY_INET;
        dst->port = (int)ntohs(sa->sin_port);
        dst->scope_id = 0;
        memcpy(dst->octets, &sa->sin_addr, 4);
    } else if (ai->ai_family == AF_INET6 && ai->ai_addrlen >= (socklen_t)sizeof(struct sockaddr_in6)) {
        const struct sockaddr_in6 *sa = (const struct sockaddr_in6 *)ai->ai_addr;

        dst->family = OL_RESOLVER_FAMILY_INET6;
        dst->port = (int)ntohs(sa->sin6_port);
        dst->scope_id = (int32_t)sa->sin6_scope_id;
        memcpy(dst->octets, &sa->sin6_addr, 16);
    } else {
        return 0;
    }
    return 1;
}

static int ol_resolver_same_address(const struct ol_resolver_addr *left, const struct ol_resolver_addr *right)
{
    return left->family == right->family && left->port == right->port && left->scope_id == right->scope_id &&
        memcmp(left->octets, right->octets, left->family == OL_RESOLVER_FAMILY_INET ? 4 : 16) == 0;
}

/* The worker alone fills the bounded list before it publishes the record. */
static void ol_resolver_record(struct ol_resolver_request *r, const struct addrinfo *ai, int64_t *kept)
{
    if (r->lookup_family != AF_UNSPEC && ai->ai_family != r->lookup_family) { return; }
    struct ol_resolver_addr decoded = {0};
    if (!ol_resolver_decode_address(ai, &decoded)) { return; }
    for (int64_t index = 0; index < *kept; ++index) {
        if (ol_resolver_same_address(&decoded, &r->addresses[index])) {
            ++r->duplicates;
            return;
        }
    }
    r->addresses[(*kept)++] = decoded;
}

#ifdef OL_TEST_PROBES
static void ol_resolver_test_claim_wait(struct ol_resolver_engine *e)
{
    pthread_mutex_lock(&e->mu);
    if (e->test_claim_armed) {
        e->test_claim_armed = 0;
        e->test_claim_reached = 1;
        pthread_cond_broadcast(&e->cv);
        while (!e->test_claim_release) {
            pthread_cond_wait(&e->cv, &e->mu);
        }
    }
    pthread_mutex_unlock(&e->mu);
}

static void ol_resolver_test_result_wait(struct ol_resolver_engine *e, struct ol_resolver_request *r)
{
    pthread_mutex_lock(&e->mu);
    if (r->test_result_armed) {
        r->test_result_armed = 0;
        r->test_result_reached = 1;
        pthread_cond_broadcast(&e->cv);
        while (!r->test_result_release) {
            pthread_cond_wait(&e->cv, &e->mu);
        }
    }
    pthread_mutex_unlock(&e->mu);
}
#endif

/* One claim plus one lookup plus one decision; the worker owns r meanwhile. */
static void ol_resolver_work(struct ol_resolver_request *r, int stopping)
{
    struct ol_resolver_engine *e = r->engine;
    struct addrinfo hints;
    struct addrinfo *result = NULL;
    char service[8];
    int rc;
    int64_t kept = 0;
    int claimed = 0;

    /*
     * Engine stop decides unclaimed work without a call. The `stopping` sample
     * from the pop may be stale: a worker can be parked before its claim while
     * admission is fenced, so the monotone engine flag is re-read at the claim
     * point. A claim already taken keeps its one system call.
     */
    if (stopping) {
        ol_resolver_seal_closed(r);
        return;
    }
#ifdef OL_TEST_PROBES
    ol_resolver_test_claim_wait(e);
#endif
    pthread_mutex_lock(&e->mu);
    pthread_mutex_lock(&r->mu);
    if (e->stopping) {
        pthread_mutex_unlock(&r->mu);
        pthread_mutex_unlock(&e->mu);
        ol_resolver_seal_closed(r);
        return;
    }
    if (!r->decided && !r->claimed && r->stop_code == 0) {
        r->claimed = 1;
        claimed = 1;
    }
    pthread_mutex_unlock(&r->mu);
    pthread_mutex_unlock(&e->mu);
    if (!claimed) {
        /* seal samples the original stop code under the request mutex. */
        ol_resolver_seal_closed(r);
        return;
    }
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = r->lookup_family;
    hints.ai_socktype = SOCK_STREAM;
    (void)snprintf(service, sizeof(service), "%d", r->port);
#ifdef OL_TEST_PROBES
    __atomic_add_fetch(&ol_resolver_lookup_calls, 1, __ATOMIC_RELAXED);
#endif
    rc = getaddrinfo(r->host, service, &hints, &result);
    int system_errno = rc == EAI_SYSTEM ? errno : 0;
#ifdef OL_TEST_PROBES
    ol_resolver_test_result_wait(e, r);
#endif
    if (rc == 0) {
        for (const struct addrinfo *ai = result; ai != NULL && kept < r->max_addresses; ai = ai->ai_next) {
            ol_resolver_record(r, ai, &kept);
        }
    }
    if (result != NULL) {
        freeaddrinfo(result);
    }
    if (rc != 0) {
        ol_resolver_seal(r, OL_RESOLVER_UNRESOLVED, rc, 0, system_errno);
    } else if (kept == 0) {
        /* A successful call with no INET/INET6 answer is still unresolved. */
        ol_resolver_seal(r, OL_RESOLVER_UNRESOLVED, 0, 0, 0);
    } else {
        ol_resolver_seal(r, 0, 0, kept, 0);
    }
}

static void *ol_resolver_worker_main(void *arg);

static void *ol_resolver_reap_main(void *arg);

static void *ol_resolver_worker_main(void *arg)
{
    struct ol_resolver_engine *e = arg;

    for (;;) {
        struct ol_resolver_request *r;
        int stopping;

        pthread_mutex_lock(&e->mu);
        while (!e->stopping && e->q_count == 0) {
            pthread_cond_wait(&e->cv, &e->mu);
        }
        if (e->q_count == 0) {
            pthread_mutex_unlock(&e->mu);
            return NULL;
        }
        r = e->q_head;
        e->q_head = r->q_next;
        if (e->q_head == NULL) {
            e->q_tail = NULL;
        }
        e->q_count--;
        e->running++;
        ol_resolver_publish_work_locked(e);
        r->q_next = NULL;
        stopping = e->stopping;
        pthread_mutex_unlock(&e->mu);
        ol_resolver_work(r, stopping);
    }
}

/* ------------------------------------------------------------------------- */
/* Engine lifetime                                                           */
/* ------------------------------------------------------------------------- */

static void ol_resolver_engine_free(struct ol_resolver_engine *e)
{
    free(e->workers);
    free(e->exit);
    free(e);
}

void *ol_resolver_new(int64_t request_capacity, int64_t worker_count, int32_t address_limit,
                      int32_t *error)
{
    struct ol_resolver_engine *e;
    pthread_attr_t attrs;
    int out[2] = {-1, -1};
    int rc;
    int started = 0;

    if (error != NULL) {
        *error = 0;
    }
    if (request_capacity <= 0 || request_capacity > OL_RESOLVER_MAX_REQUESTS || worker_count <= 0 ||
        worker_count > OL_RESOLVER_MAX_WORKERS || address_limit <= 0 || address_limit > OL_RESOLVER_MAX_ADDR) {
        if (error != NULL) {
            *error = -EINVAL;
        }
        errno = EINVAL;
        return NULL;
    }
    e = calloc(1, sizeof(*e));
    if (e == NULL) {
        if (error != NULL) {
            *error = -ENOMEM;
        }
        errno = ENOMEM;
        return NULL;
    }
    atomic_init(&e->work_snapshot, 0);
    e->request_capacity = request_capacity;
    e->worker_count = (int)worker_count;
    e->address_limit = address_limit;
    e->workers = calloc((size_t)e->worker_count, sizeof(*e->workers));
    e->exit = calloc(1, sizeof(*e->exit));
    if (e->workers == NULL || e->exit == NULL) {
        ol_resolver_engine_free(e);
        if (error != NULL) {
            *error = -ENOMEM;
        }
        errno = ENOMEM;
        return NULL;
    }
    rc = pthread_mutex_init(&e->mu, NULL);
    if (rc != 0) {
        ol_resolver_engine_free(e);
        if (error != NULL) {
            *error = -rc;
        }
        errno = rc;
        return NULL;
    }
    rc = pthread_cond_init(&e->cv, NULL);
    if (rc != 0) {
        pthread_mutex_destroy(&e->mu);
        ol_resolver_engine_free(e);
        if (error != NULL) {
            *error = -rc;
        }
        errno = rc;
        return NULL;
    }
    rc = ol_resolver_make_channel(out);
    if (rc != 0) {
        pthread_cond_destroy(&e->cv);
        pthread_mutex_destroy(&e->mu);
        ol_resolver_engine_free(e);
        if (error != NULL) {
            *error = rc;
        }
        errno = -rc;
        return NULL;
    }
    e->out[0] = out[0];
    e->out[1] = out[1];
    atomic_store_explicit(&e->exit->join_outcome, 0, memory_order_relaxed);

    rc = pthread_attr_init(&attrs);
    if (rc == 0) {
        for (int i = 0; i < e->worker_count; i++) {
            rc = pthread_create(&e->workers[i].thread, &attrs, ol_resolver_worker_main, e);
            if (rc != 0) {
                break;
            }
            started++;
        }
        pthread_attr_destroy(&attrs);
    }
    if (rc != 0 || started != e->worker_count) {
        /*
         * Unwind without a manager: fence admission, wake the live workers and
         * join them here. No caller ever saw this engine.
         */
        pthread_mutex_lock(&e->mu);
        e->stopping = 1;
        pthread_cond_broadcast(&e->cv);
        pthread_mutex_unlock(&e->mu);
        for (int i = 0; i < started; i++) {
            (void)pthread_join(e->workers[i].thread, NULL);
        }
        close(out[0]);
        close(out[1]);
        pthread_cond_destroy(&e->cv);
        pthread_mutex_destroy(&e->mu);
        ol_resolver_engine_free(e);
        if (error != NULL) {
            *error = -(rc != 0 ? rc : EAGAIN);
        }
        errno = rc != 0 ? rc : EAGAIN;
        return NULL;
    }
    /*
     * The manager is detached; it waits for real quiescence, joins every
     * worker and only then publishes the exit outcome the caller polls. If it
     * cannot start, no one else can join this reactor, so unwind here.
     */
    rc = pthread_attr_init(&attrs);
    if (rc == 0) {
        rc = pthread_attr_setdetachstate(&attrs, PTHREAD_CREATE_DETACHED);
        if (rc == 0) {
            pthread_t reaper;

            rc = pthread_create(&reaper, &attrs, ol_resolver_reap_main, e);
        }
        pthread_attr_destroy(&attrs);
    }
    if (rc != 0) {
        pthread_mutex_lock(&e->mu);
        e->stopping = 1;
        pthread_cond_broadcast(&e->cv);
        pthread_mutex_unlock(&e->mu);
        for (int i = 0; i < e->worker_count; i++) {
            (void)pthread_join(e->workers[i].thread, NULL);
        }
        close(out[0]);
        close(out[1]);
        pthread_cond_destroy(&e->cv);
        pthread_mutex_destroy(&e->mu);
        ol_resolver_engine_free(e);
        if (error != NULL) {
            *error = -rc;
        }
        errno = rc;
        return NULL;
    }
    return e;
}

int32_t ol_resolver_take_wake_fd(void *engine)
{
    struct ol_resolver_engine *e = engine;
    int fd;

    if (e == NULL || !ol_resolver_engine_enter(e)) {
        return -EBADF;
    }
    pthread_mutex_lock(&e->mu);
    fd = e->out_taken ? -1 : e->out[0];
    if (fd >= 0) {
        e->out[0] = -1;
        e->out_taken = 1;
    }
    pthread_mutex_unlock(&e->mu);
    ol_resolver_engine_leave(e);
    if (fd < 0) {
        return -EBADF;
    }
    return fd;
}

int64_t ol_resolver_request_overhead(void) { return (int64_t)sizeof(struct ol_resolver_request); }

/* ------------------------------------------------------------------------- */
/* Staging and submission                                                    */
/* ------------------------------------------------------------------------- */

static void *ol_resolver_prepare_refuse(int32_t *error, int code)
{
    if (error != NULL) {
        *error = -code;
    }
    errno = code;
    return NULL;
}

void *ol_resolver_prepare_query(void *engine, int64_t key, int32_t max_addresses, int32_t family, int32_t *error)
{
    struct ol_resolver_engine *e = engine;
    struct ol_resolver_request *r;

    if (error != NULL) {
        *error = 0;
    }
    if (e == NULL || !ol_resolver_engine_enter(e)) {
        return ol_resolver_prepare_refuse(error, EBADF);
    }
    int lookup_family;
    switch (family) {
        case OL_RESOLVER_FAMILY_ANY: lookup_family = AF_UNSPEC; break;
        case OL_RESOLVER_FAMILY_INET: lookup_family = AF_INET; break;
        case OL_RESOLVER_FAMILY_INET6: lookup_family = AF_INET6; break;
        default: lookup_family = -1; break;
    }
    if (max_addresses < 1 || max_addresses > OL_RESOLVER_MAX_ADDR || lookup_family < 0) {
        ol_resolver_engine_leave(e);
        return ol_resolver_prepare_refuse(error, EINVAL);
    }
    pthread_mutex_lock(&e->mu);
    int refusal = 0;
    if (e->stopping || e->closed) {
        refusal = ECANCELED;
    } else if (max_addresses > e->address_limit) {
        refusal = E2BIG;
    } else if (e->live_count >= (int)e->request_capacity) {
        refusal = EBUSY;
    }
    if (refusal == 0) {
        r = calloc(1, sizeof(*r));
        refusal = r == NULL ? ENOMEM : pthread_mutex_init(&r->mu, NULL);
        if (refusal != 0) free(r);
    }
    if (refusal != 0) {
        pthread_mutex_unlock(&e->mu);
        ol_resolver_engine_leave(e);
        return ol_resolver_prepare_refuse(error, refusal);
    }
    r->tag = OL_RESOLVER_TAG_REQUEST;
    r->engine = e;
    r->key = key;
    r->max_addresses = max_addresses;
    r->lookup_family = lookup_family;
    e->live_count++;
    e->handles++;
    ol_resolver_publish_work_locked(e);
    pthread_mutex_unlock(&e->mu);
    ol_resolver_engine_leave(e);
    ol_rtrace(3, "prepared key=%lld max=%d", (long long)key, max_addresses);
    return r;
}


/* ------------------------------------------------------------------------- */
/* Stop and exit handshake                                                   */
/* ------------------------------------------------------------------------- */

void ol_resolver_stop(void *engine)
{
    struct ol_resolver_engine *e = engine;

    if (e == NULL) {
        return;
    }
    pthread_mutex_lock(&e->mu);
    if (!e->stopping) {
        e->stopping = 1;
        ol_resolver_arm_locked(e); /* Wake even an idle dispatcher at the fence. */
    }
    pthread_cond_broadcast(&e->cv);
    pthread_mutex_unlock(&e->mu);
    ol_rtrace(3, "admission fenced");
}

static void *ol_resolver_reap_main(void *arg)
{
    struct ol_resolver_engine *e = arg;
    int rc;

    pthread_mutex_lock(&e->mu);
    while (!e->stopping || e->live_count != 0) {
#ifdef OL_TEST_PROBES
        if (e->stopping) { e->test_manager_held = 1; }
#endif
        pthread_cond_wait(&e->cv, &e->mu);
    }
    e->stage = OL_RESOLVER_EXIT_QUIESCENT;
    pthread_cond_broadcast(&e->cv);
    pthread_mutex_unlock(&e->mu);

    rc = 0;
    for (int i = 0; i < e->worker_count; i++) {
        const int joined = pthread_join(e->workers[i].thread, NULL);

        if (rc == 0 && joined != 0) {
            rc = joined;
        }
    }

    pthread_mutex_lock(&e->mu);
    if (rc == 0) {
        e->stage = OL_RESOLVER_EXIT_JOINED;
    }
    atomic_store_explicit(&e->exit->join_outcome, rc == 0 ? 1 : -rc, memory_order_release);
    if (rc == 0) {
        while (!e->exit_acked) {
            pthread_cond_wait(&e->cv, &e->mu);
        }
        free(e->exit);
        e->exit = NULL;
        e->stage = OL_RESOLVER_EXIT_DESTROYABLE;
        pthread_cond_broadcast(&e->cv);
    }
    pthread_mutex_unlock(&e->mu);
    return NULL;
}

void *ol_resolver_request_shutdown(void *engine)
{
    struct ol_resolver_engine *e = engine;
    void *control;

    if (e == NULL) {
        return NULL;
    }
    ol_resolver_stop(engine);
    pthread_mutex_lock(&e->mu);
    control = e->exit;
    pthread_mutex_unlock(&e->mu);
    return control;
}

int32_t ol_resolver_exit_outcome(void *exit_control)
{
    struct ol_resolver_exit *state = exit_control;

    if (state == NULL) {
        return -EINVAL;
    }
    return atomic_load_explicit(&state->join_outcome, memory_order_acquire);
}

int32_t ol_resolver_exit_stage(void *engine)
{
    struct ol_resolver_engine *e = engine;
    int stage;

    if (e == NULL) {
        return OL_RESOLVER_EXIT_RUNNING;
    }
    pthread_mutex_lock(&e->mu);
    stage = e->stage;
    pthread_mutex_unlock(&e->mu);
    return stage;
}

int32_t ol_resolver_ack_exit(void *engine)
{
    struct ol_resolver_engine *e = engine;

    if (e == NULL) {
        return -EINVAL;
    }
    pthread_mutex_lock(&e->mu);
    if (e->stage != OL_RESOLVER_EXIT_JOINED || e->exit_acked != 0 || e->q_count != 0 ||
        e->done_count != 0 || e->unacked != 0 || e->live_count != 0 || e->handles != 0 ||
        e->refs != 0) {
        pthread_mutex_unlock(&e->mu);
        return -EBUSY;
    }
    e->exit_acked = 1;
    pthread_cond_broadcast(&e->cv);
    pthread_mutex_unlock(&e->mu);
    return 0;
}

int32_t ol_resolver_destroyable(void *engine)
{
    struct ol_resolver_engine *e = engine;
    int ready;

    if (e == NULL) {
        return 0;
    }
    pthread_mutex_lock(&e->mu);
    ready = e->stage >= OL_RESOLVER_EXIT_DESTROYABLE && e->refs == 0 && e->live_count == 0 &&
            e->unacked == 0 && e->handles == 0 && e->q_count == 0 && e->done_count == 0;
    pthread_mutex_unlock(&e->mu);
    return ready;
}

int32_t ol_resolver_destroy(void *engine)
{
    struct ol_resolver_engine *e = engine;
    int out_read;
    int out_write;

    if (e == NULL) {
        return 0;
    }
    pthread_mutex_lock(&e->mu);
    if (e->stage < OL_RESOLVER_EXIT_DESTROYABLE || e->refs != 0 || e->closed ||
        e->live_count != 0 || e->handles != 0) {
        pthread_mutex_unlock(&e->mu);
        return -EBUSY;
    }
    e->closed = 1;
    out_read = e->out[0];
    out_write = e->out[1];
    e->out[0] = -1;
    e->out[1] = -1;
    pthread_mutex_unlock(&e->mu);
    /* A transferred read end belongs to the caller's adoption, not to us. */
    if (out_read >= 0) {
        close(out_read);
    }
    if (out_write >= 0) {
        close(out_write);
    }
    pthread_cond_destroy(&e->cv);
    pthread_mutex_destroy(&e->mu);
    ol_resolver_engine_free(e);
#ifdef OL_TEST_PROBES
    atomic_fetch_add(&test_completed_destroys, 1);
#endif
    return 0;
}

