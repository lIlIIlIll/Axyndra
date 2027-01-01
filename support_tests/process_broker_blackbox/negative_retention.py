#!/usr/bin/env python3
"""Negative and cross-owner black-box cases for persistent process retention.

Every step is a real operator CLI invocation against the packaged candidate.
This file never inserts SQL, never fabricates a Receipt, and never treats a
prerequisite as a pass. Each case states its actual verifiable fact and fails
loudly when that fact cannot be reached.

R0 the core regression: a `persist` daemon survives the origin command exit,
   keeps its real PID, and a *separate* command can observe and address it.
N1 a model-driven ACP prompt emits a genuine Workflow `hub_process start`
   approval; after `allow_once` a real pre-ready process marker and the durable
   `hub_process_service_reserved` row are observed, and only then is the Run
   cancelled through `session/cancel`. The in-flight tool must settle as
   cancelled with no successful parent Receipt and no surviving incarnation.
R1 a start that never commits is not retained (deterministic pre-commit
   failure; no live incarnation may survive).
R2 disabling the plugin generation kills a retained daemon and writes the
   durable `hub_process_service_revoked` row (cross-owner revocation).
R3 once the generation is gone, an identical `send` is refused; the retained
   service confers no mutation authority.
R4 a non-persistent start is never silently retained.

N1 uses the real model path, not a CLI signal: `--fixture` installs its own
deterministic provider, and a *model* tool call is the only packaged surface
that both invokes a Tool and accepts a canonical cancellation mid-flight
(`agent_rpc/src/acp.cj` `session/cancel` -> `ApplicationSession.cancel`).
No SIGTERM and no fabricated launch failure is used as a cancellation witness.
"""

from __future__ import annotations

import argparse
import fcntl
import json
import os
import queue
import sqlite3
import subprocess
import sys
import threading
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
if str(ROOT) not in sys.path:
    sys.path.insert(0, str(ROOT))
from support_tests.minimal_host_contract.check import stored_value
from support_tests.process_broker_blackbox.restart import local_process_provider
from support_tests.process_broker_blackbox.check import (
    BrokerScope, daemon_named, linux_start_identity, require, wait_identity_gone,
    terminate_owned_process,
)

WORKFLOW = "axyndra:workflow"
HUB_PROCESS = "plugin.axyndra:workflow.hub_process"


def state_database(scope: BrokerScope) -> Path:
    runtime_root = Path(scope.paths()["runtimeRoot"])
    return runtime_root.parent.parent / "state.db"


def store_rows(scope: BrokerScope, sql: str, parameters: tuple = ()) -> list:
    """Read-only projection of the canonical Store the product wrote."""
    database = state_database(scope)
    if not database.exists():
        return []
    connection = sqlite3.connect(f"file:{database}?mode=ro", uri=True)
    try:
        return connection.execute(sql, parameters).fetchall()
    finally:
        connection.close()


def committed_child_starts(scope: BrokerScope) -> list:
    """Completed child-start Receipts, with the child id they settled."""
    return store_rows(scope,
        "SELECT r.operation_id, o.normalized_plan FROM operation_receipts r "
        "JOIN operations o ON o.id=r.operation_id "
        "WHERE r.outcome='completed' AND o.normalized_plan LIKE '%host.child.start%'")


def reservations(scope: BrokerScope) -> list:
    return store_rows(scope,
        "SELECT operation_id FROM audit_events "
        "WHERE kind='hub_process_service_reserved'")


def revocations(scope: BrokerScope) -> list:
    return store_rows(scope,
        "SELECT operation_id FROM audit_events "
        "WHERE kind='hub_process_service_revoked'")


def invoke(scope: BrokerScope, label: str, arguments: dict, timeout: float = 20.0):
    """One real public CLI invocation of the selected Workflow process tool."""
    completed = scope.public_command(label, [
        "--approval-mode", "trusted", "tools", "invoke", HUB_PROCESS,
        json.dumps(arguments, separators=(",", ":")),
    ], timeout=timeout)
    return completed


