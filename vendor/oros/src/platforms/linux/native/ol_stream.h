/*
 * Oros Linux native stream provider - C ABI for the managed layer.
 *
 * Scope: TCP connections and OS pipe endpoints, assembled by the caller who
 * already owns the endpoint. This is not a socket, listener or connect API.
 *
 * Contract (see docs/oros/provider-resource-kinds.md):
 *   - Every exported call is a synchronous, non-blocking FFI entry: bounded
 *     state operations only, never waits for I/O, never calls managed code.
 *   - The descriptor belongs to the assembler until managed binding commit.
 *     Preparation ensures non-blocking mode; rollback does not close the fd.
 *   - One read attempt and one write attempt may be in flight per endpoint.
 *     A permit authorizes exactly one system call; `poll` readiness is not a
 *     permit, and neither is a stop snapshot.
 *   - `EAGAIN` and a zero-progress `EINTR` invalidate that permit without
 *     deciding anything. A positive prefix, real EOF or a terminal error
 *     decides the request with its real amount.
 *   - A stop that wins before the permit makes no system call. A stop that
 *     arrives after the permit is latched but before the result is decided
 *     publishes the stop class with the amount actually transferred.
 */

#ifndef OROS_LINUX_OL_STREAM_H
#define OROS_LINUX_OL_STREAM_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Opcodes carried by ol_stream_request_new(). */
enum {
    OL_SOP_READ = 1,
    OL_SOP_WRITE = 2,
    OL_SOP_SHUTDOWN_WRITE = 3,
    OL_SOP_CLOSE = 4,
    /*
     * Connected-TCP lifetime options. Only ol_stream_tcp_query_new() and
     * ol_stream_tcp_apply_new() make one; the ordinary constructor refuses it,
     * so an option batch can never be submitted as data or half-close.
     */
    OL_SOP_TCP_OPTIONS = 5,
    OL_SOP_SHUTDOWN_READ = 6 /* explicit Internet TCP adoption only */
};

/*
 * Closed TCP option packet. These values are the whole protocol: there is no
 * raw option number, level or descriptor anywhere on the managed boundary.
 */
enum {
    OL_SOPT_TCP_QUERY = 1, /* read one effective value */
    OL_SOPT_TCP_APPLY = 2  /* apply an ordered settings batch */
};
enum {
    OL_SOPT_NO_DELAY = 1,
    OL_SOPT_KEEP_ALIVE = 2,
    OL_SOPT_RECEIVE_BUFFER = 3,
    OL_SOPT_SEND_BUFFER = 4
};
/* Fixed bound of one batch, excluding the request header. */
#define OL_SOPT_TCP_MAX_SETTINGS 4

/* Negative statuses produced by stop arbitration, shared with the file lane. */
#define OL_SSTOP_CANCELLED (-1)
#define OL_SSTOP_TIMEOUT   (-2)
#define OL_SSTOP_CLOSED    (-3)

/* A request that has not been decided yet. */
#define OL_SSTATUS_NOT_DECIDED (-4)

/*
 * Creates a stream engine and starts its poll thread. Returns NULL with errno
 * set on failure; no partially published engine is returned.
 */
/* Capacity is the maximum number of queued read/write requests; not controls. */
void *ol_stream_engine_new(int64_t data_capacity);
int ol_stream_engine_port(void *engine);
int ol_stream_engine_token(void *engine, int index);
int ol_stream_take_notify_fault(void *engine);
int ol_stream_notify_error(void *engine);
void ol_stream_end_dispatch(void *engine);

/*
 * Connected-TCP adoption. Same ownership and flags contract as
 * `ol_stream_from_fd`, plus a provenance check read from SO_DOMAIN, SO_TYPE and
 * SO_PROTOCOL: the descriptor must be an Internet (IPv4 or IPv6) stream socket
 * whose protocol is IPPROTO_TCP. A pipe, Unix stream or datagram therefore
 * cannot pose as TCP, and option requests are refused on anything adopted the
 * ordinary way. The check never reads SO_ERROR, so a connection attempt that
 * has not resolved and its own failure still belong to the acquisition.
 */
