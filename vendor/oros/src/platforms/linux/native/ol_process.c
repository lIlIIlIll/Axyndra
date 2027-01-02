/*
 * Oros Linux native process provider - implementation.
 *
 * Layering:
 *   engine   one loopback notification listener (the shared bridge), one launch
 *            executor, one prestarted wait worker per reserved child slot, one
 *            exit manager, and one mutex over admission, plans and events
 *   plan     one reserved pipeline: the arena for copied vectors, the endpoint
 *            pipes, the reserved child slots, the preallocated event store
 *   slot     one child: its PID, its own waitid/waitpid worker, its condition
 *
 * Ownership rules implemented here:
 *   - The whole pipeline is reserved before any spawn: child slots, launch
 *     bytes, endpoint descriptors and every event record. A refused admission
 *     allocates nothing, starts nothing and leaves ownership with the caller.
 *   - The plan is the only owner of its parent endpoints and of the reaping
 *     responsibility for the children it actually started. An endpoint changes
 *     owner exactly once, through ol_proc_take_fd(); the launch path never
 *     closes a published endpoint. A failed launch closes every parent endpoint
 *     before the launch record is published, so started children see EOF and
 *     nothing partial is handed out.
 *   - Each started PID enters its pre-reserved slot before the next child is
 *     spawned. The slot's wait worker observes the exit with
 *     waitid(WEXITED|WNOWAIT) and only then reaps it with waitpid(2). The slot
 *     is finished before its terminal fact becomes visible, so a plan whose
 *     terminal records were taken can be freed immediately. A PID the host
 *     already reaped fails those calls: that is an owned WAIT_FAILURE, never a
 *     reaped child.
 *   - Per plan the event order is fixed: LAUNCH first, then child facts in the
 *     order they were observed. Facts observed before the launch result is
 *     classified wait in the plan's preallocated hold area and are released by
 *     the launch record, so classification never blocks reaping.
 *   - A submitted plan retires only when its launch record and every child fact
 *     it owns were taken; ol_proc_plan_free() then closes the endpoints nobody
 *     claimed and releases the reserved slots.
 *
 * Wake protocol (shared bridge): records live in the queue and a wake byte is
 * only a hint. At most one wake is pending; the empty observation in
 * ol_proc_take() disarms under the same mutex the producers arm, so a record
 * added after that observation always wakes again. A broken channel is latched
 * and reported once by ol_proc_take_fault(); it never discards records, never
 * terminates the process and never blocks an independent drain.
 *
 * No exported entry blocks on I/O, waits for a child or joins a thread: only
 * this engine's own threads do that.
 */

#define _GNU_SOURCE

#include "ol_process.h"
#include "ol_native.h"

#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <spawn.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

/* Child slots, and therefore pipeline stages, are bounded by this engine. */
#define OL_PROC_MAX_CHILDREN 32

/*
 * Native control state for one explicitly managed single stage. It lives in
 * an ol_proc_plan and every field is protected by the engine mutex.
 *
 * Disabled -> Armed -> Bound -> Released is the only forward order. `lost`
 * permanently withdraws signal authority without preventing release or the
 * final reap. `term_sent`/`kill_sent` make each signal at most once for this
 * generation. Only the native owner sends signals, always to the process group
 * created for this supervised stage.
 */
enum ol_proc_tool_state {
    OL_TOOL_DISABLED = 0,
    OL_TOOL_ARMED = 1,
    OL_TOOL_BOUND = 2,
    OL_TOOL_RELEASED = 3
};

struct ol_proc_tool_control {
    int32_t state;
    int32_t lost;
    int32_t launch_claimed;
    int32_t launch_sealed;
    int32_t term_sent;
    int32_t kill_sent;
    pid_t pid;
};

/*
 * Closed aggregate bounds. They are fixed multiples of the engine's declared
 * `max_children` (mc), never a tuning knob, and cover exactly two generations:
 *
 *   child slots        mc          one PID credit per concurrently running child
 *   open plan handles  2 * mc      a live generation plus a generation whose
 *                                  children were already reaped but whose
 *                                  records are still awaiting dispatch
 *   original records   6 * mc      a generation is at most mc children and at
 *                                  most mc plans (one per child), so it owns at
 *                                  most 2 * mc child facts (exit + reap) plus
 *                                  mc LAUNCH records; two generations double it
 *
 * Every plan reserves its whole record store before any allocation, so ready
 * records, unsubmitted plans and a fully reaped but undrained generation can
 * never grow the engine past these numbers, and a full new generation always
 * fits beside one already-reaped generation. Admissions beyond a bound are
 * refused with -EAGAIN before a single descriptor or child exists.
 */
static int64_t ol_proc_record_cap(int32_t max_children)
{
    /* 2 generations * (2 facts per child + 1 launch per plan), plans <= mc. */
    return 6 * (int64_t)max_children;
}

static int32_t ol_proc_plan_cap(int32_t max_children)
{
    return 2 * max_children;
}

#ifdef OL_TEST_PROBES
/*
 * Qualification counters, compiled only into the instrumented build. They count
 * actual process-plumbing system calls: every `pipe2` for a pipeline data
 * endpoint and every `posix_spawn` attempt. The notification socketpair is not
 * a data pipe and is deliberately not counted, so a rejected admission that
 * makes no process call leaves both values unchanged.
 */
static _Atomic int64_t g_proc_pipe_calls;
static _Atomic int64_t g_proc_spawn_calls;

int64_t ol_test_proc_pipe_calls(void)
{
    return atomic_load_explicit(&g_proc_pipe_calls, memory_order_relaxed);
}

int64_t ol_test_proc_spawn_calls(void)
{
    return atomic_load_explicit(&g_proc_spawn_calls, memory_order_relaxed);
}
#endif

/* Internal exit stages, mirroring the shared bridge. */
enum {
    OL_PROC_RUNNING = 0,
    OL_PROC_QUIESCENT = 1,
    OL_PROC_JOINED = 2,
    OL_PROC_DESTROYABLE = 3
};

struct ol_proc_engine;
struct ol_proc_plan;

/* Native terminal storage outlives the completion socket and every thread. */
struct ol_proc_exit_state {
    _Atomic int join_outcome; /* 0 pending, 1 joined, negative errno otherwise */
};

struct ol_proc_event_rec {
    int64_t key;
    int32_t kind;
    int32_t stage;
    int64_t detail;
};

/*
 * One reaper slot; its worker thread lives as long as the engine.
 *
 * `in_use` is the child credit: a plan reserves slots before spawning and the
 * credit is returned only after this slot's PID was actually reaped. A slot
 * whose PID ownership failed (`poisoned`) never returns its credit and is never
 * handed to another plan, because the process that would have released it is
 * no longer ours to observe. `bound` covers only the PID handover.
 */
struct ol_proc_slot {
    struct ol_proc_engine *engine;
    struct ol_proc_plan *plan; /* bound plan; cleared before its last fact */
    int32_t index;             /* child index inside that plan */
    pid_t pid;
    pthread_mutex_t mu;
    pthread_cond_t cv;
    pthread_t worker;
    int started;  /* worker thread exists */
    int in_use;   /* credit charged to a plan (engine mutex) */
    struct ol_proc_plan *owner; /* plan whose credit this is (engine mutex) */
    int poisoned; /* ownership failure: credit is retired, never reused */
    int bound;    /* a PID was handed to this slot (slot mutex) */
    int retire;   /* engine is retiring; leave when unbound (slot mutex) */
};

struct ol_proc_stage {
    int32_t argc;
    int32_t envc;
    int32_t prepared;
    int64_t path_off;  /* arena offset of the executable, or -1 */
    int64_t path_size; /* bytes including the added NUL, 0 when unset */
    char **argv; /* argc entries from the shared block, NULL-terminated */
    char **envp; /* envc entries from the shared block, NULL-terminated */
};

struct ol_proc_plan {
    struct ol_proc_engine *engine;
    int64_t key;
    int32_t stages;
    int32_t nslots;
    int64_t vector_bytes;

    uint8_t *arena;
    int64_t arena_size;
    int64_t arena_used;

    /*
     * One pointer block, sized from the declared entry total at admission:
     * every argv/envp entry plus one NULL terminator per vector per stage.
     * Stage preparation slices it in request order, so the arrays can never
     * exceed what was charged and preparation needs no allocation.
     */
    char **pointers;
    size_t pointers_n;
    int64_t entry_slots;  /* declared SUM(argc + envc) */
    int32_t stage_slots;  /* declared stages */
    int64_t entries_used; /* entries handed out by preparation */
    size_t slots_used;    /* pointer slots consumed so far */
    int32_t prepared_next; /* next stage index preparation may slice */

    struct ol_proc_stage *stage;
    struct ol_proc_slot **slots;

    /*
     * Endpoint descriptors. Each stage reads `in` and writes `out`; every stage
     * writes `err`. `-1` marks a descriptor that is closed or was transferred.
     *   stdin_rd  read end for stage 0            stdin_wr  published channel 0
     *   inter[2k] read end for stage k+1          inter[2k+1] write end of stage k
     *   stdout_rd published channel 1             stdout_wr write end of stage S-1
     *   stderr_rd published channel 2             stderr_wr write end of all stages
     */
    int stdin_rd;
    int stdin_wr;
    int *inter;
    int stdout_rd;
    int stdout_wr;
    int stderr_rd;
    int stderr_wr;
    int32_t inter_n;
    int32_t fd_taken[3];

    /* Launch classification; protected by engine->mu. */
    int32_t submitted;
    int32_t launch_published;
    int32_t launch_consumed;
    int32_t launch_ok;
    int32_t launch_index; /* stages successfully started == PID count */
    int32_t stop_latched;  /* a stop refused a later claim of this plan */
    struct ol_proc_tool_control tool;

    /*
     * Event store: the launch record at slot 0 plus at most two facts per child
     * in the same array. Facts observed before the launch result is classified
     * wait in slots 1..held_cap; publication moves them behind slot 0 in place,
     * so one reserved array serves both phases and the plan never needs a
     * second buffer or a later allocation.
     */
    struct ol_proc_event_rec *ev;
    int32_t ev_cap;
    int32_t ev_head;
    int32_t ev_count;
    int32_t held_cap;
    int32_t held_count;

    /*
     * Aggregate admission accounting; protected by engine->mu.
     * `records_reserved` is charged before any allocation and covers every
     * record this plan may ever produce. `records_outstanding` is the part of
     * it that is still owned: not yet taken, plus facts it can still emit.
     */
    int64_t records_reserved;
    int64_t records_outstanding;
    int64_t metadata_charge; /* this plan's share of `reserved_bytes` */
    int32_t metadata_released;

