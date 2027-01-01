#!/usr/bin/env python3
"""Release smoke tests against DeepSeek's official compatibility endpoints."""

from __future__ import annotations

import argparse
import ipaddress
import json
import os
import queue
import sqlite3
import subprocess
import sys
import tempfile
import threading
import time
from contextlib import closing, contextmanager
from dataclasses import dataclass
from pathlib import Path
from typing import Callable, Iterator


ROOT = Path(__file__).resolve().parents[2]
BINARY = Path(os.environ.get("AXYNDRA_BINARY", ROOT / "target/release/bin/agent_app"))
DRIVER = ROOT / "support_tests/provider_driver/target/release/bin/main"
MARKER = "axyndra-real-smoke"
sys.path.insert(0, str(ROOT / "support_tests"))
from provider_operator import install_provider, write_provider_grants
from provider_blackbox.configure import install_workspace_reader


@dataclass(frozen=True)
class Provider:
    profile: str
    provider: str
    protocol: str
    base_url: str
    model: str
    credential: str
    loopback_port: int | None = None


def required(name: str) -> str:
    value = os.environ.get(name, "").strip()
    if not value:
        raise SystemExit(f"missing required real-smoke variable: {name}")
    return value


def protocol(name: str, default: str) -> str:
    value = os.environ.get(name, default).strip()
    if value not in {"responses", "completions", "messages"}:
        raise SystemExit(
            f"unsupported real-smoke protocol in {name}: {value}"
        )
    return value


def write_provider(home: Path, spec: Provider, timeout_millis: int) -> None:
    credentials = home / "credentials"
    credentials.mkdir(exist_ok=True)
    key = credentials / f"{spec.profile}.key"
    key.write_text(spec.credential)
    key.chmod(0o600)
    (home / "config.yml").write_text(
        f"schema_version: 1\n"
        f"default_model: {spec.profile}/{spec.model}\n"
        "approval:\n"
        "  mode: manual\n"
        "  policy:\n"
        "    allow_workspace_writes: false\n"
    )
    dialect = provider_dialect(spec)
    api = (
        "openai_responses"
        if dialect in {"openai_responses", "deepseek_responses"}
        else "anthropic_messages"
        if dialect in {"anthropic_messages", "deepseek_messages", "generic_messages"}
        else "openai_chat_completions"
    )
    thinking_levels = (
        "[low, medium, high, xhigh, max]"
        if dialect == "deepseek_chat"
        else "[minimal, low, medium, high, xhigh, max]"
    )
    (home / "providers.yml").write_text(
        "providers:\n"
        f"  - id: {spec.profile}\n"
        f"    provider: {spec.provider}\n"
        f"    protocol: {spec.protocol}\n"
        f"    dialect: {dialect}\n"
        f"    base_url: {spec.base_url}\n"
        "    api_key_env: AXYNDRA_REAL_UNUSED\n"
        f"    timeout_millis: {timeout_millis}\n"
    )
    thinking_mode = "budget" if spec.loopback_port and spec.protocol == "messages" else "effort"
    (home / "models.yml").write_text(
        "models:\n"
        f"  - id: {spec.model}\n"
        f"    provider: {spec.profile}\n"
        f"    api: {api}\n"
        f"    dialect: {dialect}\n"
        "    thinking:\n"
        f"      mode: {thinking_mode}\n"
        f"      levels: {thinking_levels}\n"
    )


def provider_dialect(spec: Provider) -> str:
    if spec.loopback_port and spec.protocol == "messages":
        return "anthropic_messages"
    if spec.provider == "anthropic":
        return "deepseek_messages"
    if spec.provider == "deepseek":
        if spec.protocol == "responses":
            return "deepseek_responses"
        if spec.protocol in {"completions", "chat-completions"}:
            return "deepseek_chat"
    if spec.protocol == "responses":
        return "openai_responses"
    return "openai_chat"


def provider_private_addresses(spec: Provider) -> list[str]:
    if spec.loopback_port is not None:
        return ["127.0.0.1"]
    address = os.environ.get("AXYNDRA_REAL_DEEPSEEK_FAKE_IP")
    if not address:
        return []
    if spec.base_url not in {"https://api.deepseek.com", "https://api.deepseek.com/anthropic"}:
        raise ValueError("DeepSeek Fake-IP requires an official HTTPS endpoint")
    if ipaddress.IPv4Address(address) not in ipaddress.IPv4Network("198.18.0.0/15"):
        raise ValueError("AXYNDRA_REAL_DEEPSEEK_FAKE_IP must be one IPv4 address in 198.18.0.0/15")
    return [address]