void *ol_stream_from_fd_tcp(void *engine, int fd, int32_t *error);

/*
 * Prepares an already-connected descriptor, enabling O_NONBLOCK if needed.
 *
 * `error` is optional but is the only supported way to learn the cause. On
 * success it is 0 and the handle is non-NULL. On failure the handle is NULL
 * and *error holds the real refusal, never an invented class:
 *   -EINVAL  NULL engine, negative descriptor, or a socket whose SO_LINGER is
 *            positive (an intentional policy refusal: close must not wait);
 *   -EBADF   F_GETFL failed, so the descriptor itself is not usable;
 *   -ENOMEM  provisional storage refused;
 *   -rc      a pthread primitive returned rc.
 * Any other value is the errno the failing socket/flag call reported. errno is
 * also mirrored on every failure for older one-argument callers, but reading
 * it later is unsupported: a managed thread may resume elsewhere.
 */
void *ol_stream_from_fd(void *engine, int fd, int32_t *error);

/*
 * Fixture-only helpers for exercising a real TCP connection without a public
 * connect/listen API. They create listening and connected endpoints on
 * 127.0.0.1 and return their descriptors; the caller owns them. Compiled only
 * into the instrumented build.
 */
#ifdef OL_TEST_PROBES
void *ol_test_stream_engine_new(int64_t data_capacity);
/* Binds an ephemeral loopback port and starts listening. Returns the fd, or -1. */
int ol_test_tcp_listen(int *out_port);
/* Accepts one pending connection on a listening fd. Returns the fd, or -1. */
int ol_test_tcp_accept(int listen_fd);
/* Connects to 127.0.0.1:port. Returns the connected fd, or -1. */
int ol_test_tcp_connect(int port);
/* Creates a loopback TCP pair; client SO_SNDBUF is limited and peer is blocking. */
int ol_test_tcp_pair(int fds[2], int send_buffer);
int64_t ol_test_tcp_fill_send_buffer(int fd);
/* Closes the peer with SO_LINGER reset semantics. */
int ol_test_tcp_abort_peer(int fd);
int ol_test_tcp_wait_reset(int fd, int timeout_ms);
/* Reads exactly count bytes, retrying interruption; returns 0 or negative errno. */
int ol_test_tcp_read_exact(int fd, unsigned char *buffer, int64_t count);
/* Returns 1 for EOF, 0 for an extra byte, or negative errno. */
int ol_test_tcp_expect_eof(int fd);
int ol_test_write_zero_arm(void);
int ol_test_write_poll_barrier_arm(void);
/* Pauses a positive result before settlement or EAGAIN before permit retirement. */
int ol_test_write_barrier_arm(void);
int ol_test_write_barrier_wait(int timeout_ms);
int64_t ol_test_write_barrier_bytes(void);
int ol_test_write_barrier_resume(void);
/* Pauses one positive read result before native request settlement. */
int ol_test_stream_read_barrier_arm(void);
enum {
    OL_TEST_READ_POSITIVE = 0,
    OL_TEST_READ_BEFORE_CLAIM = 1,
    OL_TEST_READ_NO_PROGRESS = 2,
    OL_TEST_READ_RETRY_CLAIMED = 3,
    OL_TEST_HALF_BEFORE_CLAIM = 4,
    OL_TEST_READ_SHUTDOWN_BEFORE_CLAIM = 5,
    OL_TEST_READ_SHUTDOWN_AFTER_CLAIM = 6,
    OL_TEST_READ_SHUTDOWN_AFTER_SYSCALL = 7
};
int ol_test_stream_read_barrier_arm_point(int point);
int ol_test_stream_read_barrier_wait(int timeout_ms);
int ol_test_stream_wait_half_stop(int timeout_ms);
int64_t ol_test_stream_read_barrier_bytes(void);
int ol_test_stream_read_barrier_resume(void);
/*
 * Pauses after native ack has retired the record, before managed sealing.
 */
