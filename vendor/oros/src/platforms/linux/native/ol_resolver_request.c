/* Request staging, submission, stop, completion inspection and retirement.
 * Engine creation, worker dispatch and join remain in ol_resolver.c. */
#define _GNU_SOURCE

#include "ol_resolver_internal.h"

#include <errno.h>
#include <netdb.h>
#include <stdlib.h>
#include <string.h>

int32_t ol_resolver_request_host(void *request, const uint8_t *bytes, int32_t size)
{
    struct ol_resolver_request *r = request;

    if (r == NULL || r->tag != OL_RESOLVER_TAG_REQUEST || bytes == NULL || size <= 0) {
        return -EINVAL;
    }
    if (size > OL_RESOLVER_MAX_HOST) {
        return -E2BIG;
    }
    for (int32_t i = 0; i < size; i++) {
        if (bytes[i] == 0) {
            return -EINVAL;
        }
    }
    memcpy(r->host, bytes, (size_t)size);
    r->host[size] = '\0';
    r->host_set = 1;
    return 0;
}

int32_t ol_resolver_request_port(void *request, int32_t port)
{
    struct ol_resolver_request *r = request;

    if (r == NULL || r->tag != OL_RESOLVER_TAG_REQUEST || port < 0 || port > 65535) {
        return -EINVAL;
    }
    r->port = port;
    return 0;
}

int32_t ol_resolver_submit(void *engine, void *request)
{
    struct ol_resolver_engine *e = engine;
    struct ol_resolver_request *r = request;
    int stopping;

    if (e == NULL || r == NULL || r->tag != OL_RESOLVER_TAG_REQUEST || r->engine != e) {
        return -EINVAL;
    }
    if (!ol_resolver_engine_enter(e)) {
        return -EBADF;
    }
    pthread_mutex_lock(&e->mu);
    pthread_mutex_lock(&r->mu);
    if (r->submitted) {
        pthread_mutex_unlock(&r->mu);
        pthread_mutex_unlock(&e->mu);
        ol_resolver_engine_leave(e);
        return -EBUSY;
    }
    if (!r->host_set) {
        pthread_mutex_unlock(&r->mu);
        pthread_mutex_unlock(&e->mu);
        ol_resolver_engine_leave(e);
        return -EINVAL;
    }
    stopping = e->stopping;
    if (stopping || r->stop_code != 0) {
        pthread_mutex_unlock(&r->mu);
        pthread_mutex_unlock(&e->mu);
        ol_resolver_engine_leave(e);
        return -ECANCELED;
    }
    r->submitted = 1;
    if (e->q_tail == NULL) {
        e->q_head = r;
    } else {
        e->q_tail->q_next = r;
    }
    e->q_tail = r;
    e->q_count++;
    ol_resolver_publish_work_locked(e);
    /* The worker waits on this predicate; no command fd or extra write. */
    pthread_cond_broadcast(&e->cv);
    pthread_mutex_unlock(&r->mu);
    pthread_mutex_unlock(&e->mu);
    ol_resolver_engine_leave(e);
    return 0;
}

int32_t ol_resolver_request_stop(void *request, int32_t stop_code)
{
    struct ol_resolver_request *r = request;
    struct ol_resolver_engine *e;
    int applied = 0;

    if (r == NULL || r->tag != OL_RESOLVER_TAG_REQUEST) {
        return -EINVAL;
    }
    e = r->engine;
    pthread_mutex_lock(&e->mu);
    pthread_mutex_lock(&r->mu);
    if (!r->decided && r->stop_code == 0) {
        r->stop_code = stop_code;
        applied = 1;
    }
    pthread_mutex_unlock(&r->mu);
    /* Wake workers that have not popped this request yet, and any worker
     * parked on a test gate. */
    pthread_cond_broadcast(&e->cv);
    pthread_mutex_unlock(&e->mu);
    return applied;
}

/* ------------------------------------------------------------------------- */
/* Results                                                                   */
/* ------------------------------------------------------------------------- */

void *ol_resolver_take(void *engine)
{
    struct ol_resolver_engine *e = engine;
    struct ol_resolver_request *r;

    if (e == NULL) {
        return NULL;
    }
    pthread_mutex_lock(&e->mu);
    r = e->done_head;
    if (r != NULL) {
        e->done_head = r->q_next;
        if (e->done_head == NULL) {
            e->done_tail = NULL;
        }
        e->done_count--;
        r->q_next = NULL;
        pthread_mutex_lock(&r->mu);
        r->taken = 1;
        pthread_mutex_unlock(&r->mu);
        e->unacked++;
        if (e->done_head == NULL) {
            e->armed = 0;
        }
    } else {
        e->armed = 0;
    }
    pthread_mutex_unlock(&e->mu);
    return r;
}

