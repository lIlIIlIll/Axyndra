#ifndef OROS_OL_PROCESS_TOOL_H
#define OROS_OL_PROCESS_TOOL_H

#include <errno.h>
#include <signal.h>
#include <stdint.h>
#include <sys/types.h>


#ifdef OL_TEST_PROBES
/* Optional qualification hook; other probe executables need not define it. */
extern void ol_test_tool_event(int event) __attribute__((weak));

static inline void ol_proc_tool_probe_event(int event)
{
    if (ol_test_tool_event != NULL) {
        ol_test_tool_event(event);
    }
}
#else
static inline void ol_proc_tool_probe_event(int event)
{
    (void)event;
}
#endif

static inline int ol_proc_tool_managed(const struct ol_proc_tool_control *c)
{
    return c->state != OL_TOOL_DISABLED;
}

static inline int ol_proc_tool_released(const struct ol_proc_tool_control *c)
{
    return c->state == OL_TOOL_RELEASED;
}

/* Returns 0 when this single stage may be spawned, or -ECANCELED. */
static inline int ol_proc_tool_claim_locked(struct ol_proc_tool_control *c)
{
    if (!ol_proc_tool_managed(c) || c->state != OL_TOOL_ARMED || c->lost ||
        c->launch_sealed || c->launch_claimed) {
        return -ECANCELED;
    }
    c->launch_claimed = 1;
    return 0;
}

static inline void ol_proc_tool_bind_locked(struct ol_proc_tool_control *c, pid_t pid)
{
    if (!ol_proc_tool_managed(c)) {
        return;
    }
    c->pid = pid;
    if (c->state == OL_TOOL_ARMED) {
        c->state = OL_TOOL_BOUND;
    }
}

/*
 * Withdraws a launch that has not been claimed. A claimed launch is already
 * executing posix_spawn, so its real result owns the outcome instead.
 */
static inline void ol_proc_tool_cancel_locked(struct ol_proc_tool_control *c)
{
    if (ol_proc_tool_managed(c) && !c->launch_claimed) {
        c->launch_sealed = 1;
    }
}

static inline void ol_proc_tool_lost_locked(struct ol_proc_tool_control *c)
{
    if (ol_proc_tool_managed(c)) {
        c->lost = 1;
    }
}

/*
 * Transitions to Released. Returns 1 only for the first successful release of
 * a managed generation; the caller bypasses the launch-in-progress check only
 * when the launch conclusively failed without a child.
 */
static inline int ol_proc_tool_release_transition_locked(struct ol_proc_tool_control *c)
{
    if (!ol_proc_tool_managed(c) || c->state == OL_TOOL_RELEASED) {
        return 0;
    }
    c->state = OL_TOOL_RELEASED;
    c->launch_sealed = 1;
    ol_proc_tool_probe_event(3);
    return 1;
}

static inline int ol_proc_tool_fail_launch_locked(struct ol_proc_tool_control *c)
{
    return ol_proc_tool_release_transition_locked(c);
}

/*
 * Sends TERM (force == 0) or KILL (force == 1) to this generation's process
 * group. Called with the engine mutex held, so eligibility, the in-flight
 * syscall and release/wait arbitration cannot interleave. A duplicate request
 * performs no second syscall. Only a real successful signal reaches the probe.
 */
static inline int ol_proc_tool_signal_locked(struct ol_proc_tool_control *c, int32_t force)
{
    const int32_t sent = force ? c->kill_sent : c->term_sent;
    int sig;
    int rc;

    if (force != 0 && force != 1) {
        return -EINVAL;
    }
    if (!ol_proc_tool_managed(c) || c->state != OL_TOOL_BOUND || c->lost ||
        c->state == OL_TOOL_RELEASED || c->pid <= 0) {
        return -EPERM;
    }
    if (sent) {
        return 0;
    }
    sig = force ? SIGKILL : SIGTERM;
    for (;;) {
        if (kill(-c->pid, sig) == 0) {
            rc = 0;
            break;
        }
        if (errno == EINTR) {
            continue;
        }
        rc = -errno;
        break;
    }
    if (force) {
        c->kill_sent = 1;
    } else {
        c->term_sent = 1;
    }
    if (rc == 0) {
        ol_proc_tool_probe_event(force ? 2 : 1);
    }
    return rc;
}

