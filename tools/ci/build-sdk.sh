#!/bin/bash
# Reuse the pinned upstream entrypoint and an already authenticated/extracted SDK.
set -euo pipefail
revision=7fc2640243284ecc44f4a9c3f749a61746ee02cb # v11
[[ ${SDK_IMAGE:?} =~ ^ghcr[.]io/openwrt/sdk@sha256:[0-9a-f]{64}$ ]]
upstream=$(mktemp -d "$RUNNER_TEMP/sdk-action.XXXXXX")
workspace=${GITHUB_WORKSPACE:?}
host_owner="$(id -u):$(id -g)"
cleanup() {
    # Restore checkout/artifact ownership on success and failure, without chmod.
    sudo chown -R -- "$host_owner" "$workspace"
    rm -rf -- "$upstream"
}
trap cleanup EXIT
git -C "$upstream" init -q
timeout 120 git -C "$upstream" fetch -q --depth=1 https://github.com/openwrt/gh-action-sdk.git "$revision"
git -C "$upstream" checkout -q --detach FETCH_HEAD
[ "$(git -C "$upstream" rev-parse HEAD)" = "$revision" ]
[ -s "$upstream/entrypoint.sh" ]
echo "Using initialized official SDK: $SDK_IMAGE"
timeout 300 docker pull "$SDK_IMAGE"
uid=$(docker run --rm --entrypoint id "$SDK_IMAGE" -u)
gid=$(docker run --rm --entrypoint id "$SDK_IMAGE" -g)
sudo chown -R -- "$uid:$gid" "$workspace"
docker run --rm \
    --volume "$workspace:/feed" \
    --volume "$workspace:/artifacts" \
    --volume "$workspace/tools/ci/sdk-container.sh:/ci/sdk-container.sh:ro" \
    --volume "$upstream/entrypoint.sh:/entrypoint.sh:ro" \
    --env FEEDNAME --env PACKAGES --env ARCH \
    --entrypoint /bin/bash "$SDK_IMAGE" /ci/sdk-container.sh
