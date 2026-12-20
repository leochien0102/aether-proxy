# Sourced by run.sh and the isolation fast test. Requires ROOT, T and PIDS.
start_http() {
 local name=$1 directory=$2 target=${3:-} pid port
 python3 "$ROOT/tests/update/http-fixture.py" "$T/$name.port" "$directory" "$target" >"$T/$name" 2>&1 &
 pid=$!; PIDS+=("$pid")
 for _ in {1..100}; do
  kill -0 "$pid" 2>/dev/null || { echo "$name exited before ready" >&2; return 1; }
  if [ -s "$T/$name.port" ]; then
   read -r port < "$T/$name.port"
   if curl --noproxy '*' --max-time 1 -fsS "http://127.0.0.1:$port/" >/dev/null 2>&1; then
    printf -v "PORT${name#http}" '%s' "$port"
    return 0
   fi
  fi
  sleep .05
 done
 echo "$name readiness timeout" >&2
 return 1
}