    /* Queue links and lifetime bookkeeping; protected by engine->mu. */
    int32_t facts_terminal; /* REAPED/WAIT_FAILURE facts published so far */
    int32_t queued;         /* on the ready list */
    int32_t lq_queued;      /* on the launch queue */
    int32_t destroyed;      /* retired; storage still allocated for its caller */
    struct ol_proc_plan *q_next; /* ready or launch queue link */
};

struct ol_proc_engine {
    pthread_mutex_t mu;
    pthread_cond_t cv;
    pthread_cond_t launch_cv;

    int32_t max_children;
    int64_t max_launch_bytes;
    int64_t reserved_bytes;

    struct ol_proc_slot *slots;
    int32_t slot_count;
    int32_t free_slots;

    /* Aggregate, independently bounded admission:
     *   open_plans     allocated handles that still own native buffers
     *   plan_cap       2 * max_children
     *   records_used   original event records reserved or ready, not yet taken
     *   record_cap     6 * max_children
     *   metadata_used  stage metadata / vector slots charged to the launch byte
     *                  budget (`reserved_bytes`) along with the string arena
     */
    int32_t open_plans;
    int32_t plan_cap;
    int64_t records_used;
    int64_t record_cap;
    int64_t metadata_charged; /* launch-byte charge including vector metadata */
    int32_t live_plans;       /* submitted and not yet retired */

    struct ol_proc_plan *lq_head;
    struct ol_proc_plan *lq_tail;
    int32_t lq_count;

    struct ol_proc_plan *rq_head;
    struct ol_proc_plan *rq_tail;

    /* One wake pending: armed means "the managed reader must look". */
    int32_t armed;
    int32_t wake_delivered;

    pthread_t launch_thread;
    pthread_t notify_thread;
    pthread_t manager_thread;
    int32_t launch_started;
    int32_t notify_started;
    int32_t manager_started;

    int32_t listener_fd;
    int32_t notify_fd;
    int32_t notify_port;
    uint8_t token[OL_TOKEN_BYTES];
    int32_t wake_pipe[2];
    int32_t notify_error;
    int32_t notify_observed;
    int32_t fatal;

    int32_t fenced;        /* admission closed */
    int32_t dispatch_ending;
    int32_t retiring;
    int32_t exit_acked;
    int32_t stage;
    int32_t refs;
    int32_t closed;

    struct ol_proc_exit_state *exit;
};

static void ol_proc_emit_locked(struct ol_proc_engine *e, struct ol_proc_plan *p,
                                int32_t kind, int32_t stage, int64_t detail);
static void ol_proc_ready_locked(struct ol_proc_engine *e, struct ol_proc_plan *p);
static int ol_proc_engine_enter(struct ol_proc_engine *e);
static void ol_proc_engine_leave(struct ol_proc_engine *e);
#include "ol_process_tool.h"
static void ol_proc_break_notify_locked(struct ol_proc_engine *e, int error);

/* wake_pipe[0] also interrupts authentication on shutdown. Producers only
 * touch it once the authenticated socket is installed. */
static void ol_proc_signal_locked(struct ol_proc_engine *e)
{
    const uint8_t hint = 1;
    ssize_t count;

    if (e->wake_pipe[1] < 0) {
        return;
    }
    do {
        count = send(e->wake_pipe[1], &hint, 1, MSG_NOSIGNAL | MSG_DONTWAIT);
    } while (count < 0 && errno == EINTR);
    if (count != 1 && (count == 0 || (errno != EAGAIN && errno != EWOULDBLOCK))) {
        const int error = count == 0 ? EPIPE : errno;
        (void)shutdown(e->wake_pipe[0], SHUT_RDWR);
        if (!e->retiring && !e->dispatch_ending) {
            ol_proc_break_notify_locked(e, error);
        }
    }
}
static void ol_proc_plan_free_storage(struct ol_proc_plan *p);
static void ol_proc_maybe_retire_locked(struct ol_proc_engine *e, struct ol_proc_plan *p);
static void ol_proc_release_records_locked(struct ol_proc_engine *e, struct ol_proc_plan *p,
                                           int64_t count);

/* ------------------------------------------------------------------------- */
/* Descriptors                                                                */
/* ------------------------------------------------------------------------- */

static void ol_proc_close(int *fd)
{
    if (*fd >= 0) {
        (void)close(*fd);
        *fd = -1;
    }
}

/*
 * pipe2(O_CLOEXEC) whose ends always sit above the standard descriptors, so a
 * descriptor number never doubles as the child's stdin/stdout/stderr source.
 */
static int ol_proc_pipe(int out[2])
{
    int fds[2];

#ifdef OL_TEST_PROBES
    atomic_fetch_add_explicit(&g_proc_pipe_calls, 1, memory_order_relaxed);
#endif
    if (pipe2(fds, O_CLOEXEC) != 0) {
        return -errno;
    }
    for (int i = 0; i < 2; i++) {
        while (fds[i] < 3) {
            const int high = fcntl(fds[i], F_DUPFD_CLOEXEC, 3);
            if (high < 0) {
                const int err = errno;
                (void)close(fds[0]);
                (void)close(fds[1]);
                return -err;
            }
            (void)close(fds[i]);
            fds[i] = high;
        }
    }
    out[0] = fds[0];
    out[1] = fds[1];
    return 0;
}

/* Published endpoint of one channel, or -1 once taken or never created. */
static int ol_proc_channel_fd(const struct ol_proc_plan *p, int32_t channel)
{
    if (channel == 0) {
        return p->stdin_wr;
    }
    if (channel == 1) {
        return p->stdout_rd;
    }
    return p->stderr_rd;
}

/*
 * Every descriptor whose only remaining purpose was to be inherited by a child
 * or handed to the managed layer. Safe to call at any point: it only closes
 * what is still open.
 */
static void ol_proc_close_all_parent_ends(struct ol_proc_plan *p)
{
    ol_proc_close(&p->stdin_rd);
    ol_proc_close(&p->stdin_wr);
    ol_proc_close(&p->stdout_rd);
    ol_proc_close(&p->stdout_wr);
    ol_proc_close(&p->stderr_rd);
    ol_proc_close(&p->stderr_wr);
    for (int32_t i = 0; i < p->inter_n; i++) {
        ol_proc_close(&p->inter[i]);
    }
}

/* Parent aliases of child-only ends; safe to call repeatedly. */
static void ol_proc_close_child_ends(struct ol_proc_plan *p)
{
    ol_proc_close(&p->stdin_rd);
    ol_proc_close(&p->stdout_wr);
    ol_proc_close(&p->stderr_wr);
    for (int32_t i = 0; i < p->inter_n; i++) {
        if ((i & 1) == 0) {
            ol_proc_close(&p->inter[i]); /* read end for the next stage */
        }
    }
}

/* ------------------------------------------------------------------------- */
/* Engine lifetime pinning                                                    */
/* ------------------------------------------------------------------------- */

static int ol_proc_engine_enter(struct ol_proc_engine *e)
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

static void ol_proc_engine_leave(struct ol_proc_engine *e)
{
    pthread_mutex_lock(&e->mu);
    e->refs--;
    pthread_mutex_unlock(&e->mu);
}

/* ------------------------------------------------------------------------- */
/* Event publication                                                          */
/* ------------------------------------------------------------------------- */

/* Links a plan whose visible event count just became positive, and arms. */
static void ol_proc_ready_locked(struct ol_proc_engine *e, struct ol_proc_plan *p)
{
    if (!p->queued) {
        p->queued = 1;
        p->q_next = NULL;
        if (e->rq_tail == NULL) {
            e->rq_head = p;
        } else {
            e->rq_tail->q_next = p;
        }
        e->rq_tail = p;
    }
    if (!e->armed) {
        e->armed = 1;
        if (e->notify_fd >= 0 && !e->retiring && !e->dispatch_ending) {
            ol_proc_signal_locked(e);
        }
    }
}

/*
 * Adds one fact to a plan. Facts observed before the launch result is
 * classified wait in the hold area, so the launch record is always the first
 * record of its plan while reaping keeps running.
 */
static void ol_proc_emit_locked(struct ol_proc_engine *e, struct ol_proc_plan *p,
                                int32_t kind, int32_t stage, int64_t detail)
{
    struct ol_proc_event_rec rec;

    rec.key = p->key;
    rec.kind = kind;
    rec.stage = stage;
    rec.detail = detail;
    if (kind == OL_PROC_REAPED || kind == OL_PROC_WAIT_FAILURE) {
        p->facts_terminal++;
    }
    if (!p->launch_published) {
        /* Facts park in slots 1.. of the reserved array until classification.
         * They were charged at admission, so this can never be full. */
        if (p->held_count < p->held_cap) {
            p->ev[1 + p->held_count] = rec;
            p->held_count++;
        }
        return;
    }
    if (p->ev_count < p->ev_cap) {
        p->ev[(p->ev_head + p->ev_count) % p->ev_cap] = rec;
        p->ev_count++;
        ol_proc_ready_locked(e, p);
    }
}

/* ------------------------------------------------------------------------- */
/* One wait worker per reserved slot                                          */
/* ------------------------------------------------------------------------- */

/*
 * Returns this slot's PID credit. Called with engine->mu held, after the wait
 * either consumed the PID or proved it is no longer ours.
 *
 * The credit is returned before the terminal record becomes visible, so a plan
 * that already took its last record can be freed immediately. A poisoned slot
 * keeps its credit retired `poisoned`: an ownership fault permanently costs one
 * child credit, and the slot is never reused for another PID.
 */
static void ol_proc_slot_release_locked(struct ol_proc_engine *e, struct ol_proc_slot *s)
{
    if (s->in_use) {
        s->in_use = 0;
        e->free_slots++;
    }
}

/* Returns the wait slot before making its terminal ownership fact visible. */
/*
 * Publishes this child's terminal fact. `exit_published` says whether the exit
 * observation already reached the plan: when it did not, this single fact
 * replaces the two that were reserved for the child, so the spare reservation
 * retires with it.
 */