int ol_test_stream_ack_barrier_arm(void);
int ol_test_stream_ack_barrier_wait(int timeout_ms);
int ol_test_stream_ack_barrier_resume(void);
/* Test-only count of actual TCP SHUT_WR syscall attempts. */
int32_t ol_test_stream_shutdown_write_calls(void);
/* Count only real SHUT_RD calls, excluding injected failures. */
int32_t ol_test_stream_shutdown_read_calls(void);
int ol_test_stream_fail_next_shutdown_read(int fd, int err);
/* Test-only count of actual option getsockopt/setsockopt attempts. */
int32_t ol_test_stream_tcp_option_calls(void);
/*
 * Test-only observation for the no-prefetch probe. Read poll rounds and
 * syscall lengths are per engine; idle rounds mean neither direction had a
 * queued data request when the poll set was formed.
 */
struct ol_test_stream_read_probe {
    int64_t idle_rounds;
    int64_t read_poll_rounds;
    int64_t read_calls;
    int64_t last_read_key;
    int64_t last_read_size;
    int64_t last_poll_key;
    int64_t last_poll_size;
};
int ol_test_stream_read_probe_snapshot(void *engine, struct ol_test_stream_read_probe *probe);
int ol_test_stream_wait_idle_round(void *engine, int64_t after, int timeout_ms);
/*
 * Creates an OS pipe. Both descriptors come back non-blocking and close-on-exec.
 * Returns 0 on success.
 */
int ol_test_pipe(int fds[2]);
/* Bytes the kernel accepts atomically on one write to this pipe. */
int ol_test_pipe_buf(void);
int ol_test_pipe_one_block(int fd);
/*
 * Breaks the engine's wake channel: the write end is closed, so the next wake
 * write fails. The lane must keep delivering queued completions and must not
 * terminate the process.
 */
int ol_test_break_wake(void *engine);
int ol_test_stream_break_completion(void *engine);
void ol_test_stream_hold_completion(void *engine, int hold);
int ol_test_stream_saturate_completion(void *engine);
int ol_test_stream_fail_next_command(void *engine);
int ol_test_stream_completion_fd(void *engine);
/* 1 after a hard wake failure or read-side EOF. */
int ol_test_notify_broken(void *engine);
/* Test-only: fills the real nonblocking wake writer with duplicate hints. */
int ol_test_stream_saturate_wake(void *engine);
int ol_test_stream_wait_queue(void *engine, int queued, int broken, int timeout_ms);

