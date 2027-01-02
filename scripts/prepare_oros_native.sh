#!/usr/bin/env bash
set -euo pipefail
umask 077

readonly AWS_LC_COMMIT="991e67ff4cf04df4dd89e407f8b920c6936cb56a"
readonly AWS_LC_TREE="ae54cd9455f9630451d505855afe808a9f028b25"
readonly AWS_LC_URL="https://codeload.github.com/aws/aws-lc/tar.gz/${AWS_LC_COMMIT}"

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
github_env=0

while (($# > 0)); do
  case "$1" in
    --root)
      root=$(cd -- "$2" && pwd -P)
      shift 2
      ;;
    --github-env)
      github_env=1
      shift
      ;;
    *)
      printf 'usage: %s [--root <repo-root>] [--github-env]\n' "$0" >&2
      exit 2
      ;;
  esac
done

if [[ "$(uname -s)" != Linux ]]; then
  printf 'oros-native: Linux is required (got %s)\n' "$(uname -s)" >&2
  exit 2
fi
if [[ "$(uname -sm)" != "Linux x86_64" ]]; then
  printf 'oros-native: AWS-LC TLS native build requires Linux x86_64 (got %s)\n' "$(uname -sm)" >&2
  exit 2
fi

linux_build="$root/vendor/oros/src/platforms/linux/build_native.sh"
tls_build="$root/vendor/oros/src/providers/tls/build_native.sh"
verify_tree="$root/vendor/oros/src/providers/tls/native/verify_tree.py"

for required_file in "$linux_build" "$tls_build" "$verify_tree"; do
  if [[ ! -f "$required_file" ]]; then
    printf 'oros-native: missing vendored build input: %s\n' "$required_file" >&2
    exit 1
  fi
done

require_clean_path_tool() {
  local tool="$1"
  if ! PATH=/usr/bin:/bin command -v "$tool" >/dev/null 2>&1; then
    printf 'oros-native: required tool missing from /usr/bin:/bin: %s\n' "$tool" >&2
    exit 1
  fi
}

for tool in cmake ninja cc ar ranlib readelf python3 sha256sum tar; do
  require_clean_path_tool "$tool"
done
if ! command -v flock >/dev/null 2>&1; then
  printf 'oros-native: required tool missing: flock\n' >&2
  exit 1
fi

if [[ -n "${AXYNDRA_OROS_CACHE_DIR:-}" ]]; then
  cache_dir="$AXYNDRA_OROS_CACHE_DIR"
elif [[ -n "${XDG_CACHE_HOME:-}" ]]; then
  cache_dir="$XDG_CACHE_HOME/axyndra/oros-native"
elif [[ -n "${HOME:-}" ]]; then
  cache_dir="$HOME/.cache/axyndra/oros-native"
else
  printf 'oros-native: set AXYNDRA_OROS_CACHE_DIR, XDG_CACHE_HOME, or HOME\n' >&2
  exit 1