static void ol_proc_slot_finish(struct ol_proc_slot *s, struct ol_proc_plan *p, pid_t pid,
                                int32_t index, int kind, int64_t detail, int exit_published)
{
    struct ol_proc_engine *e = s->engine;

    pthread_mutex_lock(&s->mu);
    s->plan = NULL;
    s->bound = 0;
    pthread_mutex_unlock(&s->mu);

    pthread_mutex_lock(&e->mu);
    if (kind == OL_PROC_WAIT_FAILURE) {
        ol_proc_tool_lost_locked(&p->tool);
        e->fatal = 1;
        pthread_mutex_lock(&s->mu);
        s->poisoned = 1;
        pthread_mutex_unlock(&s->mu);
        if (!exit_published) {
            ol_proc_release_records_locked(e, p, 1);
        }
    }
    if (kind == OL_PROC_REAPED) {
        /* The PID is genuinely consumed: its credit may be reused now, which is
         * strictly before the dispatcher acknowledges the REAPED record. */
        ol_proc_slot_release_locked(e, s);
    }
    ol_proc_emit_locked(e, p, kind, index, detail);
    (void)pid;
    pthread_cond_broadcast(&e->cv);
    pthread_mutex_unlock(&e->mu);
}

#include "ol_process_wait.h"

/*
 * One slot's worker loop. The slot is bound only between a successful spawn and
 * the publication of that child's last fact, and a plan keeps its slots
 * reserved until its caller frees it, so a slot never describes two children.
 */
static void *ol_proc_slot_main(void *arg)
{
    struct ol_proc_slot *s = arg;

    for (;;) {
        struct ol_proc_plan *p;
        pid_t pid;
        int32_t index = 0;

        pthread_mutex_lock(&s->mu);
        while (!s->bound && !s->retire) {
            pthread_cond_wait(&s->cv, &s->mu);
        }
        if (!s->bound) {
            pthread_mutex_unlock(&s->mu);
            break;
        }
        pid = s->pid;
        p = s->plan;
        index = s->index;
        pthread_mutex_unlock(&s->mu);

        if (p != NULL) {
            ol_proc_wait_child(s, p, pid, index);
        } else {
            /* Defensive: nothing to report without a plan. */
            pthread_mutex_lock(&s->mu);
            s->bound = 0;
            pthread_mutex_unlock(&s->mu);
        }
    }
    return NULL;
}

/* ------------------------------------------------------------------------- */
/* Dispatch                                                                   */
/* ------------------------------------------------------------------------- */

int32_t ol_proc_take(void *engine, int64_t record[4])
{
    struct ol_proc_engine *e = engine;
    struct ol_proc_event_rec ev;
    int found = 0;

    if (e == NULL || record == NULL) {
        return -EINVAL;
    }
    if (!ol_proc_engine_enter(e)) {
        return -EINVAL;
    }
    pthread_mutex_lock(&e->mu);
    for (;;) {
        struct ol_proc_plan *p = e->rq_head;

        if (p == NULL) {
            /* A genuinely empty observation disarms under the producers' lock. */
            e->armed = 0;
            e->wake_delivered = 0;
            break;
        }
        if (p->ev_count == 0) {
            /* Defensive: a linked plan always has a visible record. */
            e->rq_head = p->q_next;
            if (e->rq_head == NULL) {
                e->rq_tail = NULL;
            }
            p->q_next = NULL;
            p->queued = 0;
            continue;
        }
        ev = p->ev[p->ev_head];
        p->ev_head = (p->ev_head + 1) % p->ev_cap;
        p->ev_count--;
        /* A taken record no longer occupies the aggregate record budget. */
        ol_proc_release_records_locked(e, p, 1);
        if (ev.kind == OL_PROC_LAUNCH) {
            p->launch_consumed = 1;
        }
        if (p->ev_count == 0) {
            e->rq_head = p->q_next;
            if (e->rq_head == NULL) {
                e->rq_tail = NULL;
            }
            p->q_next = NULL;
            p->queued = 0;
        }
        found = 1;
        ol_proc_maybe_retire_locked(e, p);
        break;
    }
    pthread_mutex_unlock(&e->mu);
    ol_proc_engine_leave(e);
    if (!found) {
        return 0;
    }
    record[0] = ev.key;
    record[1] = (int64_t)ev.kind;
    record[2] = (int64_t)ev.stage;
    record[3] = ev.detail;
    return 1;
}

#ifdef OL_TEST_PROBES
/* Read the same ledger admission will use, without consuming a single event. */
int32_t ol_test_proc_free_pids(void *engine)
{
    struct ol_proc_engine *e = engine;
    if (!e || !ol_proc_engine_enter(e)) return -EINVAL;
    pthread_mutex_lock(&e->mu);
    int32_t free_pids = e->free_slots;
    pthread_mutex_unlock(&e->mu);
    ol_proc_engine_leave(e);
    return free_pids;
}

/* Observe ownership, not the accounting ledger. The probe can independently
 * match the three original allocations against calls to the real free(). */
int32_t ol_test_proc_launch_addresses(void *plan, uintptr_t addresses[3])
{
    struct ol_proc_plan *p = plan;
    pthread_mutex_lock(&p->engine->mu);
    if (addresses != NULL) {
        addresses[0] = (uintptr_t)p->arena;
        addresses[1] = (uintptr_t)p->pointers;
        addresses[2] = (uintptr_t)p->stage;
    }
    int32_t live = (p->arena != NULL) + (p->pointers != NULL) + (p->stage != NULL);
    pthread_mutex_unlock(&p->engine->mu);
    return live;
}

/* Wait for the actual peer disconnect without consuming the dispatcher's fault. */
int32_t ol_test_proc_wait_wake_error(void *engine)
{
    struct ol_proc_engine *e = engine;
    pthread_mutex_lock(&e->mu);
    while (!e->notify_error && !e->dispatch_ending && !e->retiring) {
        pthread_cond_wait(&e->cv, &e->mu);
    }
    const int32_t error = e->notify_error;
    pthread_mutex_unlock(&e->mu);
    return error;
}
#endif

int32_t ol_proc_take_fault(void *engine)
{
    struct ol_proc_engine *e = engine;
    int fault = 0;

    if (e == NULL || !ol_proc_engine_enter(e)) {
        /* Nothing to report on an unknown handle; callers treat 0 as "none". */
        return 0;
    }
    pthread_mutex_lock(&e->mu);
    if (e->notify_error != 0 && !e->notify_observed) {
        e->notify_observed = 1;
        fault = -e->notify_error;
    }
    pthread_mutex_unlock(&e->mu);
    ol_proc_engine_leave(e);
    return fault;
}

/* ------------------------------------------------------------------------- */
/* Wait policy                                                               */
/* ------------------------------------------------------------------------- */

/*
 * The engine relies on being the only reaper of its children. A host that
 * ignores SIGCHLD or asks the kernel to reap automatically makes waitid and
 * waitpid meaningless, so admission is refused instead of pretending to reap.
 */
static int ol_proc_wait_policy_ok(void)
{
    struct sigaction action;

    if (sigaction(SIGCHLD, NULL, &action) != 0) {
        return -errno;
    }
    if (action.sa_handler == SIG_IGN || (action.sa_flags & SA_NOCLDWAIT) != 0) {
        return -EPERM;
    }
    return 0;
}

/* ------------------------------------------------------------------------- */
/* Plan reservation                                                          */
/* ------------------------------------------------------------------------- */

/*
 * The child keeps only descriptors 0, 1 and 2. This is one whole-range
 * child-side action, never a parent-side enumeration (which races) and never a
 * partially supported fallback: the provider is scoped to Linux with glibc,
 * where `posix_spawn_file_actions_addclosefrom_np` exists. Anything else fails
 * admission instead of silently inheriting descriptors.
 */
#if !defined(__linux__)
#error "The Oros process provider is scoped to Linux"
#endif
#if !defined(__GLIBC__) || (!( __GLIBC__ > 2 || (__GLIBC__ == 2 && __GLIBC_MINOR__ >= 34)))
#error "The Oros process provider requires glibc >= 2.34 for addclosefrom_np"
#endif

static int ol_proc_add_closefrom(posix_spawn_file_actions_t *fa)
{
    return posix_spawn_file_actions_addclosefrom_np(fa, 3);
}

/*
 * Exact launch-byte charge for one plan. This is the single authority for both
 * admission and the managed layer's own cap setup, so an independent caller can
 * compute exactly what ol_proc_plan_new() will charge:
 *
 *   vector_bytes            copied strings, one added NUL per declared entry
 *   stages * sizeof(stage)  one stage record per stage
 *   (entries + 2*stages)    pointer slots: every argv/envp entry plus the
 *     * sizeof(char *)      argv and envp NULL terminator of each stage
 *
 * `vector_entries` is SUM(argc + envc) over all stages: it includes each
 * stage's argv[0] but neither the executable path nor any NULL terminator.
 * Every product and sum is checked, so no signed overflow is possible; a
 * malformed request (negative argument) yields -EINVAL and an exact value that
 * cannot be represented yields -E2BIG, both distinct from a valid charge.
 */
int64_t ol_proc_launch_bytes(int32_t stages, int64_t vector_bytes, int64_t vector_entries)
{
    int64_t per_slot = (int64_t)sizeof(char *);
    int64_t stage_bytes = (int64_t)sizeof(struct ol_proc_stage);
    int64_t stage_ptrs;
    int64_t slots;
    int64_t stage_total;
    int64_t slot_total;
    int64_t total;

    if (stages < 0 || vector_bytes < 0 || vector_entries < 0) {
        return -EINVAL;
    }
    if (__builtin_mul_overflow((int64_t)stages, 2, &stage_ptrs) ||
        __builtin_add_overflow(vector_entries, stage_ptrs, &slots)) {
        return -E2BIG;
    }
    if (__builtin_mul_overflow((int64_t)stages, stage_bytes, &stage_total) ||
        __builtin_mul_overflow(slots, per_slot, &slot_total) ||
        __builtin_add_overflow(vector_bytes, stage_total, &total) ||
        __builtin_add_overflow(total, slot_total, &total)) {
        return -E2BIG;
    }
    return total;
}

static void ol_proc_free_launch_storage(struct ol_proc_plan *p)
{
    /* argv and envp are slices, not separate allocations. */
    free(p->stage);
    free(p->pointers);
    free(p->arena);
    p->stage = NULL;
    p->pointers = NULL;
    p->arena = NULL;
}

/* Launch-byte accounting: charged at reservation, returned at classification. */
static void ol_proc_release_launch_bytes_locked(struct ol_proc_engine *e, struct ol_proc_plan *p)
{
    if (!p->metadata_released) {
        ol_proc_free_launch_storage(p);
        p->metadata_released = 1;
        e->reserved_bytes -= p->metadata_charge;
        e->metadata_charged -= p->metadata_charge;
    }
}

