/*
 * Oros Linux native network provider - C ABI for the managed layer.
 *
 * Scope: bounded, non-blocking TCP connect/accept and UDP send/receive on
 * Linux, driven by one opt-in reactor thread per engine. This layer never
 * resolves names, never owns a managed object and never runs a managed
 * callback: the adapter copies addresses in as raw octets and copies results
 * out as raw octets plus metadata.
 *
 * Contract (see docs/oros/native-io.md and docs/oros/wirestack-interfaces.md):
 *   - Every exported call is a bounded state operation: no I/O wait, no
 *     thread join, no managed memory access.
 *   - One thread owns every system call. Requests live in a bounded queue; the
 *     engine caps the number of active requests and the total native payload
 *     at creation, and refuses staging (-EBUSY) beyond either cap.
 *   - A permit authorizes exactly one attempt. `EAGAIN`/`EWOULDBLOCK` and a
 *     zero-progress `EINTR` spend the permit without deciding; the next
 *     attempt needs a new one. A stop that wins before the permit performs no
 *     system call.
 *   - A stop that wins after the syscall but before the result is sealed
 *     publishes the stop class with the amount actually transferred, and any
 *     descriptor the syscall produced is reclaimed, so no late success leaks.
 *   - Completion and command channels are distinct. A wake byte is a hint,
 *     never a fact: records live in the ready queue, and the arm flag is
 *     cleared only by an observation of an empty queue.
 *   - SIGPIPE can reach neither the reactor nor a caller: both channels are
 *     AF_UNIX stream sockets and every write carries MSG_NOSIGNAL, and the
 *     reactor also blocks SIGPIPE for its whole lifetime.
 *
 * Status domain (see ol_net_result_status):
 *   0            success (the operation completed, possibly a zero-byte
 *                datagram or a zero-length receive)
 *   > 0          the native errno of the operation itself (ECONNREFUSED,
 *                ECONNRESET, ETIMEDOUT, ...)
 *   OL_NET_CANCELLED / OL_NET_TIMEOUT / OL_NET_CLOSED
 *                an Oros stop class: the caller's own stop code, negative.
 *                `ol_net_result_native` keeps the errno observed in the same
 *                generation when one was, so a real error is never lost.
 *   OL_NET_NOT_DECIDED
 *                the request has not been decided yet.
 *
 * Sentinel decisions:
 *   - Functions returning a handle return NULL on failure and, where a
 *     `int32_t *error` out-parameter exists, store the negative errno there
 *     and in errno.
 *   - Functions returning int32_t return 0 for success or a negative errno for
 *     a refused call. These are call failures, never I/O results.
 *   - `ol_net_take_fd` returns the descriptor (which may be 0) or -ENOENT.
 *   - `ol_net_address` returns the octet count (4 or 16) or a negative errno;
 *     a handle that carries no address returns 0.
 */

#ifndef OROS_LINUX_OL_NETWORK_H
#define OROS_LINUX_OL_NETWORK_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Opcodes carried by ol_net_prepare(). */
enum {
    OL_NET_CONNECT = 1, /* TCP connect; creates its own socket (endpoint NULL) */
    OL_NET_ACCEPT = 2,  /* TCP or AF_UNIX stream accept on a listener endpoint */
    OL_NET_RECVFROM = 3, /* one datagram receive on a datagram endpoint */
    OL_NET_SENDTO = 4,  /* one datagram send to an explicit address or name */
    OL_NET_SEND = 5,   /* one datagram send to the connected peer */
    OL_NET_UNIX_CONNECT = 6, /* one AF_UNIX stream connect, no endpoint */
    /*
     * One endpoint-bound AF_UNIX datagram peer change: a zero-payload request
     * that connects the endpoint's own socket to the destination staged with
     * ol_net_request_unix_peer(). Success records the kernel's actual peer;
     * it is the only path that installs a connected-send destination.
     */
    OL_NET_UNIX_PEER = 7
};

/* Unix address tags carried by ol_net_unix_listener/ol_net_unix_address.
 * An abstract name keeps its exact bytes, including embedded and trailing NUL;
 * an unnamed address is an observation only and is never a target. */
#define OL_NET_UNIX_PATHNAME 1
#define OL_NET_UNIX_ABSTRACT 2
#define OL_NET_UNIX_UNNAMED 3

/* Internet socket failure sites, not public lifecycle ordinals. A winning stop has no
 * failure stage even when a late errno remains available for diagnostics. */
enum {
    OL_NET_STAGE_NONE = 0,
    OL_NET_STAGE_CONFIGURE = 1,
    OL_NET_STAGE_BIND = 2,
    OL_NET_STAGE_CONNECT = 3,
    OL_NET_STAGE_ACCEPT = 4,
    OL_NET_STAGE_CREATE = 5,
    OL_NET_STAGE_LISTEN = 6,
    OL_NET_STAGE_GET_LOCAL = 7,
    OL_NET_STAGE_GET_PEER = 8,
    OL_NET_STAGE_GET_OPTION = 9,
    OL_NET_STAGE_SEND = 10,
    OL_NET_STAGE_RECEIVE = 11,
    OL_NET_STAGE_PORT_DISCONNECT = 12,
    OL_NET_STAGE_PORT_REBIND = 13,
    OL_NET_STAGE_PEER_VERIFY = 14
};

