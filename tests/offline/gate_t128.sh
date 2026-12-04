#!/usr/bin/env bash
# Fixed fast gate for T16.128 stock-Xray work. The dispatcher binds this file's
# body; an implementer must not edit it as part of a task.
#
# Covers only local, offline checks: the ucode unit runner, the product
# controller/proof cases and the capability-stream cases. Native owner/ACK
# checks, netns lab runs, package builds and device tests stay Lead gates.
#
# Exit 0 means every suite ran and passed with no skipped test. A skipped case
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
	printf '%s\n' "$out" | tail -6
	if [ "$rc" -ne 0 ]; then
		echo "FAIL $label (exit $rc)"
		return 1
	fi
	if printf '%s\n' "$out" | grep -Eq '(^|[^0-9])[1-9][0-9]* skipped|skipped=[1-9]'; then
		echo "FAIL $label: a case was skipped, which is not a pass"
		return 1
	fi
	echo "PASS $label"
	return 0
}

run 'offline: product controller/proof' \
	python3 -m unittest discover -s tests/offline -p 'test_tcp_revoke_product.py' -v || status=1
run 'offline: capability stream' \
	python3 -m unittest discover -s tests/offline -p 'test_tcp_capability_stream.py' -v || status=1
run 'host: unit runner' "$UCODE" tests/run.uc || status=1

if [ "$status" -eq 0 ]; then echo 'GATE: PASS'; else echo 'GATE: FAIL'; fi
exit "$status"