/*
 * Returns `count` original record reservations this plan can no longer consume:
 * a record that was taken, or one that can never be produced. Called with
 * engine->mu held.
 */
static void ol_proc_release_records_locked(struct ol_proc_engine *e, struct ol_proc_plan *p,
                                           int64_t count)
{
    if (count <= 0) {
        return;
    }
    if (count > p->records_outstanding) {
        count = p->records_outstanding;
    }
    p->records_outstanding -= count;
    e->records_used -= count;
    if (e->records_used < 0) {
        e->records_used = 0;
    }
}

static void ol_proc_plan_free_storage(struct ol_proc_plan *p)
{
    if (!p->metadata_released) {
        ol_proc_free_launch_storage(p);
    }
    free(p->slots);
    free(p->inter);
    free(p->ev);
    free(p);
}

/*
 * Releases the plan's *unclaimed* child credits; called with engine->mu held.
 *
 * A credit whose PID was claimed belongs to that child's reaper and is returned
 * by ol_proc_slot_release_locked only after the PID was actually consumed (or
 * retired as poisoned). Returning it here would let another plan reuse a PID
 * slot that is still outstanding.
 */
static void ol_proc_release_slots_from_locked(struct ol_proc_engine *e, struct ol_proc_plan *p, int32_t keep)
{
    for (int32_t i = keep; i < p->nslots; i++) {
        struct ol_proc_slot *s = p->slots[i];

        if (s != NULL && s->in_use && s->owner == p) {
            s->owner = NULL;
            if (!s->poisoned && !s->bound) {
                s->in_use = 0;
                e->free_slots++;
            }
        }
    }
    p->nslots = keep;
}

void *ol_proc_plan_new(void *engine, int64_t key, int32_t stages, int64_t vector_bytes,
                       int64_t vector_entries, int32_t *error)
{
    struct ol_proc_engine *e = engine;
    struct ol_proc_plan *p;
    int32_t ev_cap;

    if (error != NULL) {
        *error = 0;
    }
    if (e == NULL || stages < 1 || vector_bytes <= 0 || vector_entries < 0) {
        /* Malformed request: never a capacity answer. */
        if (error != NULL) {
            *error = -EINVAL;
        }
        return NULL;
    }
    if (stages > e->max_children) {
        /* More stages than this engine can ever run: a definite over-limit. */
        if (error != NULL) {
            *error = -E2BIG;
        }
        return NULL;
    }
    /*
     * Every entry costs at least its terminating byte from the arena, so a
     * declaration with more entries than bytes can never be fulfilled: that is a
     * malformed request, not a capacity answer.
     */
    if (vector_entries > vector_bytes) {
        if (error != NULL) {
            *error = -EINVAL;
        }
        return NULL;
    }
    /* Each entry, plus one terminator per vector per stage, is one pointer slot. */
    if ((int64_t)stages > (INT64_MAX - vector_entries) / 2) {
        if (error != NULL) {
            *error = -E2BIG;
        }
        return NULL;
    }
    if (!ol_proc_engine_enter(e)) {
        if (error != NULL) {
            *error = -ESHUTDOWN;
        }
        return NULL;
    }
    ev_cap = 1 + 2 * stages;
    if (vector_bytes > (int64_t)(SIZE_MAX / 2) ||
        (size_t)ev_cap > SIZE_MAX / sizeof(struct ol_proc_event_rec)) {
        ol_proc_engine_leave(e);
        if (error != NULL) {
            *error = -E2BIG;
        }
        return NULL;
    }
    /*
     * One atomic decision over every admission resource: PID slots, the open
     * plan handle cap, the aggregate original-record budget and the launch-byte
     * bundle (strings plus their pointer vectors and stage metadata). Nothing is
     * allocated and no system call is made before this succeeds, so a refusal
     * cannot leave a reservation behind.
     */
    /* Exact charge and overflow are one pure function, shared with callers
     * that size the budget themselves; no local arithmetic can overflow. */
    const int64_t charge = ol_proc_launch_bytes(stages, vector_bytes, vector_entries);
    if (charge < 0) {
        ol_proc_engine_leave(e);
        if (error != NULL) {
            *error = (int32_t)charge;
        }
        return NULL;
    }
    if ((int64_t)ev_cap > e->record_cap) {
        ol_proc_engine_leave(e);
        if (error != NULL) {
            *error = -E2BIG;
        }
        return NULL;
    }
    pthread_mutex_lock(&e->mu);
    int refusal = 0;
    if (e->fenced || e->retiring || e->closed || e->fatal) {
        refusal = -ESHUTDOWN;
    } else if (charge > e->max_launch_bytes) {
        refusal = -E2BIG;
    } else if (e->free_slots < stages || e->open_plans >= e->plan_cap ||
               e->records_used + ev_cap > e->record_cap) {
        refusal = -EAGAIN;
    } else if (charge > e->max_launch_bytes - e->reserved_bytes) {
        refusal = -EAGAIN;
    } else {
        e->free_slots -= stages;
        e->reserved_bytes += charge;
        e->metadata_charged += charge;
        e->records_used += ev_cap;
        e->open_plans++;
    }
    pthread_mutex_unlock(&e->mu);
    if (refusal != 0) {
        ol_proc_engine_leave(e);
        if (error != NULL) {
            *error = refusal;
        }
        return NULL;
    }
    p = calloc(1, sizeof(*p));
    if (p == NULL) {
        goto no_memory;
    }
    p->engine = e;
    p->key = key;
    p->stages = stages;
    p->vector_bytes = vector_bytes;
    p->records_reserved = ev_cap;
    p->records_outstanding = ev_cap;
    p->metadata_charge = charge;
    p->inter_n = stages > 1 ? (stages - 1) * 2 : 0;
    p->stdin_rd = -1;
    p->stdin_wr = -1;
    p->stdout_rd = -1;
    p->stdout_wr = -1;
    p->stderr_rd = -1;
    p->stderr_wr = -1;
    p->arena_size = vector_bytes;
    p->arena = malloc((size_t)vector_bytes);
    /*
     * One pointer block for the whole pipeline, sized from the declared entry
     * total. Stage preparation slices it, so a plan performs no per-stage
     * allocation and cannot half-succeed there.
     */
    p->entry_slots = vector_entries;
    p->stage_slots = stages;
    p->pointers_n = (size_t)(vector_entries + 2 * (int64_t)stages);
    p->pointers = p->pointers_n > 0 ? calloc(p->pointers_n, sizeof(*p->pointers)) : NULL;
    p->stage = calloc((size_t)stages, sizeof(*p->stage));
    p->slots = calloc((size_t)stages, sizeof(*p->slots));
    p->inter = p->inter_n > 0 ? malloc((size_t)p->inter_n * sizeof(*p->inter)) : NULL;
    p->ev = calloc((size_t)ev_cap, sizeof(*p->ev));
    if (p->arena == NULL || p->stage == NULL || p->slots == NULL ||
        (p->inter_n > 0 && p->inter == NULL) || p->ev == NULL || p->pointers == NULL) {
        ol_proc_plan_free_storage(p);
        goto no_memory;
    }
    for (int32_t i = 0; i < p->inter_n; i++) {
        p->inter[i] = -1;
    }
    for (int32_t i = 0; i < stages; i++) {
        p->stage[i].path_off = -1;
    }
    p->ev_cap = ev_cap;
    p->held_cap = ev_cap - 1; /* slot 0 is the launch record */

    /*
     * Assign the reserved physical slots. Poisoned slots are permanently
     * retired, so they are skipped; the credit count was already charged above,
     * and an ownership fault can only *reduce* the number of usable slots, in
     * which case this plan is rolled back with the same quota refusal.
     */
    pthread_mutex_lock(&e->mu);
    int32_t taken = 0;
    for (int32_t i = 0; i < e->slot_count && taken < stages; i++) {
        struct ol_proc_slot *s = &e->slots[i];

        if (!s->in_use && !s->poisoned) {
            s->in_use = 1;
            s->owner = p;
            p->slots[taken++] = s;
        }
    }
    const int32_t short_by = stages - taken;
    p->nslots = taken;
    if (short_by != 0) {
        for (int32_t i = 0; i < p->nslots; i++) {
            p->slots[i]->in_use = 0;
            p->slots[i]->owner = NULL;
        }
        e->free_slots += stages;
        ol_proc_release_launch_bytes_locked(e, p);
        e->records_used -= p->records_reserved;
        e->open_plans--;
        pthread_cond_broadcast(&e->cv);
        pthread_mutex_unlock(&e->mu);
        ol_proc_plan_free_storage(p);
        ol_proc_engine_leave(e);
        if (error != NULL) {
            *error = -EAGAIN;
        }
        return NULL;
    }
    pthread_mutex_unlock(&e->mu);
    ol_proc_engine_leave(e);
    return p;

no_memory:
    pthread_mutex_lock(&e->mu);
    e->free_slots += stages;
    e->reserved_bytes -= charge;
    e->metadata_charged -= charge;
    e->records_used -= ev_cap;
    e->open_plans--;
    pthread_cond_broadcast(&e->cv);
    pthread_mutex_unlock(&e->mu);
    ol_proc_engine_leave(e);
    if (error != NULL) {
        *error = -ENOMEM;
    }
    return NULL;
}

int32_t ol_proc_stage_prepare(void *plan, int32_t stage, int32_t argc, int32_t envc)
{
    struct ol_proc_plan *p = plan;
    struct ol_proc_stage *st;
    int64_t entries = (int64_t)argc + (int64_t)envc;
    size_t need;

    if (p == NULL || stage < 0 || stage >= p->stages || argc < 1 || envc < 0) {
        return -EINVAL;
    }
    if (p->submitted) {
        return -EBUSY;
    }
    st = &p->stage[stage];
    if (st->prepared) {
        return -EBUSY;
    }
    if (stage != p->prepared_next) {
        /* Slices are handed out in request order; out-of-order preparation
         * would have no reserved position, so refuse instead of guessing. */
        return -EINVAL;
    }
    need = (size_t)entries + 2;
    /*
     * Each entry occupies one pointer slot and each vector one terminator, and
     * the plan declared its whole entry total at admission. Both the cumulative
     * entry count and the cumulative slot count are checked here, before any
     * state changes, so preparation can neither overcommit the block nor run
     * past the arena that admission charged for the same declarations.
     */
    if (entries > p->entry_slots - p->entries_used ||
        need > p->pointers_n - p->slots_used ||
        entries > p->arena_size - p->arena_used) {
        return -E2BIG;
    }
    st->argv = p->pointers + p->slots_used;
    st->envp = st->argv + (int64_t)argc + 1;
    /* The block is calloc'd, so both vectors are already NULL-terminated. */
    st->argc = argc;
    st->envc = envc;
    st->prepared = 1;
    p->slots_used += need;
    p->entries_used += entries;
    p->prepared_next++;
    return 0;
}