fi
if [[ "$cache_dir" != /* ]]; then
  printf 'oros-native: cache directory must be absolute: %s\n' "$cache_dir" >&2
  exit 1
fi
mkdir -p -- "$cache_dir"
chmod 0700 -- "$cache_dir"
cache_dir=$(readlink -f -- "$cache_dir")
case "$cache_dir" in
  "$root"|"$root"/*)
    printf 'oros-native: cache directory must be outside repository: %s\n' "$cache_dir" >&2
    exit 1
    ;;
esac

mkdir -p -- "$cache_dir/locks" "$cache_dir/linux" "$cache_dir/tls" "$cache_dir/sources" "$cache_dir/downloads"

hash_paths() {
  local base="$1"
  shift
  local path
  while IFS= read -r -d '' path; do
    local rel="${path#"$base"/}"
    printf '%s  %s\n' "$(sha256sum -- "$path" | cut -d' ' -f1)" "$rel"
  done < <(find "$@" -type f -print0 | LC_ALL=C sort -z)
}

compute_linux_key() {
  local cc_path cc_ver ar_ver
  cc_path=$(readlink -f -- "$(command -v cc)")
  cc_ver=$(cc --version 2>&1 | head -n1)
  ar_ver=$(ar --version 2>&1 | head -n1)
  {
    printf 'schema=1\n'
    printf 'platform=%s\n' "$(uname -sm)"
    printf 'cc=%s|%s\n' "$cc_path" "$cc_ver"
    printf 'ar=%s\n' "$ar_ver"
    hash_paths "$root/vendor/oros" \
      "$root/vendor/oros/src/platforms/linux/build_native.sh" \
      "$root/vendor/oros/src/platforms/linux/native" \
      "$root/vendor/oros/LICENSE"
  } | sha256sum | cut -c1-24
}

compute_tls_key() {
  local cc_path cc_ver cmake_ver ninja_ver
  cc_path=$(PATH=/usr/bin:/bin readlink -f -- "$(PATH=/usr/bin:/bin command -v cc)")
  cc_ver=$(PATH=/usr/bin:/bin cc --version 2>&1 | head -n1)
  cmake_ver=$(PATH=/usr/bin:/bin cmake --version 2>&1 | head -n1)
  ninja_ver=$(PATH=/usr/bin:/bin ninja --version 2>&1 | head -n1)
  {
    printf 'schema=1\n'
    printf 'platform=%s\n' "$(uname -sm)"
    printf 'aws_lc_commit=%s\n' "$AWS_LC_COMMIT"
    printf 'aws_lc_tree=%s\n' "$AWS_LC_TREE"
    printf 'cc=%s|%s\n' "$cc_path" "$cc_ver"
    printf 'cmake=%s\n' "$cmake_ver"
    printf 'ninja=%s\n' "$ninja_ver"
    hash_paths "$root/vendor/oros" \
      "$root/vendor/oros/src/providers/tls/build_native.sh" \
      "$root/vendor/oros/src/providers/tls/native" \
      "$root/vendor/oros/tests/consumer/native/tls_provider_abi.c" \
      "$root/vendor/oros/LICENSE" \
      "$root/vendor/oros/THIRD_PARTY_NOTICES.md"
  } | sha256sum | cut -c1-24
}

linux_archive_valid() {
  local dir="$1"
  [[ -s "$dir/liboros_linux_native.a" && -s "$dir/LICENSE" ]]
}

tls_package_valid() {
  local dir="$1"
  [[ -s "$dir/lib/liboros_tls_awslc.a" && -s "$dir/SHA256SUMS" && \
     -s "$dir/licenses/aws-lc/LICENSE" && -s "$dir/licenses/aws-lc/NOTICE" ]] || return 1
  (cd "$dir" && sha256sum --check --status SHA256SUMS)
}

verify_aws_lc_tree() {
  local src="$1"
  local actual
  if ! actual=$(python3 "$verify_tree" "$src"); then
    printf 'oros-native: AWS-LC tree verification failed for %s\n' "$src" >&2
    return 1
  fi
  if [[ "$actual" != "$AWS_LC_TREE" ]]; then
    printf 'oros-native: AWS-LC tree mismatch: got %s, expected %s\n' "$actual" "$AWS_LC_TREE" >&2
    return 1
  fi
}

ensure_aws_lc_source() {
  if [[ -n "${OROS_AWS_LC_SOURCE_DIR:-}" ]]; then
    local pre_staged="$OROS_AWS_LC_SOURCE_DIR"
    if [[ ! -d "$pre_staged" ]]; then
      printf 'oros-native: OROS_AWS_LC_SOURCE_DIR does not exist: %s\n' "$pre_staged" >&2
      exit 1
    fi
    verify_aws_lc_tree "$pre_staged" >/dev/null || exit 1
    printf '%s\n' "$pre_staged"
    return 0
  fi

  local final_src="$cache_dir/sources/aws-lc-${AWS_LC_COMMIT}"
  if [[ -d "$final_src" ]]; then
    verify_aws_lc_tree "$final_src" >/dev/null || exit 1
    printf '%s\n' "$final_src"
    return 0
  fi

  local lock_file="$cache_dir/locks/aws-lc-${AWS_LC_COMMIT}.lock"
  (
    exec 9>"$lock_file"
    flock 9
    if [[ -d "$final_src" ]]; then
      verify_aws_lc_tree "$final_src" >/dev/null
      exit 0
    fi

    local archive=""
    local downloaded=0
    local tmp_archive=""
    local stage_src=""
    cleanup_source() {
      if [[ -n "$stage_src" && -e "$stage_src" ]]; then
        rm -rf -- "$stage_src"
      fi
      if [[ "$downloaded" == 1 && -n "$tmp_archive" && -e "$tmp_archive" ]]; then
        rm -f -- "$tmp_archive"
      fi
    }
    trap cleanup_source EXIT

    local cached_archive="$cache_dir/downloads/aws-lc-${AWS_LC_COMMIT}.tar.gz"
    if [[ -n "${OROS_AWS_LC_ARCHIVE:-}" ]]; then
      archive="$OROS_AWS_LC_ARCHIVE"
      if [[ ! -f "$archive" ]]; then
        printf 'oros-native: OROS_AWS_LC_ARCHIVE does not exist: %s\n' "$archive" >&2
        exit 1
      fi
    elif [[ -f "$cached_archive" ]]; then
      archive="$cached_archive"
    else
      if [[ "${OROS_AWS_LC_OFFLINE:-0}" == 1 ]]; then
        printf 'oros-native: offline mode enabled and AWS-LC %s is not cached; set OROS_AWS_LC_SOURCE_DIR or OROS_AWS_LC_ARCHIVE\n' "$AWS_LC_COMMIT" >&2
        exit 1
      fi
      if ! command -v curl >/dev/null 2>&1; then
        printf 'oros-native: curl is required to fetch pinned AWS-LC source %s\n' "$AWS_LC_COMMIT" >&2
        exit 1
      fi
      tmp_archive=$(mktemp "$cache_dir/downloads/.aws-lc-${AWS_LC_COMMIT}.XXXXXX.tar.gz")
      printf 'oros-native: fetching pinned AWS-LC source %s\n' "$AWS_LC_COMMIT" >&2
      curl --fail --location --show-error --silent \
        --proto '=https' --tlsv1.2 --retry 3 --retry-delay 2 \
        -o "$tmp_archive" "$AWS_LC_URL"
      archive="$tmp_archive"
      downloaded=1
    fi

    stage_src=$(mktemp -d "$cache_dir/sources/.aws-lc-stage.XXXXXX")
    tar -xzf "$archive" --strip-components=1 -C "$stage_src"
    verify_aws_lc_tree "$stage_src" >/dev/null || exit 1

    if [[ "$downloaded" == 1 ]]; then
      mv -nT -- "$tmp_archive" "$cached_archive"
      if [[ -e "$tmp_archive" ]]; then
        rm -f -- "$tmp_archive"
      fi
      downloaded=0
    fi
    mv -nT -- "$stage_src" "$final_src"
    if [[ -d "$stage_src" ]]; then
      rm -rf -- "$stage_src"
      verify_aws_lc_tree "$final_src" >/dev/null || exit 1
    fi
    stage_src=""
  ) || exit 1
  printf '%s\n' "$final_src"
}

ensure_linux_archive() {
  local key="$1"
  local final_dir="$cache_dir/linux/$key"
  if linux_archive_valid "$final_dir"; then
    printf '%s\n' "$final_dir"
    return 0
  fi

  local lock_file="$cache_dir/locks/linux-${key}.lock"
  (
    exec 9>"$lock_file"
    flock 9
    if linux_archive_valid "$final_dir"; then
      exit 0
    fi
    if [[ -e "$final_dir" ]]; then
      printf 'oros-native: invalid cached Linux native directory: %s\n' "$final_dir" >&2
      exit 1
    fi
    local stage_out="$cache_dir/linux/.stage.${key}.$$.${RANDOM}"
    cleanup_linux() {
      if [[ -e "$stage_out" ]]; then
        rm -rf -- "$stage_out"
      fi
    }
    trap cleanup_linux EXIT
    printf 'oros-native: building liboros_linux_native.a (%s)\n' "$key" >&2
    bash "$linux_build" "$stage_out" >&2
    if ! linux_archive_valid "$stage_out"; then
      printf 'oros-native: built Linux native archive failed verification\n' >&2
      exit 1
    fi
    mv -nT -- "$stage_out" "$final_dir"
    if [[ -d "$stage_out" ]]; then
      rm -rf -- "$stage_out"
      linux_archive_valid "$final_dir" || exit 1
    fi
  ) || exit 1
  printf '%s\n' "$final_dir"
}

ensure_tls_package() {
  local key="$1"
  local final_dir="$cache_dir/tls/$key"
  if tls_package_valid "$final_dir"; then
    printf '%s\n' "$final_dir"
    return 0
  fi

  local lock_file="$cache_dir/locks/tls-${key}.lock"
  (
    exec 9>"$lock_file"
    flock 9
    if tls_package_valid "$final_dir"; then
      exit 0
    fi
    if [[ -e "$final_dir" ]]; then
      printf 'oros-native: invalid cached TLS native package: %s\n' "$final_dir" >&2
      exit 1
    fi
    local aws_lc_src
    aws_lc_src=$(ensure_aws_lc_source) || exit 1
    local stage_out="$cache_dir/tls/.stage.${key}.$$.${RANDOM}"
    cleanup_tls() {
      if [[ -e "$stage_out" ]]; then
        rm -rf -- "$stage_out"
      fi
    }
    trap cleanup_tls EXIT
    printf 'oros-native: building liboros_tls_awslc.a (%s)\n' "$key" >&2
    env -u LD_LIBRARY_PATH /bin/bash -p "$tls_build" "$aws_lc_src" "$stage_out" >&2
    if ! tls_package_valid "$stage_out"; then
      printf 'oros-native: built TLS native package failed verification\n' >&2
      exit 1
    fi
    mv -nT -- "$stage_out" "$final_dir"
    if [[ -d "$stage_out" ]]; then
      rm -rf -- "$stage_out"
      tls_package_valid "$final_dir" || exit 1
    fi
  ) || exit 1
  printf '%s\n' "$final_dir"
}

linux_key=$(compute_linux_key)
tls_key=$(compute_tls_key)

linux_dir=$(ensure_linux_archive "$linux_key")
tls_pkg_dir=$(ensure_tls_package "$tls_key")
tls_native_dir="$tls_pkg_dir/lib"

output=$(printf 'OROS_NATIVE_DIR=%s\nOROS_TLS_NATIVE_DIR=%s\nOROS_TLS_PACKAGE_DIR=%s\n' \
  "$linux_dir" "$tls_native_dir" "$tls_pkg_dir")

if [[ "$github_env" == 1 ]]; then
  if [[ -z "${GITHUB_ENV:-}" ]]; then
    printf 'oros-native: --github-env requires GITHUB_ENV\n' >&2
    exit 1
  fi
  printf '%s\n' "$output" >> "$GITHUB_ENV"
fi
printf '%s\n' "$output"