@contextmanager
def provider_workspace(spec: Provider) -> Iterator[tuple[Path, Path]]:
    with tempfile.TemporaryDirectory(
        prefix=f"axyndra-real-{spec.profile}-"
    ) as directory:
        root = Path(directory)
        home = root / "home"
        workspace = root / "workspace"
        home.mkdir()
        workspace.mkdir()
        local = spec.loopback_port is not None
        if local and (spec.base_url != f"http://127.0.0.1:{spec.loopback_port}" or spec.credential != "test-key"):
            raise ValueError("loopback fixture requires its exact origin and test credential")
        addresses = provider_private_addresses(spec)
        write_provider(home, spec, 120_000)
        record = install_provider(BINARY, home, workspace)
        contribution, suffix = (
            ("anthropic-messages", "/v1/messages") if spec.protocol == "messages" else
            ("openai-responses", "/v1/responses") if spec.protocol == "responses" else
            ("openai-chat-completions", "/v1/chat/completions"))
        key = spec.profile + ".key"
        dialect = provider_dialect(spec)
        levels = (["low", "medium", "high", "xhigh", "max"] if dialect == "deepseek_chat"
                  else ["minimal", "low", "medium", "high", "xhigh", "max"])
        thinking = dict(mode="effort", levels=levels, tiers=[])
        if local and spec.protocol == "messages":
            thinking = dict(mode="budget", levels=levels, tiers=[dict(level=level, tokens=tokens)
                for level, tokens in zip(levels, (1024, 2048, 8192, 16384, 32768, 32768))])
        mapping = dict(version=2, model=spec.profile + "/" + spec.model, wire_model=spec.model,
            contribution=contribution, provider_id=spec.profile, credential_refs=[key],
            capabilities=dict(context_window=131072, max_output=8192, endpoint_max_output=None,
                thinking=thinking, tools=True,
                parallel_tools=dialect not in {"deepseek_messages", "deepseek_chat", "deepseek_responses"},
                images=False, structured_output=False, prompt_cache=False),
            configuration=dict(base_url=spec.base_url, provider=spec.provider, dialect=dialect,
                               headers={}, timeout_ms=120000, allow_insecure_http=local))
        write_provider_grants(home, record, [mapping],
            [dict(url=spec.base_url + suffix, methods=["POST"],
                  private_addresses=addresses, credential_refs=[key])],
            [dict(ref=key, source=dict(file=key), injection=(dict(header="x-api-key", prefix="")
                if spec.protocol == "messages" else dict(header="Authorization", prefix="Bearer ")))])
        if (local and spec.protocol == "responses") or (BINARY.parent.parent / "share/axyndra/plugins/workspace/axyndra.plugin.json").is_file():
            install_workspace_reader(BINARY, home, workspace)
        yield home, workspace


def run(
    executable: Path,
    arguments: list[str],
    *,
    home: Path,
    workspace: Path,
    timeout: int = 150,
) -> subprocess.CompletedProcess[str]:
    environment = os.environ.copy()
    environment["AXYNDRA_HOME"] = str(home)
    if executable == DRIVER and not environment.get("AXYNDRA_NETWORK_BRIDGE"):
        candidate_bridge = BINARY.parent / "sandbox-net-bridge"
        if candidate_bridge.is_file():
            environment["AXYNDRA_NETWORK_BRIDGE"] = str(candidate_bridge)
    return subprocess.run(
        [str(executable), *arguments],
        cwd=workspace,
        env=environment,
        text=True,
        capture_output=True,
        timeout=timeout,
        check=False,
    )


def require_success(
    process: subprocess.CompletedProcess[str],
    scenario: str,
) -> str:
    if process.returncode != 0:
        raise SystemExit(
            f"{scenario} failed with exit {process.returncode}:\n"
            + process.stdout
            + process.stderr
        )
    output = process.stdout.strip()
    if not output:
        raise SystemExit(f"{scenario} returned no output")
    return output