/* Copies one string into the reserved arena exactly once, with its NUL. */
static int ol_proc_arena_copy(struct ol_proc_plan *p, const uint8_t *bytes, int64_t size,
                              char **out)
{
    uint8_t *slot;

    if (size < 0 || (size > 0 && bytes == NULL)) {
        return -EINVAL;
    }
    for (int64_t i = 0; i < size; i++) {
        if (bytes[i] == 0) {
            /* An embedded NUL would silently truncate argv or envp. */
            return -EINVAL;
        }
    }
    if (size + 1 > p->arena_size - p->arena_used) {
        return -E2BIG;
    }
    slot = p->arena + p->arena_used;
    if (size > 0) {
        memcpy(slot, bytes, (size_t)size);
    }
    slot[size] = 0;
    p->arena_used += size + 1;
    *out = (char *)slot;
    return 0;
}

int32_t ol_proc_stage_set(void *plan, int32_t stage, int32_t field, int32_t index,
                          const uint8_t *bytes, int64_t size)
{
    struct ol_proc_plan *p = plan;
    struct ol_proc_stage *st;
    char *copy = NULL;
    int rc;

    if (p == NULL || stage < 0 || stage >= p->stages) {
        return -EINVAL;
    }
    if (p->submitted) {
        return -EBUSY;
    }
    st = &p->stage[stage];
    if (!st->prepared) {
        return -EINVAL;
    }
    switch (field) {
    case OL_PROC_PATH:
        /* Absolute only: there is no PATH search and no shell. */
        if (st->path_size != 0) {
            return -EBUSY;
        }
        /* Absolute only: there is no PATH search and no shell. */
        if (index != 0 || size <= 0 || bytes == NULL || bytes[0] != '/') {
            return -EINVAL;
        }
        rc = ol_proc_arena_copy(p, bytes, size, &copy);
        if (rc != 0) {
            return rc;
        }
        st->path_off = p->arena_used - (size + 1);
        st->path_size = size + 1;
        return 0;
    case OL_PROC_ARGUMENT:
        if (index < 0 || index >= st->argc) {
            return -EINVAL;
        }
        if (st->argv[index] != NULL) {
            return -EBUSY;
        }
        if (size > 0 && bytes == NULL) {
            return -EINVAL;
        }
        rc = ol_proc_arena_copy(p, bytes, size, &copy);
        if (rc != 0) {
            return rc;
        }
        st->argv[index] = copy;
        return 0;
    case OL_PROC_ENVIRONMENT: {
        int64_t equal = -1;

        if (index < 0 || index >= st->envc) {
            return -EINVAL;
        }
        if (st->envp[index] != NULL) {
            return -EBUSY;
        }
        if (bytes == NULL || size <= 0) {
            return -EINVAL;
        }
        for (int64_t i = 0; i < size; i++) {
            if (bytes[i] == '=') {
                equal = i;
                break;
            }
        }
        if (equal <= 0) {
            /* NAME=VALUE with a nonempty NAME. */
            return -EINVAL;
        }
        rc = ol_proc_arena_copy(p, bytes, size, &copy);
        if (rc != 0) {
            return rc;
        }
        st->envp[index] = copy;
        return 0;
    }
    default:
        return -EINVAL;
    }
}

/* Validates a prepared plan without touching any system resource. */
static int ol_proc_plan_validate(const struct ol_proc_plan *p)
{
    for (int32_t i = 0; i < p->stages; i++) {
        const struct ol_proc_stage *st = &p->stage[i];

        if (!st->prepared || st->path_size <= 0 || st->argv == NULL || st->envp == NULL) {
            return -EINVAL;
        }
        if (st->argv[0] == NULL || st->argv[0][0] == 0) {
            /* argv[0] is explicit and nonempty; it is never synthesised. */
            return -EINVAL;
        }
        for (int32_t a = 1; a < st->argc; a++) {
            if (st->argv[a] == NULL) {
                return -EINVAL;
            }
        }
        for (int32_t v = 0; v < st->envc; v++) {
            if (st->envp[v] == NULL) {
                return -EINVAL;
            }
        }
    }
    return 0;
}

/* dup2 of this stage's three ends, then "the child inherits only 0, 1 and 2". */
static int ol_proc_stage_actions(posix_spawn_file_actions_t *fa, const struct ol_proc_plan *p,
                                 int32_t stage)
{
    const int32_t s = stage;
    const int in_fd = s == 0 ? p->stdin_rd : p->inter[(int32_t)(s - 1) * 2 + 0];
    const int out_fd = s == p->stages - 1 ? p->stdout_wr : p->inter[(int32_t)s * 2 + 1];
    const int err_fd = p->stderr_wr;
    int rc;

    if (in_fd < 0 || out_fd < 0 || err_fd < 0) {
        return EBADF;
    }
    rc = posix_spawn_file_actions_adddup2(fa, in_fd, 0);
    if (rc == 0) {
        rc = posix_spawn_file_actions_adddup2(fa, out_fd, 1);
    }
    if (rc == 0) {
        rc = posix_spawn_file_actions_adddup2(fa, err_fd, 2);
    }
    if (rc == 0) {
        rc = ol_proc_add_closefrom(fa);
    }
    return rc;
}


/* ------------------------------------------------------------------------- */
/* Launch                                                                    */
/* ------------------------------------------------------------------------- */

/*
 * Hands `pid` to its reserved slot; the slot's worker then owns that wait.
 *
 * This cannot collide: the slot is reserved exclusively for this plan from
 * reservation until the plan retires, and a previous plan's worker clears
 * `bound` before publishing the terminal fact retirement requires. The launch
 * executor therefore never waits for a child or for another plan.
 */
static void ol_proc_slot_bind(struct ol_proc_slot *s, struct ol_proc_plan *p, int32_t index, pid_t pid)
{
    pthread_mutex_lock(&s->mu);
    s->plan = p;
    s->index = index;
    s->pid = pid;
    s->bound = 1;
    pthread_cond_signal(&s->cv);
    pthread_mutex_unlock(&s->mu);
}

/*
 * Claims the next stage of this pipeline. The claim is the commit point that
 * fences stop admission against spawning: while it is held, one reason is
 * decided under the engine lock.
 *
 * Returns 0 when the stage was claimed and handled, with `*child_errno` holding
 * a real `posix_spawn` failure (recorded as such, never rewritten into a stop
 * class) or zero when the child started. ECANCELED means a latched stop refused
 * the claim, so nothing was spawned for this stage.
 */
static int ol_proc_claim_stage(struct ol_proc_plan *p, int32_t next, int *child_errno,
                               posix_spawnattr_t *attr)
{
    struct ol_proc_engine *e = p->engine;
    posix_spawn_file_actions_t fa;
    pid_t pid = -1;
    const char *path;
    int prepared;
    int rc;

    path = p->stage[next].path_off >= 0 ? (const char *)(p->arena + p->stage[next].path_off) : NULL;
    rc = path != NULL ? posix_spawn_file_actions_init(&fa) : EINVAL;
    prepared = rc == 0;
    if (prepared) {
        rc = ol_proc_stage_actions(&fa, p, next);
    }

#ifdef OL_TEST_PROBES
    if (ol_proc_tool_managed(&p->tool)) { ol_proc_tool_probe_event(6); }
#endif
    /* Claim and stop arbitration share one lock window: a stop that is already
     * latched refuses this stage before any system call, and once claimed the
     * spawn result is accounted for even if a stop arrives meanwhile. */
    pthread_mutex_lock(&e->mu);
    if (ol_proc_tool_managed(&p->tool)) {
        int claim = ol_proc_tool_claim_locked(&p->tool);
        if (claim != 0 || p->stages != 1 || next != 0 ||
            e->fenced || e->retiring || e->fatal || p->stop_latched) {
            p->stop_latched = 1;
            ol_proc_tool_cancel_locked(&p->tool);
            rc = ECANCELED;
        }
    } else if (e->fenced || e->retiring || e->fatal || p->stop_latched) {
        /* Latch for this plan: later stages refuse in the same window. */
        p->stop_latched = 1;
        rc = ECANCELED;
    }
    pthread_mutex_unlock(&e->mu);

    if (rc != 0) {
        if (prepared) {
            (void)posix_spawn_file_actions_destroy(&fa);
        }
        return rc;
    }
#ifdef OL_TEST_PROBES
    atomic_fetch_add_explicit(&g_proc_spawn_calls, 1, memory_order_relaxed);
#endif
    rc = posix_spawn(&pid, path, &fa, attr, p->stage[next].argv, p->stage[next].envp);
    (void)posix_spawn_file_actions_destroy(&fa);
    if (rc != 0) {
        *child_errno = rc;
        return 0;
    }
    /* The PID enters its reserved slot before the next child can exist. */
    ol_proc_slot_bind(p->slots[next], p, next, pid);
    if (ol_proc_tool_managed(&p->tool)) {
        pthread_mutex_lock(&e->mu);
        ol_proc_tool_bind_locked(&p->tool, pid);
        pthread_cond_broadcast(&e->cv);
        pthread_mutex_unlock(&e->mu);
    }
    return 0;
}

/*
 * Runs the whole reserved pipeline. Every child starts in order and its PID is
 * bound to its slot before the next child exists; the parent's transient
 * copies are closed as soon as the child that needed them was started.
 *
 * `ol_proc_claim_stage` is the only place a stage is started, so stop admission
 * either wins before a claim (that stage and every later one spawn nothing) or
 * loses and the claimed spawn is accounted for by its real result. A launch
 * failure is never classified from waiting on an already started child: the
 * failure is published, the started children keep their own reapers, and the
 * unclaimed parent aliases are closed so those children see EOF.
 */
