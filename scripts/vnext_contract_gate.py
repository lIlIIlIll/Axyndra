#!/usr/bin/env python3
"""Run the focused axyndra vNext architecture contracts.

This is intentionally not a release gate. It proves the new semantic-owner,
durability, lifecycle, projection, child-run, and skill boundaries without
claiming real-provider, PTY, packaging, or full-workspace coverage.
"""

from __future__ import annotations

import argparse
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import subprocess
import sys
import time


CONTRACTS = (
    "agent_core_contract",
    "model_adapters_contract",
    "tool_runtime_contract",
    "thread_runtime_contract",
    "thread_runtime_integration_contract",
    "public_client_request_custody_contract",
    "product_thread_runtime_contract",
    "thread_scale_vnext_contract",
    "app_protocol_vnext_contract",
    "agent_store_contract",
    "sqlite_run_repository_contract",
    "run_lifecycle_vnext_contract",
    "context_projector_vnext_contract",
    "operation_domain_vnext_contract",
    "child_run_vnext_contract",
    "skill_runtime_vnext_contract",
    "app_mailbox_vnext_contract",
    "chaos_contract",
)


def git_value(repo: Path, *arguments: str) -> str | None:
    try:
        result = subprocess.run(
            ["git", *arguments],
            cwd=repo,
            check=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
        )
    except (OSError, subprocess.CalledProcessError):
        return None
    return result.stdout.strip() or None


def parse_shard(spec: str) -> tuple[int, int]:
    parts = spec.split("/")
    if len(parts) != 2:
        raise ValueError(f"invalid --shard value: {spec}")
    index, total = int(parts[0]), int(parts[1])
    if total < 1 or index < 0 or index >= total:
        raise ValueError(f"invalid --shard range: {spec}")
    return index, total


def selected_contracts(shard: tuple[int, int] | None = None) -> tuple[str, ...]:
    if shard is None:
        return CONTRACTS
    index, total = shard
    return tuple(CONTRACTS[index::total])


def write_evidence(
    repo: Path,
    sdk_root: Path | None,
    started: float,
    result: str,
    records: list[dict[str, object]],
    included: tuple[str, ...] = CONTRACTS,
) -> bool:
    destination = os.environ.get("AXYNDRA_EVIDENCE_DIR", "")
    if not destination:
        return True
    try:
        output = Path(destination)
        output.mkdir(parents=True, exist_ok=True)
        manifest = {
            "schema_version": 1,
            "gate": "vnext-focused",
            "result": result,
            "generated_at_utc": datetime.now(timezone.utc).isoformat(),
            "elapsed_seconds": round(time.monotonic() - started, 3),
            "commit": git_value(repo, "rev-parse", "HEAD"),
            "tree": git_value(repo, "rev-parse", "HEAD^{tree}"),
            "sdk_root": str(sdk_root) if sdk_root is not None else None,
            "scope": {
                "includes": list(included),
                "excludes": [
                    "provider_real_smoke",
                    "pty_and_tui_gates",
                    "package_readiness",
                    "full_release_gate",
                ],
            },
            "contracts": records,
        }
        (output / "vnext-contract-summary.json").write_text(
            json.dumps(manifest, ensure_ascii=False, indent=2, sort_keys=True) + "\n",
            encoding="utf-8",
        )
    except (OSError, TypeError, ValueError) as error:
        print(f"vNext evidence write failed: {error}", file=sys.stderr)
        return False
    return True


def run(command: list[str], *, cwd: Path, env: dict[str, str]) -> None:
    print(f"[vnext] {cwd.name}: {' '.join(command)}", flush=True)
    subprocess.run(command, cwd=cwd, env=env, check=True)



