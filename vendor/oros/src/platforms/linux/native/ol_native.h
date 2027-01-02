/*
 * Oros Linux native file provider - C ABI for the Cangjie managed layer.
 *
 * Scope: one optional leaf file provider for the Oros native engine prototype.
 * It performs write/read/pread/pwrite/seek/fstat on a single file through a
 * bounded private pthread worker pool, publishes one completion record per
 * admitted command, and wakes the managed dispatcher through a loopback socket
 * whose listener, token and authentication live entirely in this library.
 *
 * Contract summary (see docs/oros/native-io.md):
 *   - Request submission and completion do not block for I/O. Provisioning
 *     and explicit directory metadata transactions may wait for the VFS.
 *   - Engine, file and request handles are opaque C pointers. No managed
 *     reference crosses this boundary.
 *   - A command is admitted only while the engine accepts work. A rejected
 *     submission (non-zero return) leaves ownership with the caller.
 *   - Each admitted command is decided exactly once by the engine and appears
 *     exactly once in the done queue. The caller acks the request after it has
 *     consumed the result; the ack releases the native buffer and the request's
 *     admission quota.
 *   - Wake bytes are hints. Completions and commands live in real queues, so a
 *     merged, duplicated or missing wake never loses or duplicates a record.
 */

#ifndef OROS_LINUX_OL_NATIVE_H
#define OROS_LINUX_OL_NATIVE_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Length in bytes of the one-shot loopback authentication token. */
#define OL_TOKEN_BYTES 16

/* Private loopback bridge startup, shared by the native file and stream lanes.
 * Both return an owned fd or negative errno; accept never consumes listener. */
int ol_notify_listener(uint8_t token[OL_TOKEN_BYTES], int *port);
int ol_notify_authenticate(int listener, int stop_read, const uint8_t token[OL_TOKEN_BYTES],
                           void (*progress)(void *, int), void *context);

/* Opcodes carried by ol_request_new(). */
enum {
    OL_OP_READ_SEQ = 1,  /* read at the shared logical cursor, advance it */
    OL_OP_READ_AT = 2,   /* pread at an absolute offset, cursor unchanged */
    OL_OP_WRITE_SEQ = 3, /* write at the shared logical cursor, advance it */
    OL_OP_WRITE_AT = 4,  /* pwrite at an absolute offset, cursor unchanged */
    OL_OP_SEEK_SET = 5,  /* absolute seek, arg = new position */
    OL_OP_SEEK_CUR = 6,  /* relative seek, arg = signed delta */
    OL_OP_SEEK_END = 7,  /* seek from end, arg = signed delta from length */
    OL_OP_POSITION = 8,  /* query the shared logical cursor */
    OL_OP_LENGTH = 9,    /* query the current file length */
    OL_OP_FLUSH = 10,    /* completion barrier only, no durability guarantee */
    OL_OP_CLOSE = 11,    /* close the descriptor at most once */
    OL_OP_OPEN_BENEATH = 12 /* acquire a regular snapshot-length file beneath a leased root */
};

/* Negative request statuses produced by stop arbitration. */
#define OL_STOP_CANCELLED (-1)
#define OL_STOP_TIMEOUT   (-2)
#define OL_STOP_CLOSED    (-3)

/*
 * Status reported by ol_request_status() for a request that has not been
 * decided yet. It is outside the settled status domain and only appears when a
 * caller queries a request it never received from ol_engine_take().
 */
#define OL_STATUS_NOT_DECIDED (-4)

/* Seek arithmetic exceeded the cursor domain, distinct from every errno. */
#define OL_STATUS_SEEK_RANGE (-5)
#define OL_STATUS_ROOTED_EOF   (-6)
#define OL_STATUS_ROOTED_LIMIT (-9)
#define OL_STATUS_ROOTED_KIND  (-8)

#ifdef OL_TEST_PROBES
/* Gate points for the bounded test instrumentation below (bitmask values). */
#define OL_GATE_BEFORE_CLAIM 1 /* worker holds the command, stop may still win */
#define OL_GATE_AFTER_CLAIM  2 /* commit point passed, no system call yet */
#define OL_GATE_AFTER_IO     4 /* system call returned, result not decided yet */
#endif

