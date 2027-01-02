#ifndef OROS_LINUX_OL_STREAM_NOTIFY_H
#define OROS_LINUX_OL_STREAM_NOTIFY_H

/* Private to ol_stream.c. The command and completion channels share the
 * first fault. Never close a descriptor still owned by the poll thread. */
static void ol_sengine_break_notify_locked(struct ol_stream_engine *e, int error)
{
    if (e->exit->notify_error) {
        return;
    }
    e->exit->notify_error = error;
    ol_strace(3, "notification broken errno=%d", error);
    if (e->wake_pipe[0] >= 0) {
        (void)shutdown(e->wake_pipe[0], SHUT_RD);
    }
    if (e->notify_fd >= 0) {
        /* A hard send need not wake the dispatcher parked in TcpSocket.read. */
        (void)shutdown(e->notify_fd, SHUT_RDWR);
    }
    pthread_cond_broadcast(&e->cv);
}

/* e->mu protects the pending bit and prevents simultaneous writes. */
static int ol_sengine_send_completion_locked(struct ol_stream_engine *e)
{
    const uint8_t wake = 1;
    const ssize_t n = send(e->notify_fd, &wake, 1, MSG_DONTWAIT | MSG_NOSIGNAL);
    if (n == 1) {
        e->completion_pending = 0;
#ifdef OL_TEST_PROBES
        ol_strace(3, "completion wake sent records=%d", e->done_count);
#endif
        return 0;
    }
    const int error = n == 0 ? EPIPE : errno;
    if (error == EAGAIN || error == EINTR) {
#ifdef OL_TEST_PROBES
        ol_strace(3, "completion wake deferred errno=%d records=%d", error, e->done_count);
#endif
    } else {
        ol_sengine_break_notify_locked(e, error);
    }
    return -error;
}

/* Queue insertion and the dispatcher's empty observation share e->mu.
 * Try once on the arm edge. EAGAIN/EINTR keep pending for POLLOUT. */
static void ol_sengine_arm_completion_locked(struct ol_stream_engine *e, const struct ol_sreq *r)
{
    if (e->notify_fd < 0 || e->exit->notify_error || e->completion_armed) {
        return;
    }
    e->completion_armed = 1;
    e->completion_pending = 1;
#ifdef OL_TEST_PROBES
    if (e->probe_hold_completion || r->test_injected) {
        return;
    }
#endif
    if (!e->dispatch_ending && ol_sreq_uses_poll(r) && r->stream->tcp_profile) {
        (void)ol_sengine_send_completion_locked(e);
    }
}

static void ol_sengine_notify_ready(struct ol_stream_engine *e, short events)
{
    pthread_mutex_lock(&e->mu);
    if (e->exit->notify_error || e->dispatch_ending) {
        pthread_mutex_unlock(&e->mu);
        return;
    }
    if (events & (POLLERR | POLLHUP | POLLNVAL)) {
        ol_sengine_break_notify_locked(e, EPIPE);
    } else if (events & POLLIN) {
        uint8_t unexpected;
        const ssize_t n = recv(e->notify_fd, &unexpected, 1, MSG_DONTWAIT);
        if (n >= 0) {
            ol_sengine_break_notify_locked(e, n == 0 ? EPIPE : EPROTO);
        } else if (errno != EAGAIN && errno != EINTR) {
            ol_sengine_break_notify_locked(e, errno);
        }
    }
    if (!e->exit->notify_error && (events & POLLOUT) && e->completion_pending) {
        (void)ol_sengine_send_completion_locked(e);
    }
    pthread_mutex_unlock(&e->mu);
}

#endif