def json_frames(
    process: subprocess.CompletedProcess[str],
    scenario: str,
    expected_exit: int,
) -> list[dict[str, object]]:
    if process.returncode != expected_exit:
        raise SystemExit(
            f"{scenario} exited {process.returncode}, "
            f"expected {expected_exit}:\n"
            + process.stdout
            + process.stderr
        )
    frames: list[dict[str, object]] = []
    for line in process.stdout.splitlines():
        try:
            value = json.loads(line)
        except json.JSONDecodeError as error:
            raise SystemExit(
                f"{scenario} emitted non-JSON output: {line}"
            ) from error
        if isinstance(value, dict):
            frames.append(value)
    if not frames:
        raise SystemExit(f"{scenario} emitted no JSON frames")
    return frames


def event_codes(frames: list[dict[str, object]]) -> list[str]:
    result: list[str] = []
    for frame in frames:
        event = frame.get("event")
        if isinstance(event, dict):
            code = event.get("code")
            if isinstance(code, str):
                result.append(code)
    return result


def rpc_approval_continue(
    spec: Provider,
    home: Path,
    workspace: Path,
) -> None:
    environment = os.environ.copy()
    environment["AXYNDRA_HOME"] = str(home)
    process = subprocess.Popen(
        [
            str(BINARY),
            "--mode",
            "rpc",
            "--approval-mode",
            "manual",
        ],
        cwd=workspace,
        env=environment,
        text=True,
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        bufsize=1,
    )
    assert process.stdin is not None
    assert process.stdout is not None
    frames: list[dict[str, object]] = []
    received: queue.Queue[dict[str, object] | None] = queue.Queue()

    def read_frames() -> None:
        assert process.stdout is not None
        for line in process.stdout:
            value = json.loads(line)
            if isinstance(value, dict):
                received.put(value)
        received.put(None)

    threading.Thread(target=read_frames, daemon=True).start()
    requested_path = "approval-proof.txt"
    approval_path = workspace / requested_path

    def wait_for(
        predicate: Callable[[dict[str, object]], bool],
        scenario: str,
        timeout: float = 150,
    ) -> dict[str, object]:
        deadline = time.monotonic() + timeout
        scanned = 0
        while True:
            while scanned < len(frames):
                frame = frames[scanned]
                scanned += 1
                if predicate(frame):
                    return frame
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise SystemExit(
                    f"{scenario} timed out; frames="
                    + json.dumps(frames, ensure_ascii=False)
                )
            try:
                value = received.get(timeout=remaining)
            except queue.Empty:
                continue
            if value is None:
                error = (
                    process.stderr.read()
                    if process.stderr is not None
                    else ""
                )
                raise SystemExit(
                    f"{scenario} RPC process ended early: {error}"
                )
            frames.append(value)

    seen_operations: set[str] = set()

    def approve(tool: str, decision: str) -> str:
        context_step = 0
        while True:
            approval = wait_for(
                lambda f: (
                    f.get("type") == "approval_request"
                    and f.get("operationId") not in seen_operations
                    and (f.get("tool") == tool or f.get("tool") == "host.context.read")
                )
                or f.get("type") == "response" and f.get("success") is False,
                tool + " approval")
            operation = approval.get("operationId")
            if approval.get("type") != "approval_request" or not isinstance(operation, str) or not operation or approval_path.exists():
                raise SystemExit(f"missing pre-effect approval for {tool}: {approval}")
            seen_operations.add(operation)
            actual_tool = approval.get("tool")
            if actual_tool == "apply_file_plan":
                assert approval["sessionApprovalAllowed"] is False
                assert approval["preview"]["plan_digest"] and approval["preview"]["plan_ref"]
            # The approval frame precedes the worker's return. Observe public
            # readiness before submitting the decision exactly once.
            deadline = time.monotonic() + 5
            sequence = 0
            step_id = f"{decision}-ctx-{context_step}" if actual_tool == "host.context.read" else decision
            while time.monotonic() < deadline:
                sequence += 1
                state_id = f"{step_id}-state-{sequence}"
                process.stdin.write(json.dumps(dict(id=state_id, type="get_state")) + "\n")
                process.stdin.flush()
                state = wait_for(lambda f: f.get("id") == state_id, "RPC readiness", deadline - time.monotonic())
                assert state.get("success") is True, state
                if state["data"]["isStreaming"] is False:
                    break
                time.sleep(.01)
            else:
                raise SystemExit("RPC did not retire the previous worker")
            process.stdin.write(json.dumps(dict(id=step_id, type="approve", operationId=operation)) + "\n")
            process.stdin.flush()
            reply = wait_for(lambda f: f.get("type") == "response" and f.get("id") == step_id,
                             str(actual_tool) + " acknowledgement")
            assert reply.get("success") is True, reply
            if actual_tool == "host.context.read":
                context_step += 1
                continue
            assert actual_tool == tool, approval
            return operation

    try:
        wait_for(
            lambda frame: frame.get("type") == "ready",
            "approval RPC ready",
        )
        uses_workspace_plugin = (
            spec.loopback_port is not None
            or (BINARY.parent.parent / "share/axyndra/plugins/workspace/axyndra.plugin.json").is_file()
        )
        prompt_message = (
            "Immediately call the workspace write tool (with path and content parameters, not write_resource) "
            f"with path set to {requested_path} and content set to the "
            "literal eight-character ASCII string \"approved\". "
            "If the write tool returns an application_plan instead of modifying the file directly, "
            "immediately call apply_file_plan with that exact plan_ref and plan_digest to complete the write. "
            "This is an isolated release-smoke workspace and each step is expected "
            "to pause for manual approval. Do not inspect the workspace, do not explain, "
            "and do not call any other tool."
        )
        process.stdin.write(
            json.dumps(
                {
                    "id": "approval-prompt",
                    "type": "prompt",
                    "message": prompt_message,
                }
            )
            + "\n"
        )
        process.stdin.flush()
        if uses_workspace_plugin:
            proposal = approve("plugin.axyndra:workspace.write", "approve-proposal")
            application = approve("apply_file_plan", "approve-application")
            assert proposal != application
        else:
            approve("write", "approval-decision")
        wait_for(
            lambda frame: (
                frame.get("type") == "agent_event"
                and isinstance(frame.get("event"), dict)
                and frame["event"].get("code")
                == "tool.execution_completed"
            ),
            "approved tool completion",
        )
        wait_for(
            lambda frame: (
                frame.get("type") == "agent_event"
                and isinstance(frame.get("event"), dict)
                and frame["event"].get("code") == "run.completed"
            ),
            "approved run completion",
        )
        if (
            not approval_path.is_file()
            or approval_path.read_text() != "approved"
        ):
            raise SystemExit(
                "approved write did not commit the expected content"
            )
    finally:
        if process.stdin is not None and not process.stdin.closed:
            process.stdin.close()
        try:
            process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait(timeout=5)
            raise
    assert process.returncode == 0, process.returncode
    if spec.loopback_port is not None:
        database = (home / "sessions/state.db").resolve(strict=True)
        with closing(sqlite3.connect(database.as_uri() + "?mode=ro", uri=True)) as db:
            rows = db.execute(
                "SELECT o.id,e.tool_id,o.state,r.outcome,o.run_id FROM operations o "
                "JOIN operation_effect_records e ON e.operation_id=o.id AND e.run_id=o.run_id "
                "JOIN operation_receipts r ON r.operation_id=o.id AND r.id=e.reserved_receipt_id "
                "WHERE o.id IN (?,?) ORDER BY o.rowid", (proposal, application)).fetchall()
            assert len(rows) == 2 and rows[0][4] == rows[1][4], rows
            assert [row[:4] for row in rows] == [
                (proposal, "plugin.axyndra:workspace.write", "committed", "completed"),
                (application, "apply_file_plan", "committed", "completed")], rows


