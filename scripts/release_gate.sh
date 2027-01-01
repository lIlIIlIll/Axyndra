#!/usr/bin/env bash
set -euo pipefail

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
gate_kind=${AXYNDRA_GATE_KIND:-release}
if [[ "$gate_kind" != "release" && "$gate_kind" != "implementation" ]]; then
  printf 'unsupported AXYNDRA_GATE_KIND: %s\n' "$gate_kind" >&2
  exit 2
fi

if [[ "$gate_kind" == "release" ]]; then
  if [[ "${AXYNDRA_REAL_SMOKE:-0}" != "1" ]]; then
    printf '%s\n' \
      'release gate requires AXYNDRA_REAL_SMOKE=1 and DEEPSEEK_API_KEY' \
      >&2
    exit 2
  fi
  if [[ -z "${DEEPSEEK_API_KEY:-}" ]]; then
    printf 'release gate requires DEEPSEEK_API_KEY\n' >&2
    exit 2
  fi
fi

mapfile -t contracts < "$root/scripts/release_contracts.txt"
contract_timeout_seconds=${AXYNDRA_CONTRACT_TIMEOUT_SECONDS:-180}
if [[ ! "$contract_timeout_seconds" =~ ^[1-9][0-9]*$ ]]; then
  printf 'AXYNDRA_CONTRACT_TIMEOUT_SECONDS must be a positive integer\n' >&2
  exit 2
fi
for contract in "${contracts[@]}"; do
  if [[ ! -f "$root/support_tests/$contract/cjpm.toml" ||
        ! -d "$root/support_tests/$contract/src" ]]; then
    printf 'release contract source closure is missing: %s\n' "$contract" >&2
    exit 2
  fi
done

cd "$root"
python3 scripts/tracked_artifact_gate.py
python3 scripts/docs_gate.py
exact_toolchain=0
if [[ "$gate_kind" == release ]]; then
  exact_toolchain=1
