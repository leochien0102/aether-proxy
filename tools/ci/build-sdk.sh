#!/bin/bash
# Build the pinned action unchanged, outside the feed's recursive package scan.
set -euo pipefail
revision=7fc2640243284ecc44f4a9c3f749a61746ee02cb # v11
upstream=$(mktemp -d "$RUNNER_TEMP/sdk-action.XXXXXX")
image="aether-sdk:${ARCH}"
workspace=${GITHUB_WORKSPACE:?}
host_owner="$(id -u):$(id -g)"
cleanup() {
    # The image's default UID writes artifacts; checkout/upload must regain ownership,
    # including on failure. Do not chmod the feed or run the build as root to fix this.
    sudo chown -R -- "$host_owner" "$workspace"
    rm -rf -- "$upstream"
}
trap cleanup EXIT
git -C "$upstream" init -q
timeout 120 git -C "$upstream" fetch -q --depth=1 https://github.com/openwrt/gh-action-sdk.git "$revision"
git -C "$upstream" checkout -q --detach FETCH_HEAD
[ "$(git -C "$upstream" rev-parse HEAD)" = "$revision" ]
timeout 300 docker build --build-arg "ARCH=$ARCH" -t "$image" "$upstream"
uid=$(docker run --rm --entrypoint id "$image" -u)
gid=$(docker run --rm --entrypoint id "$image" -g)
sudo chown -R -- "$uid:$gid" "$workspace"
docker run --rm \
    --volume "$workspace:/feed" \
    --volume "$workspace:/artifacts" \
    --volume "$workspace/tools/ci:/ci:ro" \
    --env FEEDNAME --env PACKAGES --env ARCH \
    --entrypoint /bin/bash "$image" /ci/sdk-container.sh