def normal_output(spec: Provider) -> int:
    with provider_workspace(spec) as (home, workspace):
        output = require_success(
            run(
                BINARY,
                [
                    "--approval-mode",
                    "trusted",
                    "--print",
                    f"Reply with exactly: {MARKER}-{spec.protocol}",
                ],
                home=home,
                workspace=workspace,
            ),
            f"{spec.profile} {spec.protocol} output",
        )
        expected = f"{MARKER}-{spec.protocol}"
        if expected not in output:
            raise SystemExit(
                f"{spec.profile} output did not contain {expected!r}: "
                f"{output!r}"
            )
        return len(output)


def agent_loop_extended(spec: Provider) -> None:
    if not DRIVER.is_file():
        raise SystemExit(
            "provider driver is missing; run implementation_gate.sh first"
        )
    with provider_workspace(spec) as (home, workspace):
        proof = "axyndra-real-tool-proof"
        (workspace / "tool-proof.txt").write_text(proof + "\n")
        tool_frames = json_frames(
            run(
                BINARY,
                [
                    "--mode",
                    "json",
                    "--approval-mode", "trusted",
                    "Use the read tool exactly once to read tool-proof.txt. "
                    f"Then reply with exactly: {MARKER}-tool",
                ],
                home=home,
                workspace=workspace,
            ),
            f"{spec.profile} {spec.protocol} tool loop",
            0,
        )
        codes = event_codes(tool_frames)
        if (
            "tool.execution_started" not in codes
            or "tool.execution_completed" not in codes
            or "model.text_delta" not in codes
        ):
            raise SystemExit(
                "DeepSeek agent-loop tool loop missed required events: "
                + ",".join(codes)
            )

        if spec.loopback_port is not None:
            text = "".join(frame["event"]["text"] for frame in tool_frames
                           if frame.get("event", {}).get("code") == "model.text_delta")
            assert text == f"{MARKER}-tool", "missing read proof response"
        (workspace / "tool-proof.txt").unlink()
        rpc_approval_continue(spec, home, workspace)
        if spec.loopback_port is not None:
            outside = workspace.parent / "outside"
            outside.mkdir()
            denied = run(BINARY, ["--approval-mode", "trusted", "tools", "invoke",
                "plugin.axyndra:workspace.write", json.dumps({"path": "../outside/approval-proof.txt",
                                                             "content": "forbidden"})],
                home=home, workspace=workspace)
            # The host deliberately does not forward the plugin's path diagnostic.
            assert denied.returncode == 1 and "error[read_view.prepare_rejected]" in denied.stdout, denied.stdout
            assert not (outside / "approval-proof.txt").exists()

        cancel = require_success(
            run(
                DRIVER,
                ["cancel"],
                home=home,
                workspace=workspace,
            ),
            f"{spec.profile} {spec.protocol} cancellation",
        )
        if "cancel smoke passed" not in cancel:
            raise SystemExit(f"unexpected cancellation output: {cancel}")

        write_provider(home, spec, 1)
        timed_out = require_success(
            run(
                DRIVER,
                ["timeout"],
                home=home,
                workspace=workspace,
            ),
            f"{spec.profile} {spec.protocol} timeout",
        )
        if "timeout smoke passed" not in timed_out:
            raise SystemExit(f"unexpected timeout output: {timed_out}")

        write_provider(home, spec, 120_000)
        concurrent = require_success(
            run(
                DRIVER,
                ["concurrency"],
                home=home,
                workspace=workspace,
                timeout=240,
            ),
            f"{spec.profile} {spec.protocol} concurrent sessions",
        )
        if "concurrency smoke passed" not in concurrent:
            raise SystemExit(f"unexpected concurrency output: {concurrent}")


