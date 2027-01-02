/*
 * Oros Linux native system resolver - C ABI for the managed layer.
 *
 * Scope: one opt-in system-resolver backend for `oros_linux.net`. The adapter
 * chooses it explicitly; `oros.net`, `oros.http` and the pure numeric endpoint
 * path never reach this module. The lookup itself is the platform's
 * `getaddrinfo`, run on a bounded private worker pool. A worker copies the host
 * bytes it was given and never retains a managed pointer, closure or callback.
 *
 * Contract (see docs/oros/native-io.md and docs/oros/wirestack-interfaces.md):
 *   - Every exported call is a bounded state operation: no I/O wait, no join,
 *     no managed-memory access, no user callback.
 *   - `request_capacity` bounds live requests (staged until ack) and
 *     `worker_count` bounds concurrent `getaddrinfo` calls. The engine never
 *     claims a total native-allocation bound for the system resolver's own
 *     internal allocations; it only bounds how many lookups can run at once.
 *   - A request is admitted by ol_resolver_prepare_query(), receives its owned host
 *     copy and port before submission, and is decided exactly once. Every
 *     admitted request produces exactly one completion record, including one
 *     stopped before its worker claimed it.
 *   - A stop that wins before the claim performs no `getaddrinfo` call. A stop
 *     that wins after the call returns publishes the stop class with count 0
 *     and discards the addresses; the worker still frees its `addrinfo` list.
 *   - Completion hints are hints only: records live in the ready queue and the
 *     arm flag is cleared only by an observation of an empty queue.
 *
 * Status domain (see ol_resolver_result_status):
 *   0                 success; count addresses are readable
 *   OL_RESOLVER_UNRESOLVED
 *                     the system resolver returned no usable address. The raw
 *                     EAI_* value is in ol_resolver_result_native().
 *   > 0               the native errno of a refused internal operation; no
 *                     address is readable
 *   OL_RESOLVER_CANCELLED / OL_RESOLVER_TIMEOUT / OL_RESOLVER_CLOSED
 *                     an Oros stop class, negative. The native error observed
 *                     in the same generation (if any) stays in
 *                     ol_resolver_result_native().
 *   OL_RESOLVER_NOT_DECIDED
 *                     the request has not been decided yet.
 *
 * Sentinel decisions:
 *   - Functions returning a handle return NULL on failure and store the
 *     negative errno in *error (and errno) when that parameter exists.
 *   - Functions returning int32_t return 0 on success or a negative errno for a
 *     refused call; these are call failures, never lookup results.
 */

#ifndef OROS_LINUX_OL_RESOLVER_H
#define OROS_LINUX_OL_RESOLVER_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Host bytes accepted by ol_resolver_request_host(), excluding the terminator.
 * The bound is fixed here so a caller never depends on the system resolver's
 * own limits. */
#define OL_RESOLVER_MAX_HOST 255

/* Addresses retained for one request, at most. */
#define OL_RESOLVER_MAX_ADDRESSES 32

/* Stable selectors; ANY is only a request selector, never a result family. */
#define OL_RESOLVER_FAMILY_ANY 0
#define OL_RESOLVER_FAMILY_INET 4
#define OL_RESOLVER_FAMILY_INET6 6

/* Stop classes, numerically identical to the shared stop domain. */
#define OL_RESOLVER_CANCELLED (-1)
#define OL_RESOLVER_TIMEOUT (-2)
#define OL_RESOLVER_CLOSED (-3)

/* A request that has not been decided yet, outside the settled domain. */
#define OL_RESOLVER_NOT_DECIDED (-4)

/* The name did not resolve; the raw EAI_* code is in result_native(). */
#define OL_RESOLVER_UNRESOLVED (-5)

/* Stable classes for decided unresolved lookups, independent of libc codes. */
enum {
    OL_RESOLVER_ERROR_UNCLASSIFIED = 0,
    OL_RESOLVER_ERROR_TEMPORARY = 1,
    OL_RESOLVER_ERROR_NAME_NOT_FOUND = 2,
    OL_RESOLVER_ERROR_NO_DATA = 3,
    OL_RESOLVER_ERROR_FAMILY = 4,
    OL_RESOLVER_ERROR_SYSTEM = 5
};