static void ol_proc_launch(struct ol_proc_plan *p)
{
    struct ol_proc_engine *e = p->engine;
    posix_spawnattr_t attr;
    int32_t started = 0;
    int32_t err = 0;
    int32_t attr_ready = 0;
    const int32_t stages = p->stages;

    err = -ol_proc_wait_policy_ok();
    if (err == 0) {
        err = ol_proc_spawn_attr(&attr, ol_proc_tool_managed(&p->tool));
        attr_ready = err == 0;
    }
    for (int32_t s = 0; s < stages && err == 0; s++) {
        int child_errno = 0;
        int rc = ol_proc_claim_stage(p, s, &child_errno, &attr);

        if (rc == ECANCELED) {
            /*
             * A stop won before this stage's claim: it and every later stage
             * spawn nothing. The plan reports the stop class, not an errno,
             * and an earlier latched launch failure is never rewritten.
             */
            err = -ECANCELED;
            break;
        }
        if (rc != 0) {
            err = rc;
            break;
        }
        if (child_errno != 0) {
            err = child_errno;
            break;
        }
        started++;
        /* Parent aliases this child alone needed are gone from here on. */
        if (s == 0) {
            ol_proc_close(&p->stdin_rd);
        } else {
            ol_proc_close(&p->inter[(int32_t)(s - 1) * 2 + 0]);
        }
        if (s == stages - 1) {
            ol_proc_close(&p->stdout_wr);
        } else {
            ol_proc_close(&p->inter[(int32_t)s * 2 + 1]);
        }
    }
    if (attr_ready) {
        (void)posix_spawnattr_destroy(&attr);
    }
    /* Child-only ends: after the last attempt no child can inherit them again. */
    ol_proc_close_child_ends(p);
    if (err != 0) {
        /*
         * A partial pipeline must not leave a parent write end (or a read end)
         * open: closing them first makes already started children see EOF and
         * EPIPE, so their reapers terminate instead of hanging on a writer that
         * nothing owns. This happens before the launch record is published, so
         * no endpoint is ever handed out for a failed plan, and it never waits
         * on the children it just released.
         */
        ol_proc_close_all_parent_ends(p);
    }

    pthread_mutex_lock(&e->mu);
    if (ol_proc_tool_managed(&p->tool)) {
        p->tool.launch_claimed = 0;
        if (err != 0) {
            p->tool.launch_sealed = 1;
            if (started == 0) {
                (void)ol_proc_tool_fail_launch_locked(&p->tool);
                pthread_cond_broadcast(&e->cv);
            }
        }
    }
    p->launch_index = started;
    p->launch_ok = err == 0 ? 1 : 0;
    p->launch_published = 1;
    /* Parameter/environment native bytes retire when the launch is decided. */
    ol_proc_release_launch_bytes_locked(e, p);
    /* The parked facts already sit in slots 1.. in observation order; the
     * launch record takes slot 0, so everything stays in place. */
    p->ev[0].key = p->key;
    p->ev[0].kind = OL_PROC_LAUNCH;
    p->ev[0].stage = started;
    p->ev[0].detail = (int64_t)err;
    p->ev_head = 0;
    p->ev_count = 1 + p->held_count;
    p->held_count = 0;
    /*
     * Every stage that never started can no longer produce its two facts
     * (exit observation and reap), so exactly those reservations retire now.
     * From here on the plan holds `1 + 2 * started` reservations, each consumed
     * by one take.
     */
    ol_proc_release_records_locked(e, p, 2 * (int64_t)(p->stages - started));
    ol_proc_release_slots_from_locked(e, p, started);
    if (p->ev_count > 0) {
        ol_proc_ready_locked(e, p);
    }
    pthread_cond_broadcast(&e->cv);
    pthread_mutex_unlock(&e->mu);
}

static void *ol_proc_launch_main(void *arg)
{
    struct ol_proc_engine *e = arg;

    for (;;) {
        struct ol_proc_plan *p;

        pthread_mutex_lock(&e->mu);
        while (e->lq_head == NULL && !e->retiring) {
            pthread_cond_wait(&e->launch_cv, &e->mu);
        }
        if (e->lq_head == NULL) {
            pthread_mutex_unlock(&e->mu);
            break;
        }
        p = e->lq_head;
        e->lq_head = p->q_next;
        if (e->lq_head == NULL) {
            e->lq_tail = NULL;
        }
        p->q_next = NULL;
        p->lq_queued = 0;
        e->lq_count--;
        pthread_mutex_unlock(&e->mu);

        ol_proc_launch(p);
    }
    return NULL;
}

/* Creates every endpoint pipe the plan needs; all of them are CLOEXEC. */
static int ol_proc_open_endpoints(struct ol_proc_plan *p)
{
    int fds[2];
    int rc;

    rc = ol_proc_pipe(fds);
    if (rc != 0) {
        return rc;
    }
    p->stdin_rd = fds[0];
    p->stdin_wr = fds[1];
    rc = ol_proc_pipe(fds);
    if (rc != 0) {
        return rc;
    }
    p->stdout_rd = fds[0];
    p->stdout_wr = fds[1];
    rc = ol_proc_pipe(fds);
    if (rc != 0) {
        return rc;
    }
    p->stderr_rd = fds[0];
    p->stderr_wr = fds[1];
    for (int32_t s = 0; s + 1 < p->stages; s++) {
        rc = ol_proc_pipe(fds);
        if (rc != 0) {
            return rc;
        }
        p->inter[(int32_t)s * 2 + 0] = fds[0];
        p->inter[(int32_t)s * 2 + 1] = fds[1];
    }
    return 0;
}

int32_t ol_proc_submit(void *plan)
{
    struct ol_proc_plan *p = plan;
    struct ol_proc_engine *e;
    int32_t rc;

    if (p == NULL) {
        return -EINVAL;
    }
    e = p->engine;
    if (p->submitted) {
        return -EBUSY;
    }
    rc = ol_proc_plan_validate(p);
    if (rc != 0) {
        return rc;
    }
    /* A host that reaps for us would make the wait workers lie. */
    rc = ol_proc_wait_policy_ok();
    if (rc != 0) {
        return rc;
    }
    if (!ol_proc_engine_enter(e)) {
        return -ESHUTDOWN;
    }
    pthread_mutex_lock(&e->mu);
    const int fenced = e->fenced || e->retiring || e->fatal;
    pthread_mutex_unlock(&e->mu);
    if (fenced) {
        ol_proc_engine_leave(e);
        return -ESHUTDOWN;
    }
    /* Every endpoint is reserved here, before the first child can exist. */
    rc = ol_proc_open_endpoints(p);
    if (rc != 0) {
        /* No child exists yet and nothing was published: plain rollback. */
        ol_proc_close_all_parent_ends(p);
        ol_proc_engine_leave(e);
        return rc;
    }
    pthread_mutex_lock(&e->mu);
    if (e->fenced || e->retiring || e->fatal || e->closed) {
        pthread_mutex_unlock(&e->mu);
        ol_proc_close_all_parent_ends(p);
        ol_proc_engine_leave(e);
        return -ESHUTDOWN;
    }
    p->submitted = 1;
    e->live_plans++;
    p->q_next = NULL;
    if (e->lq_tail == NULL) {
        e->lq_head = p;
    } else {
        e->lq_tail->q_next = p;
    }
    e->lq_tail = p;
    p->lq_queued = 1;
    e->lq_count++;
    pthread_cond_signal(&e->launch_cv);
    pthread_mutex_unlock(&e->mu);
    ol_proc_engine_leave(e);
    return 0;
}

/* ------------------------------------------------------------------------- */
/* Endpoints                                                                 */
/* ------------------------------------------------------------------------- */

int32_t ol_proc_take_fd(void *plan, int32_t channel)
{
    struct ol_proc_plan *p = plan;
    struct ol_proc_engine *e;
    int32_t fd;

    if (p == NULL || channel < 0 || channel > 2) {
        return -EINVAL;
    }
    e = p->engine;
    if (!ol_proc_engine_enter(e)) {
        return -ESHUTDOWN;
    }
    pthread_mutex_lock(&e->mu);
    if (!p->submitted) {
        pthread_mutex_unlock(&e->mu);
        ol_proc_engine_leave(e);
        return -EINVAL;
    }
    if (!p->launch_published) {
        pthread_mutex_unlock(&e->mu);
        ol_proc_engine_leave(e);
        return -EBUSY;
    }
    if (!p->launch_ok) {
        /* A failed plan has no endpoints: they were closed before publication. */
        pthread_mutex_unlock(&e->mu);
        ol_proc_engine_leave(e);
        return -EINVAL;
    }
    if (p->fd_taken[channel]) {
        pthread_mutex_unlock(&e->mu);
        ol_proc_engine_leave(e);
        return -EBUSY;
    }
    fd = ol_proc_channel_fd(p, channel);
    if (fd < 0) {
        pthread_mutex_unlock(&e->mu);
        ol_proc_engine_leave(e);
        return -EINVAL;
    }
    p->fd_taken[channel] = 1;
    if (channel == 0) {
        p->stdin_wr = -1;
    } else if (channel == 1) {
        p->stdout_rd = -1;
    } else {
        p->stderr_rd = -1;
    }
    pthread_mutex_unlock(&e->mu);
    /*
     * The parent side becomes non-blocking before handover, as every other
     * native endpoint contract requires. A pipe's read end and write end are
     * separate open file descriptions, so this never changes the child's mode.
     */
    {
        const int flags = fcntl(fd, F_GETFL, 0);

        if (flags < 0 || fcntl(fd, F_SETFL, flags | O_NONBLOCK) != 0) {
            const int error = errno;

            /* The transfer already happened: close instead of handing out a
             * descriptor whose mode contradicts the contract. */
            (void)close(fd);
            ol_proc_engine_leave(e);
            return -error;
        }
    }
    ol_proc_engine_leave(e);
    return fd;
}

/* ------------------------------------------------------------------------- */
/* Managed tool control                                                      */
/* ------------------------------------------------------------------------- */


/* ------------------------------------------------------------------------- */
/* Retirement                                                                */
/* ------------------------------------------------------------------------- */

/*
 * Called with engine->mu held. A submitted plan retires once its launch record
 * was taken and each started child published and had taken exactly one terminal
 * fact. The wait worker clears `bound` before publishing the terminal record,
 * so this observation is final: no later record can arrive for the plan.
 */
static void ol_proc_maybe_retire_locked(struct ol_proc_engine *e, struct ol_proc_plan *p)
{
    if (p->destroyed || !p->submitted || !p->launch_published || !p->launch_consumed ||
        p->ev_count != 0 || p->held_count != 0 || p->facts_terminal < p->launch_index) {
        return;
    }
    /*
     * Endpoints are never closed here: they belong to the managed layer until
     * it takes them or frees the plan. Their data stays readable after the
     * child exited, which is exactly the post-exit output a pipeline delivers.
     * A failed launch has no takable endpoint, so its parent writes/reads are
     * already gone; retirement only accounts for the records.
     */
    p->destroyed = 1;
    e->live_plans--;
    ol_proc_release_slots_from_locked(e, p, 0);
    pthread_cond_broadcast(&e->cv);
    pthread_cond_broadcast(&e->launch_cv);
}

