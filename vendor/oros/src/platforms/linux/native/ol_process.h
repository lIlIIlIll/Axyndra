#ifndef OROS_OL_PROCESS_H
#define OROS_OL_PROCESS_H

#include <stdint.h>

/* All status returns are negative errno or nonnegative results. The ABI is
 * private to the Linux adapter; C never owns a managed pointer or callback. */
void *ol_proc_new(int32_t max_children, int64_t max_launch_bytes, int32_t *error);
int32_t ol_proc_port(void *engine);
int32_t ol_proc_token(void *engine, int32_t index);

/*
 * Exact launch-byte charge for one plan, as a pure function so a caller can
 * size its own budget without duplicating this arithmetic:
 *
 *   vector_bytes + stages * sizeof(stage record)
 *                 + (vector_entries + 2 * stages) * sizeof(char *)
 *
 * `vector_entries` is SUM(argc + envc) over all stages: every argv/envp entry,
 * including each stage's argv[0], but neither executable path nor a NULL
 * terminator. The result counts the copied strings (with an added NUL per
 * declared entry), the per-stage records, and one pointer slot per entry plus
 * one per argv/envp terminator of each stage. Every product and sum is checked:
 * a negative argument yields -EINVAL and an exact value that does not fit in
 * int64_t yields -E2BIG, both distinct from a valid non-negative charge.
 */
int64_t ol_proc_launch_bytes(int32_t stages, int64_t vector_bytes, int64_t vector_entries);

/*
 * Reserves the entire pipeline in one admission decision, before any heap
 * allocation or system call: PID slots, an open plan handle, the plan's whole
 * event-record store, and exactly ol_proc_launch_bytes() of launch bytes.
 *
 * `vector_bytes` counts an added NUL per declared string, including each path
 * and argv[0]; `vector_entries` is the plan's total SUM(argc + envc). One
 * pointer block of `vector_entries + 2 * stages` slots is reserved here, and
 * each ol_proc_stage_prepare() slices it, so a plan allocates no per-stage
 * vector and cannot half-succeed while preparing.
 *
 * Closed numeric bounds, fixed multiples of the engine's `max_children` (mc):
 *   - child slots and PIDs        mc          one credit per running child
 *   - open plan handles           2 * mc      a live generation plus a reaped
 *                                             generation whose records await
 *                                             dispatch
 *   - original event records      6 * mc      two generations of at most
 *                                             2 * mc child facts plus mc launch
 *                                             records
 * A refusal creates no descriptor and no child:
 *   -EAGAIN  bounded capacity is full (slots, records or launch bytes held by
 *            other plans) and would succeed later
 *   -E2BIG   this single plan can never fit (stages > mc, record store, or the
 *            exact launch-byte charge)
 *   -EINVAL  malformed request; -ESHUTDOWN engine fenced; -ENOMEM allocation.
 * Allocation refusal is not quota refusal: no charge survives any failure.
 */
void *ol_proc_plan_new(void *engine, int64_t key, int32_t stages, int64_t vector_bytes,
                       int64_t vector_entries, int32_t *error);
/*
 * Slices the plan's reserved pointer block for one stage, in stage order.
 * argc must be at least 1 (argv[0] is explicit) and envc at least 0. Every
 * entry costs one reserved pointer slot and one byte of the arena (its NUL), so
 * a declaration that would exceed the plan's remaining entries, pointer slots
 * or arena bytes is refused with -E2BIG, a repeated stage with -EBUSY, and an
 * out-of-order or malformed request with -EINVAL, all without changing plan
 * state. The block is calloc'd, so both vectors are already NULL-terminated.
 */
int32_t ol_proc_stage_prepare(void *plan, int32_t stage, int32_t argc, int32_t envc);

enum ol_proc_field {
    OL_PROC_PATH = 1,
    OL_PROC_ARGUMENT = 2, /* argv[0] is index zero */
    OL_PROC_ENVIRONMENT = 3 /* already encoded as NAME=VALUE */
};
int32_t ol_proc_stage_set(void *plan, int32_t stage, int32_t field, int32_t index,
                          const uint8_t *bytes, int64_t size);
