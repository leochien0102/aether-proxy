#!/bin/bash
# Narrow adapter for setup.sh's wget -nv SDK_URL; metadata uses the real wget.
set -euo pipefail
archive=false
for arg in "$@"; do
    case "$arg" in *openwrt-sdk-*.tar.*) archive=true ;; esac
done
if [ "$archive" = false ]; then
    exec "${SDK_REAL_WGET:?}" "$@"
fi
# Never silently fall back to unbounded wget for a changed SDK invocation.
if [ "$#" != 2 ] || [ "$1" != -nv ] ||
   [[ ! "$2" =~ ^https://(downloads[.]openwrt[.]org|mirror-[0-9]+[.]infra[.]openwrt[.]org)/(releases/[0-9.]+/targets/[a-zA-Z0-9_/-]+/openwrt-sdk-[a-zA-Z0-9_.+-]+\.tar\.(xz|zst))$ ]]; then
    echo 'SDK download: unsupported archive invocation; refusing unbounded wget' >&2
    exit 1
fi
# Accept the official metadata host too, but reconstruct every archive URL from
# the fixed source list below rather than following an arbitrary input host.
relative=${BASH_REMATCH[2]}
filename=${relative##*/}
partial=$(mktemp "./${filename}.part.XXXXXX")
trap 'rm -f -- "$partial"' EXIT
# Both endpoints serve the same OpenWrt tree. Their bytes are NOT trusted here:
# upstream setup.sh must still authenticate its manifest and check the SDK hash.
for source in https://downloads.openwrt.org https://mirrors.tuna.tsinghua.edu.cn/openwrt; do
    echo "SDK download: $source/$relative (240s maximum, 64KiB/s floor over 30s)" >&2
    if curl --fail --location --proto '=https' --proto-redir '=https' \
        --connect-timeout 15 --max-time 240 --speed-limit 65536 --speed-time 30 \
        --retry 0 --progress-bar --output "$partial" "$source/$relative"; then
        mv -- "$partial" "$filename"
        echo 'SDK download: complete; upstream GPG/SHA256 checks remain mandatory' >&2
        exit 0
    fi
    echo "SDK download: source failed, trying next source if available" >&2
done
echo 'SDK download: all sources failed' >&2
exit 1