def messages_tool_arguments(spec: Provider) -> None:
    with provider_workspace(spec) as (home, workspace):
        (workspace / "first.cj").write_text("package first\n\nmain() {}\n")
        (workspace / "second.cj").write_text("package second\n")
        frames = json_frames(
            run(
                BINARY,
                [
                    "--mode",
                    "json",
                    "--approval-mode", "trusted",
                    "Count the lines in every .cj file in the current "
                    "directory. Use exactly one suitable tool, then reply "
                    f"with the total and the marker {MARKER}-messages-tool.",
                ],
                home=home,
                workspace=workspace,
            ),
            f"{spec.profile} Messages streamed tool arguments",
            0,
        )
        codes = event_codes(frames)
        if (
            "tool.execution_started" not in codes
            or "tool.execution_completed" not in codes
            or "model.text_delta" not in codes
        ):
            raise SystemExit(
                "DeepSeek Messages tool loop missed required events: "
                + ",".join(codes)
            )
        serialized = json.dumps(frames, ensure_ascii=False)
        text = "".join(
            str(event.get("text", ""))
            for frame in frames
            if isinstance((event := frame.get("event")), dict)
            and event.get("code") == "model.text_delta"
        )
        if (
            f"{MARKER}-messages-tool" not in text
            or "model.invalid_response" in serialized
            or "unexpected trailing input" in serialized
        ):
            raise SystemExit(
                "DeepSeek Messages tool loop did not complete cleanly: "
                + serialized
            )