/* Portable tags for the final connect(2) or SO_ERROR result, not errno. */
enum {
    OL_NET_CONNECT_UNCLASSIFIED = 0,
    OL_NET_CONNECT_REFUSED = 1,
    OL_NET_CONNECT_HOST_UNREACHABLE = 2,
    OL_NET_CONNECT_NETWORK_UNREACHABLE = 3,
    OL_NET_CONNECT_RESET = 4,
    OL_NET_CONNECT_BROKEN_PIPE = 5,
    OL_NET_CONNECT_TIMED_OUT = 6
};

/* Address family selector for raw octet addresses. The octet count must be 4
 * for OL_NET_FAMILY_INET and 16 for OL_NET_FAMILY_INET6. */
#define OL_NET_FAMILY_INET 4
#define OL_NET_FAMILY_INET6 6

/*
 * Stop classes, numerically identical to the stream lane's shared stop domain.
 * `ol_net_request_stop` accepts negative classes other than the undecided
 * sentinel and echoes the winning class unchanged.
 */
#define OL_NET_CANCELLED (-1)
#define OL_NET_TIMEOUT (-2)
#define OL_NET_CLOSED (-3)

/* A request that has not been decided yet, outside the settled domain. */
#define OL_NET_NOT_DECIDED INT32_MIN

/*
 * Sentinel for a Unix listener whose VFS work was logically stopped before it
 * could be published. It is a state/refusal value, never an errno:
 * OL_NET_CLOSED (-3) aliases -ESRCH and -ECANCELED is a real native class, so
 * a stop that won before bind/listen must not be reported as either. Every
 * genuine negative native outcome keeps its own errno.
 *
 * `ol_net_listener_state` returns this when a close or engine stop fenced a
 * listener before its worker ran the VFS call, and when a descriptor a late
 * open produced was released instead of published (the node is never
 * unlinked). Its optional out-parameters carry the winning logical class and
 * the exact native errno, so the managed side settles from one snapshot
 * instead of guessing. `ol_net_unix_listener` stores it in *error when
 * admission itself was fenced by an engine stop or closure, or when shutdown
 * sealed the worker slot; the managed side then owns the original stop class.
 */
#define OL_NET_LISTENER_STOPPED INT32_MIN

/*
 * OL_NET_UNIX_PEER result discriminator, read through ol_net_result_value().
 * The value is 1 once the kernel really accepted the new peer, and it stays 1
 * even when a stop wins the published class: the managed caller then retires
 * the endpoint instead of keeping a stale usable peer. It is 0 when no kernel
 * peer change happened (a pre-permit stop, slot contention, a skip, or a
 * refusal). A genuine connect refusal leaves the previous kernel peer in
 * place and publishes its errno with value 0, so the recorded peer stays
 * usable. It is also 1 when the kernel really moved the peer but the actual
 * name could not be read back or represented: that record is a decided failure
 * carrying the real errno (ENAMETOOLONG for a kernel-accepted 108-byte name) in
 * both the status and the native field, with no peer name reported -- never a
 * success with a missing peer.
 *
 * For OL_NET_SENDTO/SEND the value is the sent octet count, and for
 * OL_NET_RECVFROM the full datagram length.
 */
#define OL_NET_UNIX_PEER_CHANGED 1

/* Staging refusal for a request larger than the whole native payload budget;
 * numeric equal to E2BIG so the header needs no system include. */
#define OL_NET_LIMIT_REFUSED (-7)

/* Address selectors for ol_net_address(). */
#define OL_NET_ADDR_LOCAL 0 /* getsockname of the endpoint or socket */
#define OL_NET_ADDR_PEER 1  /* getpeername, accept peer, connect target, or
                               the source of the received datagram */
#define OL_NET_ADDR_ATTEMPTED_PEER 2 /* only a decided classified IP connect failure */
/*
 * Provenance selectors, shared by the IP and Unix address entry points. They
 * never fall back to a staged target or to a configured name: each reports
 * exactly one fact, or absence.
 *
 * ATTEMPTED_LOCAL is the exact name handed to the bind that really entered the
 * kernel for this generation. A pathname bind refused before the syscall (a
 * pre-claim stop, slot contention, socket creation failure) reports nothing.
 * ATTEMPTED_PEER for a Unix stream request is the exact connect destination
 * that a connect(2) which really entered the kernel used.
 *
 * OBSERVED_PEER reports only a name the kernel itself supplied for the address
 * of this record's own socket (the accept peer, a real getpeername, a connect
 * that really succeeded). A configured listener name is never a substitute.
 * OBSERVED_LOCAL is the recorded actual local name of a request.
 */
#define OL_NET_ADDR_ATTEMPTED_LOCAL 3
#define OL_NET_ADDR_OBSERVED_LOCAL 4
#define OL_NET_ADDR_OBSERVED_PEER 5

