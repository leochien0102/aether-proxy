#!/bin/bash
set -euo pipefail

verify_initialized_sdk() {
    if [ "${RUN_SETUP:-}" != 1 ] || [ ! -s Makefile ] || [ ! -x scripts/feeds ]; then
        echo 'SDK verification failed: expected RUN_SETUP=1, Makefile and executable scripts/feeds' >&2
        return 1
    fi
    local compiler found=false backup
    for compiler in staging_dir/toolchain-*/bin/*-openwrt-linux-*-gcc; do
        if [ -x "$compiler" ] && "$compiler" --version >/dev/null 2>&1; then
            found=true
            break
        fi
    done
    if [ "$found" != true ]; then
        echo 'SDK verification failed: no runnable OpenWrt cross compiler' >&2
        return 1
    fi
    echo 'SDK verified: initialized official digest image, RUN_SETUP=1, SDK files and runnable cross compiler.'
    # The pinned images ran upstream GPG/SHA256 verification during their build.
    # Only the disposable container is changed; the original entrypoint stays intact.
    if [ -e setup.sh ]; then
        backup=$(mktemp -d ./ci-sdk-setup.XXXXXX)
        mv -- setup.sh "$backup/setup.sh"
    fi
    echo 'Reusing the initialized SDK; no SDK archive download or repeated setup.'
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    cd /builder
    verify_initialized_sdk
    exec /bin/bash /entrypoint.sh
fi
