#!/usr/bin/env python3
"""Real Workflow tools CLI contract for the canonical Unix-domain process broker."""

from __future__ import annotations

import argparse
import json
import os
import hashlib
import shutil
import signal
import socket
import stat
import subprocess
import sys
import select
import tempfile
import time
import threading
from collections import Counter
from contextlib import contextmanager
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parents[2]
if str(ROOT) not in sys.path:
    sys.path.insert(0, str(ROOT))
from support_tests.process_broker_blackbox.restart import approved_restart, local_restart_provider
from scripts.package_distribution import package_digest


class BrokerScope:
    temp_parent = Path.home() / ".cache/agent-tmp"
    workflow_package: Path

    def __init__(self, candidate: Path, label: str, *, install_workflow: bool = True) -> None:
        self.candidate = candidate
        self.temp_parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        self.root = Path(tempfile.mkdtemp(prefix="", dir=self.temp_parent))
        self.workspace = self.root / "w"
        # Context reads cannot target the operator's private settings tree.
        self.home = self.root / "h"
        self.state = self.home / "sessions"
        self.workspace.mkdir()
        self.state.mkdir(parents=True)
        self.evidence = self.root / "evidence"
        self.evidence.mkdir()
        keep = {"PATH", "LD_LIBRARY_PATH", "LANG", "LC_ALL", "HOME", "TMPDIR", "TMP", "TEMP",
                "XDG_RUNTIME_DIR", "CANGJIE_HOME", "CANGJIE_ROOT", "CANGJIE_PATH",
                "CANGJIE_SDK_ROOT", "CANGJIE_STDX_PATH", "AXYNDRA_SDK_ROOT", "AXYNDRA_STDX_ROOT",
                "AXYNDRA_NATIVE_ROOT", "AXYNDRA_NETWORK_BRIDGE", "AXYNDRA_HTTP_WORKER", "AXYNDRA_CLANG_RUNTIME_PATH",
                "SSL_CERT_FILE", "SSL_CERT_DIR"}
        self.environment = {key: value for key, value in os.environ.items() if key in keep}
        self.environment["AXYNDRA_HOME"] = str(self.home)
        self.daemons: set[str] = set()
        self.identities: dict[int, str] = {}
        self.calls: list[dict[str, Any]] = []
        self.counter = 0
        self.lock = threading.Lock()
        paths = self.paths()
        require(len(os.fsencode(paths["socketPath"])) <= 100, "fixture path exceeds the product's portable Unix socket bound")
        if install_workflow:
            self.install_workflow(label)

    def public_command(self, label: str, arguments: list[str], timeout: float = 15.0):
        with self.lock:
            self.counter += 1
            prefix = self.evidence / (f"{self.counter:04d}-" + label)
        try:
            completed = subprocess.run([str(self.candidate), "--cwd", str(self.workspace), *arguments],
                                       env=self.environment, text=True, capture_output=True, timeout=timeout, check=False)
        except subprocess.TimeoutExpired as failure:
            for suffix, value in [(".stdout", failure.stdout), (".stderr", failure.stderr)]:
                raw = value if isinstance(value, bytes) else (value or "").encode("utf-8")
                prefix.with_suffix(suffix).write_bytes(raw)
            prefix.with_suffix(".json").write_text(json.dumps({"arguments": arguments, "timeout": timeout,
                "exit_code": None, "timed_out": True}, indent=2) + "\n", encoding="utf-8")
            raise
        prefix.with_suffix(".stdout").write_text(completed.stdout, encoding="utf-8")
        prefix.with_suffix(".stderr").write_text(completed.stderr, encoding="utf-8")
        prefix.with_suffix(".json").write_text(json.dumps({"arguments": arguments, "timeout": timeout,
            "exit_code": completed.returncode}, indent=2) + "\n", encoding="utf-8")
        return completed

    def install_workflow(self, label: str) -> None:
        def installed():
            listed = self.public_command("installed-" + label, ["plugin", "list", "--json"])
            require(listed.returncode == 0, "real Workflow list failed: " + listed.stderr)
            return [value for value in json.loads(listed.stdout) if value["namespace"] == "axyndra:workflow"]

        records = installed()
        if not records:
            imported = self.public_command("import-" + label, ["plugin", "import", str(self.workflow_package), "--scope", "user"])
            require(imported.returncode == 0, "real Workflow import failed: " + imported.stdout + imported.stderr)
            records = installed()
            require(len(records) == 1 and records[0]["enabled"] is False, "explicit import must not enable Workflow")
        require(len(records) == 1, "real import did not create one exact Workflow record")
        record = records[0]
        require(record["source_kind"] == "local" and record["scope"] == "user" and
                record["content_digest"] == package_digest(self.workflow_package) and
                Path(record["locator"]).resolve() == self.workflow_package, "Workflow import identity differs from actual package")
        selected = {"version": 1, "plugins": [{"namespace": record["namespace"],
            "package_digest": record["content_digest"], "tools": [
                {"name": "hub_process", "profile": "frozen-primitives-v1", "services": ["process.service"],
                 "preparation_provider": "prepare_child", "invocation_capability": "process.spawn"},
                {"name": "hub_process_read", "profile": "frozen-primitives-v1", "services": ["process.observe"],
                 "preparation_provider": "prepare_child", "invocation_capability": "workspace.read",
                 "tool_payload_limits": {"schema": "axyndra.ordinary-tool-payload/v1", "contribution": "hub_process_read",
                     "max_input_bytes": 2097152, "max_result_bytes": 1114112,
                     "max_service_response_bytes": 1114112, "max_message_bytes": 2162688}}]}]}
        (self.home / "plugins/primitives.json").write_text(json.dumps(selected, indent=2) + "\n", encoding="utf-8")
        enabled = self.public_command("enable-" + label, ["plugin", "enable", record["namespace"], "--scope", "user"])
        require(enabled.returncode == 0, "real Workflow enable failed: " + enabled.stdout + enabled.stderr)
        listed = self.public_command("enabled-" + label, ["plugin", "list", "--json"])
        require(listed.returncode == 0 and [value for value in json.loads(listed.stdout)
            if value["namespace"] == record["namespace"]] == [dict(record, enabled=True)], "Workflow enabled identity changed")
        (self.evidence / "workflow-record.json").write_text(json.dumps(dict(record, enabled=True), indent=2) + "\n")

    def command(self) -> list[str]:
        return [
            str(self.candidate),
            "__process-broker-client",
            "--state-root",
            str(self.state),
            "--workspace",
            str(self.workspace),
        ]

    def invoke_raw(self, *arguments: str, timeout: float = 15.0) -> tuple[int, dict[str, Any], str]:
        completed = subprocess.run(
            [*self.command(), *arguments],
            env=self.environment,
            text=True,
            capture_output=True,
            timeout=timeout,
            check=False,
        )
        lines = [line for line in completed.stdout.splitlines() if line.strip()]
        if len(lines) != 1:
            raise AssertionError(
                f"broker client emitted {len(lines)} JSON lines; "
                f"stdout={completed.stdout!r} stderr={completed.stderr!r}"
            )
        try:
            value = json.loads(lines[0])
        except json.JSONDecodeError as error:
            raise AssertionError(
                f"broker client emitted invalid JSON: {completed.stdout!r}; "
                f"stderr={completed.stderr!r}"
            ) from error
        if not isinstance(value, dict):
            raise TypeError(f"broker client result is not an object: {value!r}")
        return completed.returncode, value, completed.stderr

    def paths(self) -> dict[str, Any]:
        code, value, _ = self.invoke_raw("--paths")
        require(code == 0, f"paths failed: {value}")
        return value

    def probe(self, token: str = "") -> dict[str, Any]:
        arguments = ["--probe"]
        if token:
            arguments.extend(["--token", token])
        code, value, _ = self.invoke_raw(*arguments)
        require(code == 0, f"probe failed: {value}")
        self.remember_identity(value)
        return value

    def request(
        self,
        op: str,
        arguments: dict[str, Any],
        *,
        owner: str,
        call_id: str,
        timeout: float = 15.0,
    ) -> dict[str, Any]:
        # Historical owner/call labels identify fixture clients only. The real
        # tools CLI creates and seals its own Session, Direct Root and ToolCall.
        family = "hub_process" if op in {"start", "stop", "restart", "send"} else "hub_process_read"
        tool = "plugin.axyndra:workflow." + family
        source = dict(arguments, op=op)
        if op == "restart" and "network" not in source:
            source["network"] = {"mode": "denied"}
        completed = self.public_command(call_id, ["--approval-mode", "trusted", "tools", "invoke", tool,
            json.dumps(source, separators=(",", ":"))], timeout)
        require(completed.returncode == 0, f"{op} failed: {completed.stdout}; stderr={completed.stderr!r}")
        output = json.loads(completed.stdout)
        require(isinstance(output, dict), f"{op} returned no actual object output: {output}")
        with self.lock:
            self.calls.append({"tool": tool, "arguments": source, "client_label": owner, "fixture_call_label": call_id})
        return output

    def remember_identity(self, value: dict[str, Any]) -> None:
        pid = value.get("pid")
        identity = value.get("startIdentity")
        if isinstance(pid, int) and pid > 0 and isinstance(identity, str) and identity:
            self.identities[pid] = identity

    def best_effort_cleanup(self, preserve: bool = False) -> None:
        for name in tuple(self.daemons):
            try:
                self.request(
                    "stop",
                    {"name": name, "timeout": 1},
                    owner="contract-cleanup",
                    call_id=f"cleanup-{name}",
                    timeout=5.0,
                )
            except Exception:  # noqa: BLE001, S110 -- best-effort cleanup
                pass
        try:
            self.remember_identity(self.probe())
        except Exception:  # noqa: BLE001, S110 -- best-effort cleanup
            pass
        for pid, identity in tuple(self.identities.items()):
            terminate_owned_process(pid, identity)
        if not preserve:
            shutil.rmtree(self.root, ignore_errors=True)
        else:
            print(f"Preserved failure evidence: {self.root}", file=sys.stderr)