def start_persistent(scope: BrokerScope, name: str, script: str, label: str):
    completed = invoke(scope, label, {
        "op": "start", "name": name, "application": "/bin/bash",
        "args": ["-lc", script], "cwd": ".", "pty": True, "detached": True,
        "ready": {"log": "READY", "timeout": 3}, "restart": "no",
    })
    require(completed.returncode == 0,
            f"{label}: real start failed: {completed.stdout!r} {completed.stderr!r}")
    started = json.loads(completed.stdout)
    daemon = started.get("daemon")
    require(isinstance(daemon, dict), f"{label}: start returned no daemon: {started}")
    return started, daemon


def read_daemon(scope: BrokerScope, name: str, label: str):
    """Observe through the read tool, from a fresh CLI process."""
    completed = scope.public_command(label, [
        "--approval-mode", "trusted", "tools", "invoke",
        "plugin.axyndra:workflow.hub_process_read",
        json.dumps({"op": "ps"}, separators=(",", ":")),
    ])
    require(completed.returncode == 0,
            f"{label}: ps failed: {completed.stdout!r} {completed.stderr!r}")
    return daemon_named(json.loads(completed.stdout), name)


def stop_daemon(scope: BrokerScope, name: str, label: str) -> None:
    stopped = invoke(scope, label, {"op": "stop", "name": name, "timeout": 3})
    require(stopped.returncode == 0, f"{label}: stop failed: {stopped.stdout!r} {stopped.stderr!r}")


def case_retained_survives_origin(scope: BrokerScope) -> None:
    """R0: the reported defect — a persist daemon must outlive its own command."""
    name = "r0-retained"
    started, daemon = start_persistent(
        scope, name,
        "trap 'exit 0' TERM INT; printf 'READY\\n'; "
        "while true; do if IFS= read -r -d $'\\r' line; then "
        "printf 'ECHO:%s\\n' \"$line\"; else sleep 1; fi; done",
        "r0-start")
    scope.daemons.add(name)
    require(daemon.get("state") == "ready" and started.get("readyTimedOut") is False,
            f"R0 start was not ready: {started}")
    pid = daemon.get("pid")
    identity = daemon.get("startIdentity")
    require(isinstance(pid, int) and pid > 0 and isinstance(identity, str) and identity,
            f"R0 no real incarnation identity: {daemon}")

    # The start command has already exited. A separate process must observe the
    # same live incarnation, which is exactly what the defect destroyed.
    require(linux_start_identity(pid) == identity,
            f"R0 the daemon died with its originating command: pid={pid}")
    listed = read_daemon(scope, name, "r0-ps")
    require(listed.get("state") == "ready" and listed.get("pid") == pid,
            f"R0 a later command cannot observe the retained daemon: {listed}")
    require(listed.get("startIdentity") == identity,
            f"R0 retained daemon identity changed: {listed}")

    # Cross-command authority: send from yet another command, then read text.
    sent = invoke(scope, "r0-send", {"op": "send", "name": name, "text": "r0-hello"})
    require(sent.returncode == 0, f"R0 send failed: {sent.stdout!r} {sent.stderr!r}")
    logged = scope.public_command("r0-logs", [
        "--approval-mode", "trusted", "tools", "invoke",
        "plugin.axyndra:workflow.hub_process_read",
        json.dumps({"op": "logs", "name": name, "cursor": 0, "lines": 20},
                   separators=(",", ":")),
    ])
    require(logged.returncode == 0, f"R0 logs failed: {logged.stdout!r}")
    text = json.loads(logged.stdout).get("text", "")
    require("ECHO:r0-hello" in text,
            f"R0 the retained daemon never received real input: {text!r}")

    require(linux_start_identity(pid) == identity,
            "R0 the daemon died after a successful cross-command send")
    stop_daemon(scope, name, "r0-stop")
    require(wait_identity_gone(pid, identity, timeout=10.0),
            f"R0 explicit stop did not terminate the retained daemon: pid={pid}")
    scope.daemons.discard(name)
    print("PASS R0 a persist daemon survives its origin command and stays addressable")