int32_t ol_proc_submit(void *plan);

/* Managed single-stage process control. ol_proc_tool_enable() arms one stage
 * before submit (0, or -EINVAL/-EBUSY/-ESHUTDOWN). ol_proc_tool_signal()
 * sends TERM (force 0) or KILL (force 1) at most once to that supervised
 * process group; it returns 0, -ESRCH from the real syscall, or -EINVAL/-EPERM
 * when no bound authority exists. ol_proc_tool_release() is idempotent, wakes
 * the reap gate and returns 0, -EBUSY while a claimed launch is unresolved,
 * -EINVAL if unmanaged or -ESHUTDOWN. ol_proc_tool_cancel_launch() seals an
 * unclaimed launch (0) so a later claim cannot spawn; a claimed launch keeps
 * its real result. */
int32_t ol_proc_tool_enable(void *plan);
int32_t ol_proc_tool_signal(void *plan, int32_t force);
int32_t ol_proc_tool_release(void *plan);
int32_t ol_proc_tool_cancel_launch(void *plan);

/* LAUNCH `detail` is 0 on success, a positive errno when a claimed stage failed
 * to start, and exactly -ECANCELED when a stop refused a stage before its claim
 * (that stage and every later one started nothing). `index` is the number of
 * successfully started children in every case, so on success it equals the
 * stage count. EXIT/SIGNAL detail is the actual value; WAIT_FAILURE is distinct
 * from REAPED and carries errno. */
enum ol_proc_event {
    OL_PROC_LAUNCH = 1,
    OL_PROC_EXITED = 2,
    OL_PROC_SIGNALLED = 3,
    OL_PROC_REAPED = 4,
    OL_PROC_WAIT_FAILURE = 5
};
/* Returns 1 and {key, kind, stage, detail}, or 0 and disarms only after a
 * genuinely empty queue observation. The copied scalar record is consumed and
 * its admission reservation is returned, so a reaped generation becomes free
 * for a new one only after its records were actually taken. */
int32_t ol_proc_take(void *engine, int64_t record[4]);
/* Returns and consumes the original negative notification errno; 0 if none. */
int32_t ol_proc_take_fault(void *engine);

/* Once LAUNCH succeeds: transfers a parent endpoint exactly once (0 stdin,
 * 1 final stdout, 2 merged stderr) with its parent side already non-blocking.
 * A failed plan has no endpoints to take. Endpoints nobody claimed survive the
 * children's exit and reap, so post-exit output is still readable until the
 * plan is freed. */
int32_t ol_proc_take_fd(void *plan, int32_t channel);
/* Also rolls back a prepared but unsubmitted plan and closes unclaimed ends.
 * A submitted plan remains owned until all its launch/exit/reap events retire;
 * after the last one is taken this closes the unclaimed endpoints and returns
 * the reserved child slots. */
int32_t ol_proc_plan_free(void *plan);

/* Fences admission. Accepted work still launches/reaps, and the adapter keeps
 * draining its original events before ending dispatch and requesting join. */
void ol_proc_stop_admission(void *engine);
void ol_proc_end_dispatch(void *engine);
void *ol_proc_request_shutdown(void *engine);
int32_t ol_proc_exit_outcome(void *confirmation); /* 0 pending, 1 joined, -errno */
int32_t ol_proc_ack_exit(void *engine);
int32_t ol_proc_destroyable(void *engine);
int32_t ol_proc_destroy(void *engine);

#ifdef OL_TEST_PROBES
/*
 * Qualification-only counters (instrumented archive; never shipped). They are
 * monotone for the whole process and advance immediately before the actual
 * system call:
 *   pipe_calls   one per pipeline data `pipe2` (never the notification bridge)
 *   spawn_calls  one per `posix_spawn` attempt
 * A rejected admission that performs no process call leaves both unchanged.
 */
int64_t ol_test_proc_pipe_calls(void);
int64_t ol_test_proc_spawn_calls(void);
int32_t ol_test_proc_free_pids(void *engine);
int32_t ol_test_proc_launch_addresses(void *plan, uintptr_t addresses[3]);
int32_t ol_test_proc_wait_wake_error(void *engine);
#endif

#endif
