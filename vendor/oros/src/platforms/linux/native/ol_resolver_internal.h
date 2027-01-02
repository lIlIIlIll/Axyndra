/* Private shared state of the worker and request halves. Both translation
 * units must use the same OL_TEST_PROBES selection. Never expose this layout
 * through the managed ABI. */
#ifndef OROS_LINUX_OL_RESOLVER_INTERNAL_H
#define OROS_LINUX_OL_RESOLVER_INTERNAL_H

#include "ol_resolver.h"
#include <pthread.h>
#include <stdatomic.h>

#define OL_RESOLVER_MAX_REQUESTS (1 << 16)
#define OL_RESOLVER_MAX_WORKERS 32
#define OL_RESOLVER_MAX_ADDR 32

#define OL_RESOLVER_TAG_REQUEST 0x52455331

_Static_assert(__atomic_always_lock_free(sizeof(_Atomic uint64_t), 0),
               "ol_resolver work snapshot must be lock-free on the target");

struct ol_resolver_engine;
struct ol_resolver_request;

struct ol_resolver_addr {
    int family; /* OL_RESOLVER_FAMILY_INET or _INET6 */
    int port;
    int32_t scope_id;
    uint8_t octets[16];
};

struct ol_resolver_request {
    int32_t tag;
    struct ol_resolver_engine *engine;
    struct ol_resolver_request *q_next;

    int64_t key;
    char host[OL_RESOLVER_MAX_HOST + 1];
    int host_set;
    int port;
    int max_addresses;
    int lookup_family; /* libc family fixed at admission */

    struct ol_resolver_addr addresses[OL_RESOLVER_MAX_ADDR];
    int64_t count;
    int64_t duplicates;

    pthread_mutex_t mu;
    int stop_code;
    int claimed;
    int decided;
    int status;
    int native; /* raw EAI_* on OL_RESOLVER_UNRESOLVED, or errno of a refusal */
    int system_errno; /* errno captured at EAI_SYSTEM, not an EAI_* value */

    int submitted;
    int acked;
    int taken;

#ifdef OL_TEST_PROBES
    int test_result_armed;
    int test_result_reached;
    int test_result_release;
#endif
};

struct ol_resolver_exit {
    _Atomic int join_outcome; /* 0 pending, 1 joined, negative errno */
};

struct ol_resolver_engine {
    pthread_mutex_t mu;
    pthread_cond_t cv;

    struct ol_resolver_request *q_head;
    struct ol_resolver_request *q_tail;
    int q_count;
    int running; /* dequeued and not yet posted to the completion queue */

    struct ol_resolver_request *done_head;
    struct ol_resolver_request *done_tail;
    int done_count;

    int64_t request_capacity;
    int worker_count;
    int32_t address_limit;

    int live_count; /* staged/submitted requests, from prepare until ack */
    _Atomic uint64_t work_snapshot;
    int handles;    /* allocated request handles, from prepare until free */
    int unacked;    /* taken records not yet acknowledged */

    struct pthread_array {
        pthread_t thread;
    } *workers;

    int stopping;
    int closed;
    int stage;
    int exit_acked;
    int refs;

    int out[2];
    int out_taken;
    int armed;
    int fault;
    int fault_reported;

    struct ol_resolver_exit *exit;

#ifdef OL_TEST_PROBES
    int test_claim_armed;
    int test_claim_reached;
    int test_claim_release;
    int test_manager_held;
#endif
};

static inline int ol_resolver_engine_enter(struct ol_resolver_engine *e)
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

static inline void ol_resolver_engine_leave(struct ol_resolver_engine *e)
{
    pthread_mutex_lock(&e->mu);
    e->refs--;
    pthread_mutex_unlock(&e->mu);
}

/* Caller holds e->mu. Both 65536-slot counts need 17 bits; the remaining
 * 30 bits easily fit the bounded worker count. No pointer is published. */
static inline void ol_resolver_publish_work_locked(struct ol_resolver_engine *e)
{
    const uint64_t live = (uint64_t)e->live_count;
    const uint64_t queued = (uint64_t)e->q_count;
    const uint64_t running = (uint64_t)e->running;
    const uint64_t snapshot = live | (queued << 17) | (running << 34);

    atomic_store_explicit(&e->work_snapshot, snapshot, memory_order_release);
}

#endif