/*
 * Bounded engine counters and queue depths. `outstanding` counts admitted data
 * requests whose quota has not been released by an ack; the control lane has its
 * own independent counters.
 */
typedef struct ol_engine_stats {
    uint64_t submitted;
    uint64_t completed;
    uint64_t acked;
    uint64_t wakes;
    uint64_t empty_drains;
    uint64_t notify_errors;
    uint64_t gate_hits;
    uint64_t gate_timeouts;
    uint64_t inject_wins;
    uint64_t syscalls;
    uint64_t stop_before_claim;
    uint64_t wake_deferred;
    uint64_t gate_wait_hits;
    int64_t buffer_bytes;
    int64_t buffer_bytes_peak;
    int64_t request_bytes;
    int64_t request_bytes_peak;
    int capacity;
    int pending_commands;
    int pending_control;
    int pending_done;
    int outstanding;
    int outstanding_control;
    int data_live;
    int data_peak;
    int control_live;
} ol_engine_stats;

/* ------------------------------------------------------------------------- */
/* Engine                                                                     */
/* ------------------------------------------------------------------------- */

/*
 * Creates an engine with `capacity` bounded file workers (clamped to a small
 * internal maximum) and starts its notification thread. The loopback listener
 * is already bound to 127.0.0.1 and a one-shot token is already generated when
 * this returns, so ol_engine_port() and ol_engine_token() are valid
 * immediately. Returns NULL with errno set on failure; no partially published
 * engine is returned.
 */
void *ol_engine_new(int capacity);
/* Same file provider, with separate protected capacity for provisioned
 * close nodes; ordinary control and data limits do not change. */
void *ol_engine_new_with_file_closes(int capacity, int protected_closes);

/* Loopback port of the notification listener, or -1. */
int ol_engine_port(void *engine);

/* Byte `index` (0..15) of the authentication token, or -1. */
int ol_engine_token(void *engine, int index);

/*
 * Non-blocking authentication state:
 *   0   handshake still pending
 *   1   client authenticated, wake channel armed
 *   -x  handshake failed with errno x (e.g. -EACCES, -ETIMEDOUT, -ECANCELED)
 */
int ol_engine_ready(void *engine);

#ifdef OL_TEST_PROBES
/*
 * Test instrumentation: token bytes the notification side has consumed from an
 * accepted candidate, 0 before acceptance. Lets a fixture stop only once the
 * handshake is genuinely in progress. Compiled only into the instrumented
 * archive.
 */
int ol_engine_handshake_bytes(void *engine);
#endif

/*
 * Pops one decided request from the done queue, or returns NULL when the queue
 * is empty. Returning NULL is the empty check that re-arms notification under
 * the same lock as the producers, so a later submission always wakes again.
 * Requests already taken but not acked still hold their quota; draining must
 * therefore continue until NULL.
 */
void *ol_engine_take(void *engine);

enum {
    OL_FILE_EXIT_RUNNING,
    OL_FILE_EXIT_QUIESCENT,
    OL_FILE_EXIT_JOINED,
    OL_FILE_EXIT_DESTROYABLE
};

/*
 * Seals both lanes immediately; authenticated notification stops after
 * quiescence. The single exit consumer gets the independent confirmation
 * pointer here. It must not dereference it after acknowledging it.
 */
void *ol_engine_stop(void *engine);
/* Observes a read failure; 1 for unsolicited transport loss, 0 for planned EOF. */
int ol_engine_note_peer_lost(void *engine);
/* 0 pending, 1 all threads joined, or negative pthread error. */
int ol_file_exit_outcome(void *control);
/* Positive transport errno, 0 for planned stop, or negative if not joined. */
int ol_file_exit_cause(void *control);
/* A single consumer observes outcome and cause, then acknowledges once. */
int ol_engine_ack_exit(void *engine);
int ol_engine_exit_stage(void *engine);

void ol_engine_nudge_stop(void *engine);
int ol_request_wake_error(void *request);

#ifdef OL_TEST_PROBES
/*
 * Test instrumentation: makes the next command wake report a failed
 * `pthread_cond_signal` instead of writing its real return code. The request
 * keeps its queue ownership either way. Provided by the qualification archive,
 * not by the shipped provider.
 */
