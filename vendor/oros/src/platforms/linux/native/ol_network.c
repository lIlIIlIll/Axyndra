/*
 * Oros Linux native network provider - implementation.
 *
 * Layering:
 *   engine    one reactor thread, an internal command channel, a completion
 *             channel whose read end may be adopted by the caller, a bounded
 *             active-request queue and a bounded ready queue
 *   endpoint  one owned descriptor (TCP listener or UDP socket), its deferred
 *             close state and the address the kernel reported
 *   request   one prepared request: payload, arbitration block, its result and
 *             the socket it may own between attempts and after success
 *
 * All system calls happen on the reactor thread. A permit is claimed on the
 * request's own mutex immediately before a call and released when the call
 * made no progress, so `EAGAIN` and a zero-progress `EINTR` never decide
 * anything. Stop and result arbitrate under that same lock, which is what
 * keeps a stop that wins before the seal from leaking the socket the call just
 * produced.
 *
 * No managed object, address, closure or callback crosses this boundary, and
 * no managed address is ever consulted after submission: the native copy taken
 * by ol_net_request_peer() is the only one the reactor reads.
 */

#define _GNU_SOURCE

#include "ol_network.h"

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stddef.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/uio.h>
#include <time.h>
#include <unistd.h>

/* Round timeout bounds a lost wake or a channel fault, never a wait for I/O. */
#define OL_NET_POLL_MS 20

#ifdef OL_TEST_PROBES
/* Qualification-only count of real Unix datagram recvmsg attempts. */
static _Atomic int64_t ol_net_test_recv_calls;
#endif

/* Pacing clock substitution; only the qualification build ever uses it. */
static _Atomic int ol_net_test_clock_held;
static _Atomic int64_t ol_net_test_clock_value;

/* Whole-engine cap on request slots; the caller also passes its own. */
#define OL_NET_MAX_REQUESTS (1 << 20)

/* Handle discriminators, so one address entry point reads either handle. */
#define OL_NET_TAG_ENDPOINT 0x4E455031
#define OL_NET_TAG_REQUEST 0x4E455132


#ifdef OL_TEST_PROBES
/*
 * Qualification-only controls for the completion-channel fault witness. They
 * exist only in the instrumented archive; the shipping build has neither the
 * variables nor the break.
 */
/*
 * 1: the next command-lane write is made to fail, which is how a real hard
 * channel fault is produced. The completion lane is never touched here: the
 * wake a borrowed reader gets must come from `ol_net_latch_fault_locked`.
 */
static _Atomic int test_break_next_command;
static _Atomic int test_break_final_hint;
static _Atomic int test_final_hint_peer_read;
static _Atomic int64_t test_completed_destroys;
int64_t ol_test_net_completed_destroys(void) { return atomic_load(&test_completed_destroys); }
#endif

struct ol_net_engine;
struct ol_net_endpoint;
struct ol_net_request;

/* One address exactly as the caller supplied or the kernel reported it. */
struct ol_net_addr {
    int present;
    int family;
    int port;
    int32_t scope_id;
    uint8_t octets[16];
};

struct ol_net_tcp_options {
    int no_delay; /* zero keeps default, -1 disables, +1 enables */
    int keep_alive; /* same encoding */
    int receive_bytes;
    int send_bytes;
};

/* One AF_UNIX name exactly as supplied or as the kernel reported it.
 * `length` is significant for abstract names: embedded and trailing NUL are
 * part of the name and nothing is trimmed or padded. */
struct ol_net_unix_name {
    int present;
    int kind; /* OL_NET_UNIX_PATHNAME, OL_NET_UNIX_ABSTRACT, OL_NET_UNIX_UNNAMED */
    int32_t length;
    uint8_t bytes[107];
};

struct ol_net_request {
    int32_t tag; /* OL_NET_TAG_REQUEST; ol_net_address dispatches on it */
    struct ol_net_engine *engine;
    struct ol_net_endpoint *endpoint;
    struct ol_net_request *q_next;

    int op;
    int64_t size; /* payload bytes: receive capacity or send length */
    int64_t key;
    uint8_t *buf; /* NULL iff size == 0 */

    struct ol_net_addr peer;        /* connect target or datagram destination */
    struct ol_net_addr local_addr;  /* this attempt's own socket */
    struct ol_net_addr result_addr; /* accept peer or datagram source */
    struct ol_net_tcp_options tcp;
    int unix;                           /* AF_UNIX stream endpoint request */
    int unix_datagram;                  /* SENDTO/SEND on an AF_UNIX datagram endpoint */
    struct ol_net_unix_name unix_name;   /* OL_NET_UNIX_CONNECT or SENDTO destination */
    struct ol_net_unix_name unix_local;  /* getsockname of a produced socket */
    struct ol_net_unix_name unix_result; /* getpeername of a produced socket */
    /*
     * The exact destination handed to a connect(2)/sendto(2) that really
     * entered the kernel. It stays absent for a request that never reached the
     * syscall (a stop before the attempt, a socket-creation failure), so a
     * refused dial never looks attempted. The kernel's own peer is a separate
     * fact in `unix_result`.
     */
    struct ol_net_unix_name unix_attempted;

    pthread_mutex_t mu;
    int stop_code; /* first latched negative stop, or 0 */
    int claimed;   /* a permit is held; only the reactor thread decides */
    int decided;
    int tried;     /* the reactor attempted at least once */
    int status;
    int64_t count; /* bytes transferred */
    int64_t value; /* full kernel datagram length for RECVFROM */
    int native;    /* errno observed in this generation */
    int connect_error;
    int socket_stage;
    /*
     * Unix backlog admission. `backoff_until` is the next earliest attempt on
     * a retry schedule; `backoff_step` grows it and is reset by any real
     * readiness. This is retry pacing, not a terminal decision: no errno maps
     * to a synthetic deadline here, the caller's own stop does.
     */
    int64_t backoff_until;
    int backoff_step;
    int fd;        /* in-progress connect socket or a produced socket, or -1 */
    int fd_taken;
    /* 1 once the kernel confirmed a peer for this request's mutation, so the
     * peer selector never falls back to a staged target. */
    int unix_result_present;

    int submitted;
    int acked;
    int taken;     /* the dispatcher took the record; ack requires this */
    int poll_index; /* reactor-side poll entry, -1 when absent this round */
#ifdef OL_TEST_PROBES
    /* Qualification-only dispatch-attempt count for this request. */
    int test_attempts;
#endif
};

struct ol_net_endpoint {
    int32_t tag; /* OL_NET_TAG_ENDPOINT */
    struct ol_net_engine *engine;
    struct ol_net_endpoint *e_next;
    pthread_mutex_t mu;
    int fd;      /* -1 once really closed */
    int close_error; /* protected by mu; independent of the release fact */
    int kind;    /* OL_NET_ACCEPT for a listener, OL_NET_RECVFROM for datagrams */
    int closing; /* no new request may bind */
    int peer_control;
    int refs;    /* handle reference plus one per referencing request */
    int poll_index;
    struct ol_net_addr local;
    struct ol_net_addr udp_peer;
    struct ol_net_tcp_options accepted_tcp;
    struct ol_net_unix_name unix_name; /* bound name of a Unix listener/datagram */
    int unix;          /* AF_UNIX endpoint: accept and address handling differ */
    int unix_datagram; /* bound SOCK_DGRAM; no accept, no listen, peer control */
    int unix_backlog;
    /*
     * The kernel's actual peer of a connected Unix datagram socket, recorded
     * from getpeername after every issued mutation. `unix_peer_present` is only
     * ever set from a successful getpeername; a target staged on a request is
     * never a substitute. `unix_peer_verified` records that the kernel supplied
     * the current peer fact (present or genuinely absent), so "unnamed" is an
     * observation rather than an assumption. A mutation the kernel cannot be
     * asked about leaves both clear, which forbids a connected send.
     * `peer_pending` counts staged/submitted peer-control requests, which
     * exclude data operations for the whole endpoint.
     */
    struct ol_net_unix_name unix_peer;
    int unix_peer_present;
    int unix_peer_verified;
    int peer_pending;
    /*
     * Memory-lifetime references: the handle itself plus every request handle
     * that names this endpoint, dropped only when that request handle is freed.
     * It is deliberately separate from `refs`, which is the operational count
     * (staging until acknowledgement) that admission and peer control use, so
     * keeping a decided record's endpoint alive costs no operational capacity.
     */
    int holders;
    /* 1 once the user freed the endpoint handle: the block is detached from the
     * engine and reclaimed by the last request handle that still names it, so a
     * late stop offer on a decided record always reaches live memory. */
    int detached;
    /* Pathname opening state, guarded by ep->mu; synchronous kinds set ready. */
    int unix_pending;  /* the lazy worker still holds this endpoint */
    int unix_state;    /* 1 ready, 0 opening, negative native failure, or
                        * OL_NET_LISTENER_STOPPED */
    /* Snapshot published with the state, all guarded by ep->mu: the winning
     * logical stop class (0 when none was offered) and the exact native errno
     * of an admitted attempt that really failed (0 when none did). */
    int unix_stop_class; /* the first winning logical stop, 0 when none */
    int unix_native;
    /*
     * The exact name handed to the bind that this endpoint's worker really
     * entered the kernel with. A bind skipped before the syscall (early stop,
     * engine fence, socket creation failure) leaves it absent, so a refusal is
     * never blamed on a bind that never happened. Guarded by ep->mu.
     */
    struct ol_net_unix_name unix_attempted;
};

/* Native terminal storage that outlives the channels and the reactor thread. */
struct ol_net_exit {
    _Atomic int join_outcome; /* 0 pending, 1 joined, negative errno */
};

struct ol_net_engine {
    pthread_mutex_t mu;
    pthread_cond_t cv;

    struct ol_net_request *q_head;
    struct ol_net_request *q_tail;
    int q_count;     /* submitted, not yet decided */
    int live_count;  /* staged/submitted requests plus endpoint handles */
    /*
     * Allocated request handles, from prepare until free. A handle stays
     * valid (and free() must still work) after its record was acked, so the
     * engine cannot be destroyed on `live_count` alone.
     */
    int handles;
    /* Taken records whose ack has not happened yet. A leak here would let the
     * engine look quiescent while a caller still holds a live handle. */
    int unacked;
#ifdef OL_TEST_PROBES
    int manager_saw_unacked;
    int test_final_hint_armed;
    int test_final_hint_peer;
    int test_retire_started;
#endif
    int64_t payload; /* native payload bytes reserved and not yet acked */

    struct ol_net_request *done_head;
    struct ol_net_request *done_tail;
    int done_count;

    int64_t request_capacity;
    int64_t payload_capacity;

    /* Preallocated poll snapshot: the reactor allocates nothing per round. */
    struct ol_net_request **snapshot;
    struct pollfd *fds;
    int snapshot_cap;
    int fds_cap;

    struct ol_net_endpoint *endpoints;

    int stopping;

    /*
     * Two distinct channels. The command channel is internal and only ever
     * wakes the reactor; the completion channel's read end may be transferred
     * to the caller once, so completion signalling can never be starved by the
     * caller taking the only readable end.
     */
    int cmd[2];
    int out[2];
    int out_taken;
    int armed;          /* a completion hint is outstanding for the current queue */
    int fault;          /* first hard channel error, latched and never cleared */
    int fault_reported; /* the latched error was already handed out once */

    /*
     * Sticky view of the engine fence. `stopping` is the same fact but is only
     * read under e->mu; this atomic mirror lets an early stop that may not take
     * that lock decide its first-winner class without a spin or an extra
     * export. It is set once and never cleared.
     */
    _Atomic int fence_sticky;

    int stage;
    int exit_acked;
    int refs;
    int closed;
    int retired; /* reactor finished: requests decided, descriptors released */

    pthread_t thread;
    struct ol_net_exit *exit;

    /*
     * Lazy pathname worker: one job slot, started on first use and never
     * duplicated. Pathname VFS calls (bind/listen/connect) must not run on the
     * reactor thread, so they occupy this one slot while the reactor keeps
     * polling everything else. The slot is not a queue: a second submission
     * while it is busy is refused with -EBUSY by the admitting call.
     */
    pthread_mutex_t worker_mu;
    pthread_cond_t worker_cv;
    pthread_t worker_thread;
    int worker_started;
    /* Receipt of the worker thread's real join; declared here so a failed
     * join can never be reported as a joined exit. Guarded by e->mu. */
    int worker_joined;
    int worker_join_error;
#ifdef OL_TEST_PROBES
    _Atomic int test_join_fail;
#endif
    int worker_busy;      /* a job is admitted but not yet harvested */
    int worker_done;      /* the worker finished; the reactor still owes a harvest */
    int worker_stop;      /* no new job may be admitted */
    int worker_job_kind;  /* current job family while the thread runs it, or 0 */
    int worker_job;       /* the finished job's family, retained until harvest */
    int worker_result;    /* 0 success, positive errno, or OL_NET_WORKER_SKIPPED */
    int worker_fd;        /* descriptor the job produced or reused, or -1 */
    int64_t worker_count; /* bytes the job really transferred, 0 otherwise */
    struct ol_net_endpoint *worker_endpoint;
    struct ol_net_request *worker_request;
#ifdef OL_TEST_PROBES
    /*
     * Qualification-only pacing point before a listener job reads `closing`.
     * The fixture holds the worker here, offers the early stop on another
     * thread, and then observes that no VFS call and no node were created.
     */
    int test_worker_hold;
    int test_worker_gate_hit;
    /*
     * Actor gate, targeted at this engine. Point 1 parks the reactor only when
     * it is about to really block (a positive timeout, nothing decided this
     * round); point 2 parks the pending-cancellation seal between the zero-stop
     * precheck and the request lock.
     */
    int test_actor_hold;
    int test_actor_gate_hit;
    pthread_mutex_t test_actor_mu;
    pthread_cond_t test_actor_cv;
    /* 1 once a submission hint has been spent by a round, so a fixture can
     * prove the first permit and the submit wake were used. */
    int test_round_seen;
#endif
};


/* ------------------------------------------------------------------------- */
/* Small helpers                                                             */
/* ------------------------------------------------------------------------- */

static int ol_net_op_valid(int op)
{
    return op == OL_NET_CONNECT || op == OL_NET_ACCEPT || op == OL_NET_RECVFROM ||
           op == OL_NET_SENDTO || op == OL_NET_SEND || op == OL_NET_UNIX_CONNECT ||
           op == OL_NET_UNIX_PEER;
}

/* Every opcode except the two descriptor-producing connects binds an
 * endpoint: accept, both datagram directions and the peer change. */
static int ol_net_op_uses_endpoint(int op)
{
    return op != OL_NET_CONNECT && op != OL_NET_UNIX_CONNECT;
}

#define OL_NET_WORKER_SKIPPED (-1000)  /* stop latched before the syscall */
#define OL_NET_WORKER_DRAINING (-1001) /* engine shutdown sealed the slot */

/* Worker job families. One slot serves all of them; the family says which
 * record owns the outcome and how the harvest publishes it. */
enum {
    OL_NET_WORKER_LISTENER = 1, /* bind a pathname stream or datagram endpoint */
    OL_NET_WORKER_CONNECT = 2,  /* pathname AF_UNIX stream connect */
    OL_NET_WORKER_SENDTO = 3,   /* explicit pathname datagram send */
    OL_NET_WORKER_PEER = 4      /* pathname datagram peer change */
};

static int ol_net_worker_admit(struct ol_net_engine *e, int kind, struct ol_net_endpoint *ep,
                               struct ol_net_request *r);
static void ol_net_unix_observe_peer_locked(struct ol_net_endpoint *ep);
static void ol_net_worker_harvest(struct ol_net_engine *e);
static int ol_net_worker_claim_for_request(struct ol_net_engine *e, struct ol_net_request *r);
static void ol_net_worker_drain_and_join(struct ol_net_engine *e);
static int ol_net_worker_apply(struct ol_net_request *r, int kind, int result, int fd,
                               int64_t count);
#ifdef OL_TEST_PROBES
static void ol_net_test_worker_gate(struct ol_net_engine *e, int point);
static void ol_net_test_actor_gate(struct ol_net_engine *e, int point);
#endif

/* Latches the engine fence; called with e->mu held. */
static void ol_net_fence_engine_locked(struct ol_net_engine *e)
{
    e->stopping = 1;
    atomic_store_explicit(&e->fence_sticky, 1, memory_order_release);
}

/*
 * Retry pacing clock. Production always reads the monotonic clock; the
 * qualification build may hold it at a fixture-chosen value, so a retry
 * deadline is observed deterministically instead of being raced against thread
 * scheduling.
 */
static int64_t ol_net_now_ms(void)
{
    struct timespec now;

    if (atomic_load_explicit(&ol_net_test_clock_held, memory_order_relaxed)) {
        return atomic_load_explicit(&ol_net_test_clock_value, memory_order_relaxed);
    }
    if (clock_gettime(CLOCK_MONOTONIC, &now) != 0) {
        return 0;
    }
    return (int64_t)now.tv_sec * 1000 + now.tv_nsec / 1000000;
}

#ifdef OL_TEST_PROBES
/* Holds the pacing clock at its current value. */
void ol_test_net_clock_hold(void)
{
    struct timespec now;

    (void)clock_gettime(CLOCK_MONOTONIC, &now);
    atomic_store_explicit(&ol_net_test_clock_value,
                          (int64_t)now.tv_sec * 1000 + now.tv_nsec / 1000000,
                          memory_order_relaxed);
    atomic_store_explicit(&ol_net_test_clock_held, 1, memory_order_release);
}

/* Moves the held pacing clock; only meaningful while it is held. */
void ol_test_net_clock_set(int64_t value)
{
    atomic_store_explicit(&ol_net_test_clock_value, value, memory_order_relaxed);
}

int64_t ol_test_net_clock_value(void)
{
    return atomic_load_explicit(&ol_net_test_clock_value, memory_order_relaxed);
}

/* Returns to the real monotonic clock. */
void ol_test_net_clock_release(void)
{
    atomic_store_explicit(&ol_net_test_clock_held, 0, memory_order_release);
}
#endif

/* Unix name helpers. */
static int ol_net_unix_name_valid(int kind, const uint8_t *name, int32_t length)
{
    if (name == NULL || length < 1 || length > 107) {
        return 0;
    }
    if (kind == OL_NET_UNIX_ABSTRACT) {
        return 1;
    }
    if (kind != OL_NET_UNIX_PATHNAME) {
        return 0;
    }
    return memchr(name, 0, (size_t)length) == NULL;
}

/* Fills a sockaddr_un from exact name bytes and the exact kernel length. */
static int ol_net_unix_name_to_sockaddr(const struct ol_net_unix_name *n,
                                        struct sockaddr_un *out, socklen_t *length)
{
    memset(out, 0, sizeof(*out));
    out->sun_family = AF_UNIX;
    if (n->kind == OL_NET_UNIX_PATHNAME) {
        if (n->length < 1 || n->length > 107) {
            return -EINVAL;
        }
        memcpy(out->sun_path, n->bytes, (size_t)n->length);
        *length = (socklen_t)(offsetof(struct sockaddr_un, sun_path) + (size_t)n->length);
        return 0;
    }
    if (n->kind == OL_NET_UNIX_ABSTRACT) {
        if (n->length < 1 || n->length > 107) {
            return -EINVAL;
        }
        /* The first byte is the abstract namespace NUL; the name follows it
         * verbatim, including any embedded or trailing NUL. */
        out->sun_path[0] = 0;
        memcpy(out->sun_path + 1, n->bytes, (size_t)n->length);
        *length = (socklen_t)(offsetof(struct sockaddr_un, sun_path) + 1 + (size_t)n->length);
        return 0;
    }
    return -EINVAL;
}

/*
 * Decodes a kernel-reported Unix address without stringifying it. `len` is the
 * length the kernel returned, which owns the name: a trailing NUL on a
 * pathname is the kernel's terminator, not a name byte, while an abstract name
 * keeps every byte the length covers.
 *
 * The length is validated against the storage that actually holds the
 * sockaddr before any byte is indexed. A bare `struct sockaddr_un` view would
 * let a kernel length that fills `sun_path` (or reports the synthetic
 * terminator just past it) be indexed out of the caller's storage. The decoded
 * name stays inside the published 1..107 bound; anything longer is refused with
 * -ENAMETOOLONG rather than truncated, and callers must never publish an
 * address they could not decode.
 */
static int ol_net_unix_name_from_sockaddr(struct ol_net_unix_name *n,
                                          const struct sockaddr *sa, socklen_t len,
                                          size_t capacity)
{
    const size_t base = offsetof(struct sockaddr_un, sun_path);
    const size_t max_path = sizeof(((struct sockaddr_un *)0)->sun_path);
    const uint8_t *path;
    size_t path_len;

    memset(n, 0, sizeof(*n));
    if (sa == NULL || len < (socklen_t)base || (size_t)len > capacity ||
        sa->sa_family != AF_UNIX) {
        return -EAFNOSUPPORT;
    }
    path = (const uint8_t *)sa + base;
    path_len = (size_t)len - base;
    /* The kernel's capacity is the fixed field; refuse before indexing it. */
    if (path_len > max_path) {
        return -ENAMETOOLONG;
    }
    if (path_len == 0) {
        n->present = 1;
        n->kind = OL_NET_UNIX_UNNAMED;
        n->length = 0;
        return 0;
    }
    if (path[0] == 0) {
        const size_t count = path_len - 1;
        if (count < 1 || count > 107) {
            return -ENAMETOOLONG;
        }
        n->present = 1;
        n->kind = OL_NET_UNIX_ABSTRACT;
        n->length = (int32_t)count;
        memcpy(n->bytes, path + 1, count);
        return 0;
    }
    {
        size_t count = path_len;
        if (path[count - 1] == 0) {
            count--;
        }
        if (count < 1 || count > 107) {
            return -ENAMETOOLONG;
        }
        if (memchr(path, 0, count) != NULL) {
            return -EINVAL;
        }
        n->present = 1;
        n->kind = OL_NET_UNIX_PATHNAME;
        n->length = (int32_t)count;
        memcpy(n->bytes, path, count);
        return 0;
    }
}

/*
 * Records that a request's connect(2)/sendto(2) really entered the kernel with
 * exactly this destination. Called immediately before the syscall, under
 * r->mu, so a stop that wins afterwards still leaves the attempt visible
 * beside the published class while a request that never reached the syscall
 * reports no attempt at all.
 */
static void ol_net_req_note_attempt(struct ol_net_request *r,
                                    const struct ol_net_unix_name *name)
{
    pthread_mutex_lock(&r->mu);
    r->unix_attempted = *name;
    pthread_mutex_unlock(&r->mu);
}

/* Records that the endpoint's worker bind(2) really entered the kernel with
 * this exact name. Called before the syscall and under no lock ownership that
 * a bind refusal could invert. */
static void ol_net_endpoint_note_attempt(struct ol_net_endpoint *ep,
                                         const struct ol_net_unix_name *name)
{
    pthread_mutex_lock(&ep->mu);
    ep->unix_attempted = *name;
    pthread_mutex_unlock(&ep->mu);
}

static int ol_net_family_octets(int family)
{
    if (family == OL_NET_FAMILY_INET) {
        return 4;
    }
    if (family == OL_NET_FAMILY_INET6) {
        return 16;
    }
    return -EAFNOSUPPORT;
}

static int ol_net_family_sock(int family)
{
    return family == OL_NET_FAMILY_INET6 ? AF_INET6 : AF_INET;
}

static void ol_net_addr_clear(struct ol_net_addr *a) { memset(a, 0, sizeof(*a)); }

static int ol_net_addr_to_sockaddr(const struct ol_net_addr *a, struct sockaddr_storage *out,
                                   socklen_t *len)
{
    memset(out, 0, sizeof(*out));
    if (a->family == OL_NET_FAMILY_INET) {
        struct sockaddr_in *v4 = (struct sockaddr_in *)out;
        v4->sin_family = AF_INET;
        v4->sin_port = htons((uint16_t)a->port);
        memcpy(&v4->sin_addr, a->octets, 4);
        *len = (socklen_t)sizeof(*v4);
        return 0;
    }
    if (a->family == OL_NET_FAMILY_INET6) {
        struct sockaddr_in6 *v6 = (struct sockaddr_in6 *)out;
        v6->sin6_family = AF_INET6;
        v6->sin6_port = htons((uint16_t)a->port);
        memcpy(&v6->sin6_addr, a->octets, 16);
        v6->sin6_scope_id = (uint32_t)a->scope_id;
        *len = (socklen_t)sizeof(*v6);
        return 0;
    }
    return -EAFNOSUPPORT;
}

/* Keeps only the plain octets and metadata of an address the kernel reported. */
static int ol_net_addr_from_sockaddr(struct ol_net_addr *a, const struct sockaddr *sa,
                                     socklen_t len)
{
    ol_net_addr_clear(a);
    if (sa->sa_family == AF_INET && len >= (socklen_t)sizeof(struct sockaddr_in)) {
        const struct sockaddr_in *v4 = (const struct sockaddr_in *)sa;
        a->present = 1;
        a->family = OL_NET_FAMILY_INET;
        a->port = (int)ntohs(v4->sin_port);
        memcpy(a->octets, &v4->sin_addr, 4);
        return 0;
    }
    if (sa->sa_family == AF_INET6 && len >= (socklen_t)sizeof(struct sockaddr_in6)) {
        const struct sockaddr_in6 *v6 = (const struct sockaddr_in6 *)sa;
        a->present = 1;
        a->family = OL_NET_FAMILY_INET6;
        a->port = (int)ntohs(v6->sin6_port);
        a->scope_id = (int32_t)v6->sin6_scope_id;
        memcpy(a->octets, &v6->sin6_addr, 16);
        return 0;
    }
    return -EAFNOSUPPORT;
}

/* ------------------------------------------------------------------------- */
/* Channels                                                                  */
/* ------------------------------------------------------------------------- */

/* Latches the first hard channel error. Called with e->mu held. */
static void ol_net_latch_fault_locked(struct ol_net_engine *e, int error)
{
    if (error == 0 || e->fault != 0) {
        return;
    }
    e->fault = error;
    /*
     * NE06: a broken channel is not just a status. Admission is fenced so no
     * new work is accepted, and the reactor retires what it already holds
     * instead of parking forever on an unreachable wake.
     */
    ol_net_fence_engine_locked(e);
    /*
     * A failed write need not make the reactor's poll return, so the command
     * read end is cut to force it out of that poll.
     */
    if (e->cmd[0] >= 0) {
        (void)shutdown(e->cmd[0], SHUT_RD);
    }
    /*
     * The completion *read* end may already be transferred to the caller's
     * adoption, so it is never closed here: that descriptor is no longer ours.
     * The completion *write* end is still owned by this engine, and shutting
     * only that direction down is what produces a real EOF for the borrowed
     * reader. Without it a caller parked in that read would never wake, because
     * after a fault this thread neither signals nor publishes anything else.
     */
    if (e->out[1] >= 0) {
        (void)shutdown(e->out[1], SHUT_WR);
    }
    pthread_cond_broadcast(&e->cv);
}

/*
 * One wake byte on `fd`. The socket family and MSG_NOSIGNAL mean a dead reader
 * is an EPIPE return, never a SIGPIPE, on whichever thread is calling. EAGAIN
 * means the reader has not consumed the previous hint; the queue is the truth,
 * so that is not a failure. Lock held.
 */