fi
sdk_root=$(AXYNDRA_REQUIRE_EXACT_TOOLCHAIN="$exact_toolchain" DISABLE_ZOXIDE=1 "$root/scripts/check_sdk.sh")
source "$root/scripts/sdk_paths.sh"
stdx_root=$(resolve_cangjie_stdx_path "$sdk_root")
# Freeze the already validated, canonical SDK root for every nested
# pinned_cangjie invocation. The user-facing SDK selector may be a mutable
# symlink (for example daily) and a full gate can run across a rotation.
export AXYNDRA_SDK_ROOT="$sdk_root"
export CANGJIE_SDK_ROOT="$sdk_root"
export CANGJIE_STDX_PATH="$stdx_root"
export LD_LIBRARY_PATH="$root/libs/process4cj/native:$stdx_root:$sdk_root/runtime/lib/linux_x86_64_cjnative:$sdk_root/tools/lib"
# The unit gate compiles and checks these independent process plugins. Keep
# their paths available for the standalone release contracts that follow it.
export AXYNDRA_NATIVE_PLUGIN_FIXTURE="$root/support_tests/native_plugin_fixture/target/native-plugin"
export AXYNDRA_NATIVE_TOOL_PLUGIN_FIXTURE="$root/support_tests/native_plugin_fixture/target/tool/native-plugin-tool"
export AXYNDRA_NATIVE_SERVICE_PLUGIN_FIXTURE="$root/support_tests/native_plugin_fixture/target/service/native-plugin-service"
AXYNDRA_AST_PLUGIN_PACKAGE=$(python3 "$root/scripts/prepare_ast_plugin.py")
export AXYNDRA_AST_PLUGIN_PACKAGE
AXYNDRA_SKILLS_PLUGIN_PACKAGE=$(python3 "$root/scripts/prepare_skills_plugin.py")
export AXYNDRA_SKILLS_PLUGIN_PACKAGE
AXYNDRA_CODING_DISTRIBUTION=$(python3 "$root/scripts/prepare_coding_distribution_fixture.py" --package "$AXYNDRA_SKILLS_PLUGIN_PACKAGE")
export AXYNDRA_CODING_DISTRIBUTION
AXYNDRA_COMPACTION_PLUGIN_PACKAGE=$(python3 "$root/scripts/prepare_compaction_plugin.py")
export AXYNDRA_COMPACTION_PLUGIN_PACKAGE
AXYNDRA_WORKFLOW_PLUGIN_PACKAGE=$(python3 "$root/scripts/prepare_workflow_plugin.py")
export AXYNDRA_WORKFLOW_PLUGIN_PACKAGE
# Unit-gate child environments cannot prepare the later standalone contracts.
AXYNDRA_WORKSPACE_PLUGIN_PACKAGE=$(python3 "$root/scripts/prepare_workspace_plugin.py")
export AXYNDRA_WORKSPACE_PLUGIN_PACKAGE
AXYNDRA_PROGRAM_PLUGIN_PACKAGE=$(python3 "$root/scripts/prepare_program_plugin.py")
export AXYNDRA_PROGRAM_PLUGIN_PACKAGE
AXYNDRA_SHELL_PLUGIN_PACKAGE=$(python3 "$root/scripts/prepare_shell_plugin.py")
export AXYNDRA_SHELL_PLUGIN_PACKAGE
AXYNDRA_SHELL_READONLY_PLUGIN_PACKAGE=$(python3 "$root/scripts/prepare_shell_readonly_plugin.py")
export AXYNDRA_SHELL_READONLY_PLUGIN_PACKAGE
# Standalone contracts execute after the unit-gate Python process exits;
# child-process environment changes cannot supply their package locations.
AXYNDRA_MEMORY_PLUGIN_PACKAGE=$(python3 "$root/scripts/prepare_memory_plugin.py")
export AXYNDRA_MEMORY_PLUGIN_PACKAGE
# The latest-journal application cases require their own freshly built
# latest-context package; no other helper supplies this variable.
AXYNDRA_MEMORY_LATEST_CONTEXT_PLUGIN_PACKAGE=$(python3 "$root/scripts/prepare_memory_latest_context_plugin.py")
export AXYNDRA_MEMORY_LATEST_CONTEXT_PLUGIN_PACKAGE
AXYNDRA_MODEL_PROVIDER_PLUGIN_PACKAGE=$(bash "$root/scripts/prepare_model_provider_plugin.sh")
export AXYNDRA_MODEL_PROVIDER_PLUGIN_PACKAGE
# `lsp` and `debug` are plugins now; direct_runtime_sandbox_contract drives their
# installed services, so both packages must exist in this environment. The unit
# gate builds them for its own child process only and never exports them.
AXYNDRA_LSP_PLUGIN_PACKAGE=$(python3 "$root/scripts/prepare_language_plugin.py" --plugin lsp)
export AXYNDRA_LSP_PLUGIN_PACKAGE
AXYNDRA_DAP_PLUGIN_PACKAGE=$(python3 "$root/scripts/prepare_language_plugin.py" --plugin dap)
export AXYNDRA_DAP_PLUGIN_PACKAGE
AXYNDRA_EVAL_PLUGIN_PACKAGE=$(python3 "$root/scripts/prepare_eval_plugin.py")
export AXYNDRA_EVAL_PLUGIN_PACKAGE
python3 scripts/command_probe_native_test.py --sandbox
python3 scripts/product_unit_gate.py
"$root/scripts/pinned_cangjie" cjpm build -m agent_app -o agent_app
package_root=$(mktemp -d -t axyndra-candidate.XXXXXX)
candidate=$(
  AXYNDRA_DISTRIBUTION="${AXYNDRA_DISTRIBUTION:-coding}" \
  AXYNDRA_SDK_ROOT="$sdk_root" \
  AXYNDRA_PACKAGE_ROOT="$package_root" \
    "$root/scripts/package_candidate.sh"
)
if [[ -n "${AXYNDRA_EVIDENCE_DIR:-}" ]]; then
  mkdir -p -- "$AXYNDRA_EVIDENCE_DIR"
  printf '%s\n' "$candidate" > "$AXYNDRA_EVIDENCE_DIR/candidate-path.txt"
  printf '%s\n' "$package_root" > "$AXYNDRA_EVIDENCE_DIR/package-root-path.txt"
fi
"$root/scripts/pinned_cangjie" cjc -v \
  > "$package_root/diagnostics/cjc-version.txt" 2>&1
"$root/scripts/pinned_cangjie" cjpm --version \
  > "$package_root/diagnostics/cjpm-version.txt" 2>&1