/* Exit handshake stages; monotonic, never decreasing (see ol_net_exit_stage). */
enum {
    OL_NET_EXIT_RUNNING = 0,     /* requests and the reactor are live */
    OL_NET_EXIT_QUIESCENT = 1,   /* nothing queued or outstanding, thread live */
    OL_NET_EXIT_JOINED = 2,      /* the reactor thread was actually joined */
    OL_NET_EXIT_DESTROYABLE = 3  /* terminal control state retired */
};

/*
 * Creates an engine and starts exactly one reactor thread.
 * `request_capacity` bounds active requests (prepared until acked) and the
 * number of endpoints; `payload_capacity` bounds the sum of native request
 * payload bytes. Returns NULL and stores a negative errno in *error (and
 * errno) on failure; no partially published engine is returned.
 */
void *ol_net_new(int64_t request_capacity, int64_t payload_capacity, int32_t *error);

/*
 * Transfers ownership of the completion-channel read end exactly once.
 * The descriptor is a non-blocking, close-on-exec AF_UNIX stream socket end;
 * the engine keeps only the write end and never reads it. After the transfer
 * this call returns -EBADF. Adoption is the caller's job (a qualified
 * LinuxStreamEngine reserved for completion control).
 */
int32_t ol_net_take_wake_fd(void *engine);

/*
 * Creates a listening TCP socket bound to the given raw address (port 0 asks
 * the kernel for an ephemeral port) and starts listening with `backlog`.
 * Returns NULL and stores a negative errno on failure.
 */
void *ol_net_listener(void *engine, const uint8_t *octets, int32_t family, int32_t port,
                      int32_t scope_id, int32_t backlog, int32_t *error);

/* All fields are int32_t for the managed copy-in ABI.
 * ipv6_only: -1 leaves the default. Accepted boolean options: 0 leaves
 * the default, -1 disables, 1 enables. Zero buffer sizes keep defaults. */
struct ol_net_listener_config {
    int32_t backlog;
    int32_t reuse_address;
    int32_t reuse_port;
    int32_t ipv6_only;
    int32_t receive_bytes;
    int32_t send_bytes;
    int32_t accepted_no_delay;
    int32_t accepted_keep_alive;
    int32_t accepted_receive_bytes;
    int32_t accepted_send_bytes;
};

/* Copies configuration before return; address is [family, port, scope_id]. */
void *ol_net_listener_configured(void *engine, const uint8_t *octets, const int32_t address[3],
                                 const struct ol_net_listener_config *config, int32_t *error);

/* address = [family, port, scope_id]. NULL config selects default options and
 * default_backlog; otherwise config supplies backlog. The caller owns both
 * result words: [negative errno or zero, bind(2) itself failed (0/1)]. */
void *ol_net_listener_result(void *engine, const uint8_t *octets, const int32_t address[3],
                             const struct ol_net_listener_config *config, int32_t default_backlog, int32_t result[2]);

/* Same inputs; result = [negative errno or zero, OL_NET_STAGE_*]. */
void *ol_net_listener_result_v2(void *engine, const uint8_t *octets, const int32_t address[3],
                                const struct ol_net_listener_config *config, int32_t default_backlog, int32_t result[2]);

/*
 * Read-only kernel socket options of a published TCP listener.
 *
 * The handle must be a native TCP listener: an OL_NET_ACCEPT endpoint on an
 * Internet address family. Only these five queries exist. There is no setting,
 * no raw descriptor, no option number and no generic passthrough, so a caller
 * observes the binding policy but can never change a live listener. The value
 * is the kernel's effective value, read with getsockopt under the engine lock
 * and the endpoint's own lock, so it is the same fact a bind-policy check
 * would see. Buffers are the effective sizes the kernel reports (for example
 * the doubled size of a requested SO_RCVBUF), never the requested numbers.
 *
 * The whole result is the status:
 *   0             *value holds the kernel's effective value.
 *   -EINVAL       NULL endpoint, NULL value, or a tag outside 1..5.
 *   -EBADF        the engine is stopping, or the listener is closing, retired,
 *                 or holds no descriptor.
 *   -EBUSY        an accept record still references this listener. A query and
 *                 an accept are mutually exclusive on one endpoint; the caller
 *                 retries after that record was taken, acknowledged and freed.
 *   -EAFNOSUPPORT the handle is not a native TCP listener (UDP, Unix stream and
 *                 Unix datagram endpoints included), or Ipv6Only is queried on
 *                 an IPv4 listener.
 *   -EIO          the kernel returned a value of the wrong size.
 * A refusal never writes *value, and no call allocates, exposes a descriptor,
 * or changes any option. Precedence: shape (-EINVAL), handle identity
 * (-EAFNOSUPPORT), retirement (-EBADF), arbitration (-EBUSY), then the family
 * check for Ipv6Only (-EAFNOSUPPORT).
 */
enum ol_net_tcp_listener_option_name {
    OL_NET_TCP_LISTENER_REUSE_ADDRESS = 1,
    OL_NET_TCP_LISTENER_REUSE_PORT = 2,
    OL_NET_TCP_LISTENER_RECEIVE_BUFFER = 3,
    OL_NET_TCP_LISTENER_SEND_BUFFER = 4,
    OL_NET_TCP_LISTENER_IPV6_ONLY = 5
};