def require(condition: bool, message: str) -> None:
    if not condition:
        raise AssertionError(message)


def linux_start_identity(pid: int) -> str:
    try:
        source = Path(f"/proc/{pid}/stat").read_text(encoding="utf-8")
    except OSError:
        return ""
    right = source.rfind(")")
    if right < 0:
        return ""
    fields = source[right + 2 :].split()
    return fields[19] if len(fields) > 19 else ""


def wait_identity_gone(pid: int, identity: str, timeout: float = 3.0) -> bool:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if linux_start_identity(pid) != identity:
            return True
        time.sleep(0.02)
    return linux_start_identity(pid) != identity


def terminate_owned_process(pid: int, identity: str) -> None:
    if linux_start_identity(pid) != identity:
        return
    try:
        os.kill(pid, signal.SIGTERM)
    except ProcessLookupError:
        return
    if wait_identity_gone(pid, identity, 2.0):
        return
    try:
        os.kill(pid, signal.SIGKILL)
    except ProcessLookupError:
        return
    wait_identity_gone(pid, identity, 1.0)


def daemon_named(output: dict[str, Any], name: str) -> dict[str, Any]:
    daemons = output.get("daemons")
    require(isinstance(daemons, list), f"ps returned no daemon list: {output}")
    for daemon in daemons:
        if isinstance(daemon, dict) and daemon.get("name") == name:
            return daemon
    raise AssertionError(f"ps did not contain {name!r}: {output}")