void ol_engine_fail_command_wake(void *engine);
/* Holds the native manager at QUIESCENT; releases it when hold=0. */
void ol_test_file_hold_exit(void *engine, int hold);
#endif

/* Releases engine storage only after the acknowledged control was retired. */
int ol_engine_free(void *engine);

/* Effective worker capacity after clamping. */
int ol_engine_capacity(void *engine);

/* Commands waiting in the bounded command queue. */
int ol_engine_pending_commands(void *engine);

/* 1 when the wake channel failed or the peer disconnected, otherwise 0. */
int ol_engine_notify_broken(void *engine);

/* Copies counters and queue depths; returns 0, or -EINVAL for a NULL engine. */
int ol_engine_snapshot(void *engine, ol_engine_stats *out);

/*
 * Trace level 0 disables tracing; higher levels add per-event lines on stderr.
 * Trace level is a diagnostic switch with no production consumer, so it is a
 * qualification-only control: the shipped archive has no way to turn the
 * per-event trace on.
 */
#ifdef OL_TEST_PROBES
void ol_trace_set(int level);
#endif

/*
 * Metric selectors for ol_engine_metric(). They report bounded engine counters
 * and the retained native bytes of admitted requests.
 */
enum ol_metric {
    OL_METRIC_SUBMITTED = 1,
    OL_METRIC_COMPLETED = 2,
    OL_METRIC_ACKED = 3,
    OL_METRIC_WAKES = 4,
    OL_METRIC_EMPTY_DRAINS = 5,
    OL_METRIC_NOTIFY_ERRORS = 6,
    OL_METRIC_PENDING_DONE = 7,
    OL_METRIC_OUTSTANDING = 8,
    OL_METRIC_OUTSTANDING_CONTROL = 9,
    OL_METRIC_FATAL = 10,
    OL_METRIC_JOINED = 11,
    OL_METRIC_STOPPING = 12,
    /* Retained bytes: the request byte buffer of live data requests. */
    OL_METRIC_BUFFER_BYTES = 13,
    OL_METRIC_BUFFER_BYTES_PEAK = 14,
    /* Retained bytes: the authoritative request/control block of live requests. */
    OL_METRIC_REQUEST_BYTES = 15,
    OL_METRIC_REQUEST_BYTES_PEAK = 16,
    OL_METRIC_DATA_LIVE = 17,
    OL_METRIC_DATA_PEAK = 18,
    OL_METRIC_CONTROL_LIVE = 19,
    /*
     * Combined per-request retained bytes (byte buffer plus arbitration block)
     * and its exact simultaneous peak, sampled at the same instant as the
     * individual totals so the peak is not the sum of two unrelated maxima.
     */
    OL_METRIC_RETAINED_BYTES = 20,
    OL_METRIC_RETAINED_BYTES_PEAK = 21,
    /* Effective worker capacity and business admission quota of this engine. */
    OL_METRIC_CAPACITY = 22,
    OL_METRIC_QUOTA = 23,
    /* Bytes of one request's arbitration block, so exact peaks are checkable. */
    OL_METRIC_BLOCK_BYTES = 24
};

/*
 * Reads one bounded counter. The retained-byte metrics count only what this
 * engine holds on behalf of admitted requests: each request's byte buffer and
 * each request's arbitration block, from submission until its ack releases
 * them. Engine fixed facilities (engine state, worker array, thread stacks,
 * queues, token, sockets and pipes) and per-resource file objects are excluded.
 * Returns the value, or -EINVAL for an unknown selector or a NULL engine.
 */
int64_t ol_engine_metric(void *engine, int metric);

/* Selectors for ol_engine_counter(): bounded per-engine event counters. */
enum ol_counter {
    OL_COUNTER_SYSCALLS = 1,          /* worker data system calls entered */
    OL_COUNTER_STOP_BEFORE_CLAIM = 2, /* claims refused because a stop won first */
    OL_COUNTER_WAKE_DEFERRED = 3,     /* wakes deferred by test instrumentation */
    OL_COUNTER_GATE_HITS = 4,         /* engine-level gate hits */
    OL_COUNTER_SUBMITTED_DATA = 5,
    OL_COUNTER_SUBMITTED_SEEK = 6,
    OL_COUNTER_SUBMITTED_POSITION = 7,
    OL_COUNTER_SUBMITTED_FLUSH = 8,
    OL_COUNTER_SUBMITTED_CLOSE = 9,
    OL_COUNTER_REJECTED_TEST_RECORDS = 10
};

