set -eu
export MALLOC_ARENA_MAX=1 UV_THREADPOOL_SIZE=1
exec sh tests/luci/t135-quick.sh