int32_t ol_resolver_take_fault(void *engine)
{
    struct ol_resolver_engine *e = engine;
    int fault;

    if (e == NULL) {
        return 0;
    }
    pthread_mutex_lock(&e->mu);
    fault = e->fault_reported ? 0 : e->fault;
    if (fault != 0) {
        e->fault_reported = 1;
    }
    pthread_mutex_unlock(&e->mu);
    return fault > 0 ? -fault : fault;
}

int32_t ol_resolver_result_status(void *request)
{
    struct ol_resolver_request *r = request;
    int status;

    if (r == NULL || r->tag != OL_RESOLVER_TAG_REQUEST) {
        return OL_RESOLVER_NOT_DECIDED;
    }
    pthread_mutex_lock(&r->mu);
    status = r->decided ? r->status : OL_RESOLVER_NOT_DECIDED;
    pthread_mutex_unlock(&r->mu);
    return status;
}

int32_t ol_resolver_result_native(void *request)
{
    struct ol_resolver_request *r = request;
    int native;

    if (r == NULL || r->tag != OL_RESOLVER_TAG_REQUEST) {
        return 0;
    }
    pthread_mutex_lock(&r->mu);
    native = r->decided ? r->native : 0;
    pthread_mutex_unlock(&r->mu);
    return native;
}

static int ol_resolver_classify_native(int native)
{
    if (native == EAI_AGAIN) { return OL_RESOLVER_ERROR_TEMPORARY; }
    if (native == EAI_NONAME) { return OL_RESOLVER_ERROR_NAME_NOT_FOUND; }
    if (native == EAI_FAMILY) { return OL_RESOLVER_ERROR_FAMILY; }
    if (native == EAI_SYSTEM) { return OL_RESOLVER_ERROR_SYSTEM; }
#if defined(EAI_NODATA) && EAI_NODATA != EAI_NONAME
    if (native == EAI_NODATA) { return OL_RESOLVER_ERROR_NO_DATA; }
#endif
    if (native == 0) { return OL_RESOLVER_ERROR_NO_DATA; }
    return OL_RESOLVER_ERROR_UNCLASSIFIED;
}

int32_t ol_resolver_result_error_class(void *request)
{
    struct ol_resolver_request *r = request;
    if (r == NULL || r->tag != OL_RESOLVER_TAG_REQUEST) { return OL_RESOLVER_ERROR_UNCLASSIFIED; }
    pthread_mutex_lock(&r->mu);
    int category = r->decided && r->status == OL_RESOLVER_UNRESOLVED
        ? ol_resolver_classify_native(r->native) : OL_RESOLVER_ERROR_UNCLASSIFIED;
    pthread_mutex_unlock(&r->mu);
    return category;
}

int32_t ol_resolver_result_system_errno(void *request)
{
    struct ol_resolver_request *r = request;
    if (r == NULL || r->tag != OL_RESOLVER_TAG_REQUEST) { return 0; }
    pthread_mutex_lock(&r->mu);
    int error = r->decided ? r->system_errno : 0;
    pthread_mutex_unlock(&r->mu);
    return error;
}

int64_t ol_resolver_result_count(void *request)
{
    struct ol_resolver_request *r = request;
    int64_t count;

    if (r == NULL || r->tag != OL_RESOLVER_TAG_REQUEST) {
        return 0;
    }
    pthread_mutex_lock(&r->mu);
    count = r->decided && r->status == 0 ? r->count : 0;
    pthread_mutex_unlock(&r->mu);
    return count;
}

int64_t ol_resolver_result_duplicates(void *request)
{
    struct ol_resolver_request *r = request;
    if (r == NULL || r->tag != OL_RESOLVER_TAG_REQUEST) { return 0; }
    pthread_mutex_lock(&r->mu);
    int64_t duplicates = r->decided && r->status == 0 ? r->duplicates : 0;
    pthread_mutex_unlock(&r->mu);
    return duplicates;
}

int32_t ol_resolver_result_address(void *request, int32_t index, uint8_t *octets, int32_t capacity,
                                   int32_t *family, int32_t *port, int32_t *scope_id)
{
    struct ol_resolver_request *r = request;
    struct ol_resolver_addr address;
    int count;

    if (r == NULL || r->tag != OL_RESOLVER_TAG_REQUEST || octets == NULL || index < 0) {
        return -EINVAL;
    }
    pthread_mutex_lock(&r->mu);
    if (!r->decided || r->status != 0 || index >= r->count) {
        pthread_mutex_unlock(&r->mu);
        return -EINVAL;
    }
    address = r->addresses[index];
    count = address.family == OL_RESOLVER_FAMILY_INET6 ? 16 : 4;
    pthread_mutex_unlock(&r->mu);
    if (capacity < count) {
        return -ERANGE;
    }
    memcpy(octets, address.octets, (size_t)count);
    if (family != NULL) {
        *family = address.family;
    }
    if (port != NULL) {
        *port = address.port;
    }
    if (scope_id != NULL) {
        *scope_id = address.scope_id;
    }
    return count;
}