static int ol_net_write_hint_locked(struct ol_net_engine *e, int fd)
{
    const uint8_t hint = 1;
    ssize_t n;

    if (fd < 0) {
        ol_net_latch_fault_locked(e, EBADF);
        return -EBADF;
    }
#ifdef OL_TEST_PROBES
    /*
     * Qualification only, and only on the internal command lane: its write
     * direction is retired once so the next control wake really fails with
     * EPIPE. The completion lane is never touched here, so the fall-through
     * below is the production failure path, and the EOF a borrowed reader
     * observes is produced by `ol_net_latch_fault_locked` alone.
     */
    if (fd == e->cmd[1] &&
        atomic_exchange_explicit(&test_break_next_command, 0, memory_order_acq_rel)) {
        (void)shutdown(fd, SHUT_WR);
    }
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
        ol_net_latch_fault_locked(e, error);
        return -error;
    }
}

/* Wakes the reactor: a command was queued or the engine is stopping. */
static int ol_net_cmd_wake_locked(struct ol_net_engine *e)
{
    return ol_net_write_hint_locked(e, e->cmd[1]);
}

/*
 * Signals the completion channel. The hint is written at most once per armed
 * interval: ol_net_take() clears `armed` only after observing an empty queue,
 * so a record queued after that observation always wakes again. Lock held.
 */
static void ol_net_arm_locked(struct ol_net_engine *e)
{
    if (e->armed) {
        return;
    }
    e->armed = 1;
    if (e->out[1] < 0) {
        return;
    }
    (void)ol_net_write_hint_locked(e, e->out[1]);
    pthread_cond_broadcast(&e->cv);
}