int32_t ol_net_tcp_listener_option(void *endpoint, int32_t tag, int32_t *value);
/* Negative errno on admission refusal, positive errno after dispatch. */
int32_t ol_net_tcp_listener_option_v2(void *endpoint, int32_t tag, int32_t *value);

/*
 * Creates a bound UDP socket on the given raw address (port 0 = ephemeral).
 * Returns NULL and stores a negative errno on failure.
 */
void *ol_net_datagram(void *engine, const uint8_t *octets, int32_t family, int32_t port,
                      int32_t scope_id, int32_t *error);

struct ol_net_udp_bind_config {
    int32_t reuse_address, reuse_port, ipv6_only, receive_bytes, send_bytes;
};

/* Creates a peer-controllable datagram with a stable local port for AF_UNSPEC. */
void *ol_net_udp(void *engine, const uint8_t *octets, const int32_t address[3],
                const struct ol_net_udp_bind_config *config, int32_t *error);

/* NULL config selects plain datagram mode. result = [negative errno or zero,
 * OL_NET_STAGE_*]. Bind means the original bind, never the later port lock. */
void *ol_net_udp_result(void *engine, const uint8_t *octets, const int32_t address[3],
                        const struct ol_net_udp_bind_config *config, int32_t result[2]);

/*
 * Creates a bound AF_UNIX datagram endpoint from exact name bytes.
 *
 * Same name rules, same admission, same readiness and early-stop state as
 * ol_net_unix_listener: OL_NET_UNIX_PATHNAME runs its bind on the shared
 * single-slot worker and reports state 0 until the real bind returned, while
 * OL_NET_UNIX_ABSTRACT is bound before this call returns and reports 1.
 * ol_net_listener_state is the authority fact for both. A pathname node is
 * never unlinked, and no request may be staged against a handle whose state is
 * not 1 (-EBADF, exactly as for a listener).
 *
 * Data operations on the returned handle reuse the ordinary opcodes:
 * OL_NET_RECVFROM (owned receive: exact source, copied prefix, full length),
 * OL_NET_SENDTO (explicit destination staged with
 * ol_net_request_unix_peer), and OL_NET_SEND (connected peer). A peer change
 * is the endpoint-bound, zero-payload OL_NET_UNIX_PEER request. No fd is ever
 * transferred for any of them.
 *
 * Returns NULL and stores a negative errno in *error on refusal, except when
 * admission is fenced by an engine stop or closure: then *error is
 * OL_NET_LISTENER_STOPPED, the state sentinel outside the errno domain.
 *
 * `ol_net_unix_address(handle, OL_NET_ADDR_ATTEMPTED_LOCAL, ...)` reports the
 * exact bind input once the worker's bind(2) really entered the kernel, and
 * nothing when the open was skipped or failed before the syscall. The bound
 * name reported by OL_NET_ADDR_LOCAL is the configured target, not evidence
 * that a bind was attempted.
 */
void *ol_net_unix_datagram(void *engine, int32_t kind, const uint8_t *name, int32_t name_len,
                           int32_t *error);

/*
 * Creates a listening AF_UNIX stream endpoint from exact name bytes.
 *
 * `kind` is OL_NET_UNIX_PATHNAME (1..107 bytes, no NUL, no lexical
 * normalization) or OL_NET_UNIX_ABSTRACT (1..107 arbitrary bytes; leading,
 * embedded and trailing NUL are significant). An unnamed endpoint is refused:
 * it is not a bind target. `backlog` is 1..65535. The pathname node is never
 * unlinked, by this call or by any later close.
 *
 * An abstract listener is bound and listening before this call returns and
 * reports state 1 immediately. A pathname listener is admitted immediately
 * but its VFS bind/listen runs on the engine's lazy single-slot worker, so the
 * returned handle may still report state 0 (opening) and ol_net_prepare()
 * refuses an accept against it with -EBADF until it is really ready. The state
 * becomes 1 only when the real bind and listen returned. That single slot is
 * shared with pathname connects; while it is occupied this call fails with
 * -EBUSY and starts nothing. Readiness is signalled on the engine's normal
 * completion hint, but the hint only wakes the dispatcher:
 * ol_net_listener_state() is the authority fact, and the dispatcher re-reads
 * it after every wake. A close requested while a listener is still opening
 * does not wait: the late outcome is still harvested, so any descriptor the
 * open produced is released (the node is still never unlinked) and the
 * listener then reports OL_NET_LISTENER_STOPPED.
 *
 * Returns NULL and stores a negative errno in *error on refusal, except when
 * admission is fenced by an engine stop or closure: then *error is
 * OL_NET_LISTENER_STOPPED, the state sentinel outside the errno domain.
 */
void *ol_net_unix_listener(void *engine, int32_t kind, const uint8_t *name, int32_t name_len,
                           int32_t backlog, int32_t *error);