/* Reads one counter, or -EINVAL for an unknown selector or a NULL engine. */
int64_t ol_engine_counter(void *engine, int which);

#ifdef OL_TEST_PROBES
/*
 * Test instrumentation: the next `times` wake rounds behave as if the channel
 * were momentarily not writable. The queued record and its pending bit are
 * left intact, so the retry delivers it later; nothing is dropped or merged
 * away. Returns 0, or -EINVAL. Compiled only into the instrumented archive.
 */
int ol_engine_hold_wake(void *engine, int times);

/*
 * Test instrumentation: makes the next `times` ol_request_new() calls on this
 * file fail with ENOMEM before any request state is allocated. This is the
 * native allocation failure that happens after host admission and before
 * delegation, so the adapter must settle it through its reserved completion
 * storage without any further native allocation. Compiled only into the
 * instrumented archive.
 */
int ol_file_fail_next_request(void *file, int times);

/*
 * Test instrumentation: settles an unsubmitted request from the given values
 * and enqueues it as a completed record with no system call. The dispatcher
 * must reject such a record (its key is a duplicate of a live request or an
 * identity it no longer holds) before touching a destination buffer or
 * releasing a live buffer. After the stop fence returns OL_STOP_CLOSED. An
 * already used request returns EBUSY. Returns 0 when the done path takes
 * ownership, or an error with caller ownership unchanged. Compiled only into
 * the instrumented archive.
 */
int ol_request_synthesise(void *engine, void *request, int status, int64_t count);
#endif /* OL_TEST_PROBES */

/*
 * Pointer identity of two opaque handles. Exposed because a managed CPointer
 * has no equality operator, and the dispatcher must compare the record it took
 * against the handle registered for that key without dereferencing either.
 * Returns 1 when both refer to the same object, 0 otherwise.
 */
int ol_pointer_equal(void *left, void *right);

#ifdef OL_TEST_PROBES
/*
 * Engine-level gates. Each gate fixes one interleaving that no single request
 * owns; a gated thread blocks for at most OL_GATE_TIMEOUT_MS and holds neither
 * the engine mutex nor any request mutex, so producers keep running.
 *
 *   OL_ENGINE_GATE_BEFORE_TAKE  the dispatcher is about to run its empty check
 *   OL_ENGINE_GATE_AFTER_TAKE   the dispatcher just drained to empty (disarmed)
 *   OL_ENGINE_GATE_BEFORE_WAKE  the notification thread is about to write a wake
 *
 * ol_engine_gate_arm() takes -EBUSY when a gate is already armed.
 * ol_engine_gate_wait() returns 1 if the armed gate was hit, 0 otherwise.
 * Compiled only into the instrumented archive.
 */
enum ol_engine_gate {
    OL_ENGINE_GATE_BEFORE_TAKE = 1,
    OL_ENGINE_GATE_AFTER_TAKE = 2,
    OL_ENGINE_GATE_BEFORE_WAKE = 4
};

int ol_engine_gate_arm(void *engine, int point);
int ol_engine_gate_wait(void *engine);
void ol_engine_gate_release(void *engine);

/*
 * Test instrumentation: makes the notification wake path fail at its next
 * attempt, without touching any queued completion record. The engine then takes
 * the documented hard-error path (stop admitting, close the notification
 * connection, retire faults) exactly as a broken socket would. Returns 0, or
 * -EINVAL for a NULL engine. Compiled only into the instrumented archive.
 */
int ol_engine_break_notify(void *engine);
#endif /* OL_TEST_PROBES */

/* ------------------------------------------------------------------------- */
/* File                                                                       */
/* ------------------------------------------------------------------------- */

