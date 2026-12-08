#!/bin/bash
set -euo pipefail
# Fail closed if the pinned upstream changes its setup invocation or entrypoint.
[ "$#" -eq 1 ] && [[ "$1" = /* ]]
grep -Eq '^[[:space:]]*bash (\./)?setup[.]sh[[:space:]]*$' "$1"
export SDK_REAL_WGET
SDK_REAL_WGET=$(command -v wget)
command -v curl >/dev/null
mkdir -p /tmp/aether-sdk-download
cp /ci/sdk-wget.sh /tmp/aether-sdk-download/wget
chmod 755 /tmp/aether-sdk-download/wget
# Only setup's bash gets the wrapper PATH. Upstream still performs GPG, SHA256,
# extraction and the entire build; setup is neither edited nor run a second time.
bash() {
    case "${1:-}" in
        setup.sh|./setup.sh)
            PATH="/tmp/aether-sdk-download:$PATH" command bash "$@" ;;
        *) command bash "$@" ;;
    esac
}
export -f bash
exec /bin/bash "$1"