/*
 * Same open, reporting in the same call whether this open's bind(2) really
 * entered the kernel. It exists because a synchronously refused abstract open
 * returns NULL and owns no handle to query, while its refusal is still a
 * provable failed attempt. `bind_entered` (optional) is set to 0 on entry and
 * to 1 only when bind(2) was actually issued for this call; a validation
 * refusal, allocation failure, socket-creation failure or engine fence leaves
 * it 0. Nothing else changes: the return value, *error domain and every other
 * contract are identical to the corresponding entry point above.
 *
 * A pathname open defers its bind to the shared worker, so bind_entered is
 * always 0 here; that handle reports OL_NET_ADDR_ATTEMPTED_LOCAL only once its
 * worker really ran bind(2).
 */
void *ol_net_unix_listener_result(void *engine, int32_t kind, const uint8_t *name,
                                  int32_t name_len, int32_t backlog, int32_t *error,
                                  int32_t *bind_entered);
void *ol_net_unix_datagram_result(void *engine, int32_t kind, const uint8_t *name,
                                  int32_t name_len, int32_t *error, int32_t *bind_entered);

/*
 * The authority fact, plus an atomic snapshot of how the open settled.
 *
 * Return value:
 *   1   the descriptor is open (bound and listening), or a synchronously
 *       opened endpoint is usable.
 *   0   a pathname worker is still opening it.
 *   <0  settled: negated errno if the syscall failure was sealed without a
 *       preceding stop; otherwise OL_NET_LISTENER_STOPPED with the winning
 *       logical class. A non-listening endpoint reports OL_NET_CLOSED once
 *       its descriptor is really closed.
 *
 * `stop_code` (optional) receives the winning logical stop class: 0 for a ready
 * or still-opening handle, OL_NET_CANCELLED/OL_NET_TIMEOUT when the caller
 * offered that class first, and OL_NET_CLOSED when the engine fence won.
 * A failure sealed before a later stop keeps class 0.
 *
 * `native_errno` (optional) receives the exact positive errno of an admitted
 * attempt that really failed, including a failure observed after a stop won.
 * It is 0 if the open was skipped, succeeded, or made no syscall.
 *
 * Both facts are read under the same endpoint lock as the state, so a
 * concurrent publication can never be paired with a stale class. Pass NULL for
 * either when only readiness is being polled. This is the fact behind the
 * completion hint; the hint is never itself the state.
 */
int32_t ol_net_listener_state(void *endpoint, int32_t *stop_code, int32_t *native_errno);

/*
 * Stages the exact destination of an OL_NET_UNIX_CONNECT request, an explicit
 * OL_NET_SENDTO on a Unix datagram endpoint, or an OL_NET_UNIX_PEER change.
 * Only valid before submission and only for those opcodes (a Unix datagram
 * request refuses the IP peer entry point instead). Pathname bytes are copied
 * as-is; abstract bytes keep their exact length, embedded trailing NUL
 * included. The copy is only a target: it never becomes reported peer
 * metadata by itself.
 */
int32_t ol_net_request_unix_peer(void *request, int32_t kind, const uint8_t *name,
                                 int32_t name_len);

/*
 * Copies the exact Unix name of `handle` (endpoint or request). `kind` returns
 * OL_NET_UNIX_PATHNAME, OL_NET_UNIX_ABSTRACT, OL_NET_UNIX_UNNAMED, or 0 when
 * that address was never recorded. Returns the name byte count, which is 0 for
 * an unnamed or absent address, or a negative errno (-EINVAL bad handle or
 * selector, -ERANGE short buffer). Nothing is padded, trimmed or NUL-added.
 * `which` uses OL_NET_ADDR_LOCAL/OL_NET_ADDR_PEER. For a Unix datagram
 * endpoint, PEER is the kernel's own connected peer as read back by
 * getpeername: never a staged target and never the local name. A successful
 * getpeername reports that exact name; `ENOTCONN` is a genuine absence and
 * reports OL_NET_UNIX_UNNAMED with length 0; anything else -- including a name
 * the kernel supplies but the published 1..107-byte bound cannot represent --
 * reports no peer (kind 0, length 0), and a peer change that hit that case is
 * the decided failure described at OL_NET_UNIX_PEER_CHANGED. A Unix datagram
 * request's PEER is the kernel source of a receive or the peer that a mutation
 * really confirmed and could report; a staged target alone never becomes a
 * reported peer.
 */
int32_t ol_net_unix_address(void *handle, int32_t which, int32_t *kind, uint8_t *name,
                            int32_t capacity);

/* Caller owns a pin and excludes data operations. NULL octets disconnects.
 * `issued` distinguishes validation refusal from possible kernel mutation. */
int32_t ol_net_udp_set_peer(void *endpoint, const uint8_t *octets, const int32_t address[3], int32_t *issued);
/* Same exclusion. Nonzero site means issued, even on success. On failure
 * it identifies the operation or PEER_VERIFY for a postcondition violation. */
int32_t ol_net_udp_set_peer_v2(void *endpoint, const uint8_t *octets, const int32_t address[3], int32_t *site);

enum ol_net_udp_option_name {
    OL_NET_UDP_REUSE_ADDRESS = 1,
    OL_NET_UDP_REUSE_PORT = 2,
    OL_NET_UDP_IPV6_ONLY = 3,
    OL_NET_UDP_BROADCAST = 4,
    OL_NET_UDP_RECEIVE_BUFFER = 5,
    OL_NET_UDP_SEND_BUFFER = 6,
    OL_NET_UDP_MULTICAST_TTL = 7,
    OL_NET_UDP_MULTICAST_HOPS = 8,
    OL_NET_UDP_MULTICAST_LOOPBACK = 9,
    OL_NET_UDP_MULTICAST_INTERFACE = 10
};

