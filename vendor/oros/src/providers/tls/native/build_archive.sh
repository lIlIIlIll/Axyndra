#!/usr/bin/env bash
# Invoked from the privileged-mode launcher with an empty caller environment.
set -euo pipefail
umask 077
[[ $# == 2 ]] || { echo 'usage: build_native.sh AWS_LC_SOURCE NEW_DELIVERY' >&2; exit 2; }
[[ $(uname -sm) == 'Linux x86_64' ]] || { echo 'requires Linux x86_64' >&2; exit 2; }
root=$(cd -- "$(dirname -- "$0")/../../../.." && pwd -P)
source=$(realpath -e -- "$1"); out=$(realpath -m -- "$2"); parent=$(dirname -- "$out")
[[ -d $source && -d $parent && ! -e $out && ! -L $2 && $parent != "$source" && $parent != "$source"/* ]] || { echo 'requires clean source and a new output outside it' >&2; exit 2; }
stage=$(mktemp -d "$parent/.oros-tls.XXXXXXXX"); trap 'rm -rf -- "$stage"' EXIT
cd "$stage"; mkdir source build native package package/lib package/include package/licenses package/licenses/aws-lc
# Never consume build outputs or headers from outside the verified snapshot.
tar --exclude='./.git' -C "$source" -cf - . | tar -C source -xf -
commit=991e67ff4cf04df4dd89e407f8b920c6936cb56a
tree=$(python3 "$root/src/providers/tls/native/verify_tree.py" source)
source_id=$(printf '%s\n%s\n' "$commit" "$tree" | sha256sum | cut -d' ' -f1)
flags=(-DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF -DBUILD_TESTING=OFF -DBUILD_TOOL=OFF -DDISABLE_GO=ON -DCMAKE_POSITION_INDEPENDENT_CODE=ON)
cp -- "$root/src/providers/tls/native/aws_lc/"oros_tls_provider.{c,h} native/
{ printf 'schema=1\nsource=%s\n' "$source_id"; printf '%s\n' "${flags[@]}"; (cd native && sha256sum oros_tls_provider.h oros_tls_provider.c); } > package/build-inputs.txt
build_id=$(sha256sum package/build-inputs.txt | cut -d' ' -f1)
# Do not inherit toolchain files, compiler wrappers, include/library paths or user CMake presets.
clean=(env -i PATH=/usr/bin:/bin HOME="$stage" LC_ALL=C TMPDIR="$stage" SOURCE_DATE_EPOCH=0)
map="-ffile-prefix-map=$stage/=./ -fdebug-prefix-map=$stage/=./"
"${clean[@]}" CFLAGS="$map" CXXFLAGS="$map" ASMFLAGS="$map" cmake -S source -B build -G Ninja "${flags[@]}"
"${clean[@]}" cmake --build build --target ssl crypto --parallel 4
ccflags=(-std=c11 -O2 -fPIC -Wall -Wextra -Werror)
"${clean[@]}" cc "${ccflags[@]}" -Isource/include -Inative "-DOROS_TLS_BUILD_FINGERPRINT=\"$build_id\"" "-DOROS_TLS_PROVIDER_SOURCE_FINGERPRINT=\"$source_id\"" -c native/oros_tls_provider.c -o native/shim.o
ar -M <<'MRI'
CREATE package/lib/liboros_tls_awslc.a
ADDMOD native/shim.o
ADDLIB build/ssl/libssl.a
ADDLIB build/crypto/libcrypto.a
SAVE
END
MRI
ranlib -D package/lib/liboros_tls_awslc.a
cp native/oros_tls_provider.h package/include/
cp "$root/LICENSE" "$root/THIRD_PARTY_NOTICES.md" package/licenses/
(cd source && sha256sum --check --status <<'HASHES'
977c541bd25ffe36975dde25c028c0cd15ddf3d08243983b58e8a6a3d9447523  LICENSE
f97c469fa666b51b3dae2e1530504a5ee73bbf47b980aa76746d26c271dd591d  NOTICE
HASHES
)
cp source/{LICENSE,NOTICE} package/licenses/aws-lc/
"${clean[@]}" cc "${ccflags[@]}" -Ipackage/include "$root/tests/consumer/native/tls_provider_abi.c" package/lib/liboros_tls_awslc.a -lpthread -ldl -lm -o abi-check
bash "$root/src/providers/tls/native/check_dependencies.sh" abi-check
./abi-check "$source_id" "$build_id"
(cd package && sha256sum build-inputs.txt include/* lib/* licenses/{LICENSE,THIRD_PARTY_NOTICES.md} licenses/aws-lc/{LICENSE,NOTICE} > SHA256SUMS)
# A concurrent publisher must never replace a previous delivery.
mv -nT -- package "$out"; [[ ! -d package ]] || { echo 'output already exists' >&2; exit 1; }
printf 'PASS TLS native archive: tree=%s source=%s build=%s\n' "$tree" "$source_id" "$build_id"