def run_lifecycle_and_recovery(scope: BrokerScope) -> None:
    name = "cross-client"
    script = (
        "trap 'exit 0' TERM INT; printf 'READY\\n'; "
        "while true; do "
        "if IFS= read -r -d $'\\r' line; then printf 'ECHO:%s\\n' \"$line\"; "
        "else sleep 1; fi; done"
    )
    started = scope.request(
        "start",
        {
            "name": name,
            "application": "/bin/bash",
            "args": ["-lc", script],
            "cwd": ".",
            "pty": True,
            "detached": True,
            "ready": {"log": "READY", "timeout": 3},
            "restart": "no",
        },
        owner="client-A",
        call_id="start-A",
    )
    scope.daemons.add(name)
    daemon = started.get("daemon")
    require(isinstance(daemon, dict), f"start returned no daemon: {started}")
    require(started.get("readyTimedOut") is False and daemon.get("state") == "ready", f"readiness failed: {started}")
    require(daemon.get("persist") is True and daemon.get("detached") is True, f"detached did not imply persist: {daemon}")

    listed = scope.request("ps", {}, owner="client-B", call_id="ps-B")
    daemon_named(listed, name)
    logged = scope.request(
        "logs",
        {"name": name, "cursor": 0, "lines": 20},
        owner="client-B",
        call_id="logs-B",
    )
    require("READY" in logged.get("text", "") and logged.get("cursor", 0) > 0, f"cross-client logs failed: {logged}")
    described = scope.request("describe", {"name": name}, owner="client-B", call_id="describe-B")
    spec = described.get("spec")
    require(isinstance(spec, dict), f"describe returned no spec: {described}")
    require(
        spec.get("persist") is True
        and spec.get("detached") is True
        and spec.get("pty") is False
        and spec.get("restart") == "no",
        f"detached spec was not normalized: {spec}",
    )
    scope.request("send", {"name": name, "text": "hello"}, owner="client-B", call_id="send-B")
    waited = scope.request(
        "wait",
        {"name": name, "pattern": "ECHO:hello", "timeout": 3},
        owner="client-B",
        call_id="wait-B",
    )
    require(waited.get("timedOut") is False and waited.get("matched") == "ECHO:hello", f"send/wait failed: {waited}")
    # Each tools invocation creates its own Thread. A different client may
    # observe this process but cannot use restart to stop the original.
    denied = scope.public_command("restart-B", [
        "--approval-mode", "trusted", "tools", "invoke", "plugin.axyndra:workflow.hub_process",
        json.dumps({"op": "restart", "name": name, "network": {"mode": "denied"}}),
    ])
    require(denied.returncode == 1 and "error[hub.process_restart_not_admitted]" in denied.stdout,
            f"unexpected cross-Thread restart response: {denied}")
    current = daemon_named(scope.request("ps", {}, owner="client-B", call_id="ps-after-denial"), name)
    require(current["state"] == "ready" and current["restartCount"] == 0 and
            current["pid"] == daemon["pid"] and current["startIdentity"] == daemon["startIdentity"] and
            linux_start_identity(current["pid"]) == current["startIdentity"],
            f"denied restart changed the original process: {current}")
    stopped = scope.request(
        "stop",
        {"name": name, "timeout": 3},
        owner="client-B",
        call_id="stop-B",
    )
    require(stopped.get("daemon", {}).get("state") == "exited", f"cross-client stop failed: {stopped}")
    scope.daemons.discard(name)

    recovery_name = "crash-survivor"
    recovery_started = scope.request(
        "start",
        {
            "name": recovery_name,
            "application": "/bin/bash",
            "args": ["-lc", "printf 'RECOVERY_READY\\n'; exec /bin/sleep 30"],
            "pty": False,
            "detached": True,
            "ready": {"log": "RECOVERY_READY", "timeout": 3},
        },
        owner="client-A",
        call_id="recovery-start-A",
    )
    require(recovery_started.get("readyTimedOut") is False, f"recovery fixture was not ready: {recovery_started}")
    scope.daemons.add(recovery_name)

    identity = scope.probe()
    pid = identity["pid"]
    start_identity = identity["startIdentity"]
    os.kill(pid, signal.SIGKILL)
    require(wait_identity_gone(pid, start_identity), "broker did not exit after the crash fixture")
    recovered_list = scope.request("ps", {}, owner="client-C", call_id="ps-after-crash", timeout=20.0)
    recovered = daemon_named(recovered_list, recovery_name)
    require(
        recovered.get("state") == "recovery_required"
        and recovered.get("recoveryRequired") is True
        and recovered.get("stale") is True
        and recovered.get("pid") is None,
        f"broker crash fabricated a healthy process: {recovered}",
    )
    recovered_logs = scope.request(
        "logs",
        {"name": recovery_name, "cursor": 0, "lines": 20},
        owner="client-C",
        call_id="logs-after-crash",
    )
    require("RECOVERY_READY" in recovered_logs.get("text", ""), f"logs were lost across broker restart: {recovered_logs}")
    stopped = scope.request(
        "stop",
        {"name": recovery_name, "timeout": 3},
        owner="client-C",
        call_id="stop-after-crash",
        timeout=10.0,
    )
    stopped_daemon = stopped.get("daemon")
    require(
        isinstance(stopped_daemon, dict)
        and stopped_daemon.get("state") == "exited"
        and stopped_daemon.get("pid") is None,
        f"recovered process did not stop safely: {stopped}",
    )
    scope.daemons.discard(recovery_name)


