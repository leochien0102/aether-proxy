#!/usr/bin/env bash
# Fixed fast gate for T16.128 stock-Xray work, offline suites only.
#
# The full host unit runner (tests/run.uc) is deliberately NOT part of this
# bound gate: in the dispatch sandbox its fixture reads fail on
# tests/fixtures/t111-socks-auth/expected/xray.json even though the file is
# present and world-readable, so it cannot be used as a pass criterion there.
# The Lead runs the complete unit runner out of band before merging.
#
# Exit 0 means all suites ran and passed with no skipped case. A skipped case
# is reported as FAIL on purpose: a skipped proof is not a passing proof.
set -u

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd) || { echo 'FAIL: task tree not found'; exit 2; }
cd "$root" || exit 2
export PYTHONDONTWRITEBYTECODE=1
export UCODE="$root/tests/host/ucode"

if [ ! -x "$UCODE" ]; then
	echo "FAIL: $UCODE missing (run tests/host/bootstrap.sh before dispatch)"
	exit 3
fi

status=0
run() {
	label=$1
	shift
	out=$("$@" 2>&1)
	rc=$?
	if [ "$rc" -ne 0 ]; then
		printf '%s\n' "$out"
		echo "FAIL $label (exit $rc)"
		return 1
	fi
	if printf '%s\n' "$out" | grep -Eq '(^|[^0-9])[1-9][0-9]* skipped|skipped=[1-9]'; then
		printf '%s\n' "$out"
		echo "FAIL $label: a case was skipped, which is not a pass"
		return 1
	fi
	printf '%s\n' "$out" | tail -6
	echo "PASS $label"
	return 0
}

run 'offline: product controller/proof' \
	python3 -m unittest discover -s tests/offline -p 'test_tcp_revoke_product.py' -v || status=1
run 'offline: capability stream' \
	python3 -m unittest discover -s tests/offline -p 'test_tcp_capability_stream.py' -v || status=1

run 'offline: apply query retry' \
	python3 -m unittest discover -s tests/offline -p 'test_apply_query_retry.py' -v || status=1

if [ "$status" -eq 0 ]; then echo 'GATE: PASS'; else echo 'GATE: FAIL'; fi
exit "$status"
