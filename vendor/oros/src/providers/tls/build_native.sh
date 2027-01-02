#!/bin/bash -p
# Offline Linux x86_64 build. Run directly or with /bin/bash -p; the OS loader,
# /usr/bin and this checkout are trusted. Never run this as root.
set -eu
# The loader has already run before shell code can inspect it. The caller
# must start here from a trusted loader environment; this is refusal, not a
# way to sanitize a process into which untrusted code has already loaded.
if [[ -v LD_PRELOAD || -v LD_AUDIT || -v LD_LIBRARY_PATH ]]; then
    printf '%s\n' 'start the TLS build from a trusted clean loader environment' >&2
    exit 2
fi
here=$(builtin cd -- "${BASH_SOURCE[0]%/*}" && builtin pwd -P)
exec /usr/bin/env -i PATH=/usr/bin:/bin HOME=/nonexistent LC_ALL=C SOURCE_DATE_EPOCH=0 /bin/bash --noprofile --norc "$here/native/build_archive.sh" "$@"