def run_bounded_log(scope: BrokerScope) -> None:
    name = "bounded-log"
    # A pipe read can cross 1,100,000 before the last write arrives.
    # Wait for all 1,100 lines and the four-byte sentinel.
    end_cursor = 1024 * 1100 + len(b"TAIL")
    started = scope.request(
        "start",
        {
            "name": name,
            "application": sys.executable,
            "args": [
                "-c",
                "import sys,time;sys.stdout.write(('x'*1023+'\\n')*1100+'TAIL');sys.stdout.flush();time.sleep(30)",
            ],
            "pty": False,
            "persist": True,
        },
        owner="log-A",
        call_id="log-start",
    )
    require(isinstance(started.get("daemon"), dict), f"large-log start failed: {started}")
    scope.daemons.add(name)
    deadline = time.monotonic() + 10.0
    logged: dict[str, Any] = {}
    while time.monotonic() < deadline:
        logged = scope.request(
            "logs",
            {"name": name, "cursor": 0, "lines": 1},
            owner="log-B",
            call_id="log-read",
            timeout=10.0,
        )
        if logged.get("cursor", 0) >= end_cursor:
            break
        time.sleep(0.05)
    require(
        logged.get("reset") is True and logged.get("cursor") == end_cursor and logged.get("text") == "TAIL",
        f"1 MiB cursor reset contract failed: {logged}",
    )
    repeated = scope.request("logs", {"name": name, "cursor": 0, "lines": 1},
                             owner="log-B", call_id="log-reread", timeout=10.0)
    require(repeated.get("reset") is True and repeated.get("cursor") == end_cursor and repeated.get("text") == "TAIL",
            f"second full log observation failed: {repeated}")
    scope.request("stop", {"name": name, "timeout": 2}, owner="log-B", call_id="log-stop")
    scope.daemons.discard(name)


def run_persistent_pty(scope: BrokerScope) -> None:
    name = "persistent-pty"
    started = scope.request(
        "start",
        {
            "name": name,
            "application": "/bin/bash",
            "args": ["-lc", "stty size; exec /bin/sleep 30"],
            "pty": True,
            "persist": True,
            "detached": False,
            "ready": {"log": "40 120", "timeout": 3},
        },
        owner="pty-A",
        call_id="pty-start",
    )
    scope.daemons.add(name)
    daemon = started.get("daemon")
    require(
        started.get("readyTimedOut") is False
        and isinstance(daemon, dict)
        and daemon.get("persist") is True
        and daemon.get("detached") is False,
        f"persistent PTY did not become ready: {started}",
    )
    logged = scope.request(
        "logs",
        {"name": name, "cursor": 0, "lines": 10},
        owner="pty-B",
        call_id="pty-logs",
    )
    require("40 120" in logged.get("text", ""), f"PTY was not initialized to 120x40: {logged}")
    described = scope.request("describe", {"name": name}, owner="pty-B", call_id="pty-describe")
    spec = described.get("spec")
    require(isinstance(spec, dict) and spec.get("pty") is True, f"persistent PTY spec was lost: {described}")
    scope.request("stop", {"name": name, "timeout": 2}, owner="pty-B", call_id="pty-stop")
    scope.daemons.discard(name)