/* Pauses stop after QUIESCENT is published but before the poll thread is joined. */
int ol_test_exit_barrier_arm(void *engine);
int ol_test_exit_barrier_reached(void *engine);
int ol_test_exit_barrier_resume(void *engine);
int ol_test_exit_barrier_wait(void *engine, int timeout_ms);
enum {
    OL_TEST_STREAM_BEFORE_JOIN,
    OL_TEST_STREAM_AUTH_ACCEPTED,
    OL_TEST_STREAM_AUTH_ACKNOWLEDGED,
    OL_TEST_STREAM_DISPATCH_ENDED_PARK,
    OL_TEST_STREAM_JOIN_WAITING_RECORD
};
int ol_test_stream_lifecycle_barrier_arm(void *engine, int phase);
/* Test-only descriptor observation: 1 open, 0 closed, or a negative errno. */
int ol_test_fd_is_open(int fd);
int ol_test_stream_status_flags(int fd, int make_blocking);
/* Test-only kernel shape: 1 is a pipe, 2 is a TCP socket, 0 is neither. */
int ol_test_stream_fd_kind(int fd);
/* Fails the next native request-storage allocation. */
int ol_test_stream_fail_next_allocation(void);
/* Reports EIO after really releasing the selected descriptor. */
int ol_test_stream_fail_release(int fd);
/* Injects one zero-progress EINTR at the selected operation's syscall seam. */
int ol_test_stream_interrupt_next(int fd, int op);
/* After a real positive read, deliver EIO with that same request's exact count. */
int ol_test_stream_fail_after_prefix(int fd);
/* Injects an old-key clone (mode 1) or a same-key foreign record (mode 2). */
int ol_test_stream_inject_record(int fd, int mode);
/* The managed pending key is installed before native submit signals readiness. */
int ol_test_stream_wait_live_read(int fd, int timeout_ms);
/* Wait for a real nonblocking read on the current generation to return EAGAIN. */
int ol_test_stream_wait_read_eagain(int fd, int timeout_ms);
/* Withholds the next positive read's count on this fd without changing its identity. */
int ol_test_stream_hide_read_count(int fd);
int ol_test_stream_wait_injected_records(int64_t ack_target, int64_t free_target, int timeout_ms);
int64_t ol_test_stream_injected_ack_count(void);
int64_t ol_test_stream_injected_free_count(void);
int64_t ol_test_stream_injected_buffer_get_count(void);
int64_t ol_test_stream_last_buffer_gets(int fd);
/* Duplicates the next submitted read record with the same native pointer. */
int ol_test_stream_replay_next_read(int fd);
int64_t ol_test_stream_replayed_ack_count(void);
int64_t ol_test_stream_replayed_free_count(void);
int ol_test_stream_wait_replayed_records(int64_t ack_target, int64_t free_target, int timeout_ms);
int ol_test_stream_replay_barrier_arm(void);
int ol_test_stream_replay_barrier_wait(int timeout_ms);
int ol_test_stream_replay_barrier_resume(void);
#endif

/* Drops the handle; an unclosed fd is not closed and its original flags are restored. */
int ol_stream_release(void *stream);

/*
 * Exit handshake (§9). These are distinct observable stages, not aliases:
 *   QUIESCENT  no decided record remains queued and no request is pending;
 *              business callbacks have finished, the thread has not exited
 *   JOINED     the poll thread has actually been joined by the manager
 *   DESTROYABLE the final control state is retired; only then may the engine
 *              be released
 * The host returning from `shutdown` proves none of them.
 */
enum {
    OL_STREAM_EXIT_RUNNING = 0,
    OL_STREAM_EXIT_QUIESCENT = 1,
    OL_STREAM_EXIT_JOINED = 2,
    OL_STREAM_EXIT_DESTROYABLE = 3
};

/* Highest stage reached; monotonic and never decreases. */
int ol_stream_exit_stage(void *engine);

/*
 * The barrier: 1 once every queued record has been taken and every request
 * acked, while the poll thread is still running. False before that.
 */
int ol_stream_quiescent(void *engine);

/* Close admission and return independent join control without joining here. */
void *ol_stream_engine_request_shutdown(void *engine);
/* 0 pending, 1 joined, negative errno on a failed join. */
int ol_stream_exit_outcome(void *exit_control);
int ol_stream_ack_exit(void *engine);

#ifdef OL_TEST_PROBES
int ol_stream_engine_joined(void *engine);
int ol_stream_engine_stop(void *engine);
int ol_test_stream_ack_exit_and_wait(void *engine);
#endif

/*
 * Confirms the final control state can be retired: registry empty, every credit
 * returned, thread joined. Sets DESTROYABLE and returns 1 only on success; 0
 * while work is outstanding. The stage stays readable until release.
 */
int ol_stream_engine_ready_to_release(void *engine);

/*
 * Retires the engine's resources: closes the wake channel and marks the block
 * closed so later calls are refused. Refused unless `ready_to_release` already
 * succeeded. The block itself stays allocated, because another thread may be
 * entering an exported call with the old pointer.
 */
int ol_stream_engine_release(void *engine);

/*
 * Frees the engine block. Only valid after `release`, and only when the caller
 * can prove no other thread holds the pointer — the contract is "destroy is the
 * last call". Returns 0 or -EBUSY.
 */
int ol_stream_engine_destroy(void *engine);

#ifdef OL_TEST_PROBES
int ol_stream_engine_free(void *engine);
#endif