int32_t ol_proc_plan_free(void *plan)
{
    struct ol_proc_plan *p = plan;
    struct ol_proc_engine *e;

    if (p == NULL) {
        return 0;
    }
    e = p->engine;
    if (!ol_proc_engine_enter(e)) {
        return -EINVAL;
    }
    pthread_mutex_lock(&e->mu);
    if (p->submitted && !p->destroyed) {
        pthread_mutex_unlock(&e->mu);
        ol_proc_engine_leave(e);
        return -EBUSY;
    }
    p->destroyed = 1;
    /*
     * Unclaimed credits are returned here; claimed ones are returned only by
     * their reapers. Launch bytes usually retired at launch classification, so
     * this is a no-op for a submitted plan and the release for a rollback. Any
     * record reservation the plan never turned into a take (an unsubmitted or
     * rolled-back plan, or a fact that could not be produced) retires with the
     * handle, so the aggregate record budget cannot leak.
     */
    ol_proc_release_records_locked(e, p, p->records_outstanding);
    ol_proc_release_slots_from_locked(e, p, 0);
    ol_proc_release_launch_bytes_locked(e, p);
    /* Keep open_plans charged until even the untaken descriptors are gone. */
    pthread_mutex_unlock(&e->mu);
    ol_proc_close_all_parent_ends(p);
    ol_proc_plan_free_storage(p);
    pthread_mutex_lock(&e->mu);
    e->open_plans--;
    e->refs--;
    if (e->retiring && e->open_plans == 0) {
        pthread_cond_broadcast(&e->cv);
    }
    pthread_mutex_unlock(&e->mu);
    return 0;
}

/* ------------------------------------------------------------------------- */
/* Admission fence and exit handshake                                        */
/* ------------------------------------------------------------------------- */

void ol_proc_stop_admission(void *engine)
{
    struct ol_proc_engine *e = engine;

    if (e == NULL) {
        return;
    }
    pthread_mutex_lock(&e->mu);
    e->fenced = 1;
    pthread_cond_broadcast(&e->cv);
    pthread_cond_broadcast(&e->launch_cv);
    pthread_mutex_unlock(&e->mu);
}

void ol_proc_end_dispatch(void *engine)
{
    struct ol_proc_engine *e = engine;

    if (e == NULL) {
        return;
    }
    pthread_mutex_lock(&e->mu);
    e->dispatch_ending = 1;
    ol_proc_signal_locked(e);
    if (e->notify_fd >= 0) {
        /* Releases a managed reader blocked on this socket. */
        (void)shutdown(e->notify_fd, SHUT_WR);
    }
    pthread_mutex_unlock(&e->mu);
}

void *ol_proc_request_shutdown(void *engine)
{
    struct ol_proc_engine *e = engine;
    void *exit_control = NULL;

    if (e == NULL) {
        return NULL;
    }
    pthread_mutex_lock(&e->mu);
    e->fenced = 1;
    if (!e->retiring) {
        e->retiring = 1;
        ol_proc_signal_locked(e);
        if (e->notify_fd >= 0) {
            (void)shutdown(e->notify_fd, SHUT_WR);
        }
        pthread_cond_broadcast(&e->cv);
        pthread_cond_broadcast(&e->launch_cv);
    }
    exit_control = e->exit;
    pthread_mutex_unlock(&e->mu);
    return exit_control;
}

int32_t ol_proc_exit_outcome(void *confirmation)
{
    struct ol_proc_exit_state *state = confirmation;

    if (state == NULL) {
        return -EINVAL;
    }
    return atomic_load_explicit(&state->join_outcome, memory_order_acquire);
}

int32_t ol_proc_ack_exit(void *engine)
{
    struct ol_proc_engine *e = engine;
    int32_t rc = 0;

    if (e == NULL) {
        return -EINVAL;
    }
    pthread_mutex_lock(&e->mu);
    /* This call is not an in-flight reference, so `refs` must be zero. */
    if (e->stage != OL_PROC_JOINED || e->exit_acked || e->rq_head != NULL ||
        e->live_plans != 0 || e->open_plans != 0 || e->refs != 0) {
        rc = -EBUSY;
    } else {
        e->exit_acked = 1;
        pthread_cond_broadcast(&e->cv);
    }
    pthread_mutex_unlock(&e->mu);
    return rc;
}

int32_t ol_proc_destroyable(void *engine)
{
    struct ol_proc_engine *e = engine;
    int32_t ready;

    if (e == NULL) {
        return 0;
    }
    pthread_mutex_lock(&e->mu);
    ready = e->stage >= OL_PROC_DESTROYABLE && e->refs == 0;
    pthread_mutex_unlock(&e->mu);
    return ready;
}

/* Stops the engine's worker threads and joins all of them. */
static int ol_proc_stop_threads(struct ol_proc_engine *e)
{
    int32_t slot_count;
    int err = 0;

    pthread_mutex_lock(&e->mu);
    e->retiring = 1;
    ol_proc_signal_locked(e);
    slot_count = e->slot_count;
    pthread_cond_broadcast(&e->cv);
    pthread_cond_broadcast(&e->launch_cv);
    pthread_mutex_unlock(&e->mu);

    if (e->launch_started) {
        const int rc = pthread_join(e->launch_thread, NULL);
        if (rc != 0) {
            err = -rc;
        }
    }
    if (e->notify_started) {
        const int rc = pthread_join(e->notify_thread, NULL);
        if (rc != 0) {
            err = -rc;
        }
    }
    for (int32_t i = 0; i < slot_count; i++) {
        struct ol_proc_slot *s = &e->slots[i];

        pthread_mutex_lock(&s->mu);
        s->retire = 1;
        pthread_cond_signal(&s->cv);
        pthread_mutex_unlock(&s->mu);
    }
    for (int32_t i = 0; i < slot_count; i++) {
        struct ol_proc_slot *s = &e->slots[i];

        if (!s->started) {
            continue;
        }
        const int rc = pthread_join(s->worker, NULL);

        if (rc != 0 && err == 0) {
            err = -rc;
        }
        s->started = 0;
    }
    return err;
}

/*
 * Startup rollback for a never-published engine. Only one thread may join a
 * given thread, so when the manager exists it is the one that runs the joins
 * (it does so on its own shutdown path); this function only releases its ack
 * wait and joins it. Without a manager every started thread is joined here.
 */
static void ol_proc_rollback_threads(struct ol_proc_engine *e)
{
    pthread_mutex_lock(&e->mu);
    e->retiring = 1;
    e->exit_acked = 1;
    ol_proc_signal_locked(e);
    pthread_cond_broadcast(&e->cv);
    pthread_cond_broadcast(&e->launch_cv);
    pthread_mutex_unlock(&e->mu);

    if (e->manager_started) {
        (void)pthread_join(e->manager_thread, NULL);
        e->manager_started = 0;
    } else {
        (void)ol_proc_stop_threads(e);
    }
}

/* Native manager: QUIESCENT -> JOINED -> (ack) -> DESTROYABLE. */
static void *ol_proc_manager_main(void *arg)
{
    struct ol_proc_engine *e = arg;
    int err;

    pthread_mutex_lock(&e->mu);
    for (;;) {
        /*
         * Accepted work is finished only when nothing is queued, no submitted
         * plan is live and every allocated plan was freed by its caller, so the
         * manager never outlives a plan that still points at this engine.
         */
        if (e->retiring && e->lq_head == NULL && e->rq_head == NULL && e->live_plans == 0 &&
            e->open_plans == 0) {
            break;
        }
        pthread_cond_wait(&e->cv, &e->mu);
    }
    e->stage = OL_PROC_QUIESCENT;
    pthread_mutex_unlock(&e->mu);

    err = ol_proc_stop_threads(e);

    pthread_mutex_lock(&e->mu);
    if (err == 0) {
        e->stage = OL_PROC_JOINED;
    }
    atomic_store_explicit(&e->exit->join_outcome, err == 0 ? 1 : err, memory_order_release);
    if (err == 0) {
        while (!e->exit_acked) {
            pthread_cond_wait(&e->cv, &e->mu);
        }
        free(e->exit);
        e->exit = NULL;
        e->stage = OL_PROC_DESTROYABLE;
    }
    pthread_cond_broadcast(&e->cv);
    pthread_mutex_unlock(&e->mu);
    return NULL;
}

/* ------------------------------------------------------------------------- */
/* Notification thread (shared loopback bridge)                              */
/* ------------------------------------------------------------------------- */

/* Latches the first channel failure; the queue stays intact. */
static void ol_proc_break_notify_locked(struct ol_proc_engine *e, int error)
{
    if (e->notify_error != 0) {
        return;
    }
    e->notify_error = error;
    e->fatal = 1;
    /* No retry storm: this wake is not going to be delivered. */
    e->wake_delivered = e->armed;
    if (e->notify_fd >= 0) {
        /* Also releases a poll() waiting for POLLOUT. */
        (void)shutdown(e->notify_fd, SHUT_RDWR);
    }
    pthread_cond_broadcast(&e->cv);
}

static int ol_proc_wake_send(int fd)
{
    const uint8_t byte = 1;

    for (;;) {
        const ssize_t n = send(fd, &byte, 1, MSG_NOSIGNAL | MSG_DONTWAIT);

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
            /* Deferred, not failed: the pending bit still asks for a wake. */
            return -EAGAIN;
        }
        return -errno;
    }
}

