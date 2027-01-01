#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
binary="${1:-$repo_root/target/release/bin/agent_app}"
sdk_root=$(DISABLE_ZOXIDE=1 "$repo_root/scripts/check_sdk.sh")
source "$repo_root/scripts/sdk_paths.sh"
stdx_root=$(resolve_cangjie_stdx_path "$sdk_root")
export CANGJIE_STDX_PATH="$stdx_root"
export LD_LIBRARY_PATH="$repo_root/libs/process4cj/native:$stdx_root:$sdk_root/runtime/lib/linux_x86_64_cjnative:$sdk_root/tools/lib"
driver_root="$repo_root/support_tests/provider_driver"
driver="$driver_root/target/release/bin/main"
requested_port="${AGENT_BLACKBOX_PORT:-0}"
work="$(mktemp -d)"
port_file="$work/mock-port"

cleanup() {
  if [[ -n "${server_pid:-}" ]]; then
    kill "$server_pid" 2>/dev/null || true
    wait "$server_pid" 2>/dev/null || true
  fi
  if [[ "${AXYNDRA_KEEP_BLACKBOX_WORK:-0}" != "1" ]]; then
    rm -rf "$work"
  else
    printf 'provider blackbox work retained: %s\n' "$work" >&2
  fi
}
trap cleanup EXIT

(
  cd "$driver_root"
  "$repo_root/scripts/pinned_cangjie" cjpm build
)

python3 "$repo_root/support_tests/provider_blackbox/mock_server.py" \
  --port "$requested_port" --port-file "$port_file" &
server_pid=$!

for _ in {1..50}; do
  if ! kill -0 "$server_pid" 2>/dev/null; then
    wait "$server_pid"
    echo "provider blackbox mock server exited before publishing its port" >&2
    exit 1
  fi
  if [[ -s "$port_file" ]]; then
    break
  fi
  sleep 0.02
done
if [[ ! -s "$port_file" ]]; then
  echo "provider blackbox mock server did not publish its port" >&2
  exit 1
fi
port="$(<"$port_file")"
ready=0
for _ in {1..50}; do
  if ! kill -0 "$server_pid" 2>/dev/null; then
    wait "$server_pid"
    echo "provider blackbox mock server exited before becoming ready" >&2
    exit 1
  fi
  if python3 -c "import socket; s=socket.create_connection(('127.0.0.1',$port),.1); s.close()" 2>/dev/null; then
    ready=1
    break
  fi
  sleep 0.02
done
if [[ "$ready" != "1" ]]; then
  echo "provider blackbox mock server did not become ready" >&2
  exit 1
fi

home="$work/home"
mkdir -p "$home/credentials"
printf '%s' 'test-key' > "$home/credentials/mock-responses.key"
printf '%s' 'test-key' > "$home/credentials/mock-messages.key"
chmod 600 "$home/credentials/mock-responses.key"
chmod 600 "$home/credentials/mock-messages.key"

write_config() {
  local timeout_millis="$1"
  local base_url="${2:-http://127.0.0.1:$port}"
  printf '%s\n' \
    'schema_version: 1' \
    'default_model: mock-responses/blackbox-model' \
    > "$home/config.yml"
  printf '%s\n' \
    'models:' \
    '  - id: blackbox-model' \
    '    provider: mock-responses' \
    '    thinking:' \
    '      mode: effort' \
    '      levels: [minimal, low, medium, high, xhigh, max]' \
    '  - id: blackbox-model' \
    '    provider: mock-messages' \
    '    thinking:' \
    '      mode: budget' \
    '      levels: [minimal, low, medium, high, xhigh, max]' \
    > "$home/models.yml"
  printf '%s\n' \
    'providers:' \
    '  - id: mock-responses' \
    '    provider: mock' \
    '    protocol: responses' \
    '    dialect: openai_responses' \
    "    base_url: $base_url" \
    '    api_key_env: AGENT_BLACKBOX_UNUSED' \
    "    timeout_millis: $timeout_millis" \
    '  - id: mock-messages' \
    '    provider: mock' \
    '    protocol: messages' \
    '    dialect: anthropic_messages' \
    "    base_url: $base_url" \
    '    api_key_env: AGENT_BLACKBOX_UNUSED' \
    "    timeout_millis: $timeout_millis" \
    > "$home/providers.yml"
  python3 "$repo_root/support_tests/provider_blackbox/configure.py" "$binary" "$home" "$base_url"
}

