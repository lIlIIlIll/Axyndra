#!/usr/bin/env bash
# Print only the dedicated read-only mount. Nothing in this directory is plugin-authored.
set -euo pipefail
umask 077
root=$(cd -- "$(dirname -- "$0")/.." && pwd -P)
cd "$root"
sdk=$(scripts/check_sdk.sh)
export PATH="$sdk/bin:$sdk/tools/bin:$PATH" CANGJIE_HOME="$sdk" CANGJIE_ROOT="$sdk" CANGJIE_PATH="$sdk"
runtime="$sdk/runtime/lib/linux_x86_64_cjnative"
export LD_LIBRARY_PATH="$runtime:$sdk/tools/lib"
if [[ ! -s ${OROS_NATIVE_DIR:-}/liboros_linux_native.a || ! -s ${OROS_TLS_NATIVE_DIR:-}/liboros_tls_awslc.a ]]; then
  envs=$(scripts/prepare_oros_native.sh)
  while IFS='=' read -r key value; do
    case "$key" in OROS_NATIVE_DIR|OROS_TLS_NATIVE_DIR) export "$key=$value" ;; esac
  done <<< "$envs"
fi
cache=${AXYNDRA_OROS_CACHE_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/axyndra/oros-native}/worker
mkdir -p "$cache"
cache=$(realpath "$cache")
[[ "$cache" != "$root" && "$cache" != "$root"/* && -O "$cache" && ! -L "$cache" ]]
key=$({
  stat -Lc '%d:%i:%s:%Y' "$sdk/bin/cjc" "$sdk/tools/bin/cjpm" "$runtime"/{libcangjie-runtime,libboundscheck}.so \
    "$OROS_NATIVE_DIR/liboros_linux_native.a" "$OROS_TLS_NATIVE_DIR/liboros_tls_awslc.a"
  sha256sum scripts/prepare_http_worker.sh
  find tools/http_worker libs/http_transport vendor/oros/src -name target -prune -o -type f \
    \( -name '*.cj' -o -name '*.toml' \) -print0 | LC_ALL=C sort -z | xargs -0 sha256sum
} | sha256sum | cut -d' ' -f1)
exec 9>"$cache/$key.lock"
flock 9
out="$cache/$key/http-worker"
if [[ ! -d $out ]]; then
  stage=$(mktemp -d "$cache/.build.XXXXXXXX")
  trap 'rm -rf -- "$stage"' EXIT
  (cd tools/http_worker && cjpm build -j 4 --target-dir "$stage/build") >&2
  dir="$stage/output/http-worker"
  mkdir -p "$dir/lib"
  install -m 0755 "$stage/build/release/bin/main" "$dir/axyndra-http-worker"
  install -m 0644 "$runtime"/{libcangjie-runtime,libboundscheck}.so "$dir/lib/"
  patchelf --set-rpath '$ORIGIN/lib' "$dir/axyndra-http-worker"
  patchelf --set-rpath '$ORIGIN' "$dir/lib/libcangjie-runtime.so"
  linked=$(env -u LD_LIBRARY_PATH ldd "$dir/axyndra-http-worker")
  if grep -Eq 'not found|libstdx|libcurl|libssl\.so|libcrypto\.so' <<< "$linked"; then
    echo "unexpected HTTP worker runtime dependency" >&2
    exit 1
  fi
  (cd "$dir" && sha256sum axyndra-http-worker lib/*.so > ../SHA256SUMS)
  mv -T "$stage/output" "$cache/$key"
fi
(cd "$out" && sha256sum --check --status ../SHA256SUMS)
printf '%s\n' "$out"