static void *ol_proc_notify_main(void *arg)
{
    struct ol_proc_engine *e = arg;
    int listener;
    int client;

    pthread_mutex_lock(&e->mu);
    listener = e->listener_fd;
    pthread_mutex_unlock(&e->mu);
    client = ol_notify_authenticate(listener, e->wake_pipe[0], e->token, NULL, NULL);
    if (client < 0) {
        pthread_mutex_lock(&e->mu);
        e->listener_fd = -1;
        /* A shutdown that abandoned the handshake is not a channel fault. */
        if (!e->retiring && !e->dispatch_ending) {
            ol_proc_break_notify_locked(e, -client);
        }
        pthread_mutex_unlock(&e->mu);
        if (listener >= 0) {
            (void)close(listener);
        }
        return NULL;
    }
    pthread_mutex_lock(&e->mu);
    e->notify_fd = client;
    e->listener_fd = -1;
    pthread_cond_broadcast(&e->cv);
    pthread_mutex_unlock(&e->mu);
    if (listener >= 0) {
        (void)close(listener);
    }

    for (;;) {
        pthread_mutex_lock(&e->mu);
        const int ended = e->retiring || e->dispatch_ending || e->notify_error != 0;
        const int write_hint = e->armed && !e->wake_delivered;
        pthread_mutex_unlock(&e->mu);
        if (ended) {
            break;
        }

        struct pollfd fds[2] = {
            { .fd = e->wake_pipe[0], .events = POLLIN },
            { .fd = client, .events = POLLIN | POLLRDHUP | (write_hint ? POLLOUT : 0) },
        };
        int ready;
        do {
            ready = poll(fds, 2, -1);
        } while (ready < 0 && errno == EINTR);
        const int poll_error = ready < 0 ? errno : 0;
        if (ready > 0 && (fds[0].revents & POLLIN)) {
            uint8_t hints[64];
            while (recv(fds[0].fd, hints, sizeof(hints), MSG_DONTWAIT) > 0) {
                /* The records, not the wake bytes, say what is pending. */
            }
        }

        pthread_mutex_lock(&e->mu);
        if (e->retiring || e->dispatch_ending || e->notify_error != 0) {
            pthread_mutex_unlock(&e->mu);
            break;
        }
        if (poll_error != 0) {
            ol_proc_break_notify_locked(e, poll_error);
        } else if ((fds[0].revents | fds[1].revents) & (POLLERR | POLLHUP | POLLRDHUP | POLLNVAL)) {
            int peer_error = 0;
            socklen_t size = sizeof(peer_error);
            if (getsockopt(client, SOL_SOCKET, SO_ERROR, &peer_error, &size) != 0) {
                peer_error = errno;
            }
            ol_proc_break_notify_locked(e, peer_error == 0 ? EPIPE : peer_error);
        } else if (fds[1].revents & POLLIN) {
            uint8_t unexpected;
            const ssize_t count = recv(client, &unexpected, 1, MSG_DONTWAIT);
            if (count >= 0) {
                ol_proc_break_notify_locked(e, count == 0 ? EPIPE : EPROTO);
            } else if (errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK) {
                ol_proc_break_notify_locked(e, errno);
            }
        } else if ((fds[1].revents & POLLOUT) && e->armed && !e->wake_delivered) {
            const int sent = ol_proc_wake_send(client);
            if (sent == 0) {
                e->wake_delivered = 1;
            } else if (sent != -EAGAIN) {
                ol_proc_break_notify_locked(e, -sent);
            }
        }
        pthread_mutex_unlock(&e->mu);
    }

    pthread_mutex_lock(&e->mu);
    const int fd = e->notify_fd;

    e->notify_fd = -1;
    if (e->listener_fd >= 0) {
        (void)close(e->listener_fd);
        e->listener_fd = -1;
    }
    pthread_cond_broadcast(&e->cv);
    pthread_mutex_unlock(&e->mu);
    if (fd >= 0) {
        (void)shutdown(fd, SHUT_RDWR);
        (void)close(fd);
    }
    return NULL;
}

/* ------------------------------------------------------------------------- */
/* Engine construction and destruction                                       */
/* ------------------------------------------------------------------------- */

int32_t ol_proc_port(void *engine)
{
    struct ol_proc_engine *e = engine;

    return e == NULL ? -1 : e->notify_port;
}

int32_t ol_proc_token(void *engine, int32_t index)
{
    struct ol_proc_engine *e = engine;

    if (e == NULL || index < 0 || index >= OL_TOKEN_BYTES) {
        return -EINVAL;
    }
    return (int32_t)e->token[index];
}

static void ol_proc_slot_destroy(struct ol_proc_slot *s)
{
    pthread_cond_destroy(&s->cv);
    pthread_mutex_destroy(&s->mu);
}

void *ol_proc_new(int32_t max_children, int64_t max_launch_bytes, int32_t *error)
{
    struct ol_proc_engine *e;
    pthread_condattr_t cattr;
    int status = 0;

    if (error != NULL) {
        *error = 0;
    }
    if (max_children < 1 || max_children > OL_PROC_MAX_CHILDREN || max_launch_bytes <= 0) {
        if (error != NULL) {
            *error = -EINVAL;
        }
        return NULL;
    }
    e = calloc(1, sizeof(*e));
    if (e == NULL) {
        if (error != NULL) {
            *error = -ENOMEM;
        }
        return NULL;
    }
    e->max_children = max_children;
    e->plan_cap = ol_proc_plan_cap(max_children);
    e->record_cap = ol_proc_record_cap(max_children);
    e->max_launch_bytes = max_launch_bytes;
    e->listener_fd = -1;
    e->notify_fd = -1;
    e->wake_pipe[0] = -1;
    e->wake_pipe[1] = -1;
    if (pthread_mutex_init(&e->mu, NULL) != 0) {
        free(e);
        if (error != NULL) {
            *error = -ENOMEM;
        }
        return NULL;
    }
    if (pthread_condattr_init(&cattr) != 0) {
        status = ENOMEM;
    } else {
        if (pthread_condattr_setclock(&cattr, CLOCK_MONOTONIC) != 0) {
            status = EINVAL;
        } else {
            status = pthread_cond_init(&e->cv, &cattr);
            if (status == 0) {
                status = pthread_cond_init(&e->launch_cv, &cattr);
                if (status != 0) {
                    pthread_cond_destroy(&e->cv);
                }
            }
        }
        pthread_condattr_destroy(&cattr);
    }
    if (status != 0) {
        pthread_mutex_destroy(&e->mu);
        free(e);
        if (error != NULL) {
            *error = -status;
        }
        return NULL;
    }
    if (socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC | SOCK_NONBLOCK, 0, e->wake_pipe) != 0) {
        status = errno;
    }
    e->slots = status == 0 ? calloc((size_t)max_children, sizeof(*e->slots)) : NULL;
    e->exit = status == 0 ? calloc(1, sizeof(*e->exit)) : NULL;
    if (status == 0 && e->slots != NULL && e->exit != NULL) {
        atomic_init(&e->exit->join_outcome, 0);
        /* slot_count is the fully initialized prefix, including on rollback. */
        e->free_slots = max_children;
        for (int32_t i = 0; i < max_children; i++) {
            struct ol_proc_slot *s = &e->slots[i];

            s->engine = e;
            status = pthread_mutex_init(&s->mu, NULL);
            if (status != 0) {
                break;
            }
            status = pthread_cond_init(&s->cv, NULL);
            if (status != 0) {
                pthread_mutex_destroy(&s->mu);
                break;
            }
            e->slot_count++;
            /* Every slot's wait worker is prestarted with the engine. */
            status = pthread_create(&s->worker, NULL, ol_proc_slot_main, s);
            if (status != 0) {
                break;
            }
            s->started = 1;
        }
    } else if (status == 0) {
        status = ENOMEM;
    }
    if (status == 0) {
        /* The listener is bound and the token generated before this returns. */
        int port = 0;
        const int listener = ol_notify_listener(e->token, &port);

        if (listener < 0) {
            status = -listener;
        } else {
            e->listener_fd = listener;
            e->notify_port = port;
        }
    }
    if (status == 0) {
        status = pthread_create(&e->launch_thread, NULL, ol_proc_launch_main, e);
        if (status == 0) {
            e->launch_started = 1;
            status = pthread_create(&e->notify_thread, NULL, ol_proc_notify_main, e);
            if (status == 0) {
                e->notify_started = 1;
                status = pthread_create(&e->manager_thread, NULL, ol_proc_manager_main, e);
                if (status == 0) {
                    e->manager_started = 1;
                }
            }
        }
    }
    if (status != 0) {
        /*
         * Startup rollback: never published, so no plan can reference this
         * engine. Every thread that actually started is reaped here — an
         * aborted constructor must not leave a launch executor, a notifier
         * still in its handshake, or a wait worker behind.
         */
        if (e->launch_started || e->notify_started || e->manager_started || e->slot_count > 0) {
            ol_proc_rollback_threads(e);
        }
        if (e->listener_fd >= 0) {
            (void)close(e->listener_fd);
        }
        if (e->notify_fd >= 0) {
            (void)close(e->notify_fd);
        }
        if (e->wake_pipe[0] >= 0) {
            (void)close(e->wake_pipe[0]);
        }
        if (e->wake_pipe[1] >= 0) {
            (void)close(e->wake_pipe[1]);
        }
        for (int32_t i = 0; i < e->slot_count; i++) {
            ol_proc_slot_destroy(&e->slots[i]);
        }
        free(e->slots);
        free(e->exit);
        pthread_cond_destroy(&e->launch_cv);
        pthread_cond_destroy(&e->cv);
        pthread_mutex_destroy(&e->mu);
        free(e);
        if (error != NULL) {
            *error = -status;
        }
        return NULL;
    }
    return e;
}

int32_t ol_proc_destroy(void *engine)
{
    struct ol_proc_engine *e = engine;
    int32_t busy;

    if (e == NULL) {
        return 0;
    }
    pthread_mutex_lock(&e->mu);
    busy = e->stage < OL_PROC_DESTROYABLE || e->refs != 0;
    if (!busy && e->closed) {
        pthread_mutex_unlock(&e->mu);
        return 0;
    }
    if (!busy) {
        e->closed = 1;
    }
    pthread_mutex_unlock(&e->mu);
    if (busy) {
        return -EBUSY;
    }
    if (e->manager_started) {
        /* The manager never outlives destroy; joining prevents a leak. */
        if (!pthread_equal(pthread_self(), e->manager_thread)) {
            (void)pthread_join(e->manager_thread, NULL);
        }
        e->manager_started = 0;
    }
    if (e->listener_fd >= 0) {
        (void)close(e->listener_fd);
    }
    if (e->notify_fd >= 0) {
        (void)close(e->notify_fd);
    }
    if (e->wake_pipe[0] >= 0) {
        (void)close(e->wake_pipe[0]);
    }
    if (e->wake_pipe[1] >= 0) {
        (void)close(e->wake_pipe[1]);
    }
    for (int32_t i = 0; i < e->slot_count; i++) {
        ol_proc_slot_destroy(&e->slots[i]);
    }
    free(e->slots);
    free(e->exit);
    pthread_cond_destroy(&e->launch_cv);
    pthread_cond_destroy(&e->cv);
    pthread_mutex_destroy(&e->mu);
    free(e);
    return 0;
}