int32_t ol_resolver_ack(void *engine, void *request)
{
    struct ol_resolver_engine *e = engine;
    struct ol_resolver_request *r = request;

    if (e == NULL || r == NULL || r->tag != OL_RESOLVER_TAG_REQUEST || r->engine != e) {
        return -EINVAL;
    }
    pthread_mutex_lock(&e->mu);
    pthread_mutex_lock(&r->mu);
    if (r->acked || !r->submitted || !r->decided || !r->taken) {
        pthread_mutex_unlock(&r->mu);
        pthread_mutex_unlock(&e->mu);
        return -EINVAL;
    }
    r->acked = 1;
    e->unacked--;
    pthread_mutex_unlock(&r->mu);
    e->live_count--;
    ol_resolver_publish_work_locked(e);
    pthread_cond_broadcast(&e->cv);
    pthread_mutex_unlock(&e->mu);
    return 0;
}

int32_t ol_resolver_free(void *request)
{
    struct ol_resolver_request *r = request;
    struct ol_resolver_engine *e;
    int submitted;
    int acked;

    if (r == NULL || r->tag != OL_RESOLVER_TAG_REQUEST) {
        return -EINVAL;
    }
    e = r->engine;
    pthread_mutex_lock(&e->mu);
    pthread_mutex_lock(&r->mu);
    submitted = r->submitted;
    acked = r->acked;
    if (submitted && !acked) {
        pthread_mutex_unlock(&r->mu);
        pthread_mutex_unlock(&e->mu);
        return -EBUSY;
    }
    pthread_mutex_unlock(&r->mu);
    if (!submitted) {
        e->live_count--;
        ol_resolver_publish_work_locked(e);
        pthread_cond_broadcast(&e->cv);
    }
    e->handles--;
    pthread_mutex_unlock(&e->mu);
    pthread_mutex_destroy(&r->mu);
    free(r);
    return 0;
}

/* ------------------------------------------------------------------------- */
/* Qualification instrumentation (instrumented archive only)                 */
/* ------------------------------------------------------------------------- */

#ifdef OL_TEST_PROBES
int32_t ol_resolver_test_manager_held(void *engine)
{
    struct ol_resolver_engine *e = engine;
    pthread_mutex_lock(&e->mu);
    int held = e->test_manager_held;
    pthread_mutex_unlock(&e->mu);
    return held;
}

int32_t ol_resolver_test_arm_claim_gate(void *engine)
{
    struct ol_resolver_engine *e = engine;

    if (e == NULL) {
        return -EINVAL;
    }
    pthread_mutex_lock(&e->mu);
    e->test_claim_armed = 1;
    e->test_claim_reached = 0;
    e->test_claim_release = 0;
    pthread_mutex_unlock(&e->mu);
    return 0;
}

int32_t ol_resolver_test_claim_reached(void *engine)
{
    struct ol_resolver_engine *e = engine;
    int reached;

    if (e == NULL) {
        return 0;
    }
    pthread_mutex_lock(&e->mu);
    reached = e->test_claim_reached;
    pthread_mutex_unlock(&e->mu);
    return reached;
}

int32_t ol_resolver_test_release_claim(void *engine)
{
    struct ol_resolver_engine *e = engine;

    if (e == NULL) {
        return -EINVAL;
    }
    pthread_mutex_lock(&e->mu);
    e->test_claim_release = 1;
    pthread_cond_broadcast(&e->cv);
    pthread_mutex_unlock(&e->mu);
    return 0;
}

int32_t ol_resolver_test_arm_result_gate(void *request)
{
    struct ol_resolver_request *r = request;

    if (r == NULL || r->tag != OL_RESOLVER_TAG_REQUEST) {
        return -EINVAL;
    }
    pthread_mutex_lock(&r->engine->mu);
    r->test_result_armed = 1;
    r->test_result_reached = 0;
    r->test_result_release = 0;
    pthread_mutex_unlock(&r->engine->mu);
    return 0;
}

int32_t ol_resolver_test_result_reached(void *request)
{
    struct ol_resolver_request *r = request;
    int reached;

    if (r == NULL || r->tag != OL_RESOLVER_TAG_REQUEST) {
        return 0;
    }
    pthread_mutex_lock(&r->engine->mu);
    reached = r->test_result_reached;
    pthread_mutex_unlock(&r->engine->mu);
    return reached;
}

int32_t ol_resolver_test_release_result(void *request)
{
    struct ol_resolver_request *r = request;
    struct ol_resolver_engine *e;

    if (r == NULL || r->tag != OL_RESOLVER_TAG_REQUEST) {
        return -EINVAL;
    }
    e = r->engine;
    pthread_mutex_lock(&e->mu);
    r->test_result_release = 1;
    pthread_cond_broadcast(&e->cv);
    pthread_mutex_unlock(&e->mu);
    return 0;
}
#endif