/*
 * Opens an existing file read-write, without creating or truncating it.
 * A nonzero initial_position positions the descriptor before binding (test
 * fixture only). Later operations use pread/pwrite and the logical cursor.
 * Returns NULL with the positive error code in `*error` (if non-NULL) and
 * in errno; successful calls report 0 through `error`.
 */
void *ol_file_open_status(const char *path, int64_t initial_position, int32_t *error);

/* File-provider provisioning; may wait on the configured directory pathname.
 * The result owns the initial directory reference and is close-only. */
void *ol_directory_open_status(const char *path, int32_t *error);
void *ol_file_prepare_rooted(void);

/*
 * Closes the descriptor if it is still open and frees the file object. Use for
 * a file that was never bound to a request, or for one whose close command has
 * completed. The descriptor is touched by no other thread once all requests
 * that reference this file have been decided and acked.
 */
void ol_file_dispose(void *file);

/* Synchronous metadata operations, returning zero or negative errno. Both
 * verify and begin consume a lease. Only successful publication consumes the
 * stage; abort consumes it unconditionally. The file has separate ownership. */
int32_t ol_directory_verify(void *lease);
/* On failure both handles are NULL. The return value is the primary error;
 * each cleanup field is zero or negative errno, in cleanup order. */
struct ol_stage_result {
    void *stage;
    void *file;
    int32_t removal;
    int32_t pin_close;
    int32_t file_close;
    int32_t directory_close;
};
int32_t ol_file_stage_begin_v2(void *lease, const uint8_t *name, int64_t size, struct ol_stage_result *out);
int32_t ol_file_stage_publish(void *stage, int32_t replace);
int32_t ol_file_stage_abort(void *stage);

/* ------------------------------------------------------------------------- */
/* Request                                                                    */
/* ------------------------------------------------------------------------- */

/*
 * Allocates a request bound to `file`.
 *
 * Read/write opcodes require `size` > 0: it is the request byte count and the
 * size of the native buffer returned by ol_request_buffer(). Control opcodes
 * (5..11) require `size` == 0. `arg` is the offset or delta of the opcode and is
 * meaningless for control opcodes without one. `key` is opaque to this library
 * and is returned unchanged by ol_request_key().
 *
 * Returns NULL with errno set (EINVAL or ENOMEM); no request state is leaked.
 */
void *ol_request_new(void *file, int op, int64_t arg, int64_t size, int64_t key);

/* Rooted requests use `arg` as the byte bound and `size` as the name storage,
 * including its final NUL. Attach after managed stop registration, before
 * submit; detach explicitly on dispatch refusal. The worker detaches itself
 * before publishing an accepted completion. */
int ol_request_rooted_attach(void *request, void *directory);
void ol_request_rooted_detach(void *request);
int64_t ol_rooted_request_block_bytes(void);

/* Set the identity of a preallocated, not-yet-submitted Close node once. */
int ol_request_close_key(void *request, int64_t key);

/*
 * Native buffer of this request, valid from creation until the request is acked.
 * NULL for control requests. Write commands are filled by the caller before
 * submission; read commands are filled by the worker and copied by the caller
 * after the request was taken.
 */
uint8_t *ol_request_buffer(void *request);

/*
 * Installs the request authority with the stop intent already known at
 * admission. Must be called before submission when a stop may already be
 * latched; installing does not start the request. Returns the stop code that
 * will be honoured (0 when none, negative when latched). A later install on the
 * same request does not overwrite the first latched stop.
 */
int ol_request_install(void *request, int stop);

/*
 * Offers a stop intent to the request authority. `stop` must be negative
 * (OL_STOP_CANCELLED, OL_STOP_TIMEOUT, OL_STOP_CLOSED).
 *
 * Returns 1 when this intent won the first stop latch, 0 when it did not (a stop
 * was already latched or the result was already settled), and -EINVAL for an
 * invalid stop code or request.
 *
 * Which stop wins the result:
 *   - Before the commit point: any stop wins and no system call is made.
 *   - Data reads/writes after the commit point: a stop still wins the final
 *     status, and the real transferred count is preserved, because a write the
 *     kernel already accepted must keep reporting those bytes. A later success
 *     never overwrites the latched stop.
 *   - Atomic seek (once claimed), position/length/flush, and close: not
 *     cancellable, so the phase result stands and the cursor/descriptor state
 *     stays consistent. Close is never cancellable: releasing the descriptor
 *     must not depend on a stop.
 */
