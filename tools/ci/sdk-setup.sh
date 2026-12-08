#!/bin/bash
# Run from /builder. Preserve upstream authentication/extraction without copying it.
set -euo pipefail
[ "$#" -eq 1 ] && [ -f setup.sh ]
export SDK_REAL_WGET
SDK_REAL_WGET=$(command -v wget)
if ! command -v curl >/dev/null; then
    echo 'SDK setup: curl is required for bounded archive downloads' >&2
    exit 1
fi
wrapper=$(mktemp -d "${TMPDIR:-/tmp}/aether-sdk-download.XXXXXX")
trap 'rm -rf -- "$wrapper"' EXIT
cp -- "$1" "$wrapper/wget"
chmod 755 "$wrapper/wget"
# PATH is changed for this command only, not for the later compilation.
PATH="$wrapper:$PATH" bash setup.sh
# Only successful setup may suppress the upstream entrypoint's conditional setup.
# A unique directory avoids overwriting anything shipped in the SDK image.
backup=$(mktemp -d ./aether-sdk-setup.XXXXXX)
mv -- setup.sh "$backup/setup.sh"