bash scripts/architecture_gate.sh
python3 scripts/tui_visual_showcase_test.py
python3 scripts/tui_golden_evidence_test.py
python3 scripts/vnext_contract_gate.py --sdk-root "$sdk_root"
AXYNDRA_PACKAGE_TECHNICAL_ONLY=1 \
AXYNDRA_SDK_ROOT="$sdk_root" \
  bash scripts/package_readiness_gate.sh
bash scripts/mcp_conformance_gate.sh

for contract in "${contracts[@]}"; do
  printf 'release contract: %s\n' "$contract"
  contract_root="$root/support_tests/$contract"
  (
    cd "$contract_root"
    "$root/scripts/pinned_cangjie" cjpm clean
    "$root/scripts/pinned_cangjie" cjpm build
    timeout --foreground --signal=TERM --kill-after=5s \
      "${contract_timeout_seconds}s" \
      "$root/scripts/pinned_cangjie" target/release/bin/main
  )
done

# This contract owns a malicious loopback fixture and therefore cannot use the
# generic no-argument executable runner above.
timeout --foreground --signal=TERM --kill-after=5s \
  "${contract_timeout_seconds}s" \
  bash support_tests/native_provider_security_contract/check.sh

(
  cd "$root/support_tests/provider_driver"
  "$root/scripts/pinned_cangjie" cjpm clean
  "$root/scripts/pinned_cangjie" cjpm build
)

AXYNDRA_BINARY="$candidate" python3 support_tests/setup_blackbox/check.py
AXYNDRA_BINARY="$candidate" python3 support_tests/package_candidate_clean_env/check.py
AXYNDRA_BINARY="$candidate" python3 support_tests/provider_profiles_blackbox/check.py
AXYNDRA_BINARY="$candidate" python3 support_tests/entry_modes_blackbox/check.py
AXYNDRA_BINARY="$candidate" python3 support_tests/acp_blackbox/check.py
AXYNDRA_SKIP_APP_BUILD=1 AXYNDRA_BINARY="$candidate" bash scripts/product_regression_gate.sh
bash support_tests/provider_blackbox/check.sh "$candidate"
if [[ "$gate_kind" == "release" ]]; then
  AXYNDRA_BINARY="$candidate" python3 support_tests/provider_real_smoke/check.py
fi

python3 scripts/cold_start_gate.py \
  --candidate "$candidate" \
  --diagnostics "$package_root/diagnostics"
AXYNDRA_BINARY="$candidate" \
  python3 support_tests/plugin_performance_baseline/check.py \
  | tee "$package_root/diagnostics/plugin-performance.jsonl"
python3 scripts/tui_golden_gate.py \
  --candidate "$candidate --fixture" \
  --workflow-package "$AXYNDRA_WORKFLOW_PLUGIN_PACKAGE" \
  --scenario cards \
  --scenario default \
  --scenario initial-prompt \
  --scenario todo \
  --scenario ask
python3 scripts/tui_performance_gate.py \
  --candidate "$candidate --fixture"
AGENT_TUI_HEADLESS=1 \
AGENT_TUI_HEADLESS_DOCUMENT_PERF=1 \
  "$candidate" --fixture
AGENT_TUI_HEADLESS=1 \
AGENT_TUI_HEADLESS_COMPOSER_PERF=1 \
  "$candidate" --fixture
tui_setup_home=$(mktemp -d -t axyndra-tui-setup.XXXXXX)
trap 'rm -rf -- "$tui_setup_home"' EXIT
tui_setup_output=$(
  AXYNDRA_HOME="$tui_setup_home" \
  AGENT_TUI_HEADLESS=1 \
  AGENT_TUI_HEADLESS_SETUP=1 \
    "$candidate"
)
printf '%s\n' "$tui_setup_output"
if [[ "$tui_setup_output" != *"tui golden ok sizes="* ]]; then
  printf 'tui setup smoke did not report semantic success\n' >&2
  exit 1
fi
test -f "$tui_setup_home/config.yml"
test -f "$tui_setup_home/providers.yml"
test -f "$tui_setup_home/models.yml"
rm -rf -- "$tui_setup_home"
trap - EXIT

if [[ "$gate_kind" == "release" ]]; then
  printf 'axyndra release gate passed\n'
else
  printf 'axyndra implementation gate passed (real-provider smoke not run)\n'
fi