int ol_request_stop(void *request, int stop);

/*
 * Enqueues one command. Returns 0 on success, OL_STOP_CLOSED when the native
 * engine is stopping (both lanes) or the wake channel is broken (data only), or errno:
 *   EAGAIN    bounded quota or queue is full (no effect)
 *   ECANCELED the request had already settled before submission
 *   EBUSY     request was already submitted
 *   EINVAL    argument is not a request or engine, or the file is closed
 * On any non-zero return the caller still owns the request and must free it.
 *
 * Control requests (seek/position/length/flush/close) use a separate bounded
 * lane with its own slots. They are not gated by the data quota or a broken
 * wake channel, but must be submitted before the final engine stop fence.
 */
int ol_request_submit(void *engine, void *request);

/* Opaque key supplied at creation. */
int64_t ol_request_key(void *request);

/*
 * Settled status: 0 success, positive errno, a negative stop code, or
 * OL_STATUS_SEEK_RANGE for a logical range error. OL_STATUS_NOT_DECIDED is
 * returned only when queried before the request was decided.
 */
int ol_request_status(void *request);

/*
 * Settles this request's final status from a candidate failure, for an adapter
 * that fails after the request was handed over but before it was queued (for
 * example a failed admission of a second command). Idempotent and safe to call
 * on any request: a latched stop wins over the candidate, an already decided
 * request keeps its status, and a later admission is then refused because the
 * request is settled. Returns the resulting status (0 when the candidate is 0
 * and nothing else was latched, the stop code, or the candidate).
 */
int ol_request_decide(void *request, int candidate);

/* Actual transferred prefix, including partial progress on failure; 0 for controls. */
int64_t ol_request_count(void *request);

/* Metadata result: the new/current position, or the length, for those opcodes. */
int64_t ol_request_value(void *request);

/*
 * Releases the native buffer and this request's admission quota. Only valid for
 * a request that was taken from the done queue; any other call has no effect.
 * The request object itself stays valid for status/count/value queries until
 * ol_request_free() releases it.
 */
void ol_request_ack(void *engine, void *request);

/*
 * Frees a request object. A request that was never submitted, or that was
 * already acked, is destroyed immediately. For a submitted request that has not
 * been acked, the object is retained and freed by the eventual ack.
 */
void ol_request_free(void *request);

#ifdef OL_TEST_PROBES
/*
 * Bounded test instrumentation; it performs no I/O and never fabricates bytes.
 * Arm a gate point before submission. The worker blocks at that point for at
 * most a bounded interval (30s) unless released, which fixes interleavings such
 * as "stop wins before the claim" or "cancel arrives after the system call".
 * Compiled only into the instrumented archive.
 */
int ol_request_gate_arm(void *request, int point);
int ol_request_gate_wait(void *request, int point, int timeout_ms); /* 1 hit, 0 timeout, -EINVAL */
void ol_request_gate_release(void *request);

/*
 * Test instrumentation: number of unsubmitted requests this process has
 * destroyed for admission `key` (1 or 2), counted after every release. The
 * isolated p1-authority fixture starts with no allocations, so the count is
 * the whole process history for that key. Provided by the qualification
 * archive, not by the shipped provider.
 */
int32_t ol_p1_preparation_destroyed(int64_t key);

/*
 * Bounded test instrumentation for first-cause arbitration: while a request has
 * passed its commit point and is not yet decided, this offers a failure status
 * that the decision then honours, keeping the real transferred count (so a
 * failed write still reports the bytes the kernel actually accepted). Returns 1
 * when this call won the injection latch, 0 when not applicable.
 */
int ol_request_inject_failure(void *request, int status);

/* Provided by the qualification archive, not by the shipped provider. */
void ol_m23_arm(void);
void ol_m23_reset(void);
int ol_m23_reservations_blocked(void);
#endif /* OL_TEST_PROBES */

#ifdef __cplusplus
}
#endif

#endif /* OROS_LINUX_OL_NATIVE_H */