def case_origin_exit_then_model_cancel(scope: BrokerScope) -> None:
    """R0 then N1 in one Broker, with both required plugins configured before R0.

    The witness order is strict:
      1. a real ACP prompt makes the model emit the `hub_process start` call;
      2. the product asks for permission (no execution yet);
      3. `allow_once` executes it;
      4. a real pre-ready process marker AND the durable reservation appear;
      5. only then is the Run cancelled.
    Cancellation is the frontend's own `session/cancel`, never a signal.
    """
    name = "n1-cancel"
    sentinel = scope.workspace / "n1-started"
    if sentinel.exists():
        sentinel.unlink()

    settings = scope.home

    arguments = {
        "op": "start", "name": name, "application": "/bin/sh",
        "args": ["-c", "exec 9>n1-live.lock; flock -x 9 && printf 'N1_STARTED\\n' > n1-started && exec sleep 60"],
        "cwd": ".", "pty": True, "detached": True, "restart": "no",
        "ready": {"log": "N1_SERVICE_READY", "timeout": 30},
    }
    # One proposal. A refused start must terminate this attempt, not make
    # the model issue more calls while the checker waits for approval.
    with local_process_provider(scope, arguments, "The process call returned."):
        # The Broker reads operator settings when it opens the application.
        # Do not install N1's provider into an already-running R0 application.
        case_retained_survives_origin(scope)
        before = set(reservations(scope))

        environment = dict(scope.environment)
        environment["AXYNDRA_HOME"] = str(settings)
        process = subprocess.Popen(
            [str(scope.candidate), "acp", "--cwd", str(scope.workspace)],
            cwd=scope.workspace, env=environment, text=True,
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        frames: list[dict] = []
        pending: queue.Queue[dict] = queue.Queue()

        def reader():
            for line in process.stdout:
                try:
                    frame = json.loads(line)
                except json.JSONDecodeError:
                    continue
                frames.append(frame)
                pending.put(frame)

        thread = threading.Thread(target=reader, daemon=True)
        thread.start()

        def send(*values):
            process.stdin.write("".join(json.dumps(v) + "\n" for v in values))
            process.stdin.flush()

        def wait(predicate, timeout=40.0):
            for previous in frames:
                if predicate(previous):
                    return previous
            end = time.monotonic() + timeout
            while True:
                remaining = end - time.monotonic()
                if remaining <= 0:
                    raise AssertionError(
                        f"N1 timed out; frames={[json.dumps(f)[:400] for f in frames]}")
                try:
                    frame = pending.get(timeout=remaining)
                except queue.Empty:
                    continue
                if frame.get("id") == 3 and "error" in frame:
                    raise AssertionError(f"N1 prompt failed before the expected transition: {frame['error']}")
                if predicate(frame):
                    return frame

        try:
            send(dict(jsonrpc="2.0", id=1, method="initialize", params={"protocolVersion": 1}))
            wait(lambda f: f.get("id") == 1)
            send(dict(jsonrpc="2.0", id=2, method="session/new",
                      params={"cwd": str(scope.workspace), "mcpServers": []}))
            sid = wait(lambda f: f.get("id") == 2)["result"]["sessionId"]

            send(dict(jsonrpc="2.0", id=3, method="session/prompt",
                      params={"sessionId": sid, "prompt": [{"type": "text",
                              "text": "start the persistent process"}]}))
            seen_permissions: set = set()
            while True:
                permission = wait(lambda f: (
                    f.get("method") == "session/request_permission"
                    and f.get("id") not in seen_permissions
                ) or (f.get("id") == 3 and "method" not in f))
                require(permission.get("method") == "session/request_permission",
                        f"N1 prompt ended without a process approval: {permission}")
                seen_permissions.add(permission.get("id"))
                if permission["params"]["toolCall"]["title"] == "host.context.read":
                    send(dict(jsonrpc="2.0", id=permission["id"], result={"outcome": {
                        "outcome": "selected", "optionId": "allow_once"}}))
                    continue
                break
            require(permission["params"]["toolCall"]["title"] == HUB_PROCESS,
                    f"N1 the model did not emit the Workflow process call: {permission}")
            # No execution before the decision.
            require(not sentinel.exists(),
                    "N1 the tool ran before its approval decision")

            send(dict(jsonrpc="2.0", id=permission["id"], result={"outcome": {
                "outcome": "selected", "optionId": "allow_once"}}))

            # Real pre-ready marker: the process physically started.
            deadline = time.monotonic() + 30
            while not sentinel.exists() and time.monotonic() < deadline:
                time.sleep(0.02)
            require(sentinel.exists(),
                    f"N1 the approved daemon never reached the workspace marker; frames="
                    f"{[json.dumps(f)[:300] for f in frames]}")
            lock_path = scope.workspace / "n1-live.lock"
            with lock_path.open("rb") as witness:
                try:
                    fcntl.flock(witness, fcntl.LOCK_EX | fcntl.LOCK_NB)
                except BlockingIOError:
                    pass
                else:
                    raise AssertionError("N1 child no longer held its lock before cancellation")

            # Durable reserved row for this exact service must already exist.
            reserved = sorted(set(reservations(scope)) - before)
            require(len(reserved) == 1, "N1 expected one new durable process reservation")

            # Canonical frontend cancellation, only now.
            send(dict(jsonrpc="2.0", id=4, method="session/cancel", params={"sessionId": sid}))
            wait(lambda f: f.get("id") == 4 and "method" not in f)
            result = wait(lambda f: f.get("id") == 3 and "method" not in f)
            require(result.get("result", {}).get("stopReason") == "cancelled",
                    f"N1 the cancelled Run did not settle cancelled: {result}")
            # The frontend is still open: EOF or fixture teardown cannot
            # account for the release of this exact process-held lock.
            with lock_path.open("rb") as witness:
                fcntl.flock(witness, fcntl.LOCK_EX | fcntl.LOCK_NB)
            require(set(reserved).issubset(set(revocations(scope))),
                    "N1 cancelled Run did not revoke its reserved service")
            (scope.evidence / "n1-before-eof.json").write_text(json.dumps({
                "cancelled": True, "process_lock_released": True, "revoked": reserved}) + "\n")
        finally:
            try:
                process.stdin.close()
            except Exception:  # noqa: BLE001 -- cleanup only
                pass
            try:
                process.wait(timeout=15)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait(timeout=10)
            thread.join(timeout=5)
        require(not thread.is_alive() and process.returncode == 0, "N1 ACP did not close cleanly")

        # A process that held the lock really started. Its child Receipt is
        # not a successful parent command or authority to retain the process.
        outcomes = store_rows(scope,
            "SELECT e.tool_id,r.outcome,r.detail,pe.tool_id,pr.outcome,pr.detail FROM derived_operation_admissions a "
            "JOIN operation_effect_records e ON e.operation_id=a.operation_id "
            "JOIN operation_receipts r ON r.operation_id=a.operation_id "
            "JOIN operation_effect_records pe ON pe.operation_id=a.parent_operation_id AND pe.run_id=e.run_id "
            "JOIN operation_receipts pr ON pr.operation_id=a.parent_operation_id WHERE a.operation_id=?",
            reserved[0])
        require(len(outcomes) == 1, "N1 missing original parent or child receipt")
        child, child_outcome, obs, parent, parent_outcome, detail = outcomes[0]
        require((child, child_outcome, parent, parent_outcome) == ("host.child.start", "completed", HUB_PROCESS, "failed")
                and stored_value(detail).get("error") == "run.cancelled", "N1 wrong cancellation receipts")
        daemon = stored_value(obs)["facts"]["daemon"]
        require(daemon["name"] == name and daemon["readyAt"] is None and daemon["startIdentity"],
                "N1 cancelled child was ready or lacked its original process identity")
        if daemon["state"] == "starting":
            pid = daemon["pid"]
            require(isinstance(pid, int) and pid > 0 and linux_start_identity(pid) != daemon["startIdentity"],
                    "N1 original starting incarnation was unidentified or survived cancellation")
        else:
            # A concurrent monitor may have reaped the child before the
            # child receipt was frozen. Do not require a PID in a reaped
            # snapshot. The held-then-released kernel lock above is mandatory
            # in both orderings, before frontend EOF or fixture cleanup.
            require(daemon["state"] == "exited" and daemon["pid"] is None
                    and daemon["exitCode"] in (137, 143)
                    and isinstance(daemon["startedAt"], int) and isinstance(daemon["exitedAt"], int)
                    and daemon["exitedAt"] >= daemon["startedAt"],
                    "N1 child receipt proved neither a gone starting incarnation nor a reaped cancellation")
        listed = scope.public_command("n1-ps", [
            "--approval-mode", "trusted", "tools", "invoke",
            "plugin.axyndra:workflow.hub_process_read",
            json.dumps({"op": "ps"}, separators=(",", ":")),
        ])
        require(listed.returncode == 0, f"N1 cannot verify broker state: {listed.stdout} {listed.stderr}")
        with lock_path.open("rb") as witness:
            fcntl.flock(witness, fcntl.LOCK_EX | fcntl.LOCK_NB)
            for entry in json.loads(listed.stdout).get("daemons", []):
                if not isinstance(entry, dict) or entry.get("name") != name:
                    continue
                pid = entry.get("pid")
                identity = entry.get("startIdentity")
                require(entry.get("state") in ("failed", "exited", "recovery_required"),
                        f"N1 a cancelled pre-ready start survived: {entry}")
                if (isinstance(pid, int) and pid > 0 and isinstance(identity, str) and identity
                        and linux_start_identity(pid) == identity):
                    terminate_owned_process(pid, identity)
                    raise AssertionError(f"N1 a cancelled start left a live process: pid={pid}")
        sentinel.unlink(missing_ok=True)
        print("PASS N1 a model-driven Run cancellation kills an in-flight process tool")


def case_uncommitted_not_retained(scope: BrokerScope) -> None:
    """R1: a start that never commits may not leave a live incarnation.

    The launch fails deterministically (absent application), so the admitted
    child settles without a committed Receipt. Retention must not rescue it.
    """
    name = "r1-uncommitted"
    before_committed = len(committed_child_starts(scope))
    before_reservations = len(reservations(scope))
    completed = invoke(scope, "r1-start", {
        "op": "start", "name": name,
        "application": "/nonexistent/axyndra-retention-probe",
        "args": [], "cwd": ".", "pty": True, "detached": True, "restart": "no",
    })
    # The product must report a real failure, never a synthesized success.
    require(completed.returncode != 0 or '"state":"failed"' in completed.stdout.replace(" ", ""),
            f"R1 a failed launch reported success: {completed.stdout!r}")

    # The prerequisite must actually have been exercised.
    require(len(reservations(scope)) > before_reservations,
            "R1 no process reservation was admitted; this case proved nothing")
    require(len(committed_child_starts(scope)) == before_committed,
            "R1 the fixture committed a child start; the pre-commit branch was not exercised")

    listed = read_daemon(scope, name, "r1-ps")
    require(listed.get("state") in ("failed", "exited", "recovery_required"),
            f"R1 a never-committed start left a live daemon: {listed}")
    pid = listed.get("pid")
    identity = listed.get("startIdentity")
    if isinstance(pid, int) and pid > 0 and isinstance(identity, str) and identity:
        terminate_owned_process(pid, identity)
        raise AssertionError(f"R1 an uncommitted start kept a real process alive: pid={pid}")
    scope.daemons.add(name)
    stop_daemon(scope, name, "r1-stop")
    scope.daemons.discard(name)
    print("PASS R1 an uncommitted start is never retained")


def case_generation_disable_revokes(scope: BrokerScope) -> None:
    """R2: the cross-owner revocation must still kill a retained daemon."""
    name = "r2-disable"
    _, daemon = start_persistent(
        scope, name,
        "trap 'exit 0' TERM INT; printf 'READY\\n'; exec /bin/sleep 60",
        "r2-start")
    scope.daemons.add(name)
    require(daemon.get("state") == "ready", f"R2 start was not ready: {daemon}")
    pid = daemon.get("pid")
    incarnation = ("id", "pid", "startIdentity")
    identity = daemon.get("startIdentity")
    require(isinstance(pid, int) and pid > 0 and isinstance(identity, str) and identity,
            f"R2 no real incarnation identity: {daemon}")
    receipts = store_rows(scope,
        "SELECT r.operation_id,r.detail FROM operation_receipts r "
        "JOIN audit_events a ON a.operation_id=r.operation_id "
        "WHERE a.kind='hub_process_service_reserved' AND a.thread_id=? "
        "AND r.outcome='completed'", (daemon["owner"],))
    [child] = [operation for operation, detail in receipts
               if (record := stored_value(detail)).get("op") == "start"
               and all(record["facts"]["daemon"][key] == daemon[key] for key in incarnation)]
    granted = read_daemon(scope, name, "r2-ps-before")
    require(granted.get("state") == "ready" and all(granted.get(key) == daemon[key] for key in incarnation)
            and linux_start_identity(pid) == identity,
            f"R2 retention did not survive its origin command: {granted}")

    require((child,) not in revocations(scope), "R2 original start was revoked before disable")
    disabled = scope.public_command("r2-disable",
                                    ["plugin", "disable", WORKFLOW, "--scope", "user"])
    require(disabled.returncode == 0,
            f"R2 real plugin disable failed: {disabled.stdout!r} {disabled.stderr!r}")

    # The generation is the authority that must win over retention.
    require(wait_identity_gone(pid, identity, timeout=20.0),
            f"R2 a retained daemon survived generation disable: pid={pid}")
    require((child,) in revocations(scope),
            "R2 generation disable did not durably revoke the original committed start")
    scope.daemons.discard(name)
    print("PASS R2 generation disable revokes a retained daemon durably")


def case_no_mutation_without_generation(scope: BrokerScope) -> None:
    """R3: with the generation gone, identical input must be refused.

    Runs after R2 disabled the plugin; this case re-enables it, proves the
    authorized path, disables again, and then proves refusal. Real PIDs are
    tracked throughout and no survivor is tolerated.
    """
    reenabled = scope.public_command("r3-enable",
                                     ["plugin", "enable", WORKFLOW, "--scope", "user"])
    require(reenabled.returncode == 0,
            f"R3 real plugin enable failed: {reenabled.stdout!r} {reenabled.stderr!r}")

    name = "r3-authority"
    _, daemon = start_persistent(
        scope, name,
        "trap 'exit 0' TERM INT; printf 'READY\\n'; "
        "while true; do if IFS= read -r -d $'\\r' line; then "
        "printf '%s\\n' \"$line\" >> r3-received; printf 'ECHO:%s\\n' \"$line\"; else sleep 1; fi; done",
        "r3-start")
    scope.daemons.add(name)
    pid = daemon.get("pid")
    identity = daemon.get("startIdentity")
    require(isinstance(pid, int) and pid > 0 and isinstance(identity, str) and identity,
            f"R3 no real incarnation identity: {daemon}")

    send = {"op": "send", "name": name, "text": "r3-ok"}
    marker = scope.workspace / "r3-received"
    require(not marker.exists(), "R3 input witness already exists")
    authorized = invoke(scope, "r3-send", send)
    require(authorized.returncode == 0,
            f"R3 authorized send failed: {authorized.stdout!r} {authorized.stderr!r}")
    deadline = time.monotonic() + 3
    while time.monotonic() < deadline:
        if marker.exists() and marker.read_bytes() == b"r3-ok\n":
            break
        time.sleep(.02)
    else:
        raise AssertionError("R3 command returned success without delivering the input")

    disabled = scope.public_command("r3-disable",
                                    ["plugin", "disable", WORKFLOW, "--scope", "user"])
    require(disabled.returncode == 0,
            f"R3 real plugin disable failed: {disabled.stdout!r} {disabled.stderr!r}")
    require(wait_identity_gone(pid, identity, timeout=20.0),
            f"R3 the retained daemon survived generation disable: pid={pid}")

    refused = invoke(scope, "r3-send-denied", send)
    require(refused.returncode != 0 and "error[tool.not_found]" in (refused.stdout + refused.stderr),
            f"R3 disabled tool was not withdrawn: {refused.stdout!r} {refused.stderr!r}")
    require(marker.read_bytes() == b"r3-ok\n", "R3 disabled input was delivered again")
    scope.daemons.discard(name)

    restore = scope.public_command("r3-restore",
                                   ["plugin", "enable", WORKFLOW, "--scope", "user"])
    require(restore.returncode == 0,
            f"R3 could not restore the generation: {restore.stdout!r} {restore.stderr!r}")
    print("PASS R3 a retained service grants no mutation authority without its generation")


def case_non_persistent_not_retained(scope: BrokerScope) -> None:
    """R4: a non-persistent start must not be silently upgraded to retention."""
    name = "r4-ephemeral"
    before = set(reservations(scope))
    marker = scope.workspace / "r4-started"
    require(not marker.exists(), "R4 stale process marker")
    completed = invoke(scope, "r4-start", {
        "op": "start", "name": name, "application": "/bin/bash",
        "args": ["-lc", "touch r4-started && exec /bin/sleep 30"], "cwd": ".", "pty": True,
        "persist": False, "detached": False, "restart": "no",
    })
    if completed.returncode != 0:
        require(completed.stdout.startswith("error[hub.process_broker_persist_required]:"),
                f"R4 unexpected refusal shape: {completed.stdout!r}")
        reserved = set(reservations(scope)) - before
        require(len(reserved) == 1 and reserved <= set(revocations(scope)),
                "R4 missing actual process admission or revocation")
        child, = reserved
        outcomes = store_rows(scope,
            "SELECT c.state,r.outcome,r.detail,r.verification,p.state,pr.outcome,pr.detail "
            "FROM derived_operation_admissions a JOIN operations c ON c.id=a.operation_id "
            "JOIN operations p ON p.id=a.parent_operation_id AND p.run_id=c.run_id "
            "JOIN operation_receipts r ON r.operation_id=c.id JOIN operation_receipts pr ON pr.operation_id=p.id "
            "WHERE c.id=? AND NOT EXISTS (SELECT 1 FROM audit_events t WHERE t.operation_id=c.id "
            "AND t.kind='hub_process_root_issued')", child)
        require(len(outcomes) == 1, "R4 missing unique refusal without launch handoff")
        state, outcome, detail, verification, parent_state, parent_outcome, parent_detail = outcomes[0]
        code = "hub.process_broker_persist_required"
        require((state, outcome, parent_state, parent_outcome) == ("failed", "failed", "committed", "failed")
                and stored_value(detail) == {"code": code, "started": False}
                and stored_value(verification) == {"stage": "broker_before_lease"}
                and stored_value(parent_detail).get("error") == code, "R4 refusal lacks canonical failure evidence")
        require(not marker.exists(), "R4 refused process ran")
        print("PASS R4 broker rejected non-persistent execution after admission")
        return
    started = json.loads(completed.stdout)
    daemon = started.get("daemon") or {}
    require(daemon.get("persist") is False,
            f"R4 missing non-persistent start receipt: {daemon}")
    scope.daemons.add(name)
    pid = daemon.get("pid")
    identity = daemon.get("startIdentity")
    require(type(pid) is int and pid > 0 and isinstance(identity, str) and identity,
            f"R4 start receipt has no process identity: {daemon}")
    require(wait_identity_gone(pid, identity),
            "R4 the process outlived its originating CLI")
    scope.daemons.discard(name)
    print("PASS R4 a non-persistent start is not retained")


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--candidate", required=True, type=Path)
    parser.add_argument("--workflow-package", type=Path,
                        default=os.environ.get("AXYNDRA_WORKFLOW_PLUGIN_PACKAGE"))
    parser.add_argument("--temp-parent", type=Path, default=BrokerScope.temp_parent)
    arguments = parser.parse_args()
    candidate = arguments.candidate.resolve()
    require(candidate.is_file() and os.access(candidate, os.X_OK),
            f"agent_app candidate is not executable: {candidate}")
    bundled_workflow = candidate.parent.parent / "share/axyndra/plugins/workflow"
    if (bundled_workflow / "axyndra.plugin.json").is_file():
        BrokerScope.workflow_package = bundled_workflow.resolve(strict=True)
    else:
        require(arguments.workflow_package is not None,
                "actual Workflow package is required")
        BrokerScope.workflow_package = arguments.workflow_package.resolve(strict=True)
    BrokerScope.temp_parent = arguments.temp_parent.resolve()

    complete = False
    scope = BrokerScope(candidate, "negative")
    try:
        case_origin_exit_then_model_cancel(scope)
        case_uncommitted_not_retained(scope)
        case_generation_disable_revokes(scope)
        case_no_mutation_without_generation(scope)
        case_non_persistent_not_retained(scope)
        complete = True
        print("persistent retention negative and cross-owner cases passed")
        return 0
    finally:
        for name in tuple(scope.daemons):
            try:
                stop_daemon(scope, name, f"cleanup-{name}")
            except Exception:  # noqa: BLE001 -- cleanup only
                pass
        try:
            scope.best_effort_cleanup(preserve=not complete)
        except Exception:  # noqa: BLE001 -- cleanup only
            pass


if __name__ == "__main__":
    raise SystemExit(main())