/* Moves a sealed request to the ready queue after any losing fd is retired. */
static void ol_net_post(struct ol_net_engine *e, struct ol_net_request *r)
{
    struct ol_net_request **slot;
    struct ol_net_request *previous = NULL;

    pthread_mutex_lock(&e->mu);
    /* Unlink in the same critical section that publishes: the dispatcher may
     * take, ack and free the record as soon as it is visible. */
    for (slot = &e->q_head; *slot != NULL; previous = *slot, slot = &previous->q_next) {
        if (*slot == r) {
            *slot = r->q_next;
            if (e->q_tail == r) {
                e->q_tail = previous;
            }
            e->q_count--;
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
    ol_net_arm_locked(e);
    pthread_mutex_unlock(&e->mu);
}

/* ------------------------------------------------------------------------- */
/* Request arbitration                                                       */
/* ------------------------------------------------------------------------- */

/*
 * Settles a Unix datagram-family result under the same three locks that
 * arbitrate endpoint close, engine shutdown and the request's own stop.
 * Reading those fences inside this section is what makes the seal
 * authoritative: a close or shutdown that landed while a worker was inside
 * its syscall wins the class, and the amount the kernel really transferred
 * (or the errno it really returned) stays beside it.
 *
 * `source` publishes a receive's kernel-reported source in the same locked
 * transition as the status and count, so a live native observer can never see
 * a source before the record settles. `confirm_peer` marks a peer change the
 * kernel really accepted: the peer-changed value is published independently of
 * whether the actual peer name can be represented, and the peer is read back
 * from the endpoint's own descriptor here.
 */
static void ol_net_dgram_seal(struct ol_net_request *r, int status, int64_t count,
                              int64_t value, const struct ol_net_unix_name *source,
                              int confirm_peer)
{
    struct ol_net_engine *e = r->engine;
    struct ol_net_endpoint *ep = r->endpoint;
    int publish;


#ifdef OL_TEST_PROBES
    /* Qualification only: parks the reactor immediately before the seal takes
     * its authoritative locks, so a fixture can prove a live record exposes no
     * source even though this thread already knows it. Nothing shipping reaches
     * this. */
    ol_net_test_actor_gate(e, 3);
#endif
    pthread_mutex_lock(&e->mu);
    if (ep != NULL) {
        pthread_mutex_lock(&ep->mu);
    }
    pthread_mutex_lock(&r->mu);
    publish = !r->decided;
    if (publish) {
        if (ep != NULL && confirm_peer && status == 0) {
            struct sockaddr_storage peer;
            socklen_t peer_len = (socklen_t)sizeof(peer);
            struct ol_net_unix_name name;
            int read = 0;
            int read_error = 0;

            memset(&name, 0, sizeof(name));
            if (ep->fd >= 0 &&
                getpeername(ep->fd, (struct sockaddr *)&peer, &peer_len) == 0) {
                const int decoded = ol_net_unix_name_from_sockaddr(&name,
                                                                   (struct sockaddr *)&peer,
                                                                   peer_len, sizeof(peer));
                if (decoded == 0) {
                    ep->unix_peer = name;
                    ep->unix_peer_present = name.present;
                    ep->unix_peer_verified = 1;
                    r->unix_result = name;
                    r->unix_result_present = 1;
                    read = 1;
                } else {
                    read_error = -decoded;
                }
            } else if (errno == ENOTCONN) {
                /* The kernel reports no peer: a real absence, not a guess. */
                ep->unix_peer = (struct ol_net_unix_name){
                    .present = 1, .kind = OL_NET_UNIX_UNNAMED, .length = 0};
                ep->unix_peer_present = 0;
                ep->unix_peer_verified = 1;
                r->unix_result = ep->unix_peer;
                r->unix_result_present = 1;
                read = 1;
            } else {
                read_error = ep->fd < 0 ? EBADF : errno;
            }
            if (!read) {
                /* The kernel really moved the peer, but its actual name cannot
                 * be represented or was not readable. That is a decided failure
                 * carrying the real errno (ENAMETOOLONG for a kernel-accepted
                 * 108-byte name), never a silent success with a missing peer:
                 * the managed side must not keep a stale usable peer. The
                 * peer-changed value below still records the real mutation, and
                 * the request reports no peer name (kind 0), never a fabricated
                 * Unnamed. */
                memset(&ep->unix_peer, 0, sizeof(ep->unix_peer));
                ep->unix_peer_present = 0;
                ep->unix_peer_verified = 0;
                r->unix_result_present = 0;
                status = read_error != 0 ? read_error : EIO;
            }
            /* A real kernel peer change, independent of readback success. */
            value = OL_NET_UNIX_PEER_CHANGED;
        }
        if (source != NULL) {
            r->unix_result = *source;
            r->unix_result_present = 1;
        }
        if (r->stop_code == 0 &&
            (e->stopping || e->fault != 0 || (ep != NULL && ep->closing))) {
            r->stop_code = OL_NET_CLOSED;
        }
        if (status > 0) {
            r->native = status;
        }
        r->status = r->stop_code != 0 ? r->stop_code : status;
        r->count = count;
        r->value = value;
        r->claimed = 0;
        r->decided = 1;
    }
    pthread_mutex_unlock(&r->mu);
    if (ep != NULL) {
        pthread_mutex_unlock(&ep->mu);
    }
    pthread_mutex_unlock(&e->mu);
    if (publish) {
        ol_net_post(e, r);
    }
}

static int ol_net_req_try_claim(struct ol_net_request *r)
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

/*
 * Drops a request handle's memory-lifetime reference to its endpoint. This is
 * what finally allows the endpoint block to be released, and it happens exactly
 * once, when the request handle itself is freed. Caller holds e->mu.
 */
static int ol_net_release_holder_locked(struct ol_net_request *r)
{
    struct ol_net_endpoint *ep = r->endpoint;
    int collect = 0;

    if (ep == NULL) {
        return 0;
    }
    pthread_mutex_lock(&ep->mu);
    if (ep->holders > 0) {
        ep->holders--;
    }
    /* A detached block has no handle owner left: the last request handle that
     * names it is the one that reclaims it. */
    collect = ep->detached && ep->holders == 0;
    pthread_mutex_unlock(&ep->mu);
    return collect;
}

/* Releases one referencing request. The peer-control count falls with the
 * record that owned it, so data is admitted again only after the change is
 * decided and this reference is really gone. Caller holds e->mu. */
static void ol_net_release_ref_locked(struct ol_net_request *r)
{
    struct ol_net_endpoint *ep = r->endpoint;

    if (ep == NULL) {
        return;
    }
    pthread_mutex_lock(&ep->mu);
    ep->refs--;
    if (r->op == OL_NET_UNIX_PEER && ep->peer_pending > 0) {
        ep->peer_pending--;
    }
    pthread_mutex_unlock(&ep->mu);
}

/*
 * Claims the one attempt permit for a request bound to an endpoint, in the
 * same critical section that reads the endpoint's close fact. The reactor may
 * have sampled an open endpoint a moment earlier; a close that landed between
 * that sample and this claim must leave the packet, peer and descriptor
 * untouched, so the permit is never granted once `closing` is latched. Lock
 * order is the canonical endpoint-then-request one.
 */
static int ol_net_req_try_claim_fenced(struct ol_net_request *r)
{
    struct ol_net_endpoint *ep = r->endpoint;
    int granted = 0;

    if (ep != NULL) {
        pthread_mutex_lock(&ep->mu);
    }
    pthread_mutex_lock(&r->mu);
    /* Both first-winner facts are read here: the endpoint's own close fence and
     * the engine's sticky fence. A hard command-channel fault sets only the
     * latter, so checking just `closing` would still let a queued packet be
     * consumed or a datagram be sent after the engine was already fenced. */
    granted = (!r->decided && !r->claimed && r->stop_code == 0 &&
               (ep == NULL || !ep->closing) &&
               !atomic_load_explicit(&r->engine->fence_sticky, memory_order_acquire));
    if (granted) {
        r->claimed = 1;
    }
    pthread_mutex_unlock(&r->mu);
    if (ep != NULL) {
        pthread_mutex_unlock(&ep->mu);
    }
    return granted;
}

static void ol_net_req_unclaim(struct ol_net_request *r)
{
    pthread_mutex_lock(&r->mu);
    r->claimed = 0;
    pthread_mutex_unlock(&r->mu);
}

/*
 * Latches a stop class with first-winner semantics. An endpoint close (or the
 * engine fence that closes it) already owns the class when it landed first, so
 * a caller class offered afterwards must not turn a Close into Cancelled; a
 * caller class that landed first stays the winner for good. Lock order is the
 * canonical endpoint-then-request one.
 */
static int ol_net_req_latch_stop(struct ol_net_request *r, int stop_code)
{
    struct ol_net_endpoint *ep = r->endpoint;
    int applied = 0;

    /*
     * A decided record is refused before the endpoint lock is touched at all.
     * That is the common late-offer case, and it keeps the synchronous offer
     * path off any endpoint block whose handle its owner may already have
     * released (the retained memory-lifetime reference still covers it).
     */
    pthread_mutex_lock(&r->mu);
    if (r->decided) {
        pthread_mutex_unlock(&r->mu);
        return 0;
    }
    pthread_mutex_unlock(&r->mu);
    if (ep != NULL) {
        pthread_mutex_lock(&ep->mu);
    }
    pthread_mutex_lock(&r->mu);
    if (!r->decided && r->stop_code == 0) {
        /*
         * The engine's sticky fence owns the class only where a hard command
         * fault can leave a datagram syscall armed (the endpoint-bound Unix
         * datagram lane). The endpoint-less connect and listener lanes keep
         * their existing first-winner contract: their own sweep publishes the
         * fence, and a class latched before that sweep still wins.
         */
        const int fenced = r->unix_datagram &&
                           atomic_load_explicit(&r->engine->fence_sticky, memory_order_acquire);

        r->stop_code = (fenced || (ep != NULL && ep->closing)) ? OL_NET_CLOSED : stop_code;
        applied = 1;
    }
    pthread_mutex_unlock(&r->mu);
    if (ep != NULL) {
        pthread_mutex_unlock(&ep->mu);
    }
    return applied;
}

static int ol_net_req_take_stop(struct ol_net_request *r)
{
    int code;

    pthread_mutex_lock(&r->mu);
    code = r->stop_code;
    pthread_mutex_unlock(&r->mu);
    return code;
}

/*
 * Settles a request that holds the permit. A stop that latched first wins the
 * class; the result errno is preserved as the native code and the amount stays
 * whatever was really transferred. `value` is the kernel's full datagram
 * length for a receive and equals the amount for anything else. A socket
 * produced by this generation is closed here when the stop wins, so a rejected
 * success cannot leak it and can never be taken afterwards.
 */
static void ol_net_req_seal(struct ol_net_request *r, int status, int64_t count, int64_t value,
                            int connect_error, int socket_stage)
{
    struct ol_net_engine *e = r->engine;
    int release_fd = -1;

    pthread_mutex_lock(&r->mu);
    if (r->decided) {
        pthread_mutex_unlock(&r->mu);
        return;
    }
    if (status > 0) {
        /* A genuine terminal errno is diagnostic fact, kept beside the class;
         * it is never the published class once a stop is latched. */
        r->native = status;
    }
    if (r->stop_code != 0) {
        if (status > 0) {
            r->native = status;
        }
        status = r->stop_code;
        if (r->fd >= 0) {
            release_fd = r->fd;
            r->fd = -1;
        }
    }
    r->status = status;
    r->connect_error = status > 0 ? connect_error : OL_NET_CONNECT_UNCLASSIFIED;
    r->socket_stage = status > 0 ? socket_stage : OL_NET_STAGE_NONE;
    if (r->socket_stage == OL_NET_STAGE_SEND || r->socket_stage == OL_NET_STAGE_RECEIVE) {
        /* The request pins this immutable binding through publication. */
        r->local_addr = r->endpoint->local;
    }
    r->count = count;
    r->value = value;
    r->claimed = 0;
    r->decided = 1;
    pthread_mutex_unlock(&r->mu);
    if (release_fd >= 0) {
        close(release_fd);
    }
    ol_net_post(e, r);
}

/* The common shape: no separate datagram length. */
static void ol_net_req_finish(struct ol_net_request *r, int status, int64_t count)
{
    ol_net_req_seal(r, status, count, count, OL_NET_CONNECT_UNCLASSIFIED, OL_NET_STAGE_NONE);
}

/*
 * Decides a request whose endpoint closed underneath it. No system call is
 * made: the descriptor is gone because the caller closed the handle, so the
 * class is Closed rather than a fabricated descriptor error, and any socket an
 * earlier attempt produced is reclaimed by the same seal.
 */
static void ol_net_req_finish_closed(struct ol_net_request *r)
{
    ol_net_req_finish(r, OL_NET_CLOSED, 0);
}

/* Publishes a success whose socket now waits for ol_net_take_fd(), or
 * reclaims it when a stop or an earlier decision already owns the result. */
static void ol_net_req_publish_socket(struct ol_net_request *r, int fd)
{
    int reclaimed = 0;
    int class = 0;

    pthread_mutex_lock(&r->mu);
    if (r->stop_code != 0 || r->decided) {
        /* A stop that latched first owns this generation; a decided record
         * keeps its own result. Either way the new socket must not escape. */
        class = r->stop_code;
        reclaimed = 1;
    } else {
        r->fd = fd;
        r->claimed = 0;
        r->status = 0;
        r->count = 0;
        r->value = 0;
        r->decided = 1;
    }
    pthread_mutex_unlock(&r->mu);
    if (reclaimed) {
        close(fd);
        if (class != 0) {
            ol_net_req_finish(r, class, 0);
        }
        return;
    }
    ol_net_post(r->engine, r);
}

/* TCP success: the socket's own peer address is the reported endpoint. */
static void ol_net_req_finish_socket(struct ol_net_request *r, int fd)
{
    struct sockaddr_storage self;
    socklen_t self_len = (socklen_t)sizeof(self);

    if (getsockname(fd, (struct sockaddr *)&self, &self_len) != 0) {
        const int failure = errno;
        close(fd);
        ol_net_req_seal(r, failure, 0, 0, OL_NET_CONNECT_UNCLASSIFIED, OL_NET_STAGE_GET_LOCAL);
        return;
    }
    if (ol_net_addr_from_sockaddr(&r->local_addr, (struct sockaddr *)&self, self_len) != 0) {
        close(fd);
        ol_net_req_finish(r, EIO, 0);
        return;
    }
    ol_net_req_publish_socket(r, fd);
}

/* ------------------------------------------------------------------------- */
/* Attempts (reactor thread only)                                            */
/* ------------------------------------------------------------------------- */

static void ol_net_connect_failure(struct ol_net_request *r, int error)
{
    int classification;

    switch (error) {
        case ECONNREFUSED: classification = OL_NET_CONNECT_REFUSED; break;
        case EHOSTUNREACH: classification = OL_NET_CONNECT_HOST_UNREACHABLE; break;
        case ENETUNREACH: classification = OL_NET_CONNECT_NETWORK_UNREACHABLE; break;
        case ECONNRESET: classification = OL_NET_CONNECT_RESET; break;
        case EPIPE: classification = OL_NET_CONNECT_BROKEN_PIPE; break;
        case ETIMEDOUT: classification = OL_NET_CONNECT_TIMED_OUT; break;
        default: classification = OL_NET_CONNECT_UNCLASSIFIED; break;
    }
    ol_net_req_seal(r, error, 0, 0, classification, OL_NET_STAGE_CONNECT);
}

/* A zero SO_ERROR alone does not prove that a connection was established.
 * Retain the kernel peer, not the dial target (Linux may canonicalize it). */
static int ol_net_finish_connect(struct ol_net_request *r)
{
    struct sockaddr_storage peer;
    socklen_t len = (socklen_t)sizeof(peer);
    const int fd = r->fd;
    int error;

    if (getpeername(fd, (struct sockaddr *)&peer, &len) != 0) {
        error = errno;
        if (error == ENOTCONN || error == EINPROGRESS) {
            ol_net_req_unclaim(r);
            return 0;
        }
        r->fd = -1;
        close(fd);
        ol_net_req_seal(r, error, 0, 0, OL_NET_CONNECT_UNCLASSIFIED, OL_NET_STAGE_GET_PEER);
        return 1;
    }
    r->fd = -1;
    error = -ol_net_addr_from_sockaddr(&r->result_addr, (struct sockaddr *)&peer, len);
    if (error != 0) {
        close(fd);
        ol_net_req_finish(r, error, 0);
    } else {
        ol_net_req_finish_socket(r, fd);
    }
    return 1;
}

static int ol_net_set_int(int fd, int level, int name, int value)
{
    return setsockopt(fd, level, name, &value, (socklen_t)sizeof(value));
}

static int ol_net_apply_tcp_options(int fd, const struct ol_net_tcp_options *options)
{
    if (options->no_delay != 0 &&
        ol_net_set_int(fd, IPPROTO_TCP, TCP_NODELAY, options->no_delay > 0) != 0) {
        return errno;
    }
    if (options->keep_alive > 0 &&
        (ol_net_set_int(fd, IPPROTO_TCP, TCP_KEEPIDLE, 45) != 0 ||
         ol_net_set_int(fd, IPPROTO_TCP, TCP_KEEPINTVL, 5) != 0 ||
         ol_net_set_int(fd, IPPROTO_TCP, TCP_KEEPCNT, 5) != 0)) {
        return errno;
    }
    if (options->keep_alive != 0 &&
        ol_net_set_int(fd, SOL_SOCKET, SO_KEEPALIVE, options->keep_alive > 0) != 0) {
        return errno;
    }
    if (options->receive_bytes != 0 && ol_net_set_int(fd, SOL_SOCKET, SO_RCVBUF, options->receive_bytes) != 0) {
        return errno;
    }
    if (options->send_bytes != 0 && ol_net_set_int(fd, SOL_SOCKET, SO_SNDBUF, options->send_bytes) != 0) {
        return errno;
    }
    return 0;
}

/*
 * TCP connect. The socket is created non-blocking and close-on-exec, so
 * connect() may only report EINPROGRESS or success; the outcome is the
 * socket's own SO_ERROR. A socket still connecting stays on the request and is
 * polled for writability rather than being recreated every round.
 */
static int ol_net_connect_once(struct ol_net_request *r)
{
    if (!ol_net_req_try_claim(r)) {
        const int stop = ol_net_req_take_stop(r);
        if (stop != 0) {
            ol_net_req_finish(r, stop, 0);
            return 1;
        }
        return 0;
    }
    if (r->fd < 0) {
        struct sockaddr_storage target;
        socklen_t target_len;
        int fd;

        if (!r->peer.present) {
            ol_net_req_finish(r, EDESTADDRREQ, 0);
            return 1;
        }
        if (ol_net_addr_to_sockaddr(&r->peer, &target, &target_len) != 0) {
            ol_net_req_finish(r, EAFNOSUPPORT, 0);
            return 1;
        }
        fd = socket(ol_net_family_sock(r->peer.family), SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
        if (fd < 0) {
            ol_net_req_seal(r, errno, 0, 0, OL_NET_CONNECT_UNCLASSIFIED, OL_NET_STAGE_CREATE);
            return 1;
        }
        const int configuration_error = ol_net_apply_tcp_options(fd, &r->tcp);
        if (configuration_error != 0) {
            close(fd);
            ol_net_req_seal(r, configuration_error, 0, 0, OL_NET_CONNECT_UNCLASSIFIED, OL_NET_STAGE_CONFIGURE);
            return 1;
        }
        if (connect(fd, (const struct sockaddr *)&target, target_len) == 0) {
            r->fd = fd;
            return ol_net_finish_connect(r);
        }
        if (errno != EINPROGRESS && errno != EINTR) {
            const int failure = errno;
            close(fd);
            ol_net_connect_failure(r, failure);
            return 1;
        }
        r->fd = fd;
        ol_net_req_unclaim(r);
        return 0;
    }
    {
        /* A previous attempt is in progress: SO_ERROR is the real outcome. */
        int error = 0;
        socklen_t error_len = (socklen_t)sizeof(error);

        if (getsockopt(r->fd, SOL_SOCKET, SO_ERROR, &error, &error_len) != 0) {
            const int failure = errno;
            const int fd = r->fd;
            r->fd = -1;
            close(fd);
            ol_net_req_seal(r, failure, 0, 0, OL_NET_CONNECT_UNCLASSIFIED, OL_NET_STAGE_GET_OPTION);
            return 1;
        }
        if (error == 0) {
            return ol_net_finish_connect(r);
        }
        if (error == EINPROGRESS) {
            /* Still connecting: the permit is spent, waiting continues. */
            ol_net_req_unclaim(r);
            return 0;
        }
        {
            const int fd = r->fd;
            r->fd = -1;
            close(fd);
            ol_net_connect_failure(r, error);
        }
        return 1;
    }
}

/* TCP accept on a listener endpoint, transferred exactly once. */
static int ol_net_accept_once(struct ol_net_request *r)
{
    struct ol_net_endpoint *ep = r->endpoint;
    struct sockaddr_storage peer;
    socklen_t peer_len = (socklen_t)sizeof(peer);
    int listen_fd;
    int fd;

    if (!ol_net_req_try_claim(r)) {
        const int stop = ol_net_req_take_stop(r);
        if (stop != 0) {
            ol_net_req_finish(r, stop, 0);
            return 1;
        }
        return 0;
    }
    pthread_mutex_lock(&ep->mu);
    listen_fd = ep->fd;
    pthread_mutex_unlock(&ep->mu);
    if (listen_fd < 0) {
        ol_net_req_finish(r, EBADF, 0);
        return 1;
    }
    fd = accept4(listen_fd, (struct sockaddr *)&peer, &peer_len, SOCK_NONBLOCK | SOCK_CLOEXEC);
    if (fd < 0) {
        const int error = errno;
        if (error == EAGAIN || error == EWOULDBLOCK || error == EINTR) {
            /* Zero progress: the permit is spent, a retry needs a new one. */
            ol_net_req_unclaim(r);
            return 0;
        }
        ol_net_req_seal(r, error, 0, 0, OL_NET_CONNECT_UNCLASSIFIED, OL_NET_STAGE_ACCEPT);
        return 1;
    }
    const int configuration_error = ol_net_apply_tcp_options(fd, &ep->accepted_tcp);
    if (configuration_error != 0) {
        close(fd);
        ol_net_req_seal(r, configuration_error, 0, 0, OL_NET_CONNECT_UNCLASSIFIED, OL_NET_STAGE_CONFIGURE);
        return 1;
    }
    (void)ol_net_addr_from_sockaddr(&r->result_addr, (struct sockaddr *)&peer, peer_len);
    ol_net_req_finish_socket(r, fd);
    return 1;
}

/*
 * AF_UNIX stream accept. The accepted socket is created non-blocking and
 * close-on-exec, and its exact local and peer names are recorded from the
 * kernel: an unnamed peer stays a fact, never a fabricated name.
 */
static int ol_net_unix_accept_once(struct ol_net_request *r)
{
    struct ol_net_endpoint *ep = r->endpoint;
    struct sockaddr_storage peer;
    socklen_t peer_len = (socklen_t)sizeof(peer);
    struct sockaddr_storage self;
    socklen_t self_len = (socklen_t)sizeof(self);
    int listen_fd;
    int fd;

    if (!ol_net_req_try_claim(r)) {
        const int stop = ol_net_req_take_stop(r);
        if (stop != 0) {
            ol_net_req_finish(r, stop, 0);
            return 1;
        }
        return 0;
    }
    pthread_mutex_lock(&ep->mu);
    listen_fd = ep->fd;
    pthread_mutex_unlock(&ep->mu);
    if (listen_fd < 0) {
        ol_net_req_finish(r, EBADF, 0);
        return 1;
    }
    fd = accept4(listen_fd, (struct sockaddr *)&peer, &peer_len, SOCK_NONBLOCK | SOCK_CLOEXEC);
    if (fd < 0) {
        const int error = errno;
        if (error == EAGAIN || error == EWOULDBLOCK || error == EINTR) {
            /* Zero progress: the permit is spent, a retry needs a new one. */
            ol_net_req_unclaim(r);
            return 0;
        }
        ol_net_req_finish(r, error, 0);
        return 1;
    }
    /*
     * The accepted socket now owns a real descriptor, so a name the kernel
     * reported but could not be decoded is a failed record, not a success with
     * a missing address: the descriptor is released and the native error (or
     * the explicit length refusal) is published instead.
     */
    if (getsockname(fd, (struct sockaddr *)&self, &self_len) != 0) {
        const int error = errno;
        close(fd);
        ol_net_req_finish(r, error, 0);
        return 1;
    }
    {
        const int decoded = ol_net_unix_name_from_sockaddr(&r->unix_local,
                                                           (struct sockaddr *)&self, self_len,
                                                           sizeof(self));
        if (decoded != 0) {
            close(fd);
            ol_net_req_finish(r, -decoded, 0);
            return 1;
        }
    }
    {
        const int decoded = ol_net_unix_name_from_sockaddr(&r->unix_result,
                                                           (struct sockaddr *)&peer, peer_len,
                                                           sizeof(peer));
        if (decoded != 0) {
            close(fd);
            ol_net_req_finish(r, -decoded, 0);
            return 1;
        }
    }
    ol_net_req_publish_socket(r, fd);
    return 1;
}

/* Bounded retry schedule for a full Unix backlog: 1,2,4,...,64 ms, never a
 * busy loop and never a terminal deadline. The caller's own stop decides. */
#define OL_NET_UNIX_BACKOFF_MAX_MS 64

static void ol_net_unix_backoff_after(struct ol_net_request *r)
{
    int next = r->backoff_step < OL_NET_UNIX_BACKOFF_MAX_MS ? r->backoff_step * 2
                                                           : OL_NET_UNIX_BACKOFF_MAX_MS;
    if (next < 1) {
        next = 1;
    }
    r->backoff_step = next;
    r->backoff_until = ol_net_now_ms() + next;
}

/* A full backlog and an in-flight connect are retry facts, not decisions. */
static int ol_net_unix_retryable(int error)
{
    return error == EAGAIN || error == EWOULDBLOCK || error == EINPROGRESS || error == EALREADY ||
           error == EINTR;
}

/*
 * Decides a failed AF_UNIX connect. The in-progress socket belongs to this
 * generation and must be released before the failure is published: a record
 * that failed never carries a transmittable descriptor.
 */
static void ol_net_unix_connect_fail(struct ol_net_request *r, int error)
{
    int fd;

    pthread_mutex_lock(&r->mu);
    fd = r->fd;
    r->fd = -1;
    pthread_mutex_unlock(&r->mu);
    if (fd >= 0) {
        close(fd);
    }
    ol_net_req_finish(r, error, 0);
}

/*
 * Seals a Unix dial under both authority locks, then releases any losing
 * descriptor before publishing that same decided record. Publication gives
 * the dispatcher permission to take, ack and free the record.
 */
static void ol_net_unix_seal_success(struct ol_net_request *r, int fd)
{
    struct ol_net_engine *e = r->engine;
    int publish;
    int deliver;

    pthread_mutex_lock(&e->mu);
    pthread_mutex_lock(&r->mu);
    /* The engine fence and the socket result arbitrate in one section. */
    publish = !r->decided;
    if (publish && r->stop_code == 0 && (e->stopping || e->fault)) {
        r->stop_code = OL_NET_CLOSED;
    }
    deliver = publish && r->stop_code == 0;
    if (publish) {
        r->fd = deliver ? fd : -1;
        r->claimed = 0;
        r->status = r->stop_code;
        r->count = 0;
        r->value = 0;
        r->decided = 1;
    }
    pthread_mutex_unlock(&r->mu);
    pthread_mutex_unlock(&e->mu);
    if (!deliver) {
#ifdef OL_TEST_PROBES
        if (publish) {
            ol_net_test_worker_gate(e, 3);
        }
#endif
        close(fd);
    }
    if (publish) {
        ol_net_post(e, r);
    }
}

/* Decides an AF_UNIX connect from the outcome of one attempt. A zero errno
 * means the kernel really connected the socket. */
static void ol_net_unix_connect_result(struct ol_net_request *r, int error)
{
    int fd;

    if (error != 0) {
        ol_net_unix_connect_fail(r, error);
        return;
    }
    fd = r->fd;
    r->fd = -1;
    {
        struct sockaddr_storage self;
        struct sockaddr_storage peer;
        socklen_t self_len = (socklen_t)sizeof(self);
        socklen_t peer_len = (socklen_t)sizeof(peer);
        int error = 0;
        int decoded;

        /* A connected socket whose kernel address cannot be read or decoded is
         * published as the original failure, never as a success carrying no
         * name: the socket is released first so it cannot escape. */
        if (getsockname(fd, (struct sockaddr *)&self, &self_len) != 0) {
            error = errno;
        } else if ((decoded = ol_net_unix_name_from_sockaddr(&r->unix_local,
                                                             (struct sockaddr *)&self, self_len,
                                                             sizeof(self))) != 0) {
            error = -decoded;
        } else if (getpeername(fd, (struct sockaddr *)&peer, &peer_len) != 0) {
            error = errno;
        } else if ((decoded = ol_net_unix_name_from_sockaddr(&r->unix_result,
                                                             (struct sockaddr *)&peer, peer_len,
                                                             sizeof(peer))) != 0) {
            error = -decoded;
        }
        if (error != 0) {
            close(fd);
            ol_net_req_finish(r, error, 0);
            return;
        }
    }
#ifdef OL_TEST_PROBES
    /* Qualification only: parks between the address getters and the single
     * arbitration section, so a fixture can land a fence exactly in the gap
     * the seal must close. */
    ol_net_test_worker_gate(r->engine, 4);
#endif
    ol_net_unix_seal_success(r, fd);
}

/*
 * AF_UNIX stream connect. A full listen backlog makes Linux return EAGAIN
 * while the socket is still writable and SO_ERROR stays 0, and a writability
 * event then arrives immediately, so neither POLLOUT nor SO_ERROR may decide
 * success here: the permit is spent and the next attempt is scheduled, never
 * spun. Success is the kernel's connect result (later confirmed by a real
 * getpeername that succeeded), and a zero-length peer is still a real peer.
 * A pathname destination needs the lazy VFS worker; an abstract destination is
 * a pure socket operation and runs here.
 */
static int ol_net_unix_connect_once(struct ol_net_request *r)
{
    struct ol_net_unix_name *name = &r->unix_name;
    struct ol_net_engine *e = r->engine;
    struct sockaddr_un target;
    socklen_t target_len = 0;
    int64_t now;

    if (!ol_net_req_try_claim(r)) {
        int claimed;

        pthread_mutex_lock(&r->mu);
        claimed = r->claimed;
        pthread_mutex_unlock(&r->mu);
        if (claimed) {
            /* The lazy worker owns the generation and is inside connect(2).
             * The reactor must not decide or release the descriptor here: the
             * harvest publishes the outcome, with the stop class applied. */
            return 0;
        }
        {
            const int stop = ol_net_req_take_stop(r);
            if (stop != 0) {
                ol_net_req_finish(r, stop, 0);
                return 1;
            }
        }
        return 0;
    }
    if (!name->present) {
        ol_net_req_finish(r, EDESTADDRREQ, 0);
        return 1;
    }
    if (ol_net_unix_name_to_sockaddr(name, &target, &target_len) != 0) {
        ol_net_req_finish(r, EAFNOSUPPORT, 0);
        return 1;
    }
    now = ol_net_now_ms();
    if (r->backoff_until > now) {
        /* Pacing only: release the permit and wake again when due. */
        ol_net_req_unclaim(r);
        return 0;
    }
    if (r->fd < 0) {
        const int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
        if (fd < 0) {
            ol_net_req_finish(r, errno, 0);
            return 1;
        }
        r->fd = fd;
    }
    if (name->kind == OL_NET_UNIX_PATHNAME) {
        int status;

        /* The VFS call must not run on the reactor thread. The single worker
         * slot is refused (not queued) when another pathname operation holds
         * it, so retry pacing stays here and the caller's budget is never
         * reinterpreted as a deadline. */
        status = ol_net_worker_admit(e, OL_NET_WORKER_CONNECT, NULL, r);
        if (status == -EBUSY) {
            /* The one slot is occupied by another pathname operation. Pace the
             * retry so the reactor's poll sleeps instead of re-admitting in a
             * tight loop; the instance is bounded, not a terminal decision. */
            r->backoff_step = 0;
            ol_net_unix_backoff_after(r);
            ol_net_req_unclaim(r);
            return 0;
        }
        if (status != 0) {
            ol_net_unix_connect_fail(r, -status);
            return 1;
        }
        /* The worker owns the attempt; the reactor waits for the harvest. */
        return 0;
    }
    {
        int rc;
        int error;

        /* The syscall really enters here, so this is the one point at which the
         * request has an attempted destination to report. */
        ol_net_req_note_attempt(r, name);
        rc = connect(r->fd, (const struct sockaddr *)&target, target_len);
        error = rc == 0 ? 0 : errno;

        if (error == 0) {
            ol_net_unix_connect_result(r, 0);
            return 1;
        }
        if (!ol_net_unix_retryable(error)) {
            ol_net_unix_connect_fail(r, error);
            return 1;
        }
        /* Never re-queried through SO_ERROR for this lane: a writable socket
         * is not a connection. The retry is paced and needs a new permit. */
        r->backoff_step = 0;
        ol_net_unix_backoff_after(r);
        ol_net_req_unclaim(r);
        return 0;
    }
}

/* ------------------------------------------------------------------------- */
/* Lazy pathname worker                                                      */
/* ------------------------------------------------------------------------- */

/*
 * One job slot, one thread, created on first pathname use. The reactor never
 * blocks on a VFS call: it admits a job here and keeps polling. The worker
 * owns exactly one job while it runs; the reactor harvests the outcome under
 * the request/endpoint lock, so a stop that won while the thread was inside
 * the syscall still owns the class and any produced descriptor is reclaimed.
 *
 * The slot is shared by every pathname operation -- stream listener bind,
 * datagram bind, stream connect, peer change and explicit datagram send -- and
 * it is not a queue. A second admission while one is running returns -EBUSY
 * and starts nothing, so the thread count stays bounded by one and contention
 * is paced by the existing retry schedule.
 */
/*
 * The engine fence (`stopping`, which shutdown and the channel-fault latch
 * both set) is written under `e->mu`. A worker that read the plain field under
 * only `ep->mu` could race the latch and publish a late open or a late connect
 * after the engine was already fenced. Every claim and every publication goes
 * through this snapshot instead, and the lock is released before any VFS work.
 */
static int ol_net_engine_fenced(struct ol_net_engine *e)
{
    int fenced;

    pthread_mutex_lock(&e->mu);
    fenced = e->stopping != 0 || e->fault != 0;
    pthread_mutex_unlock(&e->mu);
    return fenced;
}

#ifdef OL_TEST_PROBES
/*
 * Qualification-only pacing point. The fixture holds the worker just before a
 * listener job reads `closing`, offers the early stop from the test thread, and
 * then releases it: the pre-claim window is deterministic instead of a race.
 * Never compiled into the shipping archive.
 */
static void ol_net_test_worker_gate(struct ol_net_engine *e, int point)
{
    pthread_mutex_lock(&e->worker_mu);
    if (e->test_worker_hold == point) {
        e->test_worker_gate_hit = point;
        while (e->test_worker_hold == point) {
            pthread_cond_wait(&e->worker_cv, &e->worker_mu);
        }
    }
    pthread_mutex_unlock(&e->worker_mu);
}

int32_t ol_test_net_worker_hold(void *engine, int32_t point)
{
    struct ol_net_engine *e = engine;

    if (e == NULL || point < 0 || point > 7) {
        return -EINVAL;
    }
    pthread_mutex_lock(&e->worker_mu);
    e->test_worker_hold = point;
    e->test_worker_gate_hit = 0;
    pthread_cond_broadcast(&e->worker_cv);
    pthread_mutex_unlock(&e->worker_mu);
    return 0;
}

int32_t ol_test_net_worker_gate_hit(void *engine)
{
    struct ol_net_engine *e = engine;
    int32_t hit;

    if (e == NULL) {
        return 0;
    }
    pthread_mutex_lock(&e->worker_mu);
    hit = e->test_worker_gate_hit;
    pthread_mutex_unlock(&e->worker_mu);
    return hit;
}

void ol_test_net_worker_release(void *engine)
{
    struct ol_net_engine *e = engine;

    if (e == NULL) {
        return;
    }
    pthread_mutex_lock(&e->worker_mu);
    e->test_worker_hold = 0;
    pthread_cond_broadcast(&e->worker_cv);
    pthread_mutex_unlock(&e->worker_mu);
}

/*
 * Parks the reactor immediately before its idle wait, so a fixture can prove
 * that a latched request class alone publishes nothing and that the ordinary
 * notification is what retires the record. Only reachable from the
 * instrumented archive; there is no shipping code path.
 */
static void ol_net_test_actor_gate(struct ol_net_engine *e, int point)
{
    /*
     * A plain mutex pair on the engine, never e->mu: the fixture arms and
     * observes while the reactor is parked here, so taking the engine lock
     * would deadlock.
     */
    pthread_mutex_lock(&e->test_actor_mu);
    if (e->test_actor_hold == point) {
        e->test_actor_gate_hit = point;
        pthread_cond_broadcast(&e->test_actor_cv);
        while (e->test_actor_hold == point) {
            pthread_cond_wait(&e->test_actor_cv, &e->test_actor_mu);
        }
    }
    pthread_mutex_unlock(&e->test_actor_mu);
}

int32_t ol_test_net_actor_hold(void *engine, int32_t hold)
{
    struct ol_net_engine *e = engine;

    if (e == NULL || hold < 0 || hold > 5) {
        return -EINVAL;
    }
    pthread_mutex_lock(&e->test_actor_mu);
    /* Re-arming with a different point releases the old one atomically, so a
     * fixture can hand off from the idle gate to a later point in the same
     * round without a window in between. */
    e->test_actor_hold = hold;
    e->test_actor_gate_hit = 0;
    pthread_cond_broadcast(&e->test_actor_cv);
    pthread_mutex_unlock(&e->test_actor_mu);
    return 0;
}

int32_t ol_test_net_actor_gate_hit(void *engine)
{
    struct ol_net_engine *e = engine;
    int32_t hit;

    if (e == NULL) {
        return 0;
    }
    pthread_mutex_lock(&e->test_actor_mu);
    hit = e->test_actor_gate_hit;
    pthread_mutex_unlock(&e->test_actor_mu);
    return hit;
}
#endif

/* Runs one admitted job. `ep` names the endpoint record (listener bind jobs)
 * and `r` the owning request; exactly one of them is set per family.
 *
 * Qualification gates 5 and 6 park a request job immediately after its real
 * syscall returned and before the outcome is published, and 7 parks it before
 * it reads the request's stop/close facts, so a fixture can land a stop in a
 * deterministic pre-claim window instead of racing the thread. */
static void ol_net_worker_job(struct ol_net_engine *e, int kind, struct ol_net_endpoint *ep,
                              struct ol_net_request *r, int *result_out, int *fd_out,
                              int64_t *count_out)
{
    int result = 0;
    int fd = -1;
    int64_t count = 0;

    if (kind == OL_NET_WORKER_LISTENER) {
        struct sockaddr_un target;
        socklen_t target_len = 0;
        struct ol_net_unix_name name;
        int closed_by_caller;
        int datagram;
        int backlog;
        int bound = -1;

#ifdef OL_TEST_PROBES
        ol_net_test_worker_gate(e, 1);
#endif
        pthread_mutex_lock(&ep->mu);
        closed_by_caller = ep->closing;
        name = ep->unix_name;
        datagram = ep->unix_datagram;
        backlog = ep->unix_backlog;
        pthread_mutex_unlock(&ep->mu);
        /* The engine fence is written under e->mu by shutdown and by the
         * channel-fault latch, so it is read there too. A bare field read here
         * could miss a fence that already won. */
        if (closed_by_caller || ol_net_engine_fenced(e)) {
            /* The early stop won before the VFS was touched: no node is
             * created and nothing is bound. */
            result = OL_NET_WORKER_SKIPPED;
        } else if (ol_net_unix_name_to_sockaddr(&name, &target, &target_len) != 0) {
            result = EINVAL;
        } else {
            bound = socket(AF_UNIX,
                           (datagram ? SOCK_DGRAM : SOCK_STREAM) | SOCK_NONBLOCK | SOCK_CLOEXEC,
                           0);
            if (bound < 0) {
                result = errno;
            } else {
                /* The VFS call really enters the kernel here: only now does the
                 * handle have an attempted bind to report. A stop that wins
                 * before this point leaves it absent. */
                ol_net_endpoint_note_attempt(ep, &name);
                if (bind(bound, (const struct sockaddr *)&target, target_len) != 0 ||
                    (!datagram && listen(bound, backlog) != 0)) {
                    result = errno;
                    close(bound);
                    bound = -1;
                }
            }
        }
        fd = bound;
    } else if (kind == OL_NET_WORKER_CONNECT && r != NULL) {
        struct sockaddr_un target;
        socklen_t target_len = 0;
        struct ol_net_unix_name name;
        int sockfd;

        pthread_mutex_lock(&r->mu);
        const int request_stopped = r->stop_code != 0 || r->decided;
        name = r->unix_name;
        sockfd = r->fd;
        pthread_mutex_unlock(&r->mu);
        if (request_stopped || ol_net_engine_fenced(e)) {
            /* An already-latched request stop, or an engine fence that won
             * before the claim: no VFS work is started. */
            result = OL_NET_WORKER_SKIPPED;
        } else if (sockfd < 0) {
            result = EBADF;
        } else if (ol_net_unix_name_to_sockaddr(&name, &target, &target_len) != 0) {
            result = EINVAL;
        } else {
            int rc;

            /* Only here does the pathname connect really enter the kernel. */
            ol_net_req_note_attempt(r, &name);
            rc = connect(sockfd, (const struct sockaddr *)&target, target_len);
            result = rc == 0 ? 0 : errno;
        }
    } else if (kind == OL_NET_WORKER_SENDTO && r != NULL) {
        struct sockaddr_un target;
        socklen_t target_len = 0;
        struct ol_net_unix_name name;
        struct ol_net_endpoint *request_ep = r->endpoint;
        uint8_t scratch;
        const uint8_t *payload;
        size_t length;
        int sockfd;
        int closed;

#ifdef OL_TEST_PROBES
        ol_net_test_worker_gate(e, 7);
#endif
        pthread_mutex_lock(&r->mu);
        const int request_stopped = r->stop_code != 0 || r->decided;
        name = r->unix_name;
        payload = r->buf != NULL ? r->buf : &scratch;
        length = r->size > 0 ? (size_t)r->size : 0;
        pthread_mutex_unlock(&r->mu);
        pthread_mutex_lock(&request_ep->mu);
        closed = request_ep->closing || request_ep->fd < 0;
        sockfd = request_ep->fd;
        pthread_mutex_unlock(&request_ep->mu);
        if (request_stopped || closed || ol_net_engine_fenced(e)) {
            result = OL_NET_WORKER_SKIPPED;
        } else if (ol_net_unix_name_to_sockaddr(&name, &target, &target_len) != 0) {
            result = EINVAL;
        } else {
            const ssize_t n = sendto(sockfd, payload, length, MSG_NOSIGNAL,
                                     (const struct sockaddr *)&target, target_len);
            if (n < 0) {
                result = errno;
            } else {
                count = (int64_t)n;
            }
#ifdef OL_TEST_PROBES
            /* Park with the datagram really delivered and nothing published. */
            ol_net_test_worker_gate(e, 5);
#endif
        }
    } else if (kind == OL_NET_WORKER_PEER && r != NULL) {
        struct sockaddr_un target;
        socklen_t target_len = 0;
        struct ol_net_unix_name name;
        struct ol_net_endpoint *request_ep = r->endpoint;
        int sockfd;
        int closed;

#ifdef OL_TEST_PROBES
        ol_net_test_worker_gate(e, 7);
#endif
        pthread_mutex_lock(&r->mu);
        const int request_stopped = r->stop_code != 0 || r->decided;
        name = r->unix_name;
        pthread_mutex_unlock(&r->mu);
        pthread_mutex_lock(&request_ep->mu);
        closed = request_ep->closing || request_ep->fd < 0;
        sockfd = request_ep->fd;
        pthread_mutex_unlock(&request_ep->mu);
        if (request_stopped || closed || ol_net_engine_fenced(e)) {
            result = OL_NET_WORKER_SKIPPED;
        } else if (sockfd < 0) {
            result = EBADF;
        } else if (ol_net_unix_name_to_sockaddr(&name, &target, &target_len) != 0) {
            result = EINVAL;
        } else {
            const int rc = connect(sockfd, (const struct sockaddr *)&target, target_len);
            result = rc == 0 ? 0 : errno;
#ifdef OL_TEST_PROBES
            if (rc == 0) {
                /* Park with the kernel peer really replaced, unpublished. */
                ol_net_test_worker_gate(e, 6);
            }
#endif
        }
    } else {
        result = EINVAL;
    }
    *result_out = result;
    *fd_out = fd;
    *count_out = count;
}

static void *ol_net_worker_main(void *arg)
{
    struct ol_net_engine *e = arg;

    pthread_mutex_lock(&e->worker_mu);
    for (;;) {
        while (e->worker_job_kind == 0 && !e->worker_stop) {
            pthread_cond_wait(&e->worker_cv, &e->worker_mu);
        }
        if (e->worker_job_kind == 0) {
            break;
        }
        {
            const int kind = e->worker_job_kind;
            struct ol_net_endpoint *ep = e->worker_endpoint;
            struct ol_net_request *r = e->worker_request;
            int result = 0;
            int fd = -1;
            int64_t count = 0;

            pthread_mutex_unlock(&e->worker_mu);
            ol_net_worker_job(e, kind, ep, r, &result, &fd, &count);
            pthread_mutex_lock(&e->worker_mu);
            e->worker_result = result;
            e->worker_fd = fd;
            e->worker_count = count;
            e->worker_job = kind;
            e->worker_job_kind = 0;
            e->worker_done = 1;
            pthread_cond_broadcast(&e->worker_cv);
            {
                /* Wake the reactor's poll: a finished job is work it owes a
                 * harvest. This is the ordinary hidden-wake path, so a real
                 * channel failure latches the engine fault instead of leaving
                 * the reactor parked. The byte is a hint; slot state is truth. */
                pthread_mutex_lock(&e->mu);
                (void)ol_net_cmd_wake_locked(e);
                pthread_mutex_unlock(&e->mu);
            }
        }
    }
    pthread_mutex_unlock(&e->worker_mu);
    return NULL;
}

/* Admits one job on the single slot, with no engine lock held. Returns 0,
 * -EBUSY for an occupied slot, -EAGAIN when the thread could not be started,
 * or OL_NET_WORKER_DRAINING when shutdown already sealed the slot. */
static int ol_net_worker_admit(struct ol_net_engine *e, int kind, struct ol_net_endpoint *ep,
                               struct ol_net_request *r)
{
    int status = 0;

    pthread_mutex_lock(&e->worker_mu);
    if (e->worker_stop) {
        status = OL_NET_WORKER_DRAINING;
    } else if (e->worker_busy || e->worker_done || e->worker_job_kind != 0) {
        status = -EBUSY;
    } else {
        if (!e->worker_started) {
            /*
             * The worker is joined during engine retirement, so its
             * joinability is declared explicitly instead of inheriting the
             * process default: a process-wide detached default would otherwise
             * make pthread_join fail with EINVAL on a thread that really ran.
             */
            pthread_attr_t worker_attrs;
            int created = EINVAL;

            if (pthread_attr_init(&worker_attrs) == 0) {
                (void)pthread_attr_setdetachstate(&worker_attrs, PTHREAD_CREATE_JOINABLE);
                created = pthread_create(&e->worker_thread, &worker_attrs, ol_net_worker_main, e);
                (void)pthread_attr_destroy(&worker_attrs);
            }
            if (created != 0) {
                status = -EAGAIN;
            } else {
                e->worker_started = 1;
            }
        }
        if (status == 0) {
            e->worker_busy = 1;
            e->worker_job_kind = kind;
            e->worker_job = 0;
            e->worker_endpoint = ep;
            e->worker_request = r;
            e->worker_result = 0;
            e->worker_fd = -1;
            e->worker_count = 0;
            pthread_cond_broadcast(&e->worker_cv);
        }
    }
    pthread_mutex_unlock(&e->worker_mu);
    return status;
}

/* Final stop: no job may be admitted, the admitted one returns, and the thread
 * is really joined before the engine can report a joined exit. */
static void ol_net_worker_drain_and_join(struct ol_net_engine *e)
{
    int started;
    int join_error = 0;

    pthread_mutex_lock(&e->worker_mu);
    e->worker_stop = 1;
    pthread_cond_broadcast(&e->worker_cv);
    while (e->worker_job_kind != 0) {
        pthread_cond_wait(&e->worker_cv, &e->worker_mu);
    }
    started = e->worker_started;
    pthread_mutex_unlock(&e->worker_mu);
    if (started) {
        join_error = pthread_join(e->worker_thread, NULL);
        if (join_error == 0) {
            pthread_mutex_lock(&e->worker_mu);
            e->worker_started = 0;
            pthread_mutex_unlock(&e->worker_mu);
        }
    }
    /* The outcome is a fact about the worker itself, not about the reactor.
     * A failed join means the worker may still touch its own mutex, condition
     * and engine, so the engine must not be destroyed. */
    pthread_mutex_lock(&e->mu);
#ifdef OL_TEST_PROBES
    /* Qualification only: the thread above really joined; this makes the
     * RECEIPT look failed so a fixture can prove that an unsuccessful worker
     * join never authorizes destruction. */
    if (atomic_load_explicit(&e->test_join_fail, memory_order_relaxed) && join_error == 0) {
        join_error = EINVAL;
    }
#endif
    e->worker_joined = join_error == 0 && (!started || e->worker_started == 0);
    e->worker_join_error = join_error;
    pthread_mutex_unlock(&e->mu);
    ol_net_worker_harvest(e);
}

/* One finished job, taken off the slot exactly once. */
struct ol_net_worker_done {
    int kind;
    int result;
    int fd;
    int64_t count;
    struct ol_net_endpoint *endpoint;
    struct ol_net_request *request;
};

/* Takes the finished job, or reports 0 when none is waiting. */
static int ol_net_worker_take(struct ol_net_engine *e, struct ol_net_worker_done *out)
{
    int have = 0;

    pthread_mutex_lock(&e->worker_mu);
    if (e->worker_done) {
        out->kind = e->worker_job;
        out->result = e->worker_result;
        out->fd = e->worker_fd;
        out->count = e->worker_count;
        out->endpoint = e->worker_endpoint;
        out->request = e->worker_request;
        e->worker_busy = 0;
        e->worker_done = 0;
        e->worker_job = 0;
        e->worker_result = 0;
        e->worker_fd = -1;
        e->worker_count = 0;
        e->worker_endpoint = NULL;
        e->worker_request = NULL;
        have = 1;
    }
    pthread_mutex_unlock(&e->worker_mu);
    return have;
}

/* Publishes a finished endpoint bind. Readiness is signalled on the ordinary
 * completion hint, but the hint only wakes the dispatcher: the state is the
 * authority fact, and a close that won still reclaims a late descriptor. */
static void ol_net_worker_publish_endpoint(struct ol_net_engine *e, struct ol_net_endpoint *ep,
                                           int result, int fd)
{
    int fenced;

#ifdef OL_TEST_PROBES
    ol_net_test_worker_gate(e, 2);
#endif
    /* The pending flag pins the handle until this harvest publishes. */
    pthread_mutex_lock(&e->mu);
    pthread_mutex_lock(&ep->mu);
    fenced = e->stopping != 0 || e->fault != 0 || ep->closing != 0;
    ep->unix_pending = 0;
    ep->unix_native = result > 0 ? result : 0;
    if (fenced || result < 0 || result == OL_NET_WORKER_SKIPPED ||
        result == OL_NET_WORKER_DRAINING) {
        if (fd >= 0) {
            close(fd);
        }
        ep->unix_state = OL_NET_LISTENER_STOPPED;
        if (ep->unix_stop_class == 0) {
            ep->unix_stop_class = OL_NET_CLOSED;
        }
    } else if (result > 0) {
        /* A real VFS error sealed without a preceding stop keeps its errno. */
        ep->unix_state = -result;
    } else {
        ep->fd = fd;
        ep->unix_state = 1;
        if (ep->unix_datagram) {
            ol_net_unix_observe_peer_locked(ep);
        }
    }
    pthread_mutex_unlock(&ep->mu);
    /* The hint wakes the dispatcher, which still reads state as the fact. */
    ol_net_arm_locked(e);
    pthread_mutex_unlock(&e->mu);
}

/* Publishes a finished request job through the request's own dispatch when
 * `decide_requests` is set; otherwise the job stays on the slot for that
 * request's dispatch, so no block is freed under a reactor snapshot. */
static void ol_net_worker_harvest_ex(struct ol_net_engine *e, int decide_requests)
{
    struct ol_net_worker_done done;

    pthread_mutex_lock(&e->worker_mu);
    if (!e->worker_done || (!decide_requests && e->worker_request != NULL)) {
        pthread_mutex_unlock(&e->worker_mu);
        return;
    }
    pthread_mutex_unlock(&e->worker_mu);
    if (!ol_net_worker_take(e, &done)) {
        return;
    }
    if (done.endpoint != NULL && done.kind == OL_NET_WORKER_LISTENER) {
        ol_net_worker_publish_endpoint(e, done.endpoint, done.result, done.fd);
        return;
    }
    if (done.request != NULL) {
        (void)ol_net_worker_apply(done.request, done.kind, done.result, done.fd, done.count);
    }
}

static void ol_net_worker_harvest(struct ol_net_engine *e)
{
    ol_net_worker_harvest_ex(e, 1);
}

/* Takes this request's own finished job, if that is what finished, so the
 * request's dispatch owns the publication and the block's lifetime. */
static int ol_net_worker_claim_for_request(struct ol_net_engine *e, struct ol_net_request *r)
{
    struct ol_net_worker_done done;

    pthread_mutex_lock(&e->worker_mu);
    if (!e->worker_done || e->worker_request != r) {
        pthread_mutex_unlock(&e->worker_mu);
        return 0;
    }
    pthread_mutex_unlock(&e->worker_mu);
    if (!ol_net_worker_take(e, &done)) {
        return 0;
    }
    if (done.fd >= 0 && done.kind != OL_NET_WORKER_LISTENER) {
        /* Endpoint-family jobs never produce a descriptor of their own. */
        close(done.fd);
        done.fd = -1;
    }
    return ol_net_worker_apply(r, done.kind, done.result, done.fd, done.count);
}

/* Decides a request from a worker outcome that already happened. The same
 * first-winner rule applies: a stop latched before the seal owns the class and
 * the exact count/native errno stay facts beside it. A produced descriptor is
 * reclaimed whenever the decision is not a deliverable success. */
static int ol_net_worker_apply(struct ol_net_request *r, int kind, int result, int fd,
                               int64_t count)
{
    struct ol_net_engine *e = r->engine;
    const int stop = ol_net_req_take_stop(r);
    const int stopping = ol_net_engine_fenced(e);

    if (fd >= 0) {
        /* Only a listener bind produces a descriptor; a request job never does. */
        close(fd);
    }
    if (kind == OL_NET_WORKER_CONNECT) {
        if (result == 0) {
            /* The kernel really connected the request's own socket. */
            ol_net_unix_connect_result(r, 0);
            return 1;
        }
        if (result == OL_NET_WORKER_SKIPPED || result == OL_NET_WORKER_DRAINING) {
            const int fallback = (result == OL_NET_WORKER_DRAINING || stopping) ? OL_NET_CLOSED : 0;
            ol_net_req_finish(r, stop != 0 ? stop : fallback, 0);
            return 1;
        }
        if (ol_net_unix_retryable(result) && stop == 0 && !stopping) {
            r->backoff_step = 0;
            ol_net_unix_backoff_after(r);
            ol_net_req_unclaim(r);
            return 0;
        }
        if (ol_net_unix_retryable(result)) {
            /* Admission is fenced: a retry could never be delivered. */
            ol_net_req_finish(r, stop != 0 ? stop : OL_NET_CLOSED, 0);
            return 1;
        }
        /* A real terminal errno from the attempt is the published class. */
        ol_net_unix_connect_fail(r, result);
        return 1;
    }

    /* Endpoint-family jobs own the endpoint's socket, never a descriptor. */
    if (result == OL_NET_WORKER_SKIPPED || result == OL_NET_WORKER_DRAINING) {
        /* No kernel mutation happened here, so the previous peer (if any) is
         * untouched and no peer-change value is published. The seal still
         * arbitrates an endpoint close or shutdown that landed meanwhile. */
        ol_net_dgram_seal(r, 0, 0, 0, NULL, 0);
        return 1;
    }
    if ((kind == OL_NET_WORKER_SENDTO || kind == OL_NET_WORKER_PEER) &&
        ol_net_unix_retryable(result) && stop == 0 && !stopping) {
        /* Zero progress spends the permit; the growing schedule avoids a spin. */
        ol_net_unix_backoff_after(r);
        ol_net_req_unclaim(r);
        return 0;
    }
    /* A kernel send or peer change really happened (or really failed). The
     * seal reads the close/shutdown/stop fences in one section: a fence that
     * won publishes Closed with the real count or errno, and a real peer
     * change always keeps the peer-changed value. */
    ol_net_dgram_seal(r, result, count, count, NULL, kind == OL_NET_WORKER_PEER);
    return 1;
}

/* One IP datagram receive: exactly one recvmsg with MSG_TRUNC, so the kernel
 * reports the full datagram length even when the buffer is shorter. A short
 * copy is a real truncation fact (count < value), not an error; a zero-byte
 * datagram is a genuine success with count == value == 0. */
static int ol_net_recvfrom_once(struct ol_net_request *r)
{
    struct ol_net_endpoint *ep = r->endpoint;
    struct sockaddr_storage from;
    struct iovec iov;
    struct msghdr msg;
    uint8_t scratch;
    ssize_t n;
    int fd;

    if (!ol_net_req_try_claim(r)) {
        const int stop = ol_net_req_take_stop(r);
        if (stop != 0) {
            ol_net_req_finish(r, stop, 0);
            return 1;
        }
        return 0;
    }
    pthread_mutex_lock(&ep->mu);
    fd = ep->fd;
    pthread_mutex_unlock(&ep->mu);
    if (fd < 0) {
        ol_net_req_finish(r, EBADF, 0);
        return 1;
    }
    iov.iov_base = r->buf != NULL ? (void *)r->buf : (void *)&scratch;
    iov.iov_len = r->size > 0 ? (size_t)r->size : 1;
    memset(&msg, 0, sizeof(msg));
    msg.msg_name = &from;
    msg.msg_namelen = (socklen_t)sizeof(from);
    msg.msg_iov = &iov;
    msg.msg_iovlen = 1;
    n = recvmsg(fd, &msg, MSG_TRUNC);
    if (n < 0) {
        const int error = errno;
        if (error == EAGAIN || error == EWOULDBLOCK || error == EINTR) {
            ol_net_req_unclaim(r);
            return 0;
        }
        ol_net_req_seal(r, error, 0, 0, OL_NET_CONNECT_UNCLASSIFIED, OL_NET_STAGE_RECEIVE);
        return 1;
    }
    (void)ol_net_addr_from_sockaddr(&r->result_addr, (struct sockaddr *)&from, msg.msg_namelen);
    {
        const int64_t full = (int64_t)n;
        const int64_t copied = full > r->size ? r->size : full;

        ol_net_req_seal(r, 0, copied, full, OL_NET_CONNECT_UNCLASSIFIED, OL_NET_STAGE_NONE);
        return 1;
    }
}

/* One IP datagram send, including a zero-length datagram; a short result is
 * recorded as the real amount and never retried or aggregated. */
static int ol_net_send_datagram_once(struct ol_net_request *r)
{
    struct ol_net_endpoint *ep = r->endpoint;
    struct sockaddr_storage target = {0};
    socklen_t target_len = 0;
    ssize_t n;
    int fd;

    if (!ol_net_req_try_claim(r)) {
        const int stop = ol_net_req_take_stop(r);
        if (stop != 0) {
            ol_net_req_finish(r, stop, 0);
            return 1;
        }
        return 0;
    }
    if (r->op == OL_NET_SENDTO && !r->peer.present) {
        ol_net_req_finish(r, EDESTADDRREQ, 0);
        return 1;
    }
    if (r->op == OL_NET_SENDTO && ol_net_addr_to_sockaddr(&r->peer, &target, &target_len) != 0) {
        ol_net_req_finish(r, EAFNOSUPPORT, 0);
        return 1;
    }
    pthread_mutex_lock(&ep->mu);
    fd = ep->fd;
    pthread_mutex_unlock(&ep->mu);
    if (fd < 0) {
        ol_net_req_finish(r, EBADF, 0);
        return 1;
    }
    n = sendto(fd, r->buf, (size_t)r->size, MSG_NOSIGNAL,
               target_len == 0 ? NULL : (const struct sockaddr *)&target, target_len);
    if (n < 0) {
        const int error = errno;
        if (error == EAGAIN || error == EWOULDBLOCK || error == EINTR) {
            ol_net_req_unclaim(r);
            return 0;
        }
        ol_net_req_seal(r, error, 0, 0, OL_NET_CONNECT_UNCLASSIFIED, OL_NET_STAGE_SEND);
        return 1;
    }
    {
        const int64_t sent = (int64_t)n;

        ol_net_req_seal(r, 0, sent, sent, OL_NET_CONNECT_UNCLASSIFIED, OL_NET_STAGE_NONE);
        return 1;
    }
}

/*
 * One AF_UNIX datagram receive. A single recvmsg(MSG_TRUNC) yields the exact
 * source name, the retained prefix and the full datagram length: a short buffer
 * discards only this packet's tail, a zero capacity still consumes one packet,
 * and a zero-length packet is a success, not EOF. msg_namelen == 0 is Linux's
 * report for a sender that really is unbound, so it stays an Unnamed fact.
 */
static int ol_net_unix_recv_once(struct ol_net_request *r)
{
    struct ol_net_endpoint *ep = r->endpoint;
    struct sockaddr_storage from;
    struct iovec iov;
    struct msghdr msg;
    uint8_t scratch;
    ssize_t n;
    int fd;

#ifdef OL_TEST_PROBES
    /* Qualification only: parks just before the permit, so a fixture can land
     * a close first and prove the queued packet is left untouched. */
    ol_net_test_actor_gate(r->engine, 4);
#endif
    if (!ol_net_req_try_claim_fenced(r)) {
        const int stop = ol_net_req_take_stop(r);

        if (stop != 0) {
            /* A class is already latched. It came from the caller or from an
             * endpoint close that won first, so publish exactly that class and
             * make no system call. */
            ol_net_req_finish(r, stop, 0);
            return 1;
        }
        /* No class yet: the endpoint was fenced before this permit (or the
         * permit is held elsewhere). Nothing is attempted or published here;
         * the reactor's own close branch decides the record. */
        return 0;
    }
#ifdef OL_TEST_PROBES
    /* Qualification only: parks with the permit held, so a fixture can prove a
     * close that wins after the permit still keeps the real progress. */
    ol_net_test_actor_gate(r->engine, 5);
#endif
    pthread_mutex_lock(&ep->mu);
    fd = ep->fd;
    pthread_mutex_unlock(&ep->mu);
    if (fd < 0) {
        ol_net_req_finish(r, EBADF, 0);
        return 1;
    }
    iov.iov_base = r->buf != NULL ? (void *)r->buf : (void *)&scratch;
    iov.iov_len = r->size > 0 ? (size_t)r->size : 1;
    memset(&msg, 0, sizeof(msg));
    msg.msg_name = &from;
    msg.msg_namelen = (socklen_t)sizeof(from);
    msg.msg_iov = &iov;
    msg.msg_iovlen = 1;
#ifdef OL_TEST_PROBES
    atomic_fetch_add_explicit(&ol_net_test_recv_calls, 1, memory_order_relaxed);
#endif
    n = recvmsg(fd, &msg, MSG_TRUNC);
    if (n < 0) {
        const int error = errno;
        if (error == EAGAIN || error == EWOULDBLOCK || error == EINTR) {
            ol_net_req_unclaim(r);
            return 0;
        }
        ol_net_dgram_seal(r, error, 0, 0, NULL, 0);
        return 1;
    }
    {
        const int64_t full = (int64_t)n;
        const int64_t copied = full > r->size ? r->size : full;
        struct ol_net_unix_name source;
        int decoded = 0;

        memset(&source, 0, sizeof(source));
        if (msg.msg_namelen == 0) {
            source.present = 1;
            source.kind = OL_NET_UNIX_UNNAMED;
            source.length = 0;
        } else {
            decoded = ol_net_unix_name_from_sockaddr(&source, (struct sockaddr *)&from,
                                                     msg.msg_namelen, sizeof(from));
        }
        /* A present but unrepresentable source is a failed record with the
         * real progress, never a guessed Unnamed peer. Both outcomes publish
         * the source (when there is one) in the same locked transition as the
         * status and count, so a live native observer cannot read a source for
         * a record that has not settled. */
        ol_net_dgram_seal(r, decoded != 0 ? -decoded : 0, copied, full,
                          decoded != 0 ? NULL : &source, 0);
        return 1;
    }
}

/* The connected-send fact. The kernel's own peer is the only destination; a
 * staged target or a listener name is never consulted. */
static int ol_net_unix_send_once(struct ol_net_request *r)
{
    struct ol_net_endpoint *ep = r->endpoint;
    uint8_t scratch;
    ssize_t n;
    int fd;

    if (!ol_net_req_try_claim_fenced(r)) {
        const int stop = ol_net_req_take_stop(r);

        if (stop != 0) {
            /* A class is already latched. It came from the caller or from an
             * endpoint close that won first, so publish exactly that class and
             * make no system call. */
            ol_net_req_finish(r, stop, 0);
            return 1;
        }
        /* No class yet: the endpoint was fenced before this permit (or the
         * permit is held elsewhere). Nothing is attempted or published here;
         * the reactor's own close branch decides the record. */
        return 0;
    }
    pthread_mutex_lock(&ep->mu);
    fd = ep->fd;
    pthread_mutex_unlock(&ep->mu);
    if (fd < 0) {
        ol_net_req_finish(r, EBADF, 0);
        return 1;
    }
    /*
     * send(2) is itself the connectedness fact: a socket with no peer reports
     * its own errno (ENOTCONN), an unrepresentable peer name does not matter
     * here, and no separate address query can replace the real errno or race a
     * close between the query and the settlement. Every outcome is decided by
     * the datagram seal, which arbitrates close/shutdown/stop in one section.
     */
    n = send(fd, r->buf != NULL ? (const void *)r->buf : (const void *)&scratch,
             (size_t)r->size, MSG_NOSIGNAL);
    if (n < 0) {
        const int error = errno;
        if (error == EAGAIN || error == EWOULDBLOCK || error == EINTR) {
            /* Zero progress: this lane has no readiness wait, so pace the retry
             * inside the existing bounded schedule instead of spinning. The
             * schedule keeps growing, so unrelated wakes cannot buy attempts. */
            ol_net_unix_backoff_after(r);
            ol_net_req_unclaim(r);
            return 0;
        }
        ol_net_dgram_seal(r, error, 0, 0, NULL, 0);
        return 1;
    }
    /* The octets really left. A close/shutdown/stop that won publishes Closed
     * with this same actual count. */
    ol_net_dgram_seal(r, 0, (int64_t)n, (int64_t)n, NULL, 0);
    return 1;
}

/* One explicit AF_UNIX datagram send. A pathname destination is a VFS lookup,
 * so it runs on the shared single worker slot; an abstract destination is a
 * pure socket operation. A zero-length send is a real empty datagram. */
static int ol_net_unix_sendto_once(struct ol_net_request *r)
{
    struct ol_net_endpoint *ep = r->endpoint;
    struct sockaddr_un target;
    socklen_t target_len = 0;
    uint8_t scratch;
    ssize_t n;
    int fd;

    if (!ol_net_req_try_claim_fenced(r)) {
        const int stop = ol_net_req_take_stop(r);

        if (stop != 0) {
            /* A class is already latched. It came from the caller or from an
             * endpoint close that won first, so publish exactly that class and
             * make no system call. */
            ol_net_req_finish(r, stop, 0);
            return 1;
        }
        /* No class yet: the endpoint was fenced before this permit (or the
         * permit is held elsewhere). Nothing is attempted or published here;
         * the reactor's own close branch decides the record. */
        return 0;
    }
    if (!r->unix_name.present) {
        ol_net_req_finish(r, EDESTADDRREQ, 0);
        return 1;
    }
    if (ol_net_unix_name_to_sockaddr(&r->unix_name, &target, &target_len) != 0) {
        ol_net_req_finish(r, EAFNOSUPPORT, 0);
        return 1;
    }
    if (r->unix_name.kind == OL_NET_UNIX_PATHNAME) {
        const int status = ol_net_worker_admit(r->engine, OL_NET_WORKER_SENDTO, NULL, r);
        if (status == -EBUSY) {
            /* The one slot is busy: pace the retry, never queue it. The
             * schedule keeps growing while contention lasts, so unrelated
             * reactor wakes cannot turn into a retry storm. */
            ol_net_unix_backoff_after(r);
            ol_net_req_unclaim(r);
            return 0;
        }
        if (status != 0) {
            ol_net_req_finish(r, -status, 0);
            return 1;
        }
        return 0;
    }
    pthread_mutex_lock(&ep->mu);
    fd = ep->fd;
    pthread_mutex_unlock(&ep->mu);
    if (fd < 0) {
        ol_net_req_finish(r, EBADF, 0);
        return 1;
    }
    n = sendto(fd, r->buf != NULL ? (const void *)r->buf : (const void *)&scratch,
               (size_t)r->size, MSG_NOSIGNAL, (const struct sockaddr *)&target, target_len);
    if (n < 0) {
        const int error = errno;
        if (error == EAGAIN || error == EWOULDBLOCK || error == EINTR) {
            /* Keep the growing schedule: an unrelated wake is not a permit. */
            ol_net_unix_backoff_after(r);
            ol_net_req_unclaim(r);
            return 0;
        }
        ol_net_dgram_seal(r, error, 0, 0, NULL, 0);
        return 1;
    }
    ol_net_dgram_seal(r, 0, (int64_t)n, (int64_t)n, NULL, 0);
    return 1;
}

/*
 * Records what the kernel reports about the endpoint's peer right now, under
 * `ep->mu`. A successful getpeername is a present peer; `ENOTCONN` is a
 * genuine unnamed observation (a fresh AF_UNIX datagram socket has no peer);
 * anything else leaves the facts clear rather than guessing.
 */
static void ol_net_unix_observe_peer_locked(struct ol_net_endpoint *ep)
{
    struct sockaddr_storage peer;
    socklen_t peer_len = (socklen_t)sizeof(peer);
    struct ol_net_unix_name name;

    memset(&name, 0, sizeof(name));
    ep->unix_peer_present = 0;
    ep->unix_peer_verified = 0;
    memset(&ep->unix_peer, 0, sizeof(ep->unix_peer));
    if (ep->fd < 0) {
        return;
    }
    if (getpeername(ep->fd, (struct sockaddr *)&peer, &peer_len) == 0) {
        if (ol_net_unix_name_from_sockaddr(&name, (struct sockaddr *)&peer, peer_len,
                                          sizeof(peer)) == 0) {
            ep->unix_peer = name;
            ep->unix_peer_present = name.present;
            ep->unix_peer_verified = 1;
        }
        return;
    }
    if (errno == ENOTCONN) {
        /* The kernel says there is no peer: a real absence, not an assumption. */
        ep->unix_peer.present = 1;
        ep->unix_peer.kind = OL_NET_UNIX_UNNAMED;
        ep->unix_peer.length = 0;
        ep->unix_peer_present = 0;
        ep->unix_peer_verified = 1;
    }
}

/* One endpoint-bound peer change. A pathname destination runs on the shared
 * worker; an abstract destination is a pure socket operation performed here
 * and the actual peer is read back under the endpoint lock. */
static int ol_net_unix_peer_once(struct ol_net_request *r)
{
    struct ol_net_endpoint *ep = r->endpoint;
    struct sockaddr_un target;
    socklen_t target_len = 0;
    int fd;

    if (!ol_net_req_try_claim_fenced(r)) {
        const int stop = ol_net_req_take_stop(r);

        if (stop != 0) {
            /* A class is already latched. It came from the caller or from an
             * endpoint close that won first, so publish exactly that class and
             * make no system call. */
            ol_net_req_finish(r, stop, 0);
            return 1;
        }
        /* No class yet: the endpoint was fenced before this permit (or the
         * permit is held elsewhere). Nothing is attempted or published here;
         * the reactor's own close branch decides the record. */
        return 0;
    }
    if (!r->unix_name.present) {
        ol_net_req_finish(r, EDESTADDRREQ, 0);
        return 1;
    }
    if (ol_net_unix_name_to_sockaddr(&r->unix_name, &target, &target_len) != 0) {
        ol_net_req_finish(r, EAFNOSUPPORT, 0);
        return 1;
    }
    if (r->unix_name.kind == OL_NET_UNIX_PATHNAME) {
        const int status = ol_net_worker_admit(r->engine, OL_NET_WORKER_PEER, NULL, r);
        if (status == -EBUSY) {
            ol_net_unix_backoff_after(r);
            ol_net_req_unclaim(r);
            return 0;
        }
        if (status != 0) {
            ol_net_req_finish(r, -status, 0);
            return 1;
        }
        return 0;
    }
    pthread_mutex_lock(&ep->mu);
    fd = ep->fd;
    pthread_mutex_unlock(&ep->mu);
    if (fd < 0) {
        ol_net_req_finish(r, EBADF, 0);
        return 1;
    }
    {
        const int rc = connect(fd, (const struct sockaddr *)&target, target_len);
        const int error = rc == 0 ? 0 : errno;

        if (error == EAGAIN || error == EWOULDBLOCK || error == EINTR) {
            /* Keep the growing schedule: an unrelated wake is not a permit. */
            ol_net_unix_backoff_after(r);
            ol_net_req_unclaim(r);
            return 0;
        }
        /* A refusal before the kernel moved the peer leaves the previous name
         * usable and publishes no peer-changed value; a real replacement keeps
         * the value even when the actual name cannot be represented. */
        ol_net_dgram_seal(r, error, 0, 0, NULL, error == 0);
        return 1;
    }
}

#ifdef OL_TEST_PROBES
/* Qualification-only counter of reactor dispatch attempts, so a fixture can
 * show that a paced request is not re-attempted on every unrelated wake. */
static _Atomic int64_t test_dispatch_attempts;

void ol_test_net_fail_worker_join(void *engine, int fail)
{
    struct ol_net_engine *e = engine;

    if (e != NULL) {
        atomic_store_explicit(&e->test_join_fail, fail ? 1 : 0, memory_order_relaxed);
    }
}

int64_t ol_test_net_recv_calls(void *engine)
{
    (void)engine;
    return atomic_load_explicit(&ol_net_test_recv_calls, memory_order_relaxed);
}

int64_t ol_test_net_dispatch_attempts(void *engine)
{
    (void)engine;
    return atomic_load_explicit(&test_dispatch_attempts, memory_order_relaxed);
}

int32_t ol_test_net_request_attempts(void *request)
{
    struct ol_net_request *r = request;
    int attempts;

    if (r == NULL || r->tag != OL_NET_TAG_REQUEST) {
        return -1;
    }
    pthread_mutex_lock(&r->mu);
    attempts = r->test_attempts;
    pthread_mutex_unlock(&r->mu);
    return attempts;
}
#endif

static int ol_net_attempt(struct ol_net_request *r)
{
#ifdef OL_TEST_PROBES
    atomic_fetch_add_explicit(&test_dispatch_attempts, 1, memory_order_relaxed);
    {
        struct ol_net_request *tracked = r;
        pthread_mutex_lock(&tracked->mu);
        tracked->test_attempts++;
        pthread_mutex_unlock(&tracked->mu);
    }
#endif
    /* A worker owns this generation and its socket; the reactor must not
     * decide or touch either until the harvest applies the outcome. */
    if (r->claimed &&
        (r->op == OL_NET_UNIX_CONNECT || r->op == OL_NET_UNIX_PEER ||
         (r->op == OL_NET_SENDTO && r->endpoint != NULL && r->endpoint->unix_datagram))) {
        int claimed;

        pthread_mutex_lock(&r->mu);
        claimed = r->claimed;
        pthread_mutex_unlock(&r->mu);
        if (claimed) {
            return 0;
        }
    }
    switch (r->op) {
        case OL_NET_CONNECT: return ol_net_connect_once(r);
        case OL_NET_ACCEPT:
            return r->endpoint != NULL && r->endpoint->unix ? ol_net_unix_accept_once(r)
                                                            : ol_net_accept_once(r);
        case OL_NET_UNIX_CONNECT: return ol_net_unix_connect_once(r);
        case OL_NET_UNIX_PEER: return ol_net_unix_peer_once(r);
        case OL_NET_RECVFROM:
            return r->endpoint != NULL && r->endpoint->unix_datagram
                       ? ol_net_unix_recv_once(r)
                       : ol_net_recvfrom_once(r);
        case OL_NET_SENDTO:
            if (r->endpoint != NULL && r->endpoint->unix_datagram) {
                return ol_net_unix_sendto_once(r);
            }
            return ol_net_send_datagram_once(r);
        case OL_NET_SEND:
            if (r->endpoint != NULL && r->endpoint->unix_datagram) {
                return ol_net_unix_send_once(r);
            }
            return ol_net_send_datagram_once(r);
        default: break;
    }
    ol_net_req_finish(r, EINVAL, 0);
    return 1;
}

/* ------------------------------------------------------------------------- */
/* Reactor                                                                   */
/* ------------------------------------------------------------------------- */


/*
 * Decides a request the reactor will never attempt again (engine stop or a
 * closing endpoint). One sealing section owns the outcome: a stop that a fast
 * offer latched after the caller's initial precheck still wins its own class,
 * so a requested `Closed` can never restamp a request that already carries a
 * different latched class. The count stays whatever was really transferred and
 * a produced descriptor is reclaimed, never published under the wrong class.
 */
static void ol_net_req_cancel_pending(struct ol_net_request *r, int status)
{
    struct ol_net_engine *e = r->engine;
    int fd;

#ifdef OL_TEST_PROBES
    /* Qualification only: parks between the reactor's zero-stop precheck and
     * the sealing section, so a fixture can latch a distinct class there and
     * observe which class the seal really publishes. */
    ol_net_test_actor_gate(r->engine, 2);
#endif
    pthread_mutex_lock(&r->mu);
    if (r->decided) {
        pthread_mutex_unlock(&r->mu);
        return;
    }
    if (r->claimed) {
        /* A lazy worker owns the permit and is inside the VFS call. Latch the
         * stop so the harvest reclaims whatever it produced; the descriptor is
         * not touched here, because that thread is still using it. */
        if (r->stop_code == 0) {
            r->stop_code = status;
        }
        pthread_mutex_unlock(&r->mu);
        return;
    }
    /* A previous offer or an earlier stop owns the published class when one is
     * already latched; otherwise this cancellation's own class applies. */
    if (r->stop_code == 0) {
        r->stop_code = status;
    }
    fd = r->fd;
    r->fd = -1;
    r->status = r->stop_code;
    r->count = 0;
    r->decided = 1;
    pthread_mutex_unlock(&r->mu);
    if (fd >= 0) {
        close(fd);
    }
    ol_net_post(e, r);
}

/* True when a paced datagram request has reached its retry instant. */
static int ol_net_dgram_due(struct ol_net_request *r)
{
    int64_t due;

    pthread_mutex_lock(&r->mu);
    due = r->backoff_until;
    pthread_mutex_unlock(&r->mu);
    return due <= ol_net_now_ms();
}

static void ol_net_round(struct ol_net_engine *e)
{
    struct pollfd *fds = e->fds;
    struct ol_net_request **pending = e->snapshot;
    int npending = 0;
    int nfds = 0;
    int timeout = -1;
    int stopping = 0;
    int broken = 0;
    int wake_index;

    /* A finished lazy job is work this thread owes. Harvest before the
     * snapshot so a request it decided is not dispatched again. */
    ol_net_worker_harvest(e);

    /* Producers only append. This thread alone unlinks undecided requests, so
     * each copied pointer stays owned here until its own dispatch below. */
    pthread_mutex_lock(&e->mu);
    if (e->stopping && e->q_count == 0) {
        pthread_mutex_unlock(&e->mu);
        return;
    }
    stopping = e->stopping;
    broken = e->fault != 0;
    for (struct ol_net_request *r = e->q_head;
         r != NULL && npending < e->snapshot_cap; r = r->q_next) {
        pending[npending++] = r;
    }
    pthread_mutex_unlock(&e->mu);

    if (stopping || broken) {
        timeout = OL_NET_POLL_MS;
    }

    for (int i = 0; i < npending; i++) {
        struct ol_net_request *r = pending[i];
        short events;

        r->poll_index = -1;
        if (r->op == OL_NET_CONNECT) {
            int fd;

            pthread_mutex_lock(&r->mu);
            fd = r->fd;
            pthread_mutex_unlock(&r->mu);
            if (fd < 0) {
                /* No socket yet: attempt in this round so a fresh request
                 * cannot wait for a readiness event that will never come. */
                timeout = 0;
                continue;
            }
            if (nfds >= e->fds_cap) {
                continue;
            }
            r->poll_index = nfds;
            fds[nfds++] = (struct pollfd){.fd = fd, .events = POLLOUT};
            if (!r->tried) {
                timeout = 0;
            }
            continue;
        }
        if (r->op == OL_NET_UNIX_CONNECT || r->op == OL_NET_UNIX_PEER ||
            (r->unix_datagram && (r->op == OL_NET_SENDTO || r->op == OL_NET_SEND))) {
            int fd;
            int claimed;
            int64_t due;

            /* The pathname lane may be running on the worker, and a retry is
             * paced. Neither is a readiness event, so this lane never waits
             * for POLLOUT and never spins: it waits for the worker hint or
             * for the retry instant. */
            pthread_mutex_lock(&r->mu);
            fd = r->fd;
            claimed = r->claimed;
            due = r->backoff_until;
            pthread_mutex_unlock(&r->mu);
            if (claimed) {
                continue;
            }
            if (r->op == OL_NET_UNIX_CONNECT) {
                if (fd < 0) {
                    timeout = 0;
                    continue;
                }
            } else {
                /* An endpoint-family job owns the endpoint's socket. */
                pthread_mutex_lock(&r->endpoint->mu);
                fd = r->endpoint->closing ? -1 : r->endpoint->fd;
                pthread_mutex_unlock(&r->endpoint->mu);
                if (fd < 0) {
                    timeout = 0;
                    continue;
                }
            }
            {
                const int64_t now = ol_net_now_ms();
                if (due > now && (timeout < 0 || due - now < timeout)) {
                    timeout = (int)(due - now);
                } else if (due <= now) {
                    timeout = 0;
                }
            }
            if (!r->tried) {
                timeout = 0;
            }
            continue;
        }
        {
            struct ol_net_endpoint *ep = r->endpoint;
            int fd;

            pthread_mutex_lock(&ep->mu);
            fd = ep->engine == e ? ep->fd : -1;
            if (ep->closing) {
                /* Closure wins over a further attempt: decide it this round. */
                fd = -1;
            }
            if (ep->poll_index < 0 && fd >= 0 && nfds < e->fds_cap) {
                ep->poll_index = nfds;
                fds[nfds++] = (struct pollfd){.fd = fd};
            }
            r->poll_index = fd >= 0 ? ep->poll_index : -1;
            pthread_mutex_unlock(&ep->mu);
            if (r->poll_index < 0) {
                /* No descriptor to wait on: the dispatch below decides it. */
                timeout = 0;
                continue;
            }
            events = (r->op == OL_NET_RECVFROM || r->op == OL_NET_ACCEPT) ? POLLIN : POLLOUT;
            fds[r->poll_index].events |= (short)(events | POLLERR | POLLHUP | POLLNVAL);
            if (!r->tried) {
                timeout = 0;
            }
        }
    }

    wake_index = nfds;
    if (nfds < e->fds_cap) {
        fds[nfds++] = (struct pollfd){
            .fd = broken ? -1 : e->cmd[0],
            .events = POLLIN,
        };
    }

#ifdef OL_TEST_PROBES
    /*
     * Idle gate point 1: the reactor is about to really block -- it has a
     * pending request, no immediate work (timeout != 0) and every pending
     * request already spent its permit. A fixture therefore cannot mistake the
     * submission hint or an immediate first round for the idle wait.
     */
    if (npending > 0 && timeout != 0) {
        int all_tried = 1;
        for (int i = 0; i < npending; i++) {
            if (!pending[i]->tried) {
                all_tried = 0;
                break;
            }
        }
        if (all_tried) {
            ol_net_test_actor_gate(e, 1);
        }
    }
#endif
    {
        const int polled = poll(fds, (nfds_t)nfds, timeout);
        const int poll_failed = polled < 0 && errno != EINTR;

        /*
         * The snapshot above predates a blocking poll. A fence latched while
         * this thread was parked must be visible to this round, otherwise a
         * pending connect or accept could still seal a success after stop.
         */
        pthread_mutex_lock(&e->mu);
        if (e->stopping || e->fault != 0) {
            stopping = 1;
        }
        broken = e->fault != 0;
        pthread_mutex_unlock(&e->mu);

        if (poll_failed) {
            /* A hard poll error is not an I/O result; back off, never spin. */
            (void)poll(NULL, 0, OL_NET_POLL_MS);
        }

        /* Drain the command channel; its byte is only a hint. The drain is
         * bounded so a stream of control wakes cannot starve dispatch. */
        if (wake_index < nfds && fds[wake_index].revents != 0) {
            uint8_t drain[32];
            ssize_t n;
            int rounds = 0;

            do {
                n = recv(fds[wake_index].fd, drain, sizeof(drain), MSG_DONTWAIT);
            } while ((n > 0 || (n < 0 && errno == EINTR)) && ++rounds < 16);
            if (n == 0) {
                pthread_mutex_lock(&e->mu);
                ol_net_latch_fault_locked(e, EPIPE);
                pthread_mutex_unlock(&e->mu);
            } else if (n < 0 && errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK) {
                const int error = errno;
                pthread_mutex_lock(&e->mu);
                ol_net_latch_fault_locked(e, error);
                pthread_mutex_unlock(&e->mu);
            }
        }

        /* A finished listener open may be published here: the endpoint block
         * is owned by the engine until a close that already waited for it. A
         * finished connect is NOT published here, because the dispatcher may
         * free that request while this round still holds its snapshot entry.
         * Each connect claims its own result in the dispatch loop below. */
        ol_net_worker_harvest_ex(e, 0);

        for (int i = 0; i < npending; i++) {
            struct ol_net_request *r = pending[i];
            short events = 0;
            int ep_closed = 0;

            if ((r->op == OL_NET_UNIX_CONNECT || r->op == OL_NET_UNIX_PEER ||
                 (r->op == OL_NET_SENDTO && r->unix_datagram)) &&
                ol_net_worker_claim_for_request(e, r)) {
                continue;
            }
            {
                /* A worker still owns this generation's socket (or is about to
                 * return it). The reactor must not decide, release or post it
                 * here: the harvest applies the outcome with the stop class.
                 * This check comes before the endpoint-closed and stop branches
                 * on purpose. */
                int worker_owned = 0;

                pthread_mutex_lock(&r->mu);
                worker_owned = r->claimed && (r->op == OL_NET_UNIX_CONNECT ||
                                              r->op == OL_NET_UNIX_PEER ||
                                              (r->op == OL_NET_SENDTO && r->unix_datagram));
                pthread_mutex_unlock(&r->mu);
                if (worker_owned) {
                    continue;
                }
            }
            if (r->endpoint != NULL) {
                pthread_mutex_lock(&r->endpoint->mu);
                r->endpoint->poll_index = -1;
                ep_closed = r->endpoint->closing || r->endpoint->fd < 0;
                pthread_mutex_unlock(&r->endpoint->mu);
            }
            if (ep_closed) {
                /* The caller closed the handle. No syscall is made, and the
                 * class is Closed rather than a fabricated descriptor error. */
                ol_net_req_finish_closed(r);
                continue;
            }
            if (stopping && ol_net_req_take_stop(r) == 0) {
                ol_net_req_cancel_pending(r, OL_NET_CLOSED);
                continue;
            }
            if (ol_net_req_take_stop(r) != 0) {
                /* One attempt is enough: it publishes the stop class at once. */
                (void)ol_net_attempt(r);
                continue;
            }
            if ((r->op == OL_NET_UNIX_PEER ||
                 (r->unix_datagram && (r->op == OL_NET_SENDTO || r->op == OL_NET_SEND))) &&
                !ol_net_dgram_due(r)) {
                /* The poll timeout is only a hint: an unrelated readable socket
                 * or a command wake ends the wait early. The paced lane must
                 * not turn that into an extra attempt, so its own retry instant
                 * is re-checked here, after the stop and close branches. */
                continue;
            }
            if (r->poll_index >= 0) {
                events = (r->op == OL_NET_RECVFROM || r->op == OL_NET_ACCEPT) ? POLLIN : POLLOUT;
                events |= POLLERR | POLLHUP | POLLNVAL;
                if (poll_failed) {
                    /* A failed poll proves nothing about readiness; guessing
                     * here would let a connect publish a not-yet-connected
                     * socket. Only a latched stop may act on failure. */
                    continue;
                }
                if (r->tried && (fds[r->poll_index].revents & events) == 0) {
                    continue;
                }
            }
            r->tried = 1;
            (void)ol_net_attempt(r);
        }
    }
}

/* Caller holds ep->mu. Publish closed only after the real descriptor release. */
static void ol_net_close_endpoint_locked(struct ol_net_endpoint *ep)
{
    int fd = ep->fd;
    if (fd >= 0) {
        // Linux releases the number even on EINTR. Never issue a second close.
        if (close(fd) != 0 && !ep->unix && !ep->unix_datagram) {
            ep->close_error = errno;
        }
        ep->fd = -1;
    }
}

/*
 * Retires endpoints whose descriptor is no longer needed. A closing endpoint
 * stays open while a request still references it, so a request admitted before
 * the close is never handed a recycled descriptor number.
 */
static void ol_net_reap_endpoints(struct ol_net_engine *e)
{
    struct ol_net_endpoint *ep;

    pthread_mutex_lock(&e->mu);
    for (ep = e->endpoints; ep != NULL; ep = ep->e_next) {
        pthread_mutex_lock(&ep->mu);
        if (!ep->unix_pending && (ep->closing || e->stopping) && ep->refs <= 1) {
            ol_net_close_endpoint_locked(ep);
        }
        pthread_mutex_unlock(&ep->mu);
    }
    pthread_mutex_unlock(&e->mu);
}

/* Final pass: no request can still reference a descriptor. */
static void ol_net_close_all_endpoints(struct ol_net_engine *e)
{
    struct ol_net_endpoint *ep;

    pthread_mutex_lock(&e->mu);
    for (ep = e->endpoints; ep != NULL; ep = ep->e_next) {
        pthread_mutex_lock(&ep->mu);
        ep->closing = 1;
        ol_net_close_endpoint_locked(ep);
        pthread_mutex_unlock(&ep->mu);
    }
    pthread_mutex_unlock(&e->mu);
}

static void *ol_net_reactor_main(void *arg)
{
    struct ol_net_engine *e = arg;
    sigset_t block;

    /*
     * SIGPIPE stays blocked on this thread for its whole life. The channel
     * writes also carry MSG_NOSIGNAL, and sockets handed to the caller are
     * written by the stream lane under its own SIGPIPE policy, so no path here
     * can terminate the process.
     */
    sigemptyset(&block);
    sigaddset(&block, SIGPIPE);
    pthread_sigmask(SIG_BLOCK, &block, NULL);

    for (;;) {
        pthread_mutex_lock(&e->mu);
        if (e->stopping && e->q_count == 0) {
            pthread_mutex_unlock(&e->mu);
            break;
        }
        pthread_mutex_unlock(&e->mu);
        ol_net_reap_endpoints(e);
        ol_net_round(e);
    }
    /* A pathname job admitted before the fence must return and its result be
     * harvested before any endpoint is retired or the reactor reports a
     * joined exit; the worker thread is really joined here. */
    ol_net_worker_drain_and_join(e);
    /* Every submitted request is decided here; descriptors are released. */
    ol_net_close_all_endpoints(e);
    /* Wake a dispatcher parked on the completion channel before leaving. */
    pthread_mutex_lock(&e->mu);
#ifdef OL_TEST_PROBES
    int peer_interrupted = 0;
    if (e->test_final_hint_armed) {
        /* Put the actual final send after the managed pre-join fault sample,
         * and interrupt its real peer rather than injecting an errno. */
        while (!e->test_retire_started) {
            pthread_cond_wait(&e->cv, &e->mu);
        }
        peer_interrupted = shutdown(e->test_final_hint_peer, SHUT_RD) == 0;
    }
#endif
    if (!e->armed) {
        e->armed = 1;
#ifdef OL_TEST_PROBES
        const int hint_status = ol_net_write_hint_locked(e, e->out[1]);
        if (e->test_final_hint_armed) {
            uint8_t byte;
            ssize_t count = recv(e->test_final_hint_peer, &byte, sizeof(byte), MSG_DONTWAIT);
            atomic_store(&test_final_hint_peer_read, peer_interrupted && hint_status == -EPIPE ? (int)count : -2);
        }
#else
        (void)ol_net_write_hint_locked(e, e->out[1]);
#endif
    }
    pthread_mutex_unlock(&e->mu);
    return NULL;
}

/* Native manager: waits for real quiescence, joins, retires control. */
static void *ol_net_reap_main(void *arg)
{
    struct ol_net_engine *e = arg;
    int err;

    pthread_mutex_lock(&e->mu);
    /*
     * Real quiescence, not just an empty queue: a record that was taken but not
     * acknowledged still holds its native reservation and its handle, so the
     * join must wait for that ack exactly as the stream lane does.
     */
    while (!e->stopping || e->q_count != 0 || e->done_count != 0 || e->unacked != 0) {
#ifdef OL_TEST_PROBES
        if (e->stopping && !e->q_count && !e->done_count && e->unacked) {
            e->manager_saw_unacked = 1;
        }
#endif
        pthread_cond_wait(&e->cv, &e->mu);
    }
    e->stage = OL_NET_EXIT_QUIESCENT;
    pthread_mutex_unlock(&e->mu);

    err = pthread_join(e->thread, NULL);

    pthread_mutex_lock(&e->mu);
    /*
     * A reactor join alone does not prove the lazy worker was joined: the
     * worker owns its own mutex, condition variable and this engine. Report the
     * worker's own saved receipt as the terminal outcome, and never wait for an
     * exit acknowledgement that could not honestly be granted.
     */
    if (err == 0 && !e->worker_joined) {
        err = e->worker_join_error != 0 ? e->worker_join_error : EINVAL;
    }
    if (err == 0) {
        e->stage = OL_NET_EXIT_JOINED;
    }
    atomic_store_explicit(&e->exit->join_outcome, err == 0 ? 1 : -err, memory_order_release);
    if (err == 0) {
        while (!e->exit_acked) {
            pthread_cond_wait(&e->cv, &e->mu);
        }
        free(e->exit);
        e->exit = NULL;
        e->stage = OL_NET_EXIT_DESTROYABLE;
    }
    pthread_cond_broadcast(&e->cv);
    pthread_mutex_unlock(&e->mu);
    return NULL;
}

/* ------------------------------------------------------------------------- */
/* Engine lifetime                                                           */
/* ------------------------------------------------------------------------- */

static int ol_net_engine_enter(struct ol_net_engine *e)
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

static void ol_net_engine_leave(struct ol_net_engine *e)
{
    pthread_mutex_lock(&e->mu);
    e->refs--;
    pthread_mutex_unlock(&e->mu);
}

/* One non-blocking, close-on-exec AF_UNIX stream pair. */
static int ol_net_make_channel(int fds[2])
{
    if (socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC | SOCK_NONBLOCK, 0, fds) != 0) {
        return -errno;
    }
    return 0;
}

static void ol_net_engine_free(struct ol_net_engine *e)
{
    free(e->snapshot);
    free(e->fds);
    free(e->exit);
    free(e);
}

void *ol_net_new(int64_t request_capacity, int64_t payload_capacity, int32_t *error)
{
    struct ol_net_engine *e;
    pthread_attr_t attrs;
    int cmd[2] = {-1, -1};
    int out[2] = {-1, -1};
    int rc;

    if (error != NULL) {
        *error = 0;
    }
    if (request_capacity <= 0 || request_capacity > OL_NET_MAX_REQUESTS || payload_capacity < 0) {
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
    e->request_capacity = request_capacity;
    e->payload_capacity = payload_capacity;
    e->snapshot_cap = (int)request_capacity;
    /* One poll entry per request at most, plus the command channel. */
    e->fds_cap = e->snapshot_cap + 1;
    e->snapshot = calloc((size_t)e->snapshot_cap, sizeof(*e->snapshot));
    e->fds = calloc((size_t)e->fds_cap, sizeof(*e->fds));
    e->exit = calloc(1, sizeof(*e->exit));
    if (e->snapshot == NULL || e->fds == NULL || e->exit == NULL) {
        ol_net_engine_free(e);
        if (error != NULL) {
            *error = -ENOMEM;
        }
        errno = ENOMEM;
        return NULL;
    }
    rc = pthread_mutex_init(&e->mu, NULL);
    if (rc != 0) {
        ol_net_engine_free(e);
        if (error != NULL) {
            *error = -rc;
        }
        errno = rc;
        return NULL;
    }
    rc = pthread_cond_init(&e->cv, NULL);
    if (rc != 0) {
        pthread_mutex_destroy(&e->mu);
        ol_net_engine_free(e);
        if (error != NULL) {
            *error = -rc;
        }
        errno = rc;
        return NULL;
    }
    rc = pthread_mutex_init(&e->worker_mu, NULL);
    if (rc == 0) {
        rc = pthread_cond_init(&e->worker_cv, NULL);
        if (rc != 0) {
            pthread_mutex_destroy(&e->worker_mu);
        }
    }
#ifdef OL_TEST_PROBES
    if (rc == 0) {
        rc = pthread_mutex_init(&e->test_actor_mu, NULL);
        if (rc != 0) {
            pthread_cond_destroy(&e->worker_cv);
            pthread_mutex_destroy(&e->worker_mu);
        } else if ((rc = pthread_cond_init(&e->test_actor_cv, NULL)) != 0) {
            pthread_mutex_destroy(&e->test_actor_mu);
            pthread_cond_destroy(&e->worker_cv);
            pthread_mutex_destroy(&e->worker_mu);
        }
    }
#endif
    if (rc != 0) {
        pthread_cond_destroy(&e->cv);
        pthread_mutex_destroy(&e->mu);
        ol_net_engine_free(e);
        if (error != NULL) {
            *error = -rc;
        }
        errno = rc;
        return NULL;
    }
    rc = ol_net_make_channel(cmd);
    if (rc == 0) {
        rc = ol_net_make_channel(out);
    }
    if (rc != 0) {
        if (cmd[0] >= 0) {
            close(cmd[0]);
            close(cmd[1]);
        }
        pthread_cond_destroy(&e->worker_cv);
        pthread_mutex_destroy(&e->worker_mu);
#ifdef OL_TEST_PROBES
        pthread_cond_destroy(&e->test_actor_cv);
        pthread_mutex_destroy(&e->test_actor_mu);
#endif
        pthread_cond_destroy(&e->cv);
        pthread_mutex_destroy(&e->mu);
        ol_net_engine_free(e);
        if (error != NULL) {
            *error = rc;
        }
        errno = -rc;
        return NULL;
    }
    e->cmd[0] = cmd[0];
    e->cmd[1] = cmd[1];
    e->out[0] = out[0];
    e->out[1] = out[1];
    atomic_store_explicit(&e->exit->join_outcome, 0, memory_order_relaxed);

    rc = pthread_attr_init(&attrs);
    if (rc == 0) {
        rc = pthread_create(&e->thread, &attrs, ol_net_reactor_main, e);
        pthread_attr_destroy(&attrs);
    }
    if (rc != 0) {
        close(cmd[0]);
        close(cmd[1]);
        close(out[0]);
        close(out[1]);
        pthread_cond_destroy(&e->cv);
        pthread_mutex_destroy(&e->mu);
        ol_net_engine_free(e);
        if (error != NULL) {
            *error = -rc;
        }
        errno = rc;
        return NULL;
    }
    rc = pthread_attr_init(&attrs);
    if (rc == 0) {
        rc = pthread_attr_setdetachstate(&attrs, PTHREAD_CREATE_DETACHED);
        if (rc == 0) {
            pthread_t reaper;
            rc = pthread_create(&reaper, &attrs, ol_net_reap_main, e);
        }
        pthread_attr_destroy(&attrs);
    }
    if (rc != 0) {
        /* Without the manager nothing else can join this reactor. */
        pthread_mutex_lock(&e->mu);
        ol_net_fence_engine_locked(e);
        (void)ol_net_cmd_wake_locked(e);
        pthread_mutex_unlock(&e->mu);
        (void)pthread_join(e->thread, NULL);
        close(cmd[0]);
        close(cmd[1]);
        close(out[0]);
        close(out[1]);
        pthread_cond_destroy(&e->cv);
        pthread_mutex_destroy(&e->mu);
        ol_net_engine_free(e);
        if (error != NULL) {
            *error = -rc;
        }
        errno = rc;
        return NULL;
    }
    return e;
}

int32_t ol_net_take_wake_fd(void *engine)
{
    struct ol_net_engine *e = engine;
    int fd;

    if (e == NULL || !ol_net_engine_enter(e)) {
        return -EBADF;
    }
    pthread_mutex_lock(&e->mu);
    fd = e->out_taken ? -1 : e->out[0];
    if (fd >= 0) {
#ifdef OL_TEST_PROBES
        if (atomic_exchange(&test_break_final_hint, 0)) {
            int peer = fcntl(fd, F_DUPFD_CLOEXEC, 0);
            if (peer < 0) {
                const int error = -errno;
                pthread_mutex_unlock(&e->mu);
                ol_net_engine_leave(e);
                return error;
            }
            e->test_final_hint_peer = peer;
            e->test_final_hint_armed = 1;
        }
#endif
        e->out[0] = -1;
        e->out_taken = 1;
    }
    pthread_mutex_unlock(&e->mu);
    ol_net_engine_leave(e);
    if (fd < 0) {
        return -EBADF;
    }
    return fd;
}

/* ------------------------------------------------------------------------- */
/* Endpoints                                                                 */
/* ------------------------------------------------------------------------- */

_Static_assert(sizeof(struct ol_net_listener_config) == 10 * sizeof(int32_t),
               "managed listener configuration is ten int32_t values");

static int ol_net_configure_bind(int fd, const struct ol_net_listener_config *config)
{
    if (config == NULL || config->reuse_address < 0) {
        (void)ol_net_set_int(fd, SOL_SOCKET, SO_REUSEADDR, 1);
        return 0;
    }
    if (ol_net_set_int(fd, SOL_SOCKET, SO_REUSEADDR, config->reuse_address) != 0 ||
        ol_net_set_int(fd, SOL_SOCKET, SO_REUSEPORT, config->reuse_port) != 0 ||
        (config->ipv6_only >= 0 && ol_net_set_int(fd, IPPROTO_IPV6, IPV6_V6ONLY, config->ipv6_only) != 0)) {
        return -1;
    }
    if ((config->receive_bytes != 0 && ol_net_set_int(fd, SOL_SOCKET, SO_RCVBUF, config->receive_bytes) != 0) ||
        (config->send_bytes != 0 && ol_net_set_int(fd, SOL_SOCKET, SO_SNDBUF, config->send_bytes) != 0)) {
        return -1;
    }
    return 0;
}

/* Linux does not lock a port selected by bind(..., 0). Before publishing
 * this socket, explicitly bind that port on the same descriptor. If another
 * socket takes it during the handoff, this endpoint is not published. */
static int ol_net_lock_datagram_port(int fd, int32_t *site)
{
    struct sockaddr_storage selected;
    socklen_t length = sizeof(selected);
    const struct sockaddr unspecified = {.sa_family = AF_UNSPEC};
    if (getsockname(fd, (struct sockaddr *)&selected, &length) != 0) {
        *site = OL_NET_STAGE_GET_LOCAL;
        return -1;
    }
    if (connect(fd, &unspecified, sizeof(unspecified)) != 0) {
        *site = OL_NET_STAGE_PORT_DISCONNECT;
        return -1;
    }
    if (bind(fd, (const struct sockaddr *)&selected, length) != 0) {
        *site = OL_NET_STAGE_PORT_REBIND;
        return -1;
    }
    return 0;
}

struct ol_net_endpoint_mode {
    int kind;
    int peer_control;
    const struct ol_net_listener_config *listener;
    int32_t *failure_stage;
};

static int ol_net_bind_endpoint(int fd, const struct sockaddr *address, socklen_t length,
                                const struct ol_net_endpoint_mode *mode)
{
    if (ol_net_configure_bind(fd, mode->listener) != 0) {
        *mode->failure_stage = OL_NET_STAGE_CONFIGURE;
        return -1;
    }
    if (bind(fd, address, length) != 0) {
        *mode->failure_stage = OL_NET_STAGE_BIND;
        return -1;
    }
    return 0;
}

static int ol_net_prepare_bound(int fd, const struct ol_net_endpoint_mode *mode, int ephemeral,
                                struct ol_net_addr *local)
{
    if (mode->peer_control && ephemeral && ol_net_lock_datagram_port(fd, mode->failure_stage) != 0) {
        return -1;
    }
    if (mode->kind == OL_NET_ACCEPT && listen(fd, mode->listener->backlog) != 0) {
        *mode->failure_stage = OL_NET_STAGE_LISTEN;
        return -1;
    }
    struct sockaddr_storage bound;
    socklen_t length = sizeof(bound);
    if (getsockname(fd, (struct sockaddr *)&bound, &length) != 0) {
        *mode->failure_stage = OL_NET_STAGE_GET_LOCAL;
        return -1;
    }
    if (ol_net_addr_from_sockaddr(local, (struct sockaddr *)&bound, length) != 0) {
        errno = EIO;
        return -1;
    }
    return 0;
}

static void *ol_net_open_endpoint(void *engine, const uint8_t *octets, const int32_t address[3],
                                  struct ol_net_endpoint_mode mode, int32_t *error)
{
    struct ol_net_engine *e = engine;
    struct sockaddr_storage bind_addr;
    struct ol_net_addr bound;
    struct ol_net_addr requested;
    struct ol_net_endpoint *ep;
    socklen_t bind_len = 0;
    int octets_count;
    int fd;

    const int32_t family = address[0], port = address[1], scope_id = address[2];
    const int kind = mode.kind;
    const struct ol_net_listener_config *config = mode.listener;
    if (error != NULL) {
        *error = 0;
    }
    if (e == NULL || octets == NULL) {
        if (error != NULL) {
            *error = -EINVAL;
        }
        errno = EINVAL;
        return NULL;
    }
    octets_count = ol_net_family_octets(family);
    if (octets_count < 0 || port < 0 || port > 65535) {
        if (error != NULL) {
            *error = -EINVAL;
        }
        errno = EINVAL;
        return NULL;
    }
    ol_net_addr_clear(&requested);
    requested.present = 1;
    requested.family = family;
    requested.port = port;
    requested.scope_id = scope_id;
    memcpy(requested.octets, octets, (size_t)octets_count);
    if (ol_net_addr_to_sockaddr(&requested, &bind_addr, &bind_len) != 0) {
        if (error != NULL) {
            *error = -EAFNOSUPPORT;
        }
        errno = EAFNOSUPPORT;
        return NULL;
    }
    if (!ol_net_engine_enter(e)) {
        if (error != NULL) {
            *error = -EBADF;
        }
        errno = EBADF;
        return NULL;
    }
    /* Endpoint handles share the request cap: one handle, one slot. */
    pthread_mutex_lock(&e->mu);
    if (e->stopping || e->closed || e->live_count >= (int)e->request_capacity) {
        pthread_mutex_unlock(&e->mu);
        ol_net_engine_leave(e);
        if (error != NULL) {
            *error = -EBUSY;
        }
        errno = EBUSY;
        return NULL;
    }
    e->live_count++;
    pthread_mutex_unlock(&e->mu);

    fd = socket(ol_net_family_sock(family),
                (kind == OL_NET_ACCEPT ? SOCK_STREAM : SOCK_DGRAM) | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    if (fd < 0) {
        const int failure = errno;
        *mode.failure_stage = OL_NET_STAGE_CREATE;

        pthread_mutex_lock(&e->mu);
        e->live_count--;
        pthread_cond_broadcast(&e->cv);
        pthread_mutex_unlock(&e->mu);
        ol_net_engine_leave(e);
        if (error != NULL) {
            *error = -failure;
        }
        errno = failure;
        return NULL;
    }
    if (ol_net_bind_endpoint(fd, (const struct sockaddr *)&bind_addr, bind_len, &mode) != 0 ||
        ol_net_prepare_bound(fd, &mode, port == 0, &bound) != 0) {
        const int failure = errno;

        close(fd);
        pthread_mutex_lock(&e->mu);
        e->live_count--;
        pthread_cond_broadcast(&e->cv);
        pthread_mutex_unlock(&e->mu);
        ol_net_engine_leave(e);
        if (error != NULL) {
            *error = -failure;
        }
        errno = failure;
        return NULL;
    }
    ep = calloc(1, sizeof(*ep));
    if (ep != NULL) {
        if (pthread_mutex_init(&ep->mu, NULL) != 0) {
            free(ep);
            ep = NULL;
        }
    }
    if (ep == NULL) {
        free(ep);
        close(fd);
        pthread_mutex_lock(&e->mu);
        e->live_count--;
        pthread_cond_broadcast(&e->cv);
        pthread_mutex_unlock(&e->mu);
        ol_net_engine_leave(e);
        if (error != NULL) {
            *error = -ENOMEM;
        }
        errno = ENOMEM;
        return NULL;
    }
    ep->tag = OL_NET_TAG_ENDPOINT;
    ep->engine = e;
    ep->fd = fd;
    ep->kind = kind;
    ep->peer_control = mode.peer_control;
    ep->refs = 1;
    ep->holders = 1;
    ep->poll_index = -1;
    if (config != NULL) {
        ep->accepted_tcp = (struct ol_net_tcp_options){
            config->accepted_no_delay, config->accepted_keep_alive,
            config->accepted_receive_bytes, config->accepted_send_bytes
        };
    }
    ep->local = bound;
    pthread_mutex_lock(&e->mu);
    if (e->stopping || e->closed) {
        /*
         * Admission was fenced while this socket was being built. Publishing
         * here would create an endpoint no scan will ever retire, so the
         * socket is released and the slot returned under the same lock.
         */
        pthread_mutex_unlock(&e->mu);
        pthread_mutex_destroy(&ep->mu);
        free(ep);
        close(fd);
        pthread_mutex_lock(&e->mu);
        e->live_count--;
        pthread_cond_broadcast(&e->cv);
        pthread_mutex_unlock(&e->mu);
        ol_net_engine_leave(e);
        if (error != NULL) {
            *error = -ECANCELED;
        }
        errno = ECANCELED;
        return NULL;
    }
    ep->e_next = e->endpoints;
    e->endpoints = ep;
    pthread_mutex_unlock(&e->mu);
    ol_net_engine_leave(e);
    return ep;
}

/* One non-blocking, close-on-exec AF_UNIX stream socket. */
static int ol_net_unix_socket(void)
{
    return socket(AF_UNIX, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
}

/* The datagram counterpart: no listen, no stream state, same flags. */
static int ol_net_unix_dgram_socket(void)
{
    return socket(AF_UNIX, SOCK_DGRAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
}

/*
 * Shared admission for both AF_UNIX bound endpoints. The endpoint is registered
 * first, so a stop or close that races the opening still owns the same record
 * and the worker's result can never create an endpoint no scan will retire. `datagram` selects
 * SOCK_DGRAM without listen; otherwise this is the stream listener. Abstract
 * names are ready before return, pathname names bind on the shared single
 * worker slot and report state 0 until the real bind returned.
 */
static void *ol_net_unix_open(void *engine, int32_t kind, const uint8_t *name, int32_t name_len,
                              int32_t backlog, int datagram, int32_t *error,
                              int32_t *bind_entered)
{
    struct ol_net_engine *e = engine;
    struct ol_net_endpoint *ep;
    struct sockaddr_un target;
    socklen_t target_len = 0;
    int fd = -1;
    int status = 0;

    /*
     * The flag describes this call only. It is written here, in the same call
     * that runs the syscall, so the caller never has to correlate a later
     * query with a possibly rescheduled task.
     */
    if (bind_entered != NULL) {
        *bind_entered = 0;
    }
    if (error != NULL) {
        *error = 0;
    }
    if (e == NULL || !ol_net_unix_name_valid(kind, name, name_len) ||
        (!datagram && (backlog <= 0 || backlog > 65535))) {
        if (error != NULL) {
            *error = -EINVAL;
        }
        errno = EINVAL;
        return NULL;
    }
    if (!ol_net_engine_enter(e)) {
        if (error != NULL) {
            *error = -EBADF;
        }
        errno = EBADF;
        return NULL;
    }
    pthread_mutex_lock(&e->mu);
    if (e->stopping || e->closed) {
        /* Admission fenced by the engine itself: the state sentinel, not an
         * errno. The managed side owns the original stop class. */
        pthread_mutex_unlock(&e->mu);
        ol_net_engine_leave(e);
        if (error != NULL) {
            *error = OL_NET_LISTENER_STOPPED;
        }
        return NULL;
    }
    if (e->live_count >= (int)e->request_capacity) {
        pthread_mutex_unlock(&e->mu);
        ol_net_engine_leave(e);
        if (error != NULL) {
            *error = -EBUSY;
        }
        errno = EBUSY;
        return NULL;
    }
    e->live_count++;
    pthread_mutex_unlock(&e->mu);

    ep = calloc(1, sizeof(*ep));
    if (ep != NULL) {
        if (pthread_mutex_init(&ep->mu, NULL) != 0) {
            free(ep);
            ep = NULL;
        }
    }
    if (ep == NULL) {
        pthread_mutex_lock(&e->mu);
        e->live_count--;
        pthread_cond_broadcast(&e->cv);
        pthread_mutex_unlock(&e->mu);
        ol_net_engine_leave(e);
        if (error != NULL) {
            *error = -ENOMEM;
        }
        errno = ENOMEM;
        return NULL;
    }
    ep->tag = OL_NET_TAG_ENDPOINT;
    ep->engine = e;
    ep->fd = -1;
    ep->kind = datagram ? OL_NET_RECVFROM : OL_NET_ACCEPT;
    ep->unix = !datagram;
    ep->unix_datagram = datagram;
    ep->unix_backlog = backlog;
    ep->refs = 1;
    ep->holders = 1;
    ep->poll_index = -1;
    ep->unix_name.present = 1;
    ep->unix_name.kind = kind;
    ep->unix_name.length = name_len;
    memcpy(ep->unix_name.bytes, name, (size_t)name_len);

    if (kind == OL_NET_UNIX_ABSTRACT) {
        if (ol_net_unix_name_to_sockaddr(&ep->unix_name, &target, &target_len) != 0) {
            status = EINVAL;
        } else {
            fd = datagram ? ol_net_unix_dgram_socket() : ol_net_unix_socket();
            if (fd < 0) {
                status = errno;
            } else {
                /* The bind really enters the kernel on this call. */
                if (bind_entered != NULL) {
                    *bind_entered = 1;
                }
                if (bind(fd, (const struct sockaddr *)&target, target_len) != 0 ||
                    (!datagram && listen(fd, backlog) != 0)) {
                    status = errno;
                    close(fd);
                    fd = -1;
                }
            }
        }
        if (status != 0) {
            pthread_mutex_destroy(&ep->mu);
            free(ep);
            pthread_mutex_lock(&e->mu);
            e->live_count--;
            pthread_cond_broadcast(&e->cv);
            pthread_mutex_unlock(&e->mu);
            ol_net_engine_leave(e);
            if (error != NULL) {
                *error = -status;
            }
            errno = status;
            return NULL;
        }
        ep->fd = fd;
        ep->unix_state = 1;
        if (datagram) {
            pthread_mutex_lock(&ep->mu);
            ol_net_unix_observe_peer_locked(ep);
            pthread_mutex_unlock(&ep->mu);
        }
    } else {
        /* Registered while still opening: the caller must see state 0 and no
         * request may be staged against it yet. */
        ep->unix_pending = 1;
        ep->unix_state = 0;
    }

    pthread_mutex_lock(&e->mu);
    if (e->stopping || e->closed) {
        pthread_mutex_unlock(&e->mu);
        pthread_mutex_destroy(&ep->mu);
        free(ep);
        if (fd >= 0) {
            close(fd);
        }
        pthread_mutex_lock(&e->mu);
        e->live_count--;
        pthread_cond_broadcast(&e->cv);
        pthread_mutex_unlock(&e->mu);
        ol_net_engine_leave(e);
        /* Nothing was registered and nothing was bound: this is the engine
         * stop, reported as the state sentinel rather than a fabricated errno
         * (a real -ECANCELED would collide with a native class). */
        if (error != NULL) {
            *error = OL_NET_LISTENER_STOPPED;
        }
        return NULL;
    }
    ep->e_next = e->endpoints;
    e->endpoints = ep;
    pthread_mutex_unlock(&e->mu);

    if (kind == OL_NET_UNIX_PATHNAME) {
        status = ol_net_worker_admit(e, OL_NET_WORKER_LISTENER, ep, NULL);
        if (status == OL_NET_WORKER_DRAINING) {
            /* Shutdown sealed the worker slot between registration and
             * submission. This is a fenced admission, not retryable slot
             * contention: the ABI promises the stop sentinel here. */
            pthread_mutex_lock(&e->mu);
            {
                struct ol_net_endpoint **slot;
                for (slot = &e->endpoints; *slot != NULL; slot = &(*slot)->e_next) {
                    if (*slot == ep) {
                        *slot = ep->e_next;
                        break;
                    }
                }
            }
            e->live_count--;
            pthread_cond_broadcast(&e->cv);
            pthread_mutex_unlock(&e->mu);
            pthread_mutex_destroy(&ep->mu);
            free(ep);
            ol_net_engine_leave(e);
            if (error != NULL) {
                *error = OL_NET_LISTENER_STOPPED;
            }
            return NULL;
        }
        if (status != 0) {
            /* The slot is occupied: refuse without starting a second worker or
             * leaving a half-registered endpoint behind. Nothing was bound. */
            pthread_mutex_lock(&e->mu);
            {
                struct ol_net_endpoint **slot;
                for (slot = &e->endpoints; *slot != NULL; slot = &(*slot)->e_next) {
                    if (*slot == ep) {
                        *slot = ep->e_next;
                        break;
                    }
                }
            }
            e->live_count--;
            pthread_cond_broadcast(&e->cv);
            pthread_mutex_unlock(&e->mu);
            pthread_mutex_destroy(&ep->mu);
            free(ep);
            ol_net_engine_leave(e);
            if (error != NULL) {
                *error = status;
            }
            errno = -status;
            return NULL;
        }
    }
    ol_net_engine_leave(e);
    return ep;
}

void *ol_net_unix_listener_result(void *engine, int32_t kind, const uint8_t *name, int32_t name_len,
                                  int32_t backlog, int32_t *error, int32_t *bind_entered)
{
    return ol_net_unix_open(engine, kind, name, name_len, backlog, 0, error, bind_entered);
}

void *ol_net_unix_listener(void *engine, int32_t kind, const uint8_t *name, int32_t name_len,
                           int32_t backlog, int32_t *error)
{
    return ol_net_unix_listener_result(engine, kind, name, name_len, backlog, error, NULL);
}

void *ol_net_unix_datagram_result(void *engine, int32_t kind, const uint8_t *name, int32_t name_len,
                                  int32_t *error, int32_t *bind_entered)
{
    /* A bound Unix datagram endpoint has no backlog and never listens. */
    return ol_net_unix_open(engine, kind, name, name_len, 0, 1, error, bind_entered);
}

void *ol_net_unix_datagram(void *engine, int32_t kind, const uint8_t *name, int32_t name_len,
                           int32_t *error)
{
    return ol_net_unix_datagram_result(engine, kind, name, name_len, error, NULL);
}

/* Snapshot readiness, winning logical class and actual errno under ep->mu. */
int32_t ol_net_listener_state(void *endpoint, int32_t *stop_code, int32_t *native_errno)
{
    struct ol_net_endpoint *ep = endpoint;
    struct ol_net_engine *e;
    int state;
    int class;
    int native;

    if (stop_code != NULL) {
        *stop_code = 0;
    }
    if (native_errno != NULL) {
        *native_errno = 0;
    }
    if (ep == NULL || ep->tag != OL_NET_TAG_ENDPOINT) {
        return -EINVAL;
    }
    /* Pinned like every other handle observation: a concurrent final teardown
     * may free this block right after the caller's last use. */
    e = ep->engine;
    if (!ol_net_engine_enter(e)) {
        return -EBADF;
    }
    pthread_mutex_lock(&ep->mu);
    if (ep->unix || ep->unix_datagram) {
        state = ep->unix_state;
        /*
         * The class and errno describe a *settled* outcome only. While the open
         * is still unpublished (0) nothing is settled yet, and a ready handle
         * (1) has no stop to report; exposing the provisional latch there would
         * let a caller read a stop for a listener that is still opening.
         *
         * A formerly ready datagram whose descriptor is really gone is retired,
         * not still usable: it reports Closed. A sealed open failure keeps its
         * own errno, and a stopped open keeps its sentinel, so this never
         * rewrites a historical outcome.
         */
        if (state == 1 && ep->unix_datagram && ep->fd < 0) {
            /* The handle was really ready and is now physically retired. A
             * class offered while it was still usable wins; an ordinary close
             * or reap that ran first leaves no class, which is Closed. The
             * native errno stays whatever a real bind produced (0 when the
             * bind succeeded), so nothing is invented here. */
            class = ep->unix_stop_class != 0 ? ep->unix_stop_class : OL_NET_CLOSED;
            native = ep->unix_native;
            state = OL_NET_CLOSED;
        } else if (state == OL_NET_LISTENER_STOPPED) {
            class = ep->unix_stop_class != 0 ? ep->unix_stop_class : OL_NET_CLOSED;
            native = ep->unix_native;
        } else if (state < 0) {
            /* A genuine terminal failure is its own coherent pair: the errno is
             * the state, and no logical stop is exposed beside it. */
            class = 0;
            native = ep->unix_native != 0 ? ep->unix_native : -state;
        } else {
            class = 0;
            native = 0;
        }
    } else {
        state = ep->fd >= 0 ? 1 : OL_NET_CLOSED;
        class = state == 1 ? 0 : OL_NET_CLOSED;
        native = 0;
    }
    pthread_mutex_unlock(&ep->mu);
    ol_net_engine_leave(e);
    if (stop_code != NULL) {
        *stop_code = class;
    }
    if (native_errno != NULL) {
        *native_errno = native;
    }
    return state;
}

void *ol_net_listener(void *engine, const uint8_t *octets, int32_t family, int32_t port,
                      int32_t scope_id, int32_t backlog, int32_t *error)
{
    const int32_t address[] = {family, port, scope_id};
    int32_t result[2];
    void *endpoint = ol_net_listener_result(engine, octets, address, NULL, backlog, result);
    if (error != NULL) {
        *error = result[0];
    }
    return endpoint;
}

static int ol_net_listener_config_error(const int32_t address[3], const struct ol_net_listener_config *c)
{
    if (address == NULL || c == NULL || c->backlog <= 0 || c->backlog > 65535 ||
        c->reuse_address < 0 || c->reuse_address > 1 || c->reuse_port < 0 || c->reuse_port > 1 ||
        c->ipv6_only < -1 || c->ipv6_only > 1 || c->receive_bytes < 0 || c->send_bytes < 0 ||
        c->accepted_no_delay < -1 || c->accepted_no_delay > 1 ||
        c->accepted_keep_alive < -1 || c->accepted_keep_alive > 1 ||
        c->accepted_receive_bytes < 0 || c->accepted_send_bytes < 0) {
        return EINVAL;
    }
    if (c->ipv6_only >= 0 && address[0] != OL_NET_FAMILY_INET6) {
        return EOPNOTSUPP;
    }
    return 0;
}

void *ol_net_listener_configured(void *engine, const uint8_t *octets, const int32_t address[3],
                                 const struct ol_net_listener_config *config, int32_t *error)
{
    int32_t result[2];
    void *endpoint = ol_net_listener_result(engine, octets, address, config, 0, result);
    if (error != NULL) {
        *error = result[0];
    }
    return endpoint;
}

void *ol_net_listener_result(void *engine, const uint8_t *octets, const int32_t address[3],
                             const struct ol_net_listener_config *config, int32_t default_backlog, int32_t result[2])
{
    void *endpoint = ol_net_listener_result_v2(engine, octets, address, config, default_backlog, result);
    if (result != NULL) {
        result[1] = result[1] == OL_NET_STAGE_BIND;
    }
    return endpoint;
}

void *ol_net_listener_result_v2(void *engine, const uint8_t *octets, const int32_t address[3],
                                const struct ol_net_listener_config *config, int32_t default_backlog, int32_t result[2])
{
    if (result == NULL) {
        errno = EINVAL;
        return NULL;
    }
    result[1] = 0;
    struct ol_net_listener_config copied = {.backlog = default_backlog, .reuse_address = -1};
    int invalid = 0;
    if (config != NULL) {
        memcpy(&copied, config, sizeof(copied));
        invalid = ol_net_listener_config_error(address, &copied);
    } else if (address == NULL || default_backlog <= 0) {
        invalid = EINVAL;
    }
    if (invalid != 0) {
        result[0] = -invalid;
        errno = invalid;
        return NULL;
    }
    const struct ol_net_endpoint_mode mode = {
        .kind = OL_NET_ACCEPT, .listener = &copied, .failure_stage = &result[1]
    };
    return ol_net_open_endpoint(engine, octets, address, mode, &result[0]);
}

void *ol_net_datagram(void *engine, const uint8_t *octets, int32_t family, int32_t port,
                      int32_t scope_id, int32_t *error)
{
    const int32_t address[] = {family, port, scope_id};
    int32_t result[2];
    void *endpoint = ol_net_udp_result(engine, octets, address, NULL, result);
    if (error != NULL) {
        *error = result[0];
    }
    return endpoint;
}

void *ol_net_udp(void *engine, const uint8_t *octets, const int32_t address[3],
                const struct ol_net_udp_bind_config *config, int32_t *error)
{
    if (config == NULL) {
        if (error != NULL) {
            *error = -EINVAL;
        }
        errno = EINVAL;
        return NULL;
    }
    int32_t result[2];
    void *endpoint = ol_net_udp_result(engine, octets, address, config, result);
    if (error != NULL) {
        *error = result[0];
    }
    return endpoint;
}

void *ol_net_udp_result(void *engine, const uint8_t *octets, const int32_t address[3],
                        const struct ol_net_udp_bind_config *config, int32_t result[2])
{
    _Static_assert(sizeof(struct ol_net_udp_bind_config) == 5 * sizeof(int32_t), "UDP bind ABI size");
    if (result == NULL) {
        errno = EINVAL;
        return NULL;
    }
    result[1] = OL_NET_STAGE_NONE;
    if (address == NULL) {
        result[0] = -EINVAL;
        errno = EINVAL;
        return NULL;
    }
    struct ol_net_endpoint_mode mode = {.kind = OL_NET_RECVFROM, .failure_stage = &result[1]};
    if (config == NULL) {
        return ol_net_open_endpoint(engine, octets, address, mode, &result[0]);
    }
    struct ol_net_udp_bind_config copied;
    memcpy(&copied, config, sizeof(copied));
    int invalid = 0;
    if (copied.reuse_address < 0 || copied.reuse_address > 1 ||
        copied.reuse_port < 0 || copied.reuse_port > 1 || copied.ipv6_only < -1 || copied.ipv6_only > 1 ||
        copied.receive_bytes < 0 || copied.send_bytes < 0) {
        invalid = EINVAL;
    } else if (copied.ipv6_only >= 0 && address[0] != OL_NET_FAMILY_INET6) {
        invalid = EOPNOTSUPP;
    }
    if (invalid != 0) {
        result[0] = -invalid;
        errno = invalid;
        return NULL;
    }
    const struct ol_net_listener_config common = {
        .reuse_address = copied.reuse_address, .reuse_port = copied.reuse_port, .ipv6_only = copied.ipv6_only,
        .receive_bytes = copied.receive_bytes, .send_bytes = copied.send_bytes
    };
    mode.peer_control = 1;
    mode.listener = &common;
    return ol_net_open_endpoint(engine, octets, address, mode, &result[0]);
}

static int ol_net_same_address(const struct ol_net_addr *a, const struct ol_net_addr *b)
{
    return a->family == b->family && a->port == b->port && a->scope_id == b->scope_id &&
           memcmp(a->octets, b->octets, (size_t)ol_net_family_octets(a->family)) == 0;
}

static int ol_net_verify_datagram_binding(struct ol_net_endpoint *ep, int32_t *site)
{
    struct sockaddr_storage address;
    socklen_t length = sizeof(address);
    struct ol_net_addr actual;

    if (ep->local.scope_id != 0) {
        *site = OL_NET_STAGE_CONFIGURE;
#ifdef SO_BINDTOIFINDEX
        if (ol_net_set_int(ep->fd, SOL_SOCKET, SO_BINDTOIFINDEX, ep->local.scope_id) != 0) {
            return -errno;
        }
#else
        return -EOPNOTSUPP;
#endif
    }
    *site = OL_NET_STAGE_GET_LOCAL;
    if (getsockname(ep->fd, (struct sockaddr *)&address, &length) != 0) {
        return -errno;
    }
    *site = OL_NET_STAGE_PEER_VERIFY;
    return ol_net_addr_from_sockaddr(&actual, (struct sockaddr *)&address, length) == 0 &&
           ol_net_same_address(&ep->local, &actual) ? 0 : -EIO;
}

static int ol_net_udp_disconnect(struct ol_net_endpoint *ep, int32_t *issued)
{
    const struct sockaddr addr = {.sa_family = AF_UNSPEC};
    struct sockaddr_storage observed;
    socklen_t length = sizeof(observed);
    *issued = OL_NET_STAGE_CONNECT;
    if (connect(ep->fd, &addr, sizeof(addr)) != 0) {
        return -errno;
    }
    *issued = OL_NET_STAGE_GET_PEER;
    if (getpeername(ep->fd, (struct sockaddr *)&observed, &length) == 0) {
        *issued = OL_NET_STAGE_PEER_VERIFY;
        return -EIO;
    }
    if (errno != ENOTCONN) {
        return -errno;
    }
    const int verified = ol_net_verify_datagram_binding(ep, issued);
    if (verified == 0) {
        ol_net_addr_clear(&ep->udp_peer);
    }
    return verified;
}

static int ol_net_udp_connect(struct ol_net_endpoint *ep, const uint8_t *octets, const int32_t address[3],
                              int32_t *issued)
{
    struct sockaddr_storage target;
    socklen_t length = 0;
    struct ol_net_addr requested;

    if (address == NULL || address[1] <= 0 || address[1] > 65535) {
        return -EINVAL;
    }
    if (address[0] != ep->local.family) {
        return -EAFNOSUPPORT;
    }
    requested = (struct ol_net_addr){
        .present = 1, .family = address[0], .port = address[1], .scope_id = address[2]
    };
    memcpy(requested.octets, octets, (size_t)ol_net_family_octets(requested.family));
    if (ol_net_addr_to_sockaddr(&requested, &target, &length) != 0) {
        return -EAFNOSUPPORT;
    }
    *issued = OL_NET_STAGE_CONNECT;
    if (connect(ep->fd, (const struct sockaddr *)&target, length) != 0) {
        return -errno;
    }
    *issued = OL_NET_STAGE_GET_PEER;
    length = sizeof(target);
    if (getpeername(ep->fd, (struct sockaddr *)&target, &length) != 0) {
        return -errno;
    }
    *issued = OL_NET_STAGE_PEER_VERIFY;
    return ol_net_addr_from_sockaddr(&ep->udp_peer, (struct sockaddr *)&target, length) == 0 ? 0 : -EIO;
}

/* On success the management pin and these locks cover exactly one bounded
 * syscall sequence; the caller never gets access to the raw descriptor. */
static int ol_net_control_lock(struct ol_net_endpoint *ep)
{
    if (ep == NULL || ep->tag != OL_NET_TAG_ENDPOINT || !ep->peer_control) {
        return -EINVAL;
    }
    struct ol_net_engine *e = ep->engine;
    if (!ol_net_engine_enter(e)) {
        return -EBADF;
    }
    pthread_mutex_lock(&e->mu);
    pthread_mutex_lock(&ep->mu);
    const int status = (e->stopping || ep->closing || ep->fd < 0) ? -EBADF : ep->refs != 1 ? -EBUSY : 0;
    if (status != 0) {
        pthread_mutex_unlock(&ep->mu);
        pthread_mutex_unlock(&e->mu);
        ol_net_engine_leave(e);
    }
    return status;
}

static void ol_net_control_unlock(struct ol_net_endpoint *ep)
{
    struct ol_net_engine *e = ep->engine;
    pthread_mutex_unlock(&ep->mu);
    pthread_mutex_unlock(&e->mu);
    ol_net_engine_leave(e);
}

int32_t ol_net_udp_set_peer(void *endpoint, const uint8_t *octets, const int32_t address[3], int32_t *issued)
{
    int32_t result = ol_net_udp_set_peer_v2(endpoint, octets, address, issued);
    if (issued != NULL) {
        *issued = *issued != OL_NET_STAGE_NONE;
    }
    return result;
}

int32_t ol_net_udp_set_peer_v2(void *endpoint, const uint8_t *octets, const int32_t address[3], int32_t *issued)
{
    if (issued == NULL) {
        return -EINVAL;
    }
    *issued = 0;
    struct ol_net_endpoint *ep = endpoint;
    int status = ol_net_control_lock(ep);
    if (status != 0) {
        return status;
    }
    status = octets == NULL ? ol_net_udp_disconnect(ep, issued) : ol_net_udp_connect(ep, octets, address, issued);
    ol_net_control_unlock(ep);
    return status;
}

struct ol_net_udp_option_spec {
    int level;
    int option;
    int minimum;
    int maximum;
};

static struct ol_net_udp_option_spec ol_net_udp_spec(int name, int v6)
{
    switch (name) {
        case OL_NET_UDP_REUSE_ADDRESS: return (struct ol_net_udp_option_spec){SOL_SOCKET, SO_REUSEADDR, 0, 0};
        case OL_NET_UDP_REUSE_PORT: return (struct ol_net_udp_option_spec){SOL_SOCKET, SO_REUSEPORT, 0, 0};
        case OL_NET_UDP_RECEIVE_BUFFER: return (struct ol_net_udp_option_spec){SOL_SOCKET, SO_RCVBUF, 1, INT32_MAX};
        case OL_NET_UDP_SEND_BUFFER: return (struct ol_net_udp_option_spec){SOL_SOCKET, SO_SNDBUF, 1, INT32_MAX};
        case OL_NET_UDP_MULTICAST_LOOPBACK:
            return v6 ? (struct ol_net_udp_option_spec){IPPROTO_IPV6, IPV6_MULTICAST_LOOP, 0, 1} :
                        (struct ol_net_udp_option_spec){IPPROTO_IP, IP_MULTICAST_LOOP, 0, 1};
        case OL_NET_UDP_IPV6_ONLY:
            if (v6) { return (struct ol_net_udp_option_spec){IPPROTO_IPV6, IPV6_V6ONLY, 0, 0}; }
            break;
        case OL_NET_UDP_BROADCAST:
            if (!v6) { return (struct ol_net_udp_option_spec){SOL_SOCKET, SO_BROADCAST, 0, 1}; }
            break;
        case OL_NET_UDP_MULTICAST_TTL:
            if (!v6) { return (struct ol_net_udp_option_spec){IPPROTO_IP, IP_MULTICAST_TTL, 0, UINT8_MAX}; }
            break;
        case OL_NET_UDP_MULTICAST_HOPS:
            if (v6) { return (struct ol_net_udp_option_spec){IPPROTO_IPV6, IPV6_MULTICAST_HOPS, 0, UINT8_MAX}; }
            break;
        case OL_NET_UDP_MULTICAST_INTERFACE:
            if (v6) { return (struct ol_net_udp_option_spec){IPPROTO_IPV6, IPV6_MULTICAST_IF, 0, INT32_MAX}; }
            break;
        default: break;
    }
    return (struct ol_net_udp_option_spec){0};
}

static int ol_net_udp_option_locked(struct ol_net_endpoint *ep, int name, int setting, int32_t *value)
{
    const int v6 = ep->local.family == OL_NET_FAMILY_INET6;
    if (setting && !v6 && name == OL_NET_UDP_MULTICAST_INTERFACE) {
        if (*value < 0) {
            return -EINVAL;
        }
        const struct ip_mreqn request = {.imr_ifindex = *value};
        return setsockopt(ep->fd, IPPROTO_IP, IP_MULTICAST_IF, &request, sizeof(request)) == 0 ? 0 : -errno;
    }
    const struct ol_net_udp_option_spec spec = ol_net_udp_spec(name, v6);
    if (spec.option == 0 || (setting && spec.maximum == 0)) {
        return -EOPNOTSUPP;
    }
    if (setting) {
        if (*value < spec.minimum || *value > spec.maximum) {
            return -EINVAL;
        }
        return ol_net_set_int(ep->fd, spec.level, spec.option, *value) == 0 ? 0 : -errno;
    }
    int out = 0;
    socklen_t length = sizeof(out);
    if (getsockopt(ep->fd, spec.level, spec.option, &out, &length) != 0) {
        return -errno;
    }
    if (length != sizeof(out)) {
        return -EIO;
    }
    *value = out;
    return 0;
}

int32_t ol_net_udp_option_v2(void *endpoint, int32_t name, int32_t setting, int32_t *value)
{
    if (value == NULL || (setting != 0 && setting != 1)) {
        return -EINVAL;
    }
    struct ol_net_endpoint *ep = endpoint;
    int status = ol_net_control_lock(ep);
    if (status != 0) {
        return status;
    }
    status = ol_net_udp_option_locked(ep, name, setting, value);
    ol_net_control_unlock(ep);
    return -status;
}

int32_t ol_net_udp_option(void *endpoint, int32_t name, int32_t setting, int32_t *value)
{
    const int32_t status = ol_net_udp_option_v2(endpoint, name, setting, value);
    return status > 0 ? -status : status;
}

/* Only these five listener queries exist. The set is closed on purpose: there
 * is no setter, no option number and no generic passthrough, so a caller can
 * never change a live listener through this entry point. */
static int ol_net_listener_option_known(int32_t tag)
{
    return tag >= OL_NET_TCP_LISTENER_REUSE_ADDRESS && tag <= OL_NET_TCP_LISTENER_IPV6_ONLY;
}

struct ol_net_listener_option_spec {
    int level;
    int option;
};

static struct ol_net_listener_option_spec ol_net_listener_option_spec(int32_t tag)
{
    switch (tag) {
        case OL_NET_TCP_LISTENER_REUSE_ADDRESS:
            return (struct ol_net_listener_option_spec){SOL_SOCKET, SO_REUSEADDR};
        case OL_NET_TCP_LISTENER_REUSE_PORT:
            return (struct ol_net_listener_option_spec){SOL_SOCKET, SO_REUSEPORT};
        case OL_NET_TCP_LISTENER_RECEIVE_BUFFER:
            return (struct ol_net_listener_option_spec){SOL_SOCKET, SO_RCVBUF};
        case OL_NET_TCP_LISTENER_SEND_BUFFER:
            return (struct ol_net_listener_option_spec){SOL_SOCKET, SO_SNDBUF};
        case OL_NET_TCP_LISTENER_IPV6_ONLY:
            return (struct ol_net_listener_option_spec){IPPROTO_IPV6, IPV6_V6ONLY};
        default:
            break;
    }
    return (struct ol_net_listener_option_spec){0, 0};
}

/*
 * Read-only listener option query. The value is the kernel's effective value,
 * read under the same engine-then-endpoint lock order the accept path uses, so
 * the query and an accept can never observe the listener at once. The
 * arbitration is the endpoint's own reference count: `refs` is 1 for the handle
 * alone, and every staged accept adds one, so a query while any accept record
 * still references the listener is -EBUSY rather than a second overlapping
 * syscall sequence. Nothing here allocates, exposes a descriptor, writes an
 * option or takes a raw descriptor from the caller.
 */
int32_t ol_net_tcp_listener_option(void *endpoint, int32_t tag, int32_t *value)
{
    int32_t result = ol_net_tcp_listener_option_v2(endpoint, tag, value);
    return result > 0 ? -result : result;
}

int32_t ol_net_tcp_listener_option_v2(void *endpoint, int32_t tag, int32_t *value)
{
    struct ol_net_endpoint *ep = endpoint;
    struct ol_net_engine *e;
    struct ol_net_listener_option_spec spec;
    socklen_t length;
    int status;
    int out = 0;

    if (ep == NULL || value == NULL || !ol_net_listener_option_known(tag)) {
        return -EINVAL;
    }
    /*
     * Identity is read before pinning, exactly as the peer-control and address
     * entry points do: these flags are immutable once the endpoint is
     * published, and only a live handle is a legal argument. A listener of any
     * other lane -- UDP, Unix stream, Unix datagram -- is not this capability.
     */
    if (ep->tag != OL_NET_TAG_ENDPOINT || ep->kind != OL_NET_ACCEPT || ep->unix ||
        ep->unix_datagram ||
        (ep->local.family != OL_NET_FAMILY_INET && ep->local.family != OL_NET_FAMILY_INET6)) {
        return -EAFNOSUPPORT;
    }
    e = ep->engine;
    if (!ol_net_engine_enter(e)) {
        return -EBADF;
    }
    pthread_mutex_lock(&e->mu);
    pthread_mutex_lock(&ep->mu);
    status = (e->stopping || ep->closing || ep->fd < 0) ? -EBADF
             : ep->refs != 1                             ? -EBUSY
                                                         : 0;
    /* An IPv4 listener has no IPV6_V6ONLY to report; refuse before the syscall
     * so the refusal is about the query, not about a kernel detail. */
    if (status == 0 && tag == OL_NET_TCP_LISTENER_IPV6_ONLY &&
        ep->local.family != OL_NET_FAMILY_INET6) {
        status = -EAFNOSUPPORT;
    }
    if (status == 0) {
        spec = ol_net_listener_option_spec(tag);
        length = (socklen_t)sizeof(out);
        if (getsockopt(ep->fd, spec.level, spec.option, &out, &length) != 0) {
            status = errno;
        } else if (length != sizeof(out)) {
            status = EIO;
        } else {
            *value = out;
        }
    }
    pthread_mutex_unlock(&ep->mu);
    pthread_mutex_unlock(&e->mu);
    ol_net_engine_leave(e);
    return status;
}

static int ol_net_udp_membership_locked(int fd, int family, const uint8_t *octets, int index, int join)
{
    if (family == OL_NET_FAMILY_INET) {
        if ((octets[0] & 0xf0) != 0xe0) {
            return -EINVAL;
        }
        struct ip_mreqn request = {.imr_ifindex = index};
        memcpy(&request.imr_multiaddr, octets, sizeof(request.imr_multiaddr));
        const int operation = join ? IP_ADD_MEMBERSHIP : IP_DROP_MEMBERSHIP;
        return setsockopt(fd, IPPROTO_IP, operation, &request, sizeof(request)) == 0 ? 0 : -errno;
    }
    if (octets[0] != 0xff) {
        return -EINVAL;
    }
    struct ipv6_mreq request = {.ipv6mr_interface = (unsigned int)index};
    memcpy(&request.ipv6mr_multiaddr, octets, sizeof(request.ipv6mr_multiaddr));
    const int operation = join ? IPV6_JOIN_GROUP : IPV6_LEAVE_GROUP;
    return setsockopt(fd, IPPROTO_IPV6, operation, &request, sizeof(request)) == 0 ? 0 : -errno;
}

int32_t ol_net_udp_membership_v2(void *endpoint, const uint8_t *octets, int32_t family, int32_t index, int32_t join)
{
    if (octets == NULL || ol_net_family_octets(family) < 0 || index < 0 || (join != 0 && join != 1)) {
        return -EINVAL;
    }
    struct ol_net_endpoint *ep = endpoint;
    int status = ol_net_control_lock(ep);
    if (status != 0) {
        return status;
    }
    status = family == ep->local.family ? ol_net_udp_membership_locked(ep->fd, family, octets, index, join) : -EAFNOSUPPORT;
    ol_net_control_unlock(ep);
    return -status;
}

int32_t ol_net_udp_membership(void *endpoint, const uint8_t *octets, int32_t family, int32_t index, int32_t join)
{
    const int32_t status = ol_net_udp_membership_v2(endpoint, octets, family, index, join);
    return status > 0 ? -status : status;
}

/*
 * Early stop, first phase only: latch the exact same `closing` fact the full
 * close latches, under `ep->mu`, and do nothing else.
 *
 * No descriptor is closed, no channel is written, no callback runs and no
 * engine lock is taken, so a managed arbiter may call this while holding its
 * own lock with a pinned handle. The block stays valid across the call because
 * a pinned handle blocks `ol_net_endpoint_free`, and a live handle blocks the
 * final engine destroy. A worker that has not yet claimed the job re-reads
 * `closing` under `ep->mu` before it touches the VFS, so no node is created;
 * an open already inside the kernel completes and its descriptor waits for the
 * harvest, which releases it. The real close (descriptor release plus wake) is
 * still `ol_net_endpoint_close`.
 */
int32_t ol_net_endpoint_offer_close(void *endpoint, int32_t stop_code)
{
    struct ol_net_endpoint *ep = endpoint;

    /* Only the normalized stop classes are accepted; 0 means "no class yet",
     * which the engine fence or the ordinary close fills in later. */
    if (stop_code != 0 && stop_code != OL_NET_CANCELLED && stop_code != OL_NET_TIMEOUT &&
        stop_code != OL_NET_CLOSED) {
        return -EINVAL;
    }
    /* `unix` is immutable once the handle is published, so reading it here is
     * safe without the lock. A published non-Unix endpoint has no deferred
     * open to fence, and its closure belongs to ol_net_endpoint_close. */
    if (ep == NULL || ep->tag != OL_NET_TAG_ENDPOINT || (!ep->unix && !ep->unix_datagram)) {
        return -EINVAL;
    }
    pthread_mutex_lock(&ep->mu);
    /*
     * A ready Unix datagram keeps its own stop class for the retirement that
     * follows: the class is latched while the handle is still usable, so the
     * READY -> retired transition reports the caller's real winner instead of
     * inventing Closed. An already-closing handle (ordinary close or reap won
     * first) is not offered this late class.
     */
    const int was_closing = ep->closing;
    ep->closing = 1;
    /*
     * First winner wins, and it is decided under this one endpoint lock:
     *  - a class already stored is never replaced;
     *  - an engine fence that is already sticky owns the settlement as Closed,
     *    so a later caller stop cannot report Cancelled/Timeout;
     *  - otherwise the incoming class is the first winner.
     * The fence is sampled here, after taking ep->mu, so a fence that lands
     * before this latch is seen and the reverse order is caught at publication.
     */
    if (ep->unix_stop_class == 0) {
        if (atomic_load_explicit(&ep->engine->fence_sticky, memory_order_acquire)) {
            ep->unix_stop_class = OL_NET_CLOSED;
        } else if (was_closing && ep->unix_datagram) {
            /* An ordinary close (or the reap) already fenced this datagram --
             * a bind still opening, or a ready handle being retired. That close
             * is the first winner, so a caller class offered afterwards must
             * not restamp it. The pending-stream contract is unchanged. */
            ep->unix_stop_class = OL_NET_CLOSED;
        } else if (stop_code != 0 &&
                   (ep->unix_pending ||
                    (ep->unix_datagram && ep->unix_state == 1 && !was_closing))) {
            ep->unix_stop_class = stop_code;
        }
    }
    pthread_mutex_unlock(&ep->mu);
    return 0;
}

/*
 * Bounded close fence: latch the close request, release a descriptor no request
 * still references, and wake the reactor so a pending accept decides Closed.
 * It never waits for the pathname worker. A descriptor the worker may still be
 * producing is left to the harvest, which releases it (or publishes the open
 * failure) and only then lets `closed` observe the real retirement.
 */
int32_t ol_net_endpoint_close(void *endpoint)
{
    struct ol_net_endpoint *ep = endpoint;
    struct ol_net_engine *e;

    if (ep == NULL || ep->tag != OL_NET_TAG_ENDPOINT) {
        return -EINVAL;
    }
    e = ep->engine;
    /*
     * Pin before the descriptor becomes invisible. Otherwise an observer can
     * see `closed`, free the endpoint, complete the engine teardown and free
     * the engine while this call is still running.
     */
    if (!ol_net_engine_enter(e)) {
        return -EBADF;
    }
    /*
     * Engine then endpoint, the canonical order every other path uses. Taking
     * ep->mu first here would invert the publication path (which reads the
     * engine fence under e->mu before publishing into the endpoint) and can
     * deadlock a close against a harvest.
     */
    pthread_mutex_lock(&e->mu);
    pthread_mutex_lock(&ep->mu);
    ep->closing = 1;
    /* An opening pathname listener has no descriptor yet; erasing `pending`
     * here would let `closed`/`free` report a retirement the worker has not
     * performed. The harvest clears it after the real return. */
    if (!ep->unix_pending && ep->refs <= 1) {
        ol_net_close_endpoint_locked(ep);
    }
    pthread_mutex_unlock(&ep->mu);
    /*
     * A pending request against this endpoint will never see readiness again,
     * so the close must wake the reactor itself; the decision is made there
     * under the request lock and without any system call.
     */
    (void)ol_net_cmd_wake_locked(e);
    pthread_mutex_unlock(&e->mu);
    ol_net_engine_leave(e);
    return 0;
}

int32_t ol_net_endpoint_closed(void *endpoint)
{
    struct ol_net_endpoint *ep = endpoint;
    struct ol_net_engine *e;
    int closed;

    if (ep == NULL || ep->tag != OL_NET_TAG_ENDPOINT) {
        return 0;
    }
    /*
     * The observation is pinned like every other handle call: a concurrent
     * final teardown may free this block right after a caller's last
     * observation, and reading `ep->mu` unpinned would touch retired memory.
     */
    e = ep->engine;
    if (!ol_net_engine_enter(e)) {
        return 0;
    }
    pthread_mutex_lock(&ep->mu);
    /* A pathname worker that has not returned still owns a possible
     * descriptor: reporting closed now would claim a retirement that has not
     * happened, and a fenced-but-pending handle would look usable as freed. */
    closed = ep->fd < 0 && !ep->unix_pending;
    pthread_mutex_unlock(&ep->mu);
    ol_net_engine_leave(e);
    return closed;
}

int32_t ol_net_endpoint_close_error(void *endpoint)
{
    struct ol_net_endpoint *ep = endpoint;
    if (ep == NULL || ep->tag != OL_NET_TAG_ENDPOINT || !ol_net_engine_enter(ep->engine)) {
        return -EBADF;
    }
    struct ol_net_engine *engine = ep->engine;
    pthread_mutex_lock(&ep->mu);
    const int failure = ep->close_error;
    pthread_mutex_unlock(&ep->mu);
    ol_net_engine_leave(engine);
    return failure;
}

int32_t ol_net_endpoint_free(void *endpoint)
{
    struct ol_net_endpoint *ep = endpoint;
    struct ol_net_engine *e;
    struct ol_net_endpoint **slot;
    int fd = -1;
    int refs;
    int collect;

    if (ep == NULL || ep->tag != OL_NET_TAG_ENDPOINT) {
        return -EINVAL;
    }
    e = ep->engine;
    if (!ol_net_engine_enter(e)) {
        return -EBADF;
    }
    /*
     * Check and unlink in one critical section, in the same order staging uses
     * (engine lock, then endpoint lock). A staged request increments `refs`
     * under the engine lock, so a free that only inspected `refs` earlier could
     * be overtaken: the endpoint would be released while a live request still
     * referenced it. After a successful free the caller no longer has a handle.
     */
    pthread_mutex_lock(&e->mu);
    pthread_mutex_lock(&ep->mu);
    fd = ep->fd;
    refs = ep->refs;
    {
        int found = 0;
        int pending = ep->unix_pending;

        for (slot = &e->endpoints; *slot != NULL; slot = &(*slot)->e_next) {
            if (*slot == ep) {
                found = 1;
                break;
            }
        }
        if (fd >= 0 || refs > 1 || !found || pending) {
            pthread_mutex_unlock(&ep->mu);
            pthread_mutex_unlock(&e->mu);
            ol_net_engine_leave(e);
            return (fd >= 0 || refs > 1 || pending) ? -EBUSY : -EINVAL;
        }
        /* Pending worker ownership was excluded before detaching the handle. */
        *slot = ep->e_next;
        /* The handle leaves the engine's scan now, but a decided request that
         * was already acknowledged may still name this block: keeping it alive
         * is what makes a later stop offer on that record safe. */
        ep->detached = 1;
        ep->holders--;
    }
    collect = ep->holders == 0;
    pthread_mutex_unlock(&ep->mu);
    e->live_count--;
    pthread_cond_broadcast(&e->cv);
    pthread_mutex_unlock(&e->mu);
    ol_net_engine_leave(e);
    if (collect) {
        pthread_mutex_destroy(&ep->mu);
        free(ep);
    }
    return 0;
}

/* ------------------------------------------------------------------------- */
/* Requests                                                                  */
/* ------------------------------------------------------------------------- */

/*
 * Every staging refusal goes through one place so the reported status and the
 * mirrored errno can never disagree. The status is the contract; errno exists
 * only for native debugging.
 */
/* Positive staging refusals; the public header publishes their negatives. */
#define OL_NET_REFUSE_LIMIT 7 /* == E2BIG */

static void *ol_net_prepare_refuse(int32_t *error, int code)
{
    if (error != NULL) {
        *error = -code;
    }
    errno = code;
    return NULL;
}

void *ol_net_prepare(void *engine, int32_t op, void *endpoint, int64_t size, int64_t key,
                     int32_t *error)
{
    struct ol_net_engine *e = engine;
    struct ol_net_endpoint *ep = endpoint;
    struct ol_net_request *r;

    if (error != NULL) {
        *error = 0;
    }
    if (e == NULL || !ol_net_op_valid(op) || size < 0) {
        return ol_net_prepare_refuse(error, EINVAL);
    }
    if (ol_net_op_uses_endpoint(op)) {
        /* Only a datagram send/receive carries payload bytes; accept and a peer
         * change are zero-payload operations. */
        if (ep == NULL || ep->tag != OL_NET_TAG_ENDPOINT) {
            return ol_net_prepare_refuse(error, EINVAL);
        }
        if ((op == OL_NET_ACCEPT || op == OL_NET_UNIX_PEER) && size != 0) {
            return ol_net_prepare_refuse(error, EINVAL);
        }
    } else {
        /* Both connect forms produce a descriptor and carry no payload. */
        if (ep != NULL || size != 0) {
            return ol_net_prepare_refuse(error, EINVAL);
        }
    }
    /* Pin the engine before touching the handle: another thread may be
     * freeing that endpoint, and only a pinned engine keeps this call's
     * reference from racing the final teardown. */
    if (!ol_net_engine_enter(e)) {
        return ol_net_prepare_refuse(error, EBADF);
    }
    if (ep != NULL) {
        /*
         * Identity is read under the endpoint's own lock: a caller may stage
         * against a handle of another engine, and a torn read here could admit
         * a request whose endpoint is not this engine's. Refusing leaves both
         * engines untouched, so misuse can never steal another engine's slot.
         */
        int foreign;
        int not_ready = 0;

        pthread_mutex_lock(&ep->mu);
        foreign = ep->tag != OL_NET_TAG_ENDPOINT || ep->engine != e ||
                  (op == OL_NET_ACCEPT ? ep->kind != OL_NET_ACCEPT : ep->kind != OL_NET_RECVFROM) ||
                  (op == OL_NET_UNIX_PEER && !ep->unix_datagram);
        /* A Unix bound endpoint whose pathname bind has not returned is not a
         * usable endpoint yet: no request may create work against it. */
        if (!foreign && (ep->unix || ep->unix_datagram) && ep->unix_state != 1) {
            not_ready = 1;
        }
        pthread_mutex_unlock(&ep->mu);
        if (foreign || not_ready) {
            ol_net_engine_leave(e);
            return ol_net_prepare_refuse(error, not_ready ? EBADF : EINVAL);
        }
    }
    /* The total budget is immutable. Waiting for a slot cannot make an
     * oversized datagram fit; reject it before allocating request storage. */
    if (size > e->payload_capacity) {
        ol_net_engine_leave(e);
        return ol_net_prepare_refuse(error, OL_NET_REFUSE_LIMIT);
    }
    r = calloc(1, sizeof(*r));
    if (r != NULL && pthread_mutex_init(&r->mu, NULL) != 0) {
        free(r);
        r = NULL;
    }
    if (r == NULL) {
        ol_net_engine_leave(e);
        return ol_net_prepare_refuse(error, ENOMEM);
    }
    r->tag = OL_NET_TAG_REQUEST;
    r->engine = e;
    r->op = op;
    r->unix = op == OL_NET_UNIX_CONNECT;
    if (ep != NULL) {
        pthread_mutex_lock(&ep->mu);
        r->unix = ep->tag == OL_NET_TAG_ENDPOINT && ep->unix;
        r->unix_datagram = ep->tag == OL_NET_TAG_ENDPOINT && ep->unix_datagram;
        pthread_mutex_unlock(&ep->mu);
    }
    r->size = size;
    r->key = key;
    r->fd = -1;
    r->poll_index = -1;

    pthread_mutex_lock(&e->mu);
    if (e->stopping || e->closed) {
        pthread_mutex_unlock(&e->mu);
        pthread_mutex_destroy(&r->mu);
        free(r);
        ol_net_engine_leave(e);
        return ol_net_prepare_refuse(error, ECANCELED);
    }
    /* Subtraction is safe after the permanent limit check above. */
    if (e->live_count >= (int)e->request_capacity || size > e->payload_capacity - e->payload) {
        pthread_mutex_unlock(&e->mu);
        pthread_mutex_destroy(&r->mu);
        free(r);
        ol_net_engine_leave(e);
        return ol_net_prepare_refuse(error, EBUSY);
    }
    if (ep != NULL) {
        /* Bind while the engine lock is held: no close can slip in between. */
        pthread_mutex_lock(&ep->mu);
        int usable = ep->fd >= 0 && !ep->closing;
        int busy = 0;
        if (usable && op == OL_NET_UNIX_PEER) {
            /* A peer change owns the whole endpoint: any other referencing
             * request, in either direction, is a conflict rather than a wait. */
            if (ep->refs != 1 || ep->peer_pending != 0) {
                usable = 0;
                busy = 1;
            }
        } else if (usable && ep->unix_datagram && ep->peer_pending != 0) {
            /* Data must not overlap a peer change that is still settling. */
            usable = 0;
            busy = 1;
        }
        if (usable) {
            ep->refs++;
            ep->holders++;
            if (op == OL_NET_UNIX_PEER) {
                ep->peer_pending++;
            }
            r->endpoint = ep;
        }
        pthread_mutex_unlock(&ep->mu);
        if (!usable) {
            pthread_mutex_unlock(&e->mu);
            pthread_mutex_destroy(&r->mu);
            free(r);
            ol_net_engine_leave(e);
            return ol_net_prepare_refuse(error, busy ? EBUSY : EBADF);
        }
    }
    e->live_count++;
    e->handles++;
    e->payload += size;
    pthread_mutex_unlock(&e->mu);

    if (size > 0) {
        r->buf = malloc((size_t)size);
        if (r->buf == NULL) {
            (void)ol_net_free(r);
            ol_net_engine_leave(e);
            return ol_net_prepare_refuse(error, ENOMEM);
        }
    }
    ol_net_engine_leave(e);
    return r;
}

int32_t ol_net_request_peer(void *request, const uint8_t *octets, int32_t family, int32_t port,
                            int32_t scope_id)
{
    struct ol_net_request *r = request;
    int octets_count;

    if (r == NULL || r->tag != OL_NET_TAG_REQUEST || octets == NULL) {
        return -EINVAL;
    }
    octets_count = ol_net_family_octets(family);
    if (octets_count < 0 || port < 0 || port > 65535) {
        return -EINVAL;
    }
    pthread_mutex_lock(&r->mu);
    if (r->submitted || r->decided) {
        pthread_mutex_unlock(&r->mu);
        return -EBUSY;
    }
    if (r->op != OL_NET_CONNECT && r->op != OL_NET_SENDTO) {
        pthread_mutex_unlock(&r->mu);
        return -EINVAL;
    }
    if (r->unix_datagram) {
        /* A Unix datagram destination is exact name bytes, never IP octets. */
        pthread_mutex_unlock(&r->mu);
        return -EAFNOSUPPORT;
    }
    ol_net_addr_clear(&r->peer);
    r->peer.present = 1;
    r->peer.family = family;
    r->peer.port = port;
    r->peer.scope_id = scope_id;
    memcpy(r->peer.octets, octets, (size_t)octets_count);
    pthread_mutex_unlock(&r->mu);
    return 0;
}

int32_t ol_net_request_unix_peer(void *request, int32_t kind, const uint8_t *name,
                                 int32_t name_len)
{
    struct ol_net_request *r = request;

    if (r == NULL || r->tag != OL_NET_TAG_REQUEST ||
        !(r->op == OL_NET_UNIX_CONNECT || r->op == OL_NET_UNIX_PEER ||
          (r->op == OL_NET_SENDTO && r->unix_datagram)) ||
        !ol_net_unix_name_valid(kind, name, name_len)) {
        return -EINVAL;
    }
    pthread_mutex_lock(&r->mu);
    if (r->submitted || r->decided) {
        pthread_mutex_unlock(&r->mu);
        return -EBUSY;
    }
    r->unix_name.present = 1;
    r->unix_name.kind = kind;
    r->unix_name.length = name_len;
    memcpy(r->unix_name.bytes, name, (size_t)name_len);
    pthread_mutex_unlock(&r->mu);
    return 0;
}

int32_t ol_net_request_tcp_options(void *request, int32_t no_delay, int32_t keep_alive,
                                  int32_t receive_bytes, int32_t send_bytes)
{
    struct ol_net_request *r = request;

    if (r == NULL || r->tag != OL_NET_TAG_REQUEST || r->op != OL_NET_CONNECT ||
        (no_delay != 0 && no_delay != 1) || (keep_alive != 0 && keep_alive != 1) ||
        receive_bytes < 0 || send_bytes < 0) {
        return -EINVAL;
    }
    pthread_mutex_lock(&r->mu);
    if (r->submitted || r->decided) {
        pthread_mutex_unlock(&r->mu);
        return -EBUSY;
    }
    r->tcp = (struct ol_net_tcp_options){
        .no_delay = no_delay == 1 ? 1 : -1,
        .keep_alive = keep_alive == 1 ? 1 : -1,
        .receive_bytes = receive_bytes,
        .send_bytes = send_bytes,
    };
    pthread_mutex_unlock(&r->mu);
    return 0;
}

uint8_t *ol_net_request_buffer(void *request)
{
    struct ol_net_request *r = request;

    if (r == NULL || r->tag != OL_NET_TAG_REQUEST) {
        return NULL;
    }
    return r->buf;
}

int32_t ol_net_submit(void *engine, void *request)
{
    struct ol_net_engine *e = engine;
    struct ol_net_request *r = request;

    if (e == NULL || r == NULL || r->tag != OL_NET_TAG_REQUEST || r->engine != e) {
        return -EINVAL;
    }
    if (!ol_net_engine_enter(e)) {
        return -EBADF;
    }
    pthread_mutex_lock(&e->mu);
    /*
     * Engine, then endpoint, then request: the same order the settlement path
     * uses. Taking the request lock first would invert it against the seal and
     * deadlock a submit against a harvest.
     */
    {
        int usable = 1;

        if (r->endpoint != NULL) {
            pthread_mutex_lock(&r->endpoint->mu);
            usable = r->endpoint->fd >= 0 && !r->endpoint->closing;
            pthread_mutex_unlock(&r->endpoint->mu);
        }
        if (!usable) {
            pthread_mutex_unlock(&e->mu);
            ol_net_engine_leave(e);
            return -ECANCELED;
        }
    }
    pthread_mutex_lock(&r->mu);
    if (e->stopping || e->closed) {
        pthread_mutex_unlock(&r->mu);
        pthread_mutex_unlock(&e->mu);
        ol_net_engine_leave(e);
        return -ECANCELED;
    }
    if (r->submitted) {
        pthread_mutex_unlock(&r->mu);
        pthread_mutex_unlock(&e->mu);
        ol_net_engine_leave(e);
        return -EBUSY;
    }
    if ((r->op == OL_NET_CONNECT || (r->op == OL_NET_SENDTO && !r->unix_datagram)) &&
        !r->peer.present) {
        pthread_mutex_unlock(&r->mu);
        pthread_mutex_unlock(&e->mu);
        ol_net_engine_leave(e);
        return -EINVAL;
    }
    if ((r->op == OL_NET_UNIX_CONNECT || r->op == OL_NET_UNIX_PEER ||
         (r->op == OL_NET_SENDTO && r->unix_datagram)) &&
        !r->unix_name.present) {
        pthread_mutex_unlock(&r->mu);
        pthread_mutex_unlock(&e->mu);
        ol_net_engine_leave(e);
        return -EINVAL;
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
    /* The wake happens before the reactor can decide and seal this request. */
    (void)ol_net_cmd_wake_locked(e);
    pthread_mutex_unlock(&r->mu);
    pthread_mutex_unlock(&e->mu);
    ol_net_engine_leave(e);
    return 0;
}

/*
 * The stop authority itself: validate and latch under the request lock only.
 * No engine lock, no channel write, no tracing, so a caller in a synchronous
 * inherited-stop path can offer without doing diagnostic I/O or an unbounded
 * wake under its own lock.
 */
int32_t ol_net_offer_stop(void *request, int32_t stop_code)
{
    struct ol_net_request *r = request;
    int applied = 0;

    if (r == NULL || r->tag != OL_NET_TAG_REQUEST || stop_code >= 0 ||
        stop_code == OL_NET_NOT_DECIDED) {
        return -EINVAL;
    }
    applied = ol_net_req_latch_stop(r, stop_code);
    return applied;
}

/*
 * Ordinary stop notification: latch through the same authority, then poke a
 * still-submitted request through the engine's bounded command channel. A
 * previously latched request is woken too, because its first-class result is
 * fixed but the reactor still has to publish it. The wake is a hint: the
 * latched code, never the byte, is the fact.
 */
int32_t ol_net_request_stop(void *request, int32_t stop_code)
{
    struct ol_net_request *r = request;
    struct ol_net_engine *e;
    int applied;
    int submitted;

    if (r == NULL || r->tag != OL_NET_TAG_REQUEST || stop_code >= 0 ||
        stop_code == OL_NET_NOT_DECIDED) {
        return -EINVAL;
    }
    applied = ol_net_offer_stop(r, stop_code);
    if (applied < 0) {
        return applied;
    }
    e = r->engine;
    pthread_mutex_lock(&r->mu);
    submitted = r->submitted && !r->decided;
    pthread_mutex_unlock(&r->mu);
    if (submitted) {
        pthread_mutex_lock(&e->mu);
        (void)ol_net_cmd_wake_locked(e);
        pthread_mutex_unlock(&e->mu);
    }
    return applied;
}

void *ol_net_take(void *engine)
{
    struct ol_net_engine *e = engine;
    struct ol_net_request *r;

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
        /* The hint still covers a non-empty queue; disarm so the last record
         * of this batch arms again after the empty observation. */
        if (e->done_head == NULL) {
            e->armed = 0;
        }
    } else {
        /* Re-arm only after a genuinely empty observation, under the same lock
         * the producers arm under: a record queued after this always wakes. */
        e->armed = 0;
    }
    pthread_mutex_unlock(&e->mu);
    return r;
}

/*
 * Returns and consumes the report of the first hard channel error as a
 * negative errno, or 0. The latch itself stays set for the engine's lifetime,
 * so the channel is never mistaken for healthy afterwards, while repeated
 * polls do not repeat the report and no queued record is ever discarded.
 */
int32_t ol_net_take_fault(void *engine)
{
    struct ol_net_engine *e = engine;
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

int32_t ol_net_result_status(void *request)
{
    struct ol_net_request *r = request;
    int status;

    if (r == NULL || r->tag != OL_NET_TAG_REQUEST) {
        return OL_NET_NOT_DECIDED;
    }
    pthread_mutex_lock(&r->mu);
    status = r->decided ? r->status : OL_NET_NOT_DECIDED;
    pthread_mutex_unlock(&r->mu);
    return status;
}

int64_t ol_net_result_count(void *request)
{
    struct ol_net_request *r = request;
    int64_t count;

    if (r == NULL || r->tag != OL_NET_TAG_REQUEST) {
        return 0;
    }
    pthread_mutex_lock(&r->mu);
    count = r->decided ? r->count : 0;
    pthread_mutex_unlock(&r->mu);
    return count;
}

int64_t ol_net_result_value(void *request)
{
    struct ol_net_request *r = request;
    int64_t value;

    if (r == NULL || r->tag != OL_NET_TAG_REQUEST) {
        return 0;
    }
    pthread_mutex_lock(&r->mu);
    value = r->decided ? r->value : 0;
    pthread_mutex_unlock(&r->mu);
    return value;
}

int32_t ol_net_result_native(void *request)
{
    struct ol_net_request *r = request;
    int native;

    if (r == NULL || r->tag != OL_NET_TAG_REQUEST) {
        return 0;
    }
    pthread_mutex_lock(&r->mu);
    native = r->native;
    pthread_mutex_unlock(&r->mu);
    return native;
}

int32_t ol_net_result_connect_error(void *request)
{
    struct ol_net_request *r = request;
    int classification;

    if (r == NULL || r->tag != OL_NET_TAG_REQUEST) {
        return OL_NET_CONNECT_UNCLASSIFIED;
    }
    pthread_mutex_lock(&r->mu);
    classification = r->decided ? r->connect_error : OL_NET_CONNECT_UNCLASSIFIED;
    pthread_mutex_unlock(&r->mu);
    return classification;
}

int32_t ol_net_result_socket_stage(void *request)
{
    struct ol_net_request *r = request;
    if (r == NULL || r->tag != OL_NET_TAG_REQUEST) {
        return OL_NET_STAGE_NONE;
    }
    pthread_mutex_lock(&r->mu);
    int stage = r->decided ? r->socket_stage : OL_NET_STAGE_NONE;
    pthread_mutex_unlock(&r->mu);
    return stage;
}

int32_t ol_net_take_fd(void *request)
{
    struct ol_net_request *r = request;
    int fd;

    if (r == NULL || r->tag != OL_NET_TAG_REQUEST) {
        return -EINVAL;
    }
    pthread_mutex_lock(&r->mu);
    if (!r->decided || r->fd < 0 || r->fd_taken) {
        pthread_mutex_unlock(&r->mu);
        return -ENOENT;
    }
    fd = r->fd;
    r->fd = -1;
    r->fd_taken = 1;
    pthread_mutex_unlock(&r->mu);
    return fd;
}

int32_t ol_net_ack(void *engine, void *request)
{
    struct ol_net_engine *e = engine;
    struct ol_net_request *r = request;
    struct ol_net_endpoint *ep;
    int64_t payload;
    int fd;

    if (e == NULL || r == NULL || r->tag != OL_NET_TAG_REQUEST || r->engine != e) {
        return -EINVAL;
    }
    ep = r->endpoint;
    pthread_mutex_lock(&e->mu);
    pthread_mutex_lock(&r->mu);
    /*
     * A record must be taken before it is acknowledged. The reactor seals a
     * request and then queues it, so allowing ack first would let the caller
     * ack, free and unlock while the record still sits in the ready queue.
     */
    if (r->acked || !r->submitted || !r->decided || !r->taken) {
        pthread_mutex_unlock(&r->mu);
        pthread_mutex_unlock(&e->mu);
        return -EINVAL;
    }
    r->acked = 1;
    e->unacked--;
    payload = r->size;
    fd = r->fd;
    r->fd = -1;
    pthread_mutex_unlock(&r->mu);
    e->live_count--;
    e->payload -= payload;
    pthread_cond_broadcast(&e->cv);
    if (ep != NULL) {
        int closing;

        /*
         * Only the operational reference is returned here. The endpoint block
         * itself stays alive until this request handle is freed, so a later
         * stop offer on the decided record never touches freed memory.
         */
        ol_net_release_ref_locked(r);
        pthread_mutex_lock(&ep->mu);
        closing = ep->closing && ep->refs <= 1;
        pthread_mutex_unlock(&ep->mu);
        if (closing) {
            /* The last request retired: the reactor may now finish the close,
             * and it has to be told because its poll is already parked. */
            (void)ol_net_cmd_wake_locked(e);
        }
    }
    pthread_mutex_unlock(&e->mu);
    if (fd >= 0) {
        /* A socket nobody took retires with the original request. */
        close(fd);
    }
    return 0;
}

int32_t ol_net_free(void *request)
{
    struct ol_net_request *r = request;
    struct ol_net_engine *e;
    struct ol_net_endpoint *ep;
    int fd;
    int submitted;
    int acked;

    if (r == NULL || r->tag != OL_NET_TAG_REQUEST) {
        return -EINVAL;
    }
    e = r->engine;
    ep = r->endpoint;
    pthread_mutex_lock(&e->mu);
    pthread_mutex_lock(&r->mu);
    submitted = r->submitted;
    acked = r->acked;
    fd = -1;
    /* A submitted request that was not acked still owns its state. Refusing
     * here must not disturb the descriptor the reactor may still be using. */
    if (submitted && !acked) {
        pthread_mutex_unlock(&r->mu);
        pthread_mutex_unlock(&e->mu);
        return -EBUSY;
    }
    fd = r->fd;
    r->fd = -1;
    pthread_mutex_unlock(&r->mu);
    if (!submitted) {
        /* Roll the staging reservation back exactly once. */
        e->live_count--;
        e->payload -= r->size;
        pthread_cond_broadcast(&e->cv);
    }
    e->handles--;
    if (ep != NULL) {
        int closing;

        if (!submitted) {
            /* An unsubmitted request still holds its staging reference. */
            ol_net_release_ref_locked(r);
        }
        /* The handle's own lifetime reference ends here. When this was the
         * last holder of an already-detached block, it is reclaimed now. */
        const int collect = ol_net_release_holder_locked(r);

        if (collect) {
            pthread_mutex_destroy(&ep->mu);
            free(ep);
            ep = NULL;
        } else {
            pthread_mutex_lock(&ep->mu);
            closing = ep->closing && ep->refs <= 1;
            pthread_mutex_unlock(&ep->mu);
            if (closing) {
                (void)ol_net_cmd_wake_locked(e);
            }
        }
    }
    pthread_cond_broadcast(&e->cv);
    pthread_mutex_unlock(&e->mu);
    if (fd >= 0) {
        close(fd);
    }
    pthread_mutex_destroy(&r->mu);
    if (r->buf != NULL) {
        free(r->buf);
    }
    free(r);
    return 0;
}

/* ------------------------------------------------------------------------- */
/* Address reporting                                                         */
/* ------------------------------------------------------------------------- */

/*
 * One entry point, two handle kinds. Both handles begin with a discriminator
 * of this module's own making, so a live handle is dispatched safely. `which`
 * selects the local socket address or the peer/source address; the result is
 * plain IP octets plus [length, port, scopeId], never a sockaddr.
 */
int32_t ol_net_address(void *handle, int32_t which, uint8_t *octets, int32_t capacity,
                       int32_t *family, int32_t *port, int32_t *scope_id)
{
    struct ol_net_addr addr;
    int count;

    if (handle == NULL || octets == NULL ||
        (which != OL_NET_ADDR_LOCAL && which != OL_NET_ADDR_PEER &&
         which != OL_NET_ADDR_ATTEMPTED_PEER)) {
        return -EINVAL;
    }
    /* A Unix handle owns no IP octets; its exact name has its own entry point
     * so an IP caller can never mistake one for the other. */
    {
        const int32_t tag = *(const int32_t *)handle;

        if (tag == OL_NET_TAG_ENDPOINT) {
            /* Both flags are immutable once the handle is published. */
            struct ol_net_endpoint *ep = handle;
            if (ep->unix || ep->unix_datagram) {
                return -EAFNOSUPPORT;
            }
        } else if (tag == OL_NET_TAG_REQUEST) {
            struct ol_net_request *r = handle;
            if (r->unix || r->unix_datagram) {
                return -EAFNOSUPPORT;
            }
        }
    }
    memset(&addr, 0, sizeof(addr));
    {
        const int32_t tag = *(const int32_t *)handle;

        if (tag == OL_NET_TAG_ENDPOINT) {
            struct ol_net_endpoint *ep = handle;

            pthread_mutex_lock(&ep->mu);
            if (which != OL_NET_ADDR_ATTEMPTED_PEER) {
                addr = which == OL_NET_ADDR_LOCAL ? ep->local : ep->udp_peer;
            }
            pthread_mutex_unlock(&ep->mu);
        } else if (tag == OL_NET_TAG_REQUEST) {
            struct ol_net_request *r = handle;

            pthread_mutex_lock(&r->mu);
            if (which == OL_NET_ADDR_LOCAL) {
                addr = r->local_addr;
            } else if (which == OL_NET_ADDR_ATTEMPTED_PEER) {
                if (r->op == OL_NET_CONNECT && r->decided && r->status > 0 &&
                    r->connect_error != OL_NET_CONNECT_UNCLASSIFIED) {
                    addr = r->peer;
                }
            } else {
                addr = r->result_addr.present ? r->result_addr : r->peer;
            }
            pthread_mutex_unlock(&r->mu);
        } else {
            return -EINVAL;
        }
    }
    if (!addr.present) {
        if (family != NULL) {
            *family = 0;
        }
        if (port != NULL) {
            *port = 0;
        }
        if (scope_id != NULL) {
            *scope_id = 0;
        }
        return 0;
    }
    count = ol_net_family_octets(addr.family);
    if (count < 0) {
        return -EAFNOSUPPORT;
    }
    if (capacity < count) {
        return -ERANGE;
    }
    memcpy(octets, addr.octets, (size_t)count);
    if (family != NULL) {
        *family = addr.family;
    }
    if (port != NULL) {
        *port = addr.port;
    }
    if (scope_id != NULL) {
        *scope_id = addr.scope_id;
    }
    return count;
}

int32_t ol_net_unix_address(void *handle, int32_t which, int32_t *kind, uint8_t *name,
                            int32_t capacity)
{
    struct ol_net_unix_name addr;
    int32_t tag;
    int length;

    if (handle == NULL || kind == NULL || capacity < 0 ||
        (which != OL_NET_ADDR_LOCAL && which != OL_NET_ADDR_PEER &&
         which != OL_NET_ADDR_ATTEMPTED_LOCAL && which != OL_NET_ADDR_ATTEMPTED_PEER &&
         which != OL_NET_ADDR_OBSERVED_LOCAL && which != OL_NET_ADDR_OBSERVED_PEER)) {
        return -EINVAL;
    }
    memset(&addr, 0, sizeof(addr));
    tag = *(const int32_t *)handle;
    if (tag == OL_NET_TAG_ENDPOINT) {
        struct ol_net_endpoint *ep = handle;

        pthread_mutex_lock(&ep->mu);
        if (which == OL_NET_ADDR_ATTEMPTED_LOCAL) {
            /* The exact name the worker's bind really used; absent before and
             * after a skipped open, so a refusal never looks attempted. */
            addr = ep->unix_attempted;
        } else if (which == OL_NET_ADDR_OBSERVED_LOCAL || which == OL_NET_ADDR_OBSERVED_PEER ||
                   which == OL_NET_ADDR_ATTEMPTED_PEER) {
            /* A bound endpoint never observes its own peer, and its configured
             * name is not an attempt: all three stay absent. */
            addr.present = 0;
        } else if (which == OL_NET_ADDR_LOCAL) {
            addr = ep->unix_name;
        } else if (ep->unix_datagram) {
            /* The peer is only ever the kernel's own observed fact: a real
             * present peer, or the real absence it reported as Unnamed. An
             * unverified peer is unreported (kind 0), never a fabricated
             * Unnamed and never a staged destination. */
            if (ep->unix_peer_verified) {
                addr = ep->unix_peer;
            }
        } else {
            /* A Unix stream listener has no peer of its own. */
            addr.present = 1;
            addr.kind = OL_NET_UNIX_UNNAMED;
        }
        pthread_mutex_unlock(&ep->mu);
    } else if (tag == OL_NET_TAG_REQUEST) {
        struct ol_net_request *r = handle;

        pthread_mutex_lock(&r->mu);
        if (which == OL_NET_ADDR_LOCAL || which == OL_NET_ADDR_OBSERVED_LOCAL) {
            addr = r->unix_local;
        } else if (which == OL_NET_ADDR_ATTEMPTED_LOCAL) {
            /* A request never binds; its own local name is an observation,
             * never an attempted bind input. */
            addr.present = 0;
        } else if (which == OL_NET_ADDR_OBSERVED_PEER) {
            /*
             * Strictly a name the kernel supplied for this record's own peer,
             * with no fallback to the staged target. A datagram receive source
             * and a confirmed connected peer set `unix_result_present`; the
             * stream accept and stream connect paths store their decoded peer
             * in the same field without it, so the field itself is the fact.
             */
            addr = r->unix_result;
        } else if (which == OL_NET_ADDR_ATTEMPTED_PEER) {
            /* Only a destination a connect/send that entered the kernel used. */
            addr = r->unix_attempted;
        } else if (r->unix_datagram) {
            /* Only a real kernel observation is reported: the receive source or
             * the confirmed peer. A staged target is never a peer fact, and an
             * unobserved peer is absent (kind 0), not a guessed Unnamed. */
            if (r->unix_result_present) {
                addr = r->unix_result;
            }
        } else {
            /* An AF_UNIX stream connect reports the kernel peer when it has
             * one, and its staged destination while undecided. */
            addr = r->unix_result.present ? r->unix_result : r->unix_name;
        }
        pthread_mutex_unlock(&r->mu);
    } else {
        return -EINVAL;
    }
    if (!addr.present) {
        *kind = 0;
        return 0;
    }
    *kind = addr.kind;
    length = addr.kind == OL_NET_UNIX_UNNAMED ? 0 : addr.length;
    if (length > capacity) {
        return -ERANGE;
    }
    if (length > 0) {
        memcpy(name, addr.bytes, (size_t)length);
    }
    return length;
}

/* ------------------------------------------------------------------------- */
/* Stop and exit handshake                                                   */
/* ------------------------------------------------------------------------- */

void ol_net_stop(void *engine)
{
    struct ol_net_engine *e = engine;
    struct ol_net_endpoint *ep;

    if (e == NULL) {
        return;
    }
    pthread_mutex_lock(&e->mu);
    ol_net_fence_engine_locked(e);
    for (ep = e->endpoints; ep != NULL; ep = ep->e_next) {
        pthread_mutex_lock(&ep->mu);
        ep->closing = 1;
        pthread_mutex_unlock(&ep->mu);
    }
    (void)ol_net_cmd_wake_locked(e);
    pthread_cond_broadcast(&e->cv);
    pthread_mutex_unlock(&e->mu);
}

void *ol_net_request_shutdown(void *engine)
{
    struct ol_net_engine *e = engine;
    void *control;

    if (e == NULL) {
        return NULL;
    }
    ol_net_stop(engine);
    pthread_mutex_lock(&e->mu);
#ifdef OL_TEST_PROBES
    if (e->test_final_hint_armed) {
        e->test_retire_started = 1;
        pthread_cond_broadcast(&e->cv);
    }
#endif
    control = e->exit;
    pthread_mutex_unlock(&e->mu);
    return control;
}

int32_t ol_net_exit_outcome(void *exit_control)
{
    struct ol_net_exit *state = exit_control;

    if (state == NULL) {
        return -EINVAL;
    }
    return atomic_load_explicit(&state->join_outcome, memory_order_acquire);
}

int32_t ol_net_exit_stage(void *engine)
{
    struct ol_net_engine *e = engine;
    int stage;

    if (e == NULL) {
        return OL_NET_EXIT_RUNNING;
    }
    pthread_mutex_lock(&e->mu);
    stage = e->stage;
    pthread_mutex_unlock(&e->mu);
    return stage;
}

#ifdef OL_TEST_PROBES
/*
 * Qualification only: makes the next completion-lane write break its reader and
 * so the next control wake fails with EPIPE and the production fault latch runs.
 * The completion lane is deliberately untouched: the EOF the caller's adopted
 * reader sees must come from the production path, not from this hook.
 */
void ol_test_net_break_next_command(void)
{
    atomic_store_explicit(&test_break_next_command, 1, memory_order_relaxed);
}

void ol_test_net_arm_final_hint_fault(void)
{
    atomic_store(&test_final_hint_peer_read, -3);
    atomic_store(&test_break_final_hint, 1);
}

int32_t ol_test_net_final_hint_peer_read(void)
{
    return atomic_load(&test_final_hint_peer_read);
}

int ol_test_net_record_fence(void *engine)
{
    struct ol_net_engine *e = engine;
    pthread_mutex_lock(&e->mu);
    const int result = e->stage >= OL_NET_EXIT_QUIESCENT ? -1 : e->manager_saw_unacked;
    pthread_mutex_unlock(&e->mu);
    return result;
}
#endif

int32_t ol_net_ack_exit(void *engine)
{
    struct ol_net_engine *e = engine;

    if (e == NULL) {
        return -EINVAL;
    }
    pthread_mutex_lock(&e->mu);
    /* Observing the join proves none of the rest. */
    /*
     * `handles` is part of the condition on purpose. An acked-but-unfreed
     * request still owns a block that stores a pointer to this engine, and
     * ol_net_free() must be able to take e->mu one last time. Confirming the
     * join while such a block exists would let destroy() retire the engine
     * underneath that free.
     */
    if (e->stage != OL_NET_EXIT_JOINED || e->exit_acked != 0 || e->q_count != 0 ||
        e->done_count != 0 || e->unacked != 0 || e->live_count != 0 || e->handles != 0 ||
        e->refs != 0 || !e->worker_joined) {
        pthread_mutex_unlock(&e->mu);
        return -EBUSY;
    }
    e->exit_acked = 1;
    pthread_cond_broadcast(&e->cv);
    pthread_mutex_unlock(&e->mu);
    return 0;
}

int32_t ol_net_destroyable(void *engine)
{
    struct ol_net_engine *e = engine;
    int ready;

    if (e == NULL) {
        return 0;
    }
    pthread_mutex_lock(&e->mu);
    /* The terminal stage, every handle gone and no call in flight. */
    ready = e->stage >= OL_NET_EXIT_DESTROYABLE && e->refs == 0 && e->endpoints == NULL &&
            e->live_count == 0 && e->unacked == 0 && e->handles == 0 && e->worker_joined &&
            e->worker_join_error == 0;
    pthread_mutex_unlock(&e->mu);
    return ready;
}

int32_t ol_net_destroy(void *engine)
{
    struct ol_net_engine *e = engine;
    int cmd_read;
    int cmd_write;
    int out_read;
    int out_write;

    if (e == NULL) {
        return 0;
    }
    pthread_mutex_lock(&e->mu);
    if (e->stage < OL_NET_EXIT_DESTROYABLE || e->refs != 0 || e->closed ||
        e->endpoints != NULL || e->live_count != 0 || e->handles != 0) {
        pthread_mutex_unlock(&e->mu);
        return -EBUSY;
    }
    e->closed = 1;
    cmd_read = e->cmd[0];
    cmd_write = e->cmd[1];
    out_read = e->out[0];
    out_write = e->out[1];
    e->cmd[0] = -1;
    e->cmd[1] = -1;
    e->out[0] = -1;
    e->out[1] = -1;
    pthread_mutex_unlock(&e->mu);
    if (cmd_read >= 0) {
        close(cmd_read);
    }
    if (cmd_write >= 0) {
        close(cmd_write);
    }
    /* A transferred read end belongs to the caller's adoption, not to us. */
    if (out_read >= 0) {
        close(out_read);
    }
    if (out_write >= 0) {
        close(out_write);
    }
#ifdef OL_TEST_PROBES
    if (e->test_final_hint_armed) {
        close(e->test_final_hint_peer);
    }
#endif
    pthread_cond_destroy(&e->cv);
    pthread_mutex_destroy(&e->mu);
    pthread_cond_destroy(&e->worker_cv);
    pthread_mutex_destroy(&e->worker_mu);
#ifdef OL_TEST_PROBES
    pthread_cond_destroy(&e->test_actor_cv);
    pthread_mutex_destroy(&e->test_actor_mu);
#endif
    ol_net_engine_free(e);
#ifdef OL_TEST_PROBES
    atomic_fetch_add(&test_completed_destroys, 1);
#endif
    return 0;
}