/* Same endpoint exclusion as peer control. For get, value is output only. */
/* v2: zero on success, negative errno before control admission, positive
 * errno from dispatch (including unsupported options) or the syscall.
 * Original entries retain negative errno for both kinds of failure. */
int32_t ol_net_udp_option_v2(void *endpoint, int32_t name, int32_t setting, int32_t *value);
int32_t ol_net_udp_membership_v2(void *endpoint, const uint8_t *octets, int32_t family, int32_t interface_index,
                                int32_t join);
int32_t ol_net_udp_option(void *endpoint, int32_t name, int32_t setting, int32_t *value);
int32_t ol_net_udp_membership(void *endpoint, const uint8_t *octets, int32_t family, int32_t interface_index,
                              int32_t join);

/*
 * Requests endpoint closure. With no request in flight the descriptor is
 * closed here; otherwise closure is deferred until the last original request
 * referencing the endpoint is decided, and `ol_net_endpoint_closed` turns 1
 * exactly when the descriptor is really gone. This call never waits: a
 * pathname listener whose worker is still opening is fenced here, and the
 * harvest releases a late descriptor (or publishes the open failure) later.
 * Idempotent; 0 or negative errno. Callers in a managed gate observe progress
 * through ol_net_listener_state/ol_net_endpoint_closed and only then free.
 */
int32_t ol_net_endpoint_close(void *endpoint);

/*
 * Two-phase early stop for an admitted but unpublished listener.
 *
 * Latches exactly the same `closing` fact as `ol_net_endpoint_close`, under
 * `ep->mu` only, and does nothing else: no descriptor close, no channel write,
 * no callback, no engine lock, no managed callback. It is therefore callable
 * while the parent arbiter is locked, with a valid pinned handle. The handle
 * stays valid because a pinned endpoint cannot be freed and its engine cannot
 * be destroyed underneath the call.
 *
 * A worker that has not yet claimed the job observes `closing` under `ep->mu`
 * before any VFS call and creates no node at all; `ol_net_listener_state`
 * then reports OL_NET_LISTENER_STOPPED. An open already inside the kernel
 * completes normally, and its descriptor waits in `unix_pending` until the
 * harvest releases it (the node is never unlinked). The descriptor stays open
 * until the ordinary `ol_net_endpoint_close`, which performs the real close and
 * the reactor wake; this call never substitutes for it.
 *
 * `stop_code` is the caller's winning class for a settlement that has not been
 * published: 0 (none yet), OL_NET_CANCELLED, OL_NET_TIMEOUT, or OL_NET_CLOSED.
 * It is remembered only while the open is still unpublished and no class is
 * latched, so an engine fence that already won still reports Closed and a
 * sealed terminal failure is never rewritten. Anything else is -EINVAL.
 *
 * 0: the fact is latched (also when it was already latched). -EINVAL: a class
 * outside the normalized set, or not a live Unix endpoint handle -- an IP
 * endpoint has no deferred open to fence and belongs to ol_net_endpoint_close
 * alone. Never blocks and never waits for the worker.
 */
int32_t ol_net_endpoint_offer_close(void *endpoint, int32_t stop_code);

/* 1 once the endpoint's descriptor has been closed, 0 otherwise. A pathname
 * listener whose worker is still opening reports 0 even after a close request
 * was fenced: the descriptor is not released until the harvest runs. */
int32_t ol_net_endpoint_closed(void *endpoint);
/* Read before free, with the handle held. Positive errno from the one
 * Internet descriptor close; zero if none. Never retry that descriptor. */
int32_t ol_net_endpoint_close_error(void *endpoint);

/*
 * Frees a closed endpoint handle. Refuses with -EBUSY while the descriptor is
 * still open or a request still references it. After success the pointer is
 * invalid; the owner must exclude further calls on it.
 */
int32_t ol_net_endpoint_free(void *endpoint);

/*
 * Copies the raw IP octets of `handle` (endpoint or request) for `which` into
 * `octets` and writes the metadata. `capacity` must hold 4 or 16 octets.
 * Returns the octet count, 0 when that address was never recorded, or a
 * negative errno (-EINVAL bad handle/selector, -ERANGE short buffer).
 */
int32_t ol_net_address(void *handle, int32_t which, uint8_t *octets, int32_t capacity,
                       int32_t *family, int32_t *port, int32_t *scope_id);