/* Staging refusal for a request beyond the engine's whole address budget;
 * numerically E2BIG so the header needs no system include. */
#define OL_RESOLVER_LIMIT_REFUSED (-7)

/* Exit handshake stages; monotonic, never decreasing. */
enum {
    OL_RESOLVER_EXIT_RUNNING = 0,    /* requests and workers are live */
    OL_RESOLVER_EXIT_QUIESCENT = 1,  /* nothing queued or outstanding, workers live */
    OL_RESOLVER_EXIT_JOINED = 2,     /* every worker thread was actually joined */
    OL_RESOLVER_EXIT_DESTROYABLE = 3 /* terminal control state retired */
};

/*
 * Creates an engine and starts exactly `worker_count` resolver threads.
 * `request_capacity` bounds staged/submitted requests and endpoints; it must be
 * in 1..65536. `worker_count` is in 1..32. `address_limit` is in 1..32 and
 * bounds the addresses retained per request. Returns NULL and stores a negative
 * errno in *error on failure; no partially published engine is returned.
 */
void *ol_resolver_new(int64_t request_capacity, int64_t worker_count, int32_t address_limit,
                      int32_t *error);

/*
 * Transfers ownership of the completion-channel read end exactly once. The
 * descriptor is a non-blocking, close-on-exec AF_UNIX stream socket end; the
 * engine keeps only the write end. After the transfer this call returns -EBADF.
 * Adoption is the caller's job (a qualified LinuxStreamEngine reserved for
 * completion control).
 */
int32_t ol_resolver_take_wake_fd(void *engine);

/* Native authority and handle storage for one request, excluding the host. */
int64_t ol_resolver_request_overhead(void);

/* Diagnostic tracing to stderr; level 0 is silent. Not a public data path. */
void ol_resolver_trace_set(int level);

/*
 * Stages one request and reserves its slot. `family` is a stable selector,
 * and `max_addresses` must be in 1..address_limit. Refusals through *error:
 *   -EINVAL    invalid address limit or family
 *   -EBUSY     the request capacity is full; waiting can resolve it
 *   -E2BIG     max_addresses is larger than the whole engine address budget
 *   -ECANCELED admission fenced by ol_resolver_stop or engine closure
 *   -EBADF     closed engine; -ENOMEM native allocation failure.
 * On any failure the caller owns nothing.
 */
void *ol_resolver_prepare_query(void *engine, int64_t key, int32_t max_addresses, int32_t family, int32_t *error);

/*
 * Copies the caller's host bytes into the request. Only valid before
 * submission. Size is 1..OL_RESOLVER_MAX_HOST bytes, must not contain a NUL,
 * and is NUL-terminated in the native copy. Returns 0 or -EINVAL/-E2BIG.
 */
int32_t ol_resolver_request_host(void *request, const uint8_t *bytes, int32_t size);

/* Sets the port (0..65535) used for every returned address. Only valid before
 * submission; a request that never set one resolves port 0. */
int32_t ol_resolver_request_port(void *request, int32_t port);

/*
 * Submits a prepared request. A non-zero return leaves ownership with the
 * caller, which must roll back with ol_resolver_free():
 *   -EBUSY     already submitted
 *   -ECANCELED a stop was latched or the engine is stopping/closed
 *   -EINVAL    no host was set, or a NULL handle
 */
int32_t ol_resolver_submit(void *engine, void *request);

/*
 * Latches the first negative stop code. Returns 1 if applied, 0 if already
 * decided or already stopped, -EINVAL for a NULL request. Never blocks. A stop
 * that wins before the worker's claim performs no getaddrinfo call.
 */
int32_t ol_resolver_request_stop(void *request, int32_t stop_code);

/*
 * Takes the next decided request, or NULL when the ready queue is empty. The
 * empty observation also clears the arm flag under the same lock producers arm
 * under, so a record queued after it always wakes again.
 */
void *ol_resolver_take(void *engine);

/* Returns the first hard channel error as a negative errno exactly once, or 0.
 * The latch stays set internally and a fault never discards a queued record. */
int32_t ol_resolver_take_fault(void *engine);