/* Requests waiting in the bounded queue. */
int ol_stream_pending(void *engine);

/* Decided requests waiting to be taken. */
int ol_stream_pending_done(void *engine);


/* Native authority and completion storage, excluding the variable payload. */
int64_t ol_stream_request_overhead(void);

/*
 * Creates a request. `size` must be positive for read and write, zero for the
 * half-close and close operations. Returns NULL with errno set; ownership stays here.
 */
void *ol_stream_request_new(void *stream, int op, int64_t size, int64_t key);

/*
 * Connected-TCP option request. The query constructor reads one effective
 * value; the apply constructor applies the ordered batch. Both live in private
 * control-only storage, so the shared request header and the ordinary
 * directional reservation do not change. Returns NULL with errno set and
 * leaves ownership here. Accepted only on a descriptor adopted with the
 * Internet TCP profile, and the ordinary constructor refuses this opcode.
 */
void *ol_stream_tcp_query_new(void *stream, int option, int64_t key);
void *ol_stream_tcp_apply_new(void *stream, const int *tags, const int64_t *values, int count, int64_t key);

/* Native buffer for this request; valid until the request handle is freed. */
uint8_t *ol_stream_request_buffer(void *request);

/* Uses that buffer as the read destination instead of an internal copy. */
int ol_stream_request_borrow(void *request, uint8_t *destination);

int ol_stream_request_stop(void *request, int stop_code);

/*
 * Decides an owned request from values the manager already knows, without
 * waiting for an attempt. Used when submission is refused after the host has
 * delegated the request, so the authority still yields exactly one result.
 * Returns 0, or -EBUSY if the request was already decided or claimed.
 */
int ol_stream_request_decide(void *request, int status, int64_t count);
int ol_stream_request_status(void *request);
/* Sealed SHUT_RD fact, independent of stop: -1 not executed, 0 success,
 * positive errno on failure, -2 wrong request or not yet decided. */
int32_t ol_stream_request_read_shutdown_result(void *request);

/* Caller-supplied key, so a record can be matched to its admission. */
int64_t ol_stream_request_key(void *request);

/*
 * The sealed causes of this generation (§5.1). Valid once the request has been
 * decided and before it is acked; each later cause keeps its own errno and
 * progress and is never part of the top-level amount.
 */
int ol_stream_request_first_native(void *request);
/* Supplementary reason for the selected socket data failure, never for a
 * losing result. Zero also covers all other endpoint kinds and controls. */
enum {
    OL_STREAM_REASON_NONE = 0,
    OL_STREAM_REASON_SOCKET_RESET = 1,
    OL_STREAM_REASON_SOCKET_BROKEN_PIPE = 2
};
int ol_stream_request_failure_reason(void *request);
int ol_stream_request_later_count(void *request);
/* Returns 0 and writes the cause, or -ERANGE past the end. */
int ol_stream_request_later(void *request, int index, int *kind, int *native, int64_t *bytes);
int64_t ol_stream_request_count(void *request);
int64_t ol_stream_request_value(void *request);

/* Submits an owned request; a non-zero return leaves ownership with the caller. */
int ol_stream_submit(void *engine, void *request);

/* Takes the next decided request, or NULL when the queue is empty. */
void *ol_stream_take(void *engine);
/* Leaves records queued while the dispatcher has an unseen hard wake fault. */
void *ol_stream_take_dispatch(void *engine);

/* Releases native accounting exactly once; request buffer remains until free. */
void ol_stream_ack(void *engine, void *request);

/* Frees a request handle; only valid after it has been acked or never submitted. */
void ol_stream_request_free(void *request);

/* `shutdown(SHUT_WR)` result for a half-closed endpoint: 0 or a positive errno. */
int ol_stream_shutdown_result(void *stream);

/* Descriptor number released by this endpoint, or -1 until one was released. */
int64_t ol_stream_released_fd(void *stream);

void ol_stream_trace_set(int level);

#ifdef __cplusplus
}
#endif

#endif /* OROS_LINUX_OL_STREAM_H */