def messages_task_arguments(spec: Provider) -> None:
    with provider_workspace(spec) as (home, workspace):
        (workspace / "first.cj").write_text("package first\n\nmain() {}\n")
        (workspace / "second.cj").write_text("package second\n")
        frames = json_frames(
            run(
                BINARY,
                [
                    "--mode",
                    "json",
                    "--approval-mode", "trusted",
                    "Delegate exactly one child agent with the task tool to "
                    "count the total lines in every .cj file in the current "
                    "directory. After the child returns, reply with the total "
                    f"and the marker {MARKER}-messages-task.",
                ],
                home=home,
                workspace=workspace,
                timeout=240,
            ),
            f"{spec.profile} Messages streamed task arguments",
            0,
        )
        codes = event_codes(frames)
        serialized = json.dumps(frames, ensure_ascii=False)
        text = "".join(
            str(event.get("text", ""))
            for frame in frames
            if isinstance((event := frame.get("event")), dict)
            and event.get("code") == "model.text_delta"
        )
        if (
            "tool.execution_started" not in codes
            or "tool.execution_completed" not in codes
            or f"{MARKER}-messages-task" not in text
            or "model.invalid_response" in serialized
        ):
            raise SystemExit(
                "DeepSeek Messages task loop did not complete cleanly: "
                + serialized
            )


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--approval-only", action="store_true")
    parser.add_argument("--messages-tool-only", action="store_true")
    parser.add_argument("--messages-task-only", action="store_true")
    parser.add_argument("--loopback-port", type=int)
    args = parser.parse_args()
    if args.loopback_port is not None:
        port = args.loopback_port
        if not 1 <= port <= 65535:
            parser.error("invalid loopback port")
        base = f"http://127.0.0.1:{port}"
        responses = Provider("mock-responses", "mock", "responses", base, "blackbox-model", "test-key", port)
        messages = Provider("mock-messages", "mock", "messages", base, "blackbox-model", "test-key", port)
        normal_output(responses)
        normal_output(messages)
        agent_loop_extended(responses)
        print("loopback provider smoke passed")
        return
    credential = required("DEEPSEEK_API_KEY")
    deepseek = Provider(
        "deepseek-openai",
        "deepseek",
        protocol("AXYNDRA_REAL_OPENAI_PROTOCOL", "completions"),
        os.environ.get(
            "AXYNDRA_REAL_OPENAI_BASE_URL",
            "https://api.deepseek.com",
        ).rstrip("/"),
        os.environ.get(
            "AXYNDRA_REAL_OPENAI_MODEL",
            "deepseek-v4-flash",
        ).strip(),
        credential,
    )
    anthropic = Provider(
        "deepseek-anthropic",
        "anthropic",
        "messages",
        os.environ.get(
            "AXYNDRA_REAL_ANTHROPIC_BASE_URL",
            "https://api.deepseek.com/anthropic",
        ).rstrip("/"),
        os.environ.get(
            "AXYNDRA_REAL_ANTHROPIC_MODEL",
            "deepseek-v4-flash",
        ).strip(),
        credential,
    )
    if args.approval_only:
        with provider_workspace(deepseek) as (home, workspace):
            rpc_approval_continue(deepseek, home, workspace)
        print("real provider smoke passed: approval continuation")
        return
    if args.messages_tool_only:
        messages_tool_arguments(anthropic)
        print(
            "real provider smoke passed: "
            "DeepSeek Anthropic Messages streamed tool arguments"
        )
        return
    if args.messages_task_only:
        messages_task_arguments(anthropic)
        print(
            "real provider smoke passed: "
            "DeepSeek Anthropic Messages streamed task arguments"
        )
        return
    deepseek_chars = normal_output(deepseek)
    anthropic_chars = normal_output(anthropic)
    agent_loop_extended(deepseek)
    print(
        "real provider smoke passed: "
        f"DeepSeek {deepseek.protocol} "
        f"({deepseek_chars} chars, tool, approval-continue, "
        "cancel, timeout, concurrency), "
        f"DeepSeek Anthropic Messages ({anthropic_chars} chars)"
    )


if __name__ == "__main__":
    main()
