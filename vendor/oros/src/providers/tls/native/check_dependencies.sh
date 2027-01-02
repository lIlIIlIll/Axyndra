#!/bin/bash
set -euo pipefail
[[ $# == 1 && -f $1 ]]
# Failed inspection is not a clean dependency set. Only inspect the dynamic
# section of the already-linked consumer, not archive strings or filenames.
section=$(LC_ALL=C /usr/bin/readelf --dynamic --wide -- "$1")
count=0
while IFS= read -r line; do
    case $line in
        *'(NEEDED)'*'[libssl.'*|*'(NEEDED)'*'[libcrypto.'*)
            echo 'unexpected system TLS dependency in the TLS consumer' >&2; exit 1 ;;
        *'(NEEDED)'*'Shared library: ['*']') count=$((count + 1)) ;;
        *'(NEEDED)'*) echo 'unrecognized dependency report' >&2; exit 1 ;;
    esac
done <<< "$section"
(( count > 0 )) || { echo 'no usable dynamic dependency report' >&2; exit 1; }
