#!/usr/bin/env bash
set -euo pipefail

if (($# != 1)); then
    printf 'Usage: bash %s <new-output-directory>\n' "$0" >&2
    exit 2
fi
if [[ $(uname -s) != Linux ]]; then
    printf 'The POSIX provider builds only on Linux\n' >&2
    exit 2
fi
root=$(cd -- "$(dirname -- "$0")" && pwd)
mkdir -m 700 -- "$1"
out=$(cd -- "$1" && pwd)
# Keep consumer interposition and test-only entry points out of this archive;
# see the root validate.sh for the instrumented build, which defines
# OL_TEST_PROBES.
# `-fdebug-prefix-map` keeps this machine's paths out of the debug info and
# makes two builds under different directories byte-identical; `ar D` drops
# the archive's member timestamps. Both values are needed: the source root
# appears in DW_AT_name, and the invocation directory in DW_AT_comp_dir, so
# mapping only one of them still leaks the run's directory. Measured, not
# assumed.
cc -std=c17 -O2 -g -Wall -Wextra -Werror -pthread -fdebug-prefix-map="$root"=. -fdebug-prefix-map="$PWD"=. \
    -c "$root/native/ol_native.c" -o "$out/ol_native.o"
# Each native lane remains a separate archive member: an unselected lane need
# not enter a statically linked consumer. Qualification interposition is absent.
cc -std=c17 -O2 -g -Wall -Wextra -Werror -pthread -fdebug-prefix-map="$root"=. -fdebug-prefix-map="$PWD"=. \
    -c "$root/native/ol_stream.c" -o "$out/ol_stream.o"
cc -std=c17 -O2 -g -Wall -Wextra -Werror -pthread -fdebug-prefix-map="$root"=. -fdebug-prefix-map="$PWD"=. \
    -c "$root/native/ol_process.c" -o "$out/ol_process.o"
cc -std=c17 -O2 -g -Wall -Wextra -Werror -pthread -fdebug-prefix-map="$root"=. -fdebug-prefix-map="$PWD"=. \
    -c "$root/native/ol_network.c" -o "$out/ol_network.o"
# The system resolver is its own archive member: a consumer that never names
# `oros_linux.net.resolver` does not pull this backend into the final ELF.
cc -std=c17 -O2 -g -Wall -Wextra -Werror -pthread -fdebug-prefix-map="$root"=. -fdebug-prefix-map="$PWD"=. \
    -r -nostdlib "$root/native/ol_resolver.c" "$root/native/ol_resolver_request.c" -o "$out/ol_resolver.o"
# Drain nm even on a match: grep -q can otherwise mask a match with SIGPIPE
# under pipefail. Inspect both definitions and dependencies before archiving.
#
# This archive is the shipping surface, so every test-only entry point is
# rejected by exact name: a loose prefix pattern would admit a probe that is
# renamed but still exported. Each name below is compiled only under
# OL_TEST_PROBES, which this build never defines.
test_only_probes=(
    ol_engine_gate_arm ol_engine_gate_wait ol_engine_gate_release
    ol_engine_hold_wake ol_engine_break_notify ol_engine_fail_command_wake
    ol_request_synthesise ol_request_gate_arm ol_request_gate_wait
    ol_request_gate_release ol_request_inject_failure ol_file_fail_next_request
    ol_engine_pending_done ol_trace_set ol_trace_level
    ol_engine_handshake_bytes ol_p1_preparation_destroyed
    ol_m23_arm ol_m23_reset ol_m23_reservations_blocked
)
nm "$out"/*.o > "$out/objects.nm.tmp"
objects_nm=$(cat "$out/objects.nm.tmp")
rm -f -- "$out/objects.nm.tmp"
if grep -E '[[:space:]](ol_(test|probe|p1|m23|m25|resolver_test)_|oros_matrix_)' <<< "$objects_nm" > /dev/null; then
    printf 'Release archive exports a test-only probe\n' >&2
    exit 1
fi
for symbol in "${test_only_probes[@]}"; do
    if grep -E "[[:space:]]${symbol}\$" <<< "$objects_nm" > /dev/null; then
        printf 'Release archive exports test-only entry point %s\n' "$symbol" >&2
        exit 1
    fi
done
ar rcsD "$out/liboros_linux_native.a" "$out/ol_native.o" "$out/ol_network.o" "$out/ol_process.o" \
    "$out/ol_resolver.o" "$out/ol_stream.o"
cp -- "$root/../../../LICENSE" "$out/LICENSE"