write_config 120000
export AXYNDRA_HOME="$home"

responses="$(
  cd "$work"
  "$binary" --approval-mode trusted --print "responses blackbox"
)" || { printf '%s\n' "$responses" >&2; exit 1; }
printf '%s\n' 'tool fixture' > "$work/tool.txt"
tool_loop="$(
  cd "$work"
  "$binary" --approval-mode trusted --print \
    "tool-blackbox: read tool.txt"
)" || { printf '%s\n' "$tool_loop" >&2; exit 1; }
messages="$(
  cd "$work"
  "$binary" --approval-mode trusted --model mock-messages/blackbox-model \
    --print "messages blackbox"
)" || { printf '%s\n' "$messages" >&2; exit 1; }
cancel="$(
  cd "$work"
  "$repo_root/scripts/pinned_cangjie" "$driver" cancel
)" || { printf '%s\n' "$cancel" >&2; exit 1; }
[[ "$cancel" == *"cancel smoke passed"* ]]
[[ ! -e "$work/cancel-stream-started" ]]
(
  cd "$work"
  "$repo_root/scripts/pinned_cangjie" "$driver" cancel-stream
)
[[ -f "$work/cancel-stream-started" ]]
python3 - "$home/sessions/state.db" <<'PY'
from contextlib import closing
from pathlib import Path
import sqlite3
import sys

with closing(sqlite3.connect(Path(sys.argv[1]).resolve(strict=True).as_uri() + "?mode=ro", uri=True)) as db:
    runs = db.execute("SELECT id,state,cancellation_reason FROM runs ORDER BY rowid DESC LIMIT 2").fetchall()
    assert len(runs) == 2 and all(state == "cancelled" and reason.startswith("run.cancelled:")
                                  for _, state, reason in runs), runs
    stream, early = runs
    assert db.execute("SELECT count(*) FROM model_attempts WHERE run_id=?", (early[0],)).fetchone() == (0,)
    attempts = db.execute("SELECT lifecycle,failure_kind,dispatch_started_at_millis IS NOT NULL "
                          "FROM model_attempts WHERE run_id=?", (stream[0],)).fetchall()
    assert attempts == [("cancelled", "user_cancelled", 1)], attempts
print("early and in-stream cancellation receipts verified")
PY
write_config 100
timeout="$(
  cd "$work"
  "$repo_root/scripts/pinned_cangjie" "$driver" timeout
)" || { printf '%s\n' "$timeout" >&2; exit 1; }
write_config 120000
concurrency="$(
  cd "$work"
  "$repo_root/scripts/pinned_cangjie" "$driver" concurrency
)" || { printf '%s\n' "$concurrency" >&2; exit 1; }
if "$binary" --approval-mode trusted --print "provider-error" \
  > "$work/provider-error.log" 2>&1; then
  echo "provider error smoke unexpectedly succeeded" >&2
  exit 1
fi
if ! grep -q 'model.rate_limited' "$work/provider-error.log"; then
  cat "$work/provider-error.log" >&2
  exit 1