/*
 * Non-blocking atomic work snapshot for a valid engine; NULL returns UINT64_MAX.
 * Bits 0..16 hold live requests (prepare until ack or uncommitted rollback),
 * bits 17..33 hold submitted requests waiting for a worker, and bits 34.. hold
 * requests running from dequeue until posted to the completion queue (including
 * unclaimed and stopped requests). Values are published under the engine lock.
 */
uint64_t ol_resolver_work_snapshot(void *engine);

/* Decided status in the domain documented above. */
int32_t ol_resolver_result_status(void *request);

/* The raw EAI_* value or native errno retained in the decided record, otherwise 0. */
int32_t ol_resolver_result_native(void *request);

/* A winning stop, pending request, or unknown result has no lookup class. */
int32_t ol_resolver_result_error_class(void *request);

/* errno captured with EAI_SYSTEM, separate from the raw EAI_* status. */
int32_t ol_resolver_result_system_errno(void *request);

/* Number of readable addresses for a successful request, 0 otherwise. */
int64_t ol_resolver_result_count(void *request);

/* Duplicates skipped while forming the bounded successful prefix. */
int64_t ol_resolver_result_duplicates(void *request);

/*
 * Copies address `index` (0-based, below result_count) as raw IP octets plus
 * [family, port, scope_id]. `capacity` must hold 4 or 16 octets. Returns the
 * octet count or a negative errno (-EINVAL bad handle/index/capacity).
 */
int32_t ol_resolver_result_address(void *request, int32_t index, uint8_t *octets, int32_t capacity,
                                   int32_t *family, int32_t *port, int32_t *scope_id);

/* Returns the request's admission reservation exactly once. A record must be
 * taken and decided first. */
int32_t ol_resolver_ack(void *engine, void *request);

/* Frees a request handle. Before submission this rolls the reservation back;
 * after submission it refuses (-EBUSY) until the request was acknowledged. */
int32_t ol_resolver_free(void *request);

/*
 * Fences admission and wakes every worker. Queued requests that no worker
 * claimed are decided as OL_RESOLVER_CLOSED without a system call; a lookup
 * already in progress finishes and is decided once (a latched stop wins the
 * class and discards the addresses). Idempotent and non-blocking.
 */
void ol_resolver_stop(void *engine);

/* Independent join control, so the caller can wait for the workers without
 * joining them. The returned block outlives the engine until ack_exit. */
void *ol_resolver_request_shutdown(void *engine);

/* 0 while the workers have not been joined, 1 once joined, negative errno. */
int32_t ol_resolver_exit_outcome(void *exit_control);

/* Highest stage reached; see the enum above. */
int32_t ol_resolver_exit_stage(void *engine);

/*
 * Confirms the joined terminal state: everything was taken, acked and no call
 * is in flight. 0 on success, -EBUSY otherwise.
 */
int32_t ol_resolver_ack_exit(void *engine);

/* 1 only when the engine block may be destroyed: terminal stage reached, no
 * request reservation left, no call in flight. */
int32_t ol_resolver_destroyable(void *engine);

/* Releases the engine; -EBUSY unless ol_resolver_destroyable() is 1. */
int32_t ol_resolver_destroy(void *engine);

#ifdef OL_TEST_PROBES
/*
 * Qualification-only instrumentation (instrumented archive, never shipped):
 *   - lookup_calls advances immediately before every getaddrinfo() call, so a
 *     stop that performs no lookup is observable.
 *   - The claim gate parks the next worker after it dequeued a request and
 *     before it claimed it, so a stop can deterministically win first.
 *   - The result gate parks a worker after getaddrinfo returned and before the
 *     result was sealed, so a stop can deterministically override a real
 *     result.
 */
int64_t ol_resolver_test_lookup_calls(void);
int64_t ol_resolver_test_completed_destroys(void);
void ol_resolver_test_break_next_hint(void);
int32_t ol_resolver_test_manager_held(void *engine);
int32_t ol_resolver_test_arm_claim_gate(void *engine);
int32_t ol_resolver_test_claim_reached(void *engine);
int32_t ol_resolver_test_release_claim(void *engine);
int32_t ol_resolver_test_arm_result_gate(void *request);
int32_t ol_resolver_test_result_reached(void *request);
int32_t ol_resolver_test_release_result(void *request);
#endif

#ifdef __cplusplus
}
#endif

#endif
