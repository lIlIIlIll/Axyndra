#ifndef OROS_OL_PROCESS_WAIT_H
#define OROS_OL_PROCESS_WAIT_H

/*
 * Observes and reaps exactly this slot's PID. waitid(WNOWAIT) leaves the child
 * reapable so the exit value is published before the reaping wait; the reap is
 * the second, separate step.
 */
static void ol_proc_wait_child(struct ol_proc_slot *s, struct ol_proc_plan *p, pid_t pid,
                               int32_t index)
{
    siginfo_t info;
    int rc;

    memset(&info, 0, sizeof(info));
    for (;;) {
        rc = waitid(P_PID, (id_t)pid, &info, WEXITED | WNOWAIT);
        if (rc == 0 || errno != EINTR) {
            break;
        }
    }
    if (rc != 0) {
        /*
         * ECHILD (or any other refusal) means this PID is no longer ours to
         * reap. It is an owned failure, never a reaped child: the slot is
         * poisoned, its credit is not returned and it is never reused.
         */
        const int error = errno;
        pthread_mutex_lock(&s->engine->mu);
        ol_proc_tool_lost_locked(&p->tool);
        pthread_cond_broadcast(&s->engine->cv);
        pthread_mutex_unlock(&s->engine->mu);
        ol_proc_slot_finish(s, p, pid, index, OL_PROC_WAIT_FAILURE, (int64_t)error, 0);
        return;
    }
    const int signalled = info.si_code == CLD_KILLED || info.si_code == CLD_DUMPED;
    if (info.si_pid != pid || (!signalled && info.si_code != CLD_EXITED)) {
        pthread_mutex_lock(&s->engine->mu);
        ol_proc_tool_lost_locked(&p->tool);
        pthread_cond_broadcast(&s->engine->cv);
        pthread_mutex_unlock(&s->engine->mu);
        ol_proc_slot_finish(s, p, pid, index, OL_PROC_WAIT_FAILURE, EPROTO, 0);
        return;
    }
    const int kind = signalled ? OL_PROC_SIGNALLED : OL_PROC_EXITED;
    /* Exit is sealed as soon as waitid observed it; the reap is separate and
     * the PID credit stays charged until it actually succeeds. */
    pthread_mutex_lock(&s->engine->mu);
    ol_proc_emit_locked(s->engine, p, kind, index, (int64_t)info.si_status);
    while (ol_proc_tool_managed(&p->tool) && !ol_proc_tool_released(&p->tool)) {
        pthread_cond_wait(&s->engine->cv, &s->engine->mu);
    }
    pthread_mutex_unlock(&s->engine->mu);
    for (;;) {
        int status;
        if (waitpid(pid, &status, 0) == pid) {
            if (ol_proc_tool_managed(&p->tool)) {
                ol_proc_tool_probe_event(4);
            }
            ol_proc_slot_finish(s, p, pid, index, OL_PROC_REAPED, 0, 1);
            return;
        }
        if (errno != EINTR) {
            ol_proc_slot_finish(s, p, pid, index, OL_PROC_WAIT_FAILURE, (int64_t)errno, 1);
            return;
        }
    }
}

#endif