def run_auth_and_permissions(scope: BrokerScope) -> None:
    identity = scope.probe()
    require(identity.get("protocol") == 1 and identity.get("workspace") == str(scope.workspace), f"invalid handshake: {identity}")
    paths = scope.paths()
    runtime_root = Path(paths["runtimeRoot"])
    token_path = Path(paths["tokenPath"])
    socket_path = Path(paths["socketPath"])
    require(stat.S_IMODE(runtime_root.stat().st_mode) == 0o700, "broker runtime is not mode 0700")
    require(stat.S_IMODE(token_path.stat().st_mode) == 0o600, "broker token is not mode 0600")
    require(stat.S_ISSOCK(socket_path.stat().st_mode), "broker endpoint is not a Unix socket")
    code, value, _ = scope.invoke_raw("--probe", "--token", "0" * 64)
    error = value.get("error", {})
    require(
        code == 1 and value.get("ok") is False and error.get("code") == "hub.process_broker_auth_failed",
        f"wrong token was not denied: {value}",
    )


def run_stale_socket(candidate: Path, scopes: list[BrokerScope]) -> None:
    scope = BrokerScope(candidate, "stale", install_workflow=False)
    scopes.append(scope)
    paths = scope.paths()
    runtime_root = Path(paths["runtimeRoot"])
    socket_path = Path(paths["socketPath"])
    runtime_root.mkdir(parents=True, mode=0o700)
    stale = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    stale.bind(str(socket_path))
    stale.close()
    Path(paths["identityPath"]).write_text(
        json.dumps(
            {
                "protocol": 1,
                "workspace": str(scope.workspace),
                "pid": 999999,
                "startIdentity": "confirmed-dead",
                "startedAt": 1,
            },
            separators=(",", ":"),
        ),
        encoding="utf-8",
    )
    require(stat.S_ISSOCK(socket_path.stat().st_mode), "failed to prepare a stale Unix socket")
    identity = scope.probe()
    require(identity.get("protocol") == 1 and stat.S_ISSOCK(socket_path.stat().st_mode), "stale socket was not recovered")