fi
for case in \
  'authentication-401:model.authentication' \
  'authorization-403:model.authentication' \
  'request-timeout-408:model.timeout' \
  'gateway-timeout-504:model.timeout' \
  'provider-failure-500:model.provider_error'; do
  prompt="${case%%:*}"
  expected="${case#*:}"
  log="$work/$prompt.log"
  if "$binary" --approval-mode trusted --print "$prompt" > "$log" 2>&1; then
    echo "$prompt unexpectedly succeeded" >&2
    exit 1
  fi
  if ! grep -q "$expected" "$log"; then
    cat "$log" >&2
    exit 1
  fi
  if grep -q '__AXYNDRA_HTTP_STATUS__' "$log"; then
    echo "curl HTTP marker leaked into $prompt diagnostics" >&2
    cat "$log" >&2
    exit 1
  fi
done
if "$binary" --approval-mode trusted --print "context-overflow" \
  > "$work/context-overflow.log" 2>&1; then
  echo "context overflow smoke unexpectedly succeeded" >&2
  exit 1
fi
if ! grep -q 'model.context_exceeded' "$work/context-overflow.log"; then
  cat "$work/context-overflow.log" >&2
  exit 1
fi
write_config 500 "http://127.0.0.1:9"
before_network=$(python3 - "$home/sessions/state.db" <<'PY'
import sqlite3, sys
from contextlib import closing
from pathlib import Path
with closing(sqlite3.connect(Path(sys.argv[1]).resolve(strict=True).as_uri() + "?mode=ro", uri=True)) as db:
    print(db.execute("SELECT max(rowid) FROM runs").fetchone()[0])
PY
)
if "$binary" --approval-mode trusted --print "network-interruption" \
  > "$work/network.log" 2>&1; then
  echo "network interruption smoke unexpectedly succeeded" >&2
  exit 1
fi
if ! grep -Fq 'error[http.exchange_outcome_unknown]' "$work/network.log"; then
  cat "$work/network.log" >&2
  exit 1
fi
python3 - "$home/sessions/state.db" "$before_network" <<'PY'
import json, sqlite3, sys
from contextlib import closing
from pathlib import Path

with closing(sqlite3.connect(Path(sys.argv[1]).resolve(strict=True).as_uri() + "?mode=ro", uri=True)) as db:
    [run] = db.execute("SELECT r.id,r.state,r.finished_at_millis,r.app_snapshot,t.state,t.active_run_id "
                       "FROM runs r JOIN turns t ON t.id=r.turn_id AND t.thread_id=r.thread_id "
                       "WHERE r.rowid>?", (int(sys.argv[2]),)).fetchall()
    assert run[1] == "recovery_required" and run[2] is not None and run[4:] == ("failed", None)
    snapshot = json.loads(run[3])
    error = snapshot["error"]
    assert snapshot["status"] == run[1] and error["kind"] == "recovery_required"
    assert error["code"] == "http.exchange_outcome_unknown"
    assert error["retryable"] is False and error["fallback_allowed"] is False
    attempts = db.execute("SELECT attempt_no,lifecycle,failure_kind,dispatch_state,"
                          "dispatch_started_at_millis IS NOT NULL,completed_at_millis IS NOT NULL "
                          "FROM model_attempts WHERE run_id=?", (run[0],)).fetchall()
    assert attempts == [(1, "failed", error["code"], "dispatch_claimed", 1, 1)], attempts
print("unknown HTTP outcome: one dispatch, recovery required, no retry or fallback")
PY

[[ "$responses" == *"responses-ok"* ]]
[[ "$tool_loop" == *"tool-loop-ok"* ]]
[[ "$messages" == *"messages-ok"* ]]
[[ "$timeout" == *"timeout smoke passed"* ]]
[[ "$concurrency" == *"concurrency smoke passed"* ]]
real_driver="$(
  # The nested SDK driver needs the same mediated bridge as the direct probes.
  AXYNDRA_BINARY="$binary" "$repo_root/scripts/pinned_cangjie" python3 \
    "$repo_root/support_tests/provider_real_smoke/check.py" --loopback-port "$port"
)"
[[ "$real_driver" == *"loopback provider smoke passed"* ]]
printf '%s\n' \
  "provider blackbox passed: Responses + Messages + release-smoke driver + tool loop + cancellation + timeout + concurrency + provider/network/context errors"