int32_t ol_proc_tool_enable(void *plan)
{
    struct ol_proc_plan *p = plan;
    struct ol_proc_engine *e;
    int32_t rc = 0;

    if (p == NULL) {
        return -EINVAL;
    }
    e = p->engine;
    if (!ol_proc_engine_enter(e)) {
        return -ESHUTDOWN;
    }
    pthread_mutex_lock(&e->mu);
    if (p->destroyed || p->submitted) {
        rc = -EBUSY;
    } else if (p->stages != 1 || ol_proc_tool_managed(&p->tool)) {
        rc = -EINVAL;
    } else {
        p->tool.state = OL_TOOL_ARMED;
    }
    pthread_mutex_unlock(&e->mu);
    ol_proc_engine_leave(e);
    return rc;
}

int32_t ol_proc_tool_signal(void *plan, int32_t force)
{
    struct ol_proc_plan *p = plan;
    struct ol_proc_engine *e;
    int32_t rc;

    if (p == NULL || (force != 0 && force != 1)) {
        return -EINVAL;
    }
    e = p->engine;
    if (!ol_proc_engine_enter(e)) {
        return -ESHUTDOWN;
    }
    pthread_mutex_lock(&e->mu);
    if (!ol_proc_tool_managed(&p->tool)) {
        rc = -EINVAL;
    } else if (p->destroyed) {
        rc = -ESHUTDOWN;
    } else {
        rc = ol_proc_tool_signal_locked(&p->tool, force);
    }
    pthread_mutex_unlock(&e->mu);
    ol_proc_engine_leave(e);
    return rc;
}

int32_t ol_proc_tool_release(void *plan)
{
    struct ol_proc_plan *p = plan;
    struct ol_proc_engine *e;
    int32_t rc = 0;

    if (p == NULL) {
        return -EINVAL;
    }
    e = p->engine;
    if (!ol_proc_engine_enter(e)) {
        return -ESHUTDOWN;
    }
    pthread_mutex_lock(&e->mu);
    if (!ol_proc_tool_managed(&p->tool)) {
        rc = -EINVAL;
    } else if (p->tool.launch_claimed) {
        rc = -EBUSY;
    } else {
        (void)ol_proc_tool_release_transition_locked(&p->tool);
        pthread_cond_broadcast(&e->cv);
    }
    pthread_mutex_unlock(&e->mu);
    ol_proc_engine_leave(e);
    return rc;
}

int32_t ol_proc_tool_cancel_launch(void *plan)
{
    struct ol_proc_plan *p = plan;
    struct ol_proc_engine *e;

    if (p == NULL) {
        return -EINVAL;
    }
    e = p->engine;
    if (!ol_proc_engine_enter(e)) {
        return -ESHUTDOWN;
    }
    pthread_mutex_lock(&e->mu);
    if (ol_proc_tool_managed(&p->tool)) {
        ol_proc_tool_cancel_locked(&p->tool);
        ol_proc_tool_probe_event(7);
    }
    pthread_mutex_unlock(&e->mu);
    ol_proc_engine_leave(e);
    return 0;
}

/*
 * Child signal state: SIGPIPE and SIGCHLD are unblocked and reset to their
 * default dispositions, so a pipeline stage sees normal pipe semantics even if
 * the host blocked them before spawning.
 */
static int ol_proc_spawn_attr(posix_spawnattr_t *attr, int supervised)
{
    sigset_t mask;
    sigset_t def;
    int rc;

    rc = posix_spawnattr_init(attr);
    if (rc != 0) {
        return rc;
    }
    rc = pthread_sigmask(SIG_SETMASK, NULL, &mask);
    if (rc != 0) {
        (void)posix_spawnattr_destroy(attr);
        return rc;
    }
    (void)sigdelset(&mask, SIGPIPE);
    (void)sigdelset(&mask, SIGCHLD);
    sigemptyset(&def);
    (void)sigaddset(&def, SIGPIPE);
    (void)sigaddset(&def, SIGCHLD);
    rc = posix_spawnattr_setsigmask(attr, &mask);
    if (rc == 0) {
        rc = posix_spawnattr_setsigdefault(attr, &def);
    }
    if (rc == 0) {
        rc = posix_spawnattr_setflags(attr, POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF |
                                          (supervised ? POSIX_SPAWN_SETPGROUP : 0));
    }
    if (rc == 0 && supervised) {
        rc = posix_spawnattr_setpgroup(attr, 0);
    }
    if (rc != 0) {
        (void)posix_spawnattr_destroy(attr);
        return rc;
    }
    return 0;
}

#endif