/*
 * Stages one request. `size` is the payload bytes (receive buffer capacity or
 * send length; 0 is legal and means a zero-byte datagram receive probe or an
 * empty datagram send, and is mandatory for CONNECT/ACCEPT). `endpoint` must
 * be NULL for CONNECT and the matching endpoint for the other opcodes.
 *
 * The reservation is taken here, and the exact refusal is reported through
 * *error so the managed side never has to guess and never reads a stale errno
 * from another thread. *error is 0 together with a non-NULL handle, or one of:
 *   -EINVAL    invalid staging: bad opcode, negative size, endpoint required
 *              or forbidden for this opcode, payload where none is allowed, an
 *              endpoint owned by another engine, or an endpoint of the wrong
 *              family for the opcode (a datagram endpoint cannot accept).
 *   -EBUSY     contention: the request cap is full, or the request fits the
 *              payload budget but not its free part right now. Only this code
 *              maps to a capacity-class Busy, and waiting can resolve it.
 *   -E2BIG     the request is larger than the entire payload budget, so no
 *              amount of waiting can admit it. Maps to a limit refusal
 *              (Oros LimitExceeded), never to Busy.
 *   -ECANCELED admission fenced by ol_net_stop or engine closure;
 *   -EBADF     closed engine, or an invalid/closing endpoint handle;
 *   -ENOMEM    native allocation failure, never a capacity refusal.
 * On any failure the caller owns nothing. errno is mirrored for native
 * debugging only and is not part of the contract.
 */
void *ol_net_prepare(void *engine, int32_t op, void *endpoint, int64_t size, int64_t key,
                     int32_t *error);

/*
 * Copies the peer/source address for CONNECT and SENDTO from raw octets.
 * Only valid before submission; returns 0 or a negative errno. The native
 * copy is what the reactor uses, so no managed address crosses the poll.
 */
int32_t ol_net_request_peer(void *request, const uint8_t *octets, int32_t family, int32_t port,
                            int32_t scope_id);

/* Stages exact TCP options on an unpublished CONNECT request. Zero buffer
 * sizes leave the kernel default. This copies values, not a managed address. */
int32_t ol_net_request_tcp_options(void *request, int32_t no_delay, int32_t keep_alive,
                                  int32_t receive_bytes, int32_t send_bytes);

/* Native payload for this request; NULL when size is 0. Valid until free. */
uint8_t *ol_net_request_buffer(void *request);

/*
 * Submits a prepared request. A non-zero return (-EBUSY already submitted,
 * -ECANCELED fenced or endpoint closing, -EINVAL missing peer) leaves
 * ownership with the caller, which must roll back with ol_net_free.
 */
int32_t ol_net_submit(void *engine, void *request);

/* Latches the first negative stop class; 1 if applied, 0 if already decided
 * or stopped, -EINVAL for NULL or an invalid class. Never blocks. */
int32_t ol_net_request_stop(void *request, int32_t stop_code);

/*
 * The same latch, with no engine lock, channel write or tracing: exactly one
 * request mutex. A synchronous inherited-stop path can offer the class without
 * diagnostic I/O or an unbounded wake under its own lock. 1 applied, 0 already
 * latched/decided, -EINVAL malformed. A wake is not required for correctness:
 * the latched class is the fact, and the ordinary reactor round still observes
 * it.
 */
int32_t ol_net_offer_stop(void *request, int32_t stop_code);

/*
 * Takes the next decided request, or NULL when the ready queue is empty. The
 * empty observation also clears the arm flag under the same lock producers
 * arm under, so a record queued after it always wakes again.
 */
void *ol_net_take(void *engine);

/*
 * Returns the first hard channel error as a negative errno exactly once, or 0.
 * The condition stays latched internally; a fault never discards a queued
 * record, so callers keep taking until the queue is empty.
 */
int32_t ol_net_take_fault(void *engine);

/* Decided status in the domain documented above. */
int32_t ol_net_result_status(void *request);

/*
 * Bytes actually transferred: the copied prefix for RECVFROM, the sent length
 * for SENDTO, 0 for CONNECT/ACCEPT and for any failed attempt.
 */
int64_t ol_net_result_count(void *request);

/*
 * The kernel's full datagram length for RECVFROM (>= count, larger than count
 * on MSG_TRUNC truncation); equal to count for SENDTO; 0 otherwise.
 */
int64_t ol_net_result_value(void *request);

/* The native errno observed in this generation, or 0 if none. */
int32_t ol_net_result_native(void *request);

/* One of the OL_NET_CONNECT_* tags; zero for unclassified, infrastructure
 * failure, a winning stop, success, or a result that is not yet decided. */
int32_t ol_net_result_connect_error(void *request);

/* Under the same decision lock as the status. Zero before a decision or
 * without a classified site. OL_NET_ADDR_PEER is the input target for
 * OL_NET_STAGE_CONNECT and the observed peer for OL_NET_STAGE_GET_LOCAL. */
int32_t ol_net_result_socket_stage(void *request);

/*
 * Transfers the socket produced by a successful CONNECT/ACCEPT exactly once.
 * The descriptor comes back non-blocking and close-on-exec. Returns -ENOENT
 * when the request holds no descriptor (not decided, not successful, already
 * taken, or a success reclaimed by a winning stop). An untaken descriptor is
 * closed by ol_net_ack.
 */
int32_t ol_net_take_fd(void *request);

/* Following ol_net_take, returns the request's admission and payload exactly once. */
int32_t ol_net_ack(void *engine, void *request);

/*
 * Frees a request handle. Before submission this also rolls the reservation
 * back; after ack it only releases handle storage.
 * Refuses (-EBUSY) while submitted but not acked.
 */