def run_concurrent_start(candidate: Path, scopes: list[BrokerScope]) -> None:
    scope = BrokerScope(candidate, "race", install_workflow=False)
    scopes.append(scope)
    processes = [
        subprocess.Popen(
            [*scope.command(), "--probe"],
            env=scope.environment,
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        for _ in range(6)
    ]
    identities: list[dict[str, Any]] = []
    for process in processes:
        stdout, stderr = process.communicate(timeout=20.0)
        require(process.returncode == 0, f"concurrent probe failed: stdout={stdout!r} stderr={stderr!r}")
        identities.append(json.loads(stdout.strip()))
    pids = {identity.get("pid") for identity in identities}
    require(len(pids) == 1 and None not in pids, f"concurrent clients elected multiple brokers: {identities}")
    for identity in identities:
        scope.remember_identity(identity)


@contextmanager
def live_owner(scope: BrokerScope):
    # Two standalone probes may legitimately span idle shutdown. A real
    # attached frontend keeps the elected owner live between observations.
    with subprocess.Popen([str(scope.candidate), "--cwd", str(scope.workspace), "--mode", "rpc"],
                          cwd=scope.workspace, env=scope.environment, text=True,
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as rpc:
        try:
            require(bool(select.select([rpc.stdout], [], [], 10)[0]), "RPC owner did not become ready")
            line = rpc.stdout.readline()
            require(bool(line) and json.loads(line).get("type") == "ready", f"RPC owner failed: {line}")
            yield
            rpc.stdin.close()
            require(rpc.wait(timeout=10) == 0, "RPC owner did not close normally")
        finally:
            if rpc.poll() is None:
                rpc.kill()
                rpc.wait(timeout=5)


def run_stale_lease(candidate: Path, scopes: list[BrokerScope]) -> None:
    scope = BrokerScope(candidate, "lease", install_workflow=False)
    scopes.append(scope)
    paths = scope.paths()
    runtime_root = Path(paths["runtimeRoot"])
    lease_path = Path(paths["leasePath"])
    runtime_root.mkdir(parents=True, mode=0o700)
    lease_path.mkdir(mode=0o700)
    owner = {
        "protocol": 1,
        "token": "a" * 64,
        "workspace": str(scope.workspace),
        "pid": 999999,
        "startIdentity": "confirmed-dead",
        "createdAt": 1,
    }
    (lease_path / "owner.json").write_text(json.dumps(owner, separators=(",", ":")), encoding="utf-8")
    started = time.monotonic()
    with live_owner(scope):
        first = scope.probe()
        elapsed = time.monotonic() - started
        second = scope.probe()
    require(elapsed < 10.0, f"stale leader lease recovery exceeded its bounded deadline: {elapsed:.3f}s")
    require(first.get("pid") == second.get("pid"), f"stale lease recovery launched multiple brokers: {first}, {second}")


def run_unverified_endpoint(candidate: Path, scopes: list[BrokerScope]) -> None:
    scope = BrokerScope(candidate, "unverified", install_workflow=False)
    scopes.append(scope)
    paths = scope.paths()
    runtime_root = Path(paths["runtimeRoot"])
    socket_path = Path(paths["socketPath"])
    runtime_root.mkdir(parents=True, mode=0o700)
    stale = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    stale.bind(str(socket_path))
    stale.close()
    inode = socket_path.stat().st_ino
    code, value, _ = scope.invoke_raw("--probe")
    error = value.get("error", {})
    require(
        code == 1
        and error.get("code") == "hub.process_broker_takeover_unverified"
        and socket_path.stat().st_ino == inode,
        f"an endpoint without a dead PID/start-token proof was replaced: {value}",
    )


def run_overload_single_owner(candidate: Path, scopes: list[BrokerScope]) -> None:
    scope = BrokerScope(candidate, "overload", install_workflow=False)
    scopes.append(scope)
    with live_owner(scope):
        check_overload_single_owner(scope)


def check_overload_single_owner(scope: BrokerScope) -> None:
    before = scope.probe()
    paths = scope.paths()
    socket_path = Path(paths["socketPath"])
    lease_owner_path = Path(paths["leasePath"]) / "owner.json"
    before_inode = socket_path.stat().st_ino
    lease_owner = json.loads(lease_owner_path.read_text(encoding="utf-8"))
    require(
        lease_owner.get("pid") == before.get("pid")
        and lease_owner.get("startIdentity") == before.get("startIdentity"),
        f"broker lease is not owned by the serving process: {lease_owner}",
    )

    blockers: list[socket.socket] = []
    probe: subprocess.Popen[str] | None = None
    try:
        for _ in range(80):
            connection = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            connection.settimeout(2.0)
            try:
                connection.connect(str(socket_path))
                blockers.append(connection)
            except OSError:
                connection.close()
            if len(blockers) >= 40:
                break
            time.sleep(0.01)
        require(
            len(blockers) >= 32,
            f"could not saturate the broker connection limit: {len(blockers)}",
        )
        time.sleep(0.25)
        probe = subprocess.Popen(
            [*scope.command(), "--probe"],
            env=scope.environment,
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        time.sleep(1.0)
        require(
            linux_start_identity(before["pid"]) == before["startIdentity"],
            "the serving broker died during connection overload",
        )
        require(
            socket_path.exists() and socket_path.stat().st_ino == before_inode,
            "connection overload replaced the live broker socket",
        )
    finally:
        for connection in blockers:
            connection.close()

    require(probe is not None, "overload probe was not started")
    stdout, stderr = probe.communicate(timeout=20.0)
    require(probe.returncode == 0, f"post-overload probe failed: stdout={stdout!r} stderr={stderr!r}")
    after = json.loads(stdout.strip())
    scope.remember_identity(after)
    after_owner = json.loads(lease_owner_path.read_text(encoding="utf-8"))
    require(
        after.get("pid") == before.get("pid")
        and after.get("startIdentity") == before.get("startIdentity")
        and socket_path.stat().st_ino == before_inode
        and after_owner.get("pid") == before.get("pid")
        and after_owner.get("startIdentity") == before.get("startIdentity"),
        f"connection overload created a second broker owner: before={before}, after={after}, lease={after_owner}",
    )


def run_persistence_ordering(scope: BrokerScope) -> None:
    paths = scope.paths()
    records = Path(paths["runtimeRoot"]) / "daemons"
    names = [f"persist-order-{index:02d}" for index in range(36)]

    def start_short_lived(name: str) -> dict[str, Any]:
        return scope.request(
            "start",
            {
                "name": name,
                "application": "/bin/bash",
                "args": ["-lc", "printf 'ORDER_READY\\n'; sleep 0.02"],
                "pty": False,
                "persist": True,
                "ready": {"log": "ORDER_READY", "timeout": 2},
            },
            owner="persist-order",
            call_id=f"start-{name}",
            timeout=30.0,
        )

    with ThreadPoolExecutor(max_workers=16) as executor:
        results = list(executor.map(start_short_lived, names))
    require(len(results) == len(names), "not all persistence ordering fixtures started")

    deadline = time.monotonic() + 5.0
    listed: dict[str, Any] = {}
    while time.monotonic() < deadline:
        listed = scope.request("ps", {}, owner="persist-order", call_id="persist-order-ps")
        if all(daemon_named(listed, name).get("state") == "exited" for name in names):
            break
        time.sleep(0.05)
    for name in names:
        daemon = daemon_named(listed, name)
        record = json.loads((records / f"{name}.json").read_text(encoding="utf-8"))
        require(
            daemon.get("state") == "exited"
            and daemon.get("pid") is None
            and record.get("state") == "exited"
            and record.get("pid") == 0,
            f"an older persistence snapshot overwrote terminal state for {name}: daemon={daemon}, record={record}",
        )


def run_persistence_failure(scope: BrokerScope) -> None:
    paths = scope.paths()
    records = Path(paths["runtimeRoot"]) / "daemons"
    records.chmod(0o500)
    name = "persist-warning"
    try:
        started = scope.request(
            "start",
            {
                "name": name,
                "application": "/bin/sleep",
                "args": ["30"],
                "pty": False,
                "persist": True,
            },
            owner="persist-warning",
            call_id="persist-warning-start",
        )
        scope.daemons.add(name)
    finally:
        records.chmod(0o700)
    warning = started.get("daemon", {}).get("persistenceWarning")
    require(
        isinstance(warning, str) and "not durably written" in warning,
        f"persistence write failure was silently swallowed: {started}",
    )
    stopped = scope.request(
        "stop",
        {"name": name, "timeout": 2},
        owner="persist-warning",
        call_id="persist-warning-stop",
    )
    require(
        stopped.get("daemon", {}).get("persistenceWarning") is None,
        f"a successful persistence retry did not clear its warning: {stopped}",
    )
    scope.daemons.discard(name)


def run_corrupt_record_isolation(candidate: Path, scopes: list[BrokerScope]) -> None:
    scope = BrokerScope(candidate, "corrupt-record")
    scopes.append(scope)
    paths = scope.paths()
    records = Path(paths["runtimeRoot"]) / "daemons"
    bad = records / "00-corrupt.json"
    bad.symlink_to(scope.root / "missing-record")
    name = "zz-valid-record"
    scope.request(
        "start",
        {
            "name": name,
            "application": "/bin/sleep",
            "args": ["30"],
            "pty": False,
            "persist": True,
        },
        owner="corrupt-record",
        call_id="corrupt-record-start",
    )
    scope.daemons.add(name)
    identity = scope.probe()
    require(linux_start_identity(identity["pid"]) == identity["startIdentity"], "record owner changed before crash")
    os.kill(identity["pid"], signal.SIGKILL)
    require(
        wait_identity_gone(identity["pid"], identity["startIdentity"]),
        "broker did not exit before corrupt-record recovery",
    )
    recovered = scope.request("ps", {}, owner="corrupt-record", call_id="corrupt-record-ps", timeout=20.0)
    valid = daemon_named(recovered, name)
    warnings = recovered.get("recoveryWarnings")
    require(
        valid.get("state") == "recovery_required"
        and isinstance(warnings, list)
        and any("00-corrupt.json" in warning for warning in warnings if isinstance(warning, str)),
        f"one corrupt record prevented independent recovery or remained silent: {recovered}",
    )
    scope.request(
        "stop",
        {"name": name, "timeout": 2},
        owner="corrupt-record",
        call_id="corrupt-record-stop",
    )
    scope.daemons.discard(name)


def run_unsafe_token_symlink(candidate: Path, scopes: list[BrokerScope]) -> None:
    # Workflow management opens an authenticated frontend and starts its broker.
    # This --probe case needs the first token read in a fresh runtime directory.
    scope = BrokerScope(candidate, "symlink", install_workflow=False)
    scopes.append(scope)
    paths = scope.paths()
    runtime_root = Path(paths["runtimeRoot"])
    token_path = Path(paths["tokenPath"])
    runtime_root.mkdir(parents=True, mode=0o700)
    victim = scope.root / "victim-token"
    victim.write_text("1" * 64 + "\n", encoding="utf-8")
    victim.chmod(0o644)
    token_path.symlink_to(victim)
    code, value, _ = scope.invoke_raw("--probe")
    error = value.get("error", {})
    require(
        code == 1 and error.get("code") == "hub.process_broker_token_invalid",
        f"unsafe token symlink was accepted: {value}",
    )
    require(stat.S_IMODE(victim.stat().st_mode) == 0o644, "token validation chmod followed the unsafe symlink")


def run_manual_restart(scope: BrokerScope, name: str) -> None:
    with local_restart_provider(scope, name) as restart:
        run_manual_restart_case(scope, name, restart)


def run_manual_restart_case(scope: BrokerScope, name: str, restart: dict) -> None:
    long = name == "long-operation"
    script = ("sleep 11; printf 'LONG_READY\\n'; sleep 60" if long else
              "if test -f manual-generation-count; then sleep 0.7; printf 'READY_NEW\\n'; "
              "else touch manual-generation-count; printf 'READY_OLD\\n'; fi; sleep 30")
    scope.daemons.add(name)
    started = time.monotonic()
    result = scope.request("start", dict(name=name, application="/bin/sh", args=["-c", script],
        persist=True, pty=False, ready=dict(log="LONG_READY" if long else "READY_", timeout=15 if long else 3)),
        owner="original", call_id="start-" + name, timeout=30)
    original = result["daemon"]
    require(original["state"] == "ready" and not result["readyTimedOut"], f"not ready: {result}")
    scope.remember_identity(original)
    if long:
        require(time.monotonic() - started >= 10, "broker cut long readiness short")
        started = time.monotonic()
        scope.request("wait", dict(name=name, pattern="NEVER_MATCH", timeout=11),
                      owner="observer", call_id="long-wait", timeout=30)
        require(time.monotonic() - started >= 10, "broker cut long wait short")
        logs = scope.request("logs", dict(name=name), owner="observer", call_id="long-logs", timeout=30)
        started = time.monotonic()
        scope.request("logs", dict(name=name, cursor=logs["cursor"], follow=True, timeout=11),
                      owner="observer", call_id="long-follow", timeout=30)
        require(time.monotonic() - started >= 10, "broker cut long follow short")
    else:
        for index in range(5):
            seen = daemon_named(scope.request("ps", {}, owner="observer", call_id=f"read-{index}"), name)
            require(seen["state"] == "ready" and seen["pid"] == original["pid"] and
                    seen["startIdentity"] == original["startIdentity"] == linux_start_identity(seen["pid"]),
                    f"observer lost the original process: {seen}")
    started = time.monotonic()
    replacement = approved_restart(scope, original, restart)["daemon"]
    scope.remember_identity(replacement)
    require(replacement["state"] == "ready" and time.monotonic() - started >= (10 if long else .6) and
            replacement["readyAt"] - replacement["startedAt"] >= (10000 if long else 600),
            f"restart did not wait for fresh readiness: {replacement}")
    require(replacement["readyMatch"] == ("LONG_READY" if long else "READY_") and
            linux_start_identity(original["pid"]) != original["startIdentity"] and
            linux_start_identity(replacement["pid"]) == replacement["startIdentity"],
            f"restart did not replace the original incarnation: {replacement}")
    if not long:
        logs = scope.request("logs", dict(name=name), owner="observer", call_id="new-logs", timeout=30)["text"]
        require("READY_OLD" in logs and "READY_NEW" in logs, "generation filtering discarded historical logs")
    scope.request("stop", dict(name=name), owner="cleanup", call_id="stop-" + name, timeout=30)
    scope.daemons.discard(name)


def run_deadlines_and_generations(scope: BrokerScope) -> None:
    def request(op, name, **extra):
        if op == "start":
            extra = {"persist": True, "pty": False, **extra}
        return scope.request(op, {"name": name, **extra}, owner="deadline-contract",
                             call_id=f"{op}-{name}", timeout=30)

    # The overlapping waiter runs in InstalledWorkflowActualProcess180Tests:
    # a fresh CLI Thread cannot authorize a concurrent manual restart.
    name = "automatic-generation"
    scope.daemons.add(name)
    script = ("if test -f automatic-generation-count; then sleep 0.7; printf 'READY_NEW\\n'; sleep 30; "
              "else touch automatic-generation-count; printf 'READY_OLD\\n'; sleep 0.2; exit 1; fi")
    request("start", name, application="/bin/sh", args=["-c", script],
            ready={"log": "READY_", "timeout": 4}, restart="on-failure")
    deadline = time.monotonic() + 8
    while time.monotonic() < deadline:
        daemon = request("describe", name)["daemon"]
        if daemon["restartCount"] > 0 and daemon["state"] == "ready":
            break
        time.sleep(.03)
    require(daemon["restartCount"] == 1 and daemon["state"] == "ready" and
            "READY_NEW" in request("logs", name)["text"], f"auto readiness not rebound: {daemon}")
    # Verify the actual persistent replacement, not just the CLI projection.
    record = json.loads((Path(scope.paths()["runtimeRoot"]) / "daemons" / f"{name}.json").read_text())
    require(record["id"] == daemon["id"] and record["state"] == "ready" and record["pid"] == daemon["pid"],
            "automatic replacement did not persist the live incarnation")
    request("stop", name)
    scope.daemons.discard(name)
    # Same-name replacement during backoff is covered by the public Product
    # case stoppingDuringBackoffCannotReplaceNewProcess, without a CLI race.
    print("PASS automatic broker restart and persistent readiness")


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--candidate", required=True, type=Path)
    parser.add_argument("--workflow-package", type=Path, default=os.environ.get("AXYNDRA_WORKFLOW_PLUGIN_PACKAGE"))
    parser.add_argument("--temp-parent", type=Path, default=BrokerScope.temp_parent)
    arguments = parser.parse_args()
    candidate = arguments.candidate.resolve()
    require(candidate.is_file() and os.access(candidate, os.X_OK), f"agent_app candidate is not executable: {candidate}")
    bundled_workflow = candidate.parent.parent / "share/axyndra/plugins/workflow"
    if (bundled_workflow / "axyndra.plugin.json").is_file():
        BrokerScope.workflow_package = bundled_workflow.resolve(strict=True)
    else:
        require(arguments.workflow_package is not None, "actual Workflow package is required; run scripts/prepare_workflow_plugin.py")
        BrokerScope.workflow_package = arguments.workflow_package.resolve(strict=True)
    BrokerScope.temp_parent = arguments.temp_parent.resolve()
    complete = False
    scopes: list[BrokerScope] = []
    try:
        main_scope = BrokerScope(candidate, "main")
        scopes.append(main_scope)
        run_lifecycle_and_recovery(main_scope)
        for name in ("manual-generation", "long-operation"):
            isolated = BrokerScope(candidate, name)
            scopes.append(isolated)
            run_manual_restart(isolated, name)
        run_deadlines_and_generations(main_scope)
        run_bounded_log(main_scope)
        run_persistent_pty(main_scope)
        with live_owner(main_scope):
            run_auth_and_permissions(main_scope)
        run_persistence_ordering(main_scope)
        run_persistence_failure(main_scope)
        run_stale_socket(candidate, scopes)
        run_stale_lease(candidate, scopes)
        run_unverified_endpoint(candidate, scopes)
        run_concurrent_start(candidate, scopes)
        run_overload_single_owner(candidate, scopes)
        run_corrupt_record_isolation(candidate, scopes)
        run_unsafe_token_symlink(candidate, scopes)
        complete = True
        print("process broker blackbox passed")
        return 0
    finally:
        for scope in reversed(scopes):
            scope.best_effort_cleanup(preserve=not complete)


if __name__ == "__main__":
    raise SystemExit(main())