def run_product_contracts(wrapper: Path, package: Path, repo: Path, env: dict[str, str]) -> None:
    # These independent Product fixtures retain legacy Raw metadata on their
    # original bank. A fresh process owns each fixture; no close is a DATA ACK.
    # The original no-argument aggregate entry remains available for diagnosis.
    for flag in (
        "--registry-worker-refusal-contract",
        "--plugin-acquisition-contract",
        "--ast-plugin-contract",
        "--ast-edit-plugin-contract",
        "--program-budget-contract",
        "--program-cancellation-recovery-contract",
        "--core-and-recovery-contract",
    ):
        run([str(wrapper), "target/release/bin/main", flag], cwd=package, env=env)
    # Includes both original compound broker entries and all lifecycle cases.
    target = Path(subprocess.check_output([str(wrapper), "--print-cjpm-target"],
                  cwd=package, env=env, text=True).strip())
    evidence = Path(env.get("AXYNDRA_EVIDENCE_DIR", str(repo / "target/gate-evidence"))).resolve()
    run([sys.executable, str(repo / "scripts/readonly_bridge_lifecycle_gate.py"),
         "--binary", str(target / "release/bin/main"),
         "--output-dir", str(evidence / ("readonly-bridge-" + str(time.time_ns())))],
        cwd=repo, env=env)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--sdk-root",
        default=os.environ.get("CANGJIE_SDK_ROOT", ""),
        help="Cangjie SDK root containing cjpm (or set CANGJIE_SDK_ROOT)",
    )
    parser.add_argument(
        "--shard",
        default=None,
        help="run only shard INDEX/TOTAL of CONTRACTS (e.g. 0/3)",
    )
    parser.add_argument(
        "--plugin-fixtures-manifest",
        type=Path,
        default=None,
        help="reuse verified prebuilt plugin fixtures from product_unit_gate manifest",
    )
    args = parser.parse_args()
    shard = parse_shard(args.shard) if args.shard else None
    contracts = selected_contracts(shard)
    repo = Path(__file__).resolve().parent.parent
    started = time.monotonic()
    records: list[dict[str, object]] = []
    sdk_root = Path(args.sdk_root).expanduser() if args.sdk_root else None
    if sdk_root is None or not any(
        candidate.exists()
        for candidate in (
            sdk_root / "tools" / "bin" / "cjpm",
            sdk_root / "cangjie" / "tools" / "bin" / "cjpm",
        )
    ):
        print(
            "vNext contract gate failed: --sdk-root must contain "
            "tools/bin/cjpm or cangjie/tools/bin/cjpm",
            file=sys.stderr,
        )
        write_evidence(repo, sdk_root, started, "failed", records)
        return 2
    wrapper = repo / "scripts" / "pinned_cangjie"
    env = os.environ.copy()
    env["DISABLE_ZOXIDE"] = "1"
    env["CANGJIE_SDK_ROOT"] = str(sdk_root)
    env.setdefault("cjHeapSize", "1024MB")
    try:
        if shard is None or shard[0] == 0:
            run([sys.executable, "scripts/vnext_contract_gate_test.py"], cwd=repo, env=env)
            run([sys.executable, "scripts/vnext_fixture_gate_test.py"], cwd=repo, env=env)
            run([sys.executable, "scripts/vnext_baseline_test.py"], cwd=repo, env=env)
            run([sys.executable, "scripts/vnext_fixture_gate.py"], cwd=repo, env=env)
        # This gate precedes workspace unit tests in CI. Build its native
        # process fixtures here so the product broker contract never skips
        # the independent executable path or depends on a developer artifact.
        fixture = repo / "support_tests" / "native_plugin_fixture"
        run([sys.executable, str(fixture / "check.py")], cwd=repo, env=env)
        env["AXYNDRA_NATIVE_PLUGIN_FIXTURE"] = str(fixture / "target" / "native-plugin")
        env["AXYNDRA_NATIVE_TOOL_PLUGIN_FIXTURE"] = str(fixture / "target" / "tool" / "native-plugin-tool")
        env["AXYNDRA_NATIVE_SERVICE_PLUGIN_FIXTURE"] = str(fixture / "target" / "service" / "native-plugin-service")
        required_plugins = (
            ("compaction", "AXYNDRA_COMPACTION_PLUGIN_PACKAGE", "prepare_compaction_plugin.py"),
            ("ast", "AXYNDRA_AST_PLUGIN_PACKAGE", "prepare_ast_plugin.py"),
            ("workspace", "AXYNDRA_WORKSPACE_PLUGIN_PACKAGE", "prepare_workspace_plugin.py"),
            ("program", "AXYNDRA_PROGRAM_PLUGIN_PACKAGE", "prepare_program_plugin.py"),
            ("shell_readonly", "AXYNDRA_SHELL_READONLY_PLUGIN_PACKAGE", "prepare_shell_readonly_plugin.py"),
        )
        if args.plugin_fixtures_manifest is not None:
            from product_unit_gate import bundled_plugin_specs, load_bundled_plugin_fixtures
            wanted = {name for name, _, _ in required_plugins}
            specs = [spec for spec in bundled_plugin_specs(repo) if spec[0] in wanted]
            for row in load_bundled_plugin_fixtures(repo, args.plugin_fixtures_manifest, specs):
                env[row["environment"]] = row["package"]
        else:
            for _name, variable, preparer in required_plugins:
                env[variable] = subprocess.check_output(
                    [sys.executable, str(repo / "scripts" / preparer)], cwd=repo, env=env, text=True,
                ).strip()
        for name in contracts:
            package = repo / "support_tests" / name
            contract_started = time.monotonic()
            try:
                run([str(wrapper), "cjpm", "build"], cwd=package, env=env)
                if name == "product_thread_runtime_contract":
                    run_product_contracts(wrapper, package, repo, env)
                else:
                    run([str(wrapper), "target/release/bin/main"], cwd=package, env=env)
            except (OSError, subprocess.CalledProcessError):
                records.append({
                    "name": name,
                    "status": "failed",
                    "elapsed_seconds": round(time.monotonic() - contract_started, 3),
                })
                raise
            records.append({
                "name": name,
                "status": "passed",
                "elapsed_seconds": round(time.monotonic() - contract_started, 3),
            })
    except (OSError, subprocess.CalledProcessError, RuntimeError, ValueError) as error:
        write_evidence(repo, sdk_root, started, "failed", records, included=contracts)
        print(f"vNext contract gate failed: {error}", file=sys.stderr)
        return 1
    elapsed = time.monotonic() - started
    if not write_evidence(repo, sdk_root, started, "passed", records, included=contracts):
        return 1
    print(
        f"vNext focused contract gate passed contracts={len(contracts)} "
        f"elapsed_seconds={elapsed:.3f}",
        flush=True,
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