int32_t ol_net_free(void *request);

/*
 * Fences admission and propagates OL_NET_CLOSED to every queued request;
 * endpoints are marked for closure. Submitted work is still dispatched and
 * decided once. Idempotent and non-blocking.
 */
void ol_net_stop(void *engine);

/*
 * Independent join control, so the caller can wait for the reactor thread
 * without joining it. The returned block outlives the engine until ack_exit.
 */
void *ol_net_request_shutdown(void *engine);

/* 0 while the reactor has not been joined, 1 once joined, negative errno. */
int32_t ol_net_exit_outcome(void *exit_control);

/* Highest stage reached; see the enum above. */
int32_t ol_net_exit_stage(void *engine);

/*
 * Confirms the joined terminal state: everything was taken, acked and no call
 * is in flight. 0 on success, -EBUSY otherwise.
 */
int32_t ol_net_ack_exit(void *engine);

/*
 * 1 only when the engine block may be destroyed: terminal stage reached, no
 * endpoint handle left, no request reservation left, no call in flight.
 */
int32_t ol_net_destroyable(void *engine);

/*
 * Retires the channels and frees the engine. Refuses with -EBUSY unless
 * ol_net_destroyable already reported 1. This is the last call on the handle.
 */
int32_t ol_net_destroy(void *engine);

#ifdef OL_TEST_PROBES
int64_t ol_test_net_completed_destroys(void);
/* 1: manager waited for outstanding ack alone; -1: already quiescent; 0: neither. */
int ol_test_net_record_fence(void *engine);

/*
 * Hard-channel-fault witness, qualification build only.
 *
 * `ol_test_net_break_next_command` retires the internal command lane's write
 * direction once, so the next control wake genuinely fails and the production
 * fault latch runs. The completion lane is untouched: the EOF a borrowed reader
 * then reports is produced by the production path, never by this hook.
 *
 * None of these exist in a shipping archive: the whole block is compiled only
 * with OL_TEST_PROBES, and no production header path names it.
 */
void ol_test_net_break_next_command(void);

/* Observes a real final send after managed retirement and its real peer EOF. */
void ol_test_net_arm_final_hint_fault(void);
int32_t ol_test_net_final_hint_peer_read(void);

/*
 * Early-stop preclaim witness, qualification build only.
 *
 * Point 1 parks before a listener claims the VFS call, 2 before its harvest,
 * 3 after sealing a losing dial but before closing the fd, 4 before sealing a
 * dial, 5 after a real pathname datagram send returned and before it is
 * published, 6 after a real datagram peer change and before it is published,
 * and 7 before a datagram request reads its stop/close facts. Holding another
 * point releases the current one. None of these hooks exists in a shipping
 * archive.
 */
int32_t ol_test_net_worker_hold(void *engine, int32_t point);
int32_t ol_test_net_worker_gate_hit(void *engine);
void ol_test_net_worker_release(void *engine);

/*
 * Reactor actor gate. `ol_test_net_actor_hold` parks the reactor immediately
 * before its idle wait (point 1), between the zero-stop precheck and the
 * sealing section (point 2), immediately before the datagram seal takes its
 * authoritative locks (point 3), immediately before the Unix datagram receive
 * permit (4), or with that permit held (5); `ol_test_net_actor_gate_hit` reports that it
 * is parked, and holding again with 0 releases it. A fixture uses it to prove
 * that a latched request class alone publishes nothing, that the ordinary
 * notification is what retires the record, and that a live record exposes no
 * receive source -- no timing assumption involved.
 */
int32_t ol_test_net_actor_hold(void *engine, int32_t hold);
int32_t ol_test_net_actor_gate_hit(void *engine);

/*
 * Qualification-only witness of reactor dispatch attempts. A paced datagram
 * lane is re-attempted only at its own retry instant, so this count must not
 * grow on unrelated wakes.
 */
int64_t ol_test_net_dispatch_attempts(void *engine);

/* Qualification-only dispatch-attempt count of one request, so a fixture can
 * show a paced lane was not re-attempted on unrelated wakes. */
int32_t ol_test_net_request_attempts(void *request);

/*
 * Qualification-only retry-pacing clock. `hold` freezes it at its current
 * value, `set` moves the frozen value, and `release` returns to the real
 * monotonic clock. A fixture freezes it, generates unrelated reactor work, and
 * proves the paced request was not retried, then advances it and proves the
 * same request delivers exactly once.
 */
/* Qualification-only: makes the next worker join RECEIPT report failure even
 * though the thread really joined, so a fixture can prove that only a
 * successful receipt authorizes destruction. */
void ol_test_net_fail_worker_join(void *engine, int fail);

/* Qualification-only count of real Unix datagram recvmsg attempts, so a
 * pre-permit close can be shown to have executed no system call at all. */
int64_t ol_test_net_recv_calls(void *engine);

void ol_test_net_clock_hold(void);
void ol_test_net_clock_set(int64_t value);
int64_t ol_test_net_clock_value(void);
void ol_test_net_clock_release(void);
#endif

#ifdef __cplusplus
}
#endif

#endif /* OROS_LINUX_OL_NETWORK_H */
