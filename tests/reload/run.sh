#!/usr/bin/env bash
# Exercise incremental reload transactions, validation budgets and docs/04 events.
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# The daemon filters child output with the packaged script (docs/09); point it at the source copy.
export AETHER_PROXY_TEST_LOGFILTER="$ROOT/aether-proxy/files/aether-proxy-logfilter.awk"
UCODE="$ROOT/tests/host/ucode"
ENTRY="$ROOT/aether-proxy/src/aether-proxy"
FIX="$ROOT/tests/fixtures/sample"
STUB_SRC="$ROOT/tests/stubs/daemon-bin"
T="$(mktemp -d)"
DAEMON_PID=''
pass=0
fail=0

cleanup() {
	local f pid
	if [ -n "$DAEMON_PID" ] && kill -0 "$DAEMON_PID" 2>>"$T/quiet.err"; then
		kill -TERM "$DAEMON_PID" 2>>"$T/quiet.err"
		for _ in {1..100}; do
			if ! kill -0 "$DAEMON_PID" 2>>"$T/quiet.err"; then break; fi
			sleep 0.05
		done
		if kill -0 "$DAEMON_PID" 2>>"$T/quiet.err"; then kill -KILL "$DAEMON_PID" 2>>"$T/quiet.err"; fi
		wait "$DAEMON_PID" 2>>"$T/quiet.err"
	fi
	for f in "$T/sysroot/xray.pid" "$T/sysroot/chinadns.pid"; do
		[ -f "$f" ] || continue
		read -r pid < "$f"
		if [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>>"$T/quiet.err"; then
			kill -TERM "$pid" 2>>"$T/quiet.err"
			for _ in {1..15}; do
				if ! kill -0 "$pid" 2>>"$T/quiet.err"; then break; fi
				sleep 0.1
			done
			if kill -0 "$pid" 2>>"$T/quiet.err"; then kill -KILL "$pid" 2>>"$T/quiet.err"; fi
		fi
	done
	if [ "${KEEP_TMP:-0}" = 1 ]; then echo "kept reload-test temp: $T"; else rm -rf "$T"; fi
}
trap cleanup EXIT INT TERM

ok() { pass=$((pass + 1)); echo "PASS  $1"; }
bad() { fail=$((fail + 1)); echo "FAIL  $1${2:+: $2}"; }
expect() { [ "$2" = "$3" ] && ok "$1" || bad "$1" "expected '$2', got '$3'"; }
count_calls() {
	if [ "$1" = "$EVENTS" ]; then
		python3 -c 'import json, sys; print(sum(json.loads(line)["code"] == sys.argv[1] for line in sys.stdin if line.strip()))' "$2" < "$1"
	else
		awk -v needle="$2" 'index($0,needle) { n++ } END { print n+0 }' "$1"
	fi
}
wait_count() {
	local file="$1" token="$2" expected="$3"
	for _ in {1..200}; do
		[ "$(count_calls "$file" "$token")" -ge "$expected" ] && return 0
		if [ -n "$DAEMON_PID" ] && ! kill -0 "$DAEMON_PID" 2>>"$T/quiet.err"; then return 1; fi
		sleep 0.05
	done
	return 1
}

# Require both streams to stay unchanged for 300 ms, with a 5 s polling budget.
await_quiet() {
	local started=${EPOCHREALTIME/./} stable_since now previous='' counts
	stable_since=$started
	while :; do
		if ! counts=$(wc -l "$EVENTS" "$LOG"); then
			bad 'reload logs become quiet' 'cannot count event and call log lines'
			return 1
		fi
		now=${EPOCHREALTIME/./}
		if (( now - started >= 5000000 )); then
			bad 'reload logs become quiet' 'timed out after 5 s'
			return 1
		fi
		if [ "$counts" != "$previous" ]; then
			stable_since=$now
			previous=$counts
		elif (( now - stable_since >= 300000 )); then
			return 0
		fi
		sleep 0.05
	done
}

# Wait for committed state, not merely a restarted child: publication follows readiness.
wait_field() {
	local field="$1" wanted="$2" got=''
	for _ in {1..200}; do
		if [ -s "$SYSROOT/var/run/aether-proxy/state.json" ]; then
			got=$("$UCODE" "$ROOT/tests/cli/jget.uc" -- "$field" < "$SYSROOT/var/run/aether-proxy/state.json")
		fi
		[ "$got" = "$wanted" ] && return 0
		sleep 0.05
	done
	return 1
}

# Count only rendered-table validation, not precheck's separate kernel-feature probe.
artifact_checks() { grep -Ec 'nft -c -f .*/aether-proxy\.nft$' "$LOG"; }
reload_checkpoint() {
	await_quiet
	last_reload_before=$(python3 -c 'import json,sys; print(json.load(sys.stdin).get("last_reload", {}).get("at", 0))' \
		< "$SYSROOT/var/run/aether-proxy/state.json")
	applied_before=$(count_calls "$EVENTS" 'RELOAD_APPLIED')
	tests_before=$(count_calls "$LOG" 'xray run -test')
	checks_before=$(artifact_checks)
	pre_before=$(count_calls "$LOG" 'ip rule help')
	loads_before=$(count_calls "$LOG" 'nft -f ')
	xray_starts_before=$(count_calls "$SYSROOT/calls.log" 'xray run -c ')
	dns_starts_before=$(count_calls "$SYSROOT/calls.log" 'chinadns-ng -C ')
	hups_before=$(count_calls "$LOG" 'killall -HUP dnsmasq')
	resolves_before=$(count_calls "$LOG" 'resolveip ')
	for hook in config_load data_load domain_paths render_nft render_chinadns render_dnsmasq render_xray; do
		budget_before[$hook]=$(count_calls "$T/daemon.stderr" "TRACE T9.9 $hook")
	done
}
# T10.71: completion is later than RELOAD_APPLIED; wait for its own publication.
assert_completion() {
	local label="$1" node="$2" mode="$3" success="$4"
	if python3 "$ROOT/tests/reload/assert-last-reload.py" \
		"$SYSROOT/var/run/aether-proxy/state.json" "$node" "$mode" "$success" "${last_reload_before:-0}"; then
		ok "T10.71 $label last_reload matches target outcome and preserves runtime fields"
	else
		bad "T10.71 $label last_reload matches target outcome and preserves runtime fields"
	fi
}

# Entry traces come from real functions in a temporary module copy, not mocked renderers.
# Regressing to build() after resolution or sets export increments these counts.
declare -A budget_before
assert_budget() {
	local label="$1" extra_nft="$2" hook expected
	for hook in config_load data_load domain_paths render_nft render_chinadns render_dnsmasq render_xray; do
		expected=1
		[ "$hook" = render_nft ] && expected=$((1 + extra_nft))
		expect "T9.9 $label $hook budget $expected" "$((budget_before[$hook] + expected))" \
			"$(count_calls "$T/daemon.stderr" "TRACE T9.9 $hook")"
	done
}
assert_build_bytes() {
	local label="$1" restored="$2"
	if "$UCODE" "$ROOT/tests/reload/compare-build.uc" -- "$label" "$restored" "${args[@]}"; then
		ok "T9.9 $label all four installed artifacts match build"
	else
		bad "T9.9 $label all four installed artifacts match build"
	fi
}
assert_applied() {
	local label="$1" from="$2" to="$3" actions="$4"
	wait_count "$EVENTS" 'RELOAD_APPLIED' "$((applied_before + 1))" \
		&& ok "T9.8 $label emits RELOAD_APPLIED" || bad "T9.8 $label emits RELOAD_APPLIED"
	expect "T9.8 $label emits exactly one success event" "$((applied_before + 1))" \
		"$(count_calls "$EVENTS" 'RELOAD_APPLIED')"
	if python3 "$ROOT/tests/reload/assert-event.py" "$EVENTS" "$from" "$to" "$actions" "${5:-0}" \
		> "$T/$label-event.json"; then
		ok "T9.8 $label event nodes actions notice and nonnegative integer timings"
		ok "T9.12 $label detail keys match operations and integer sums fit parent timings"
		printf 'TRACE T9.8 %s: %s\n' "$label" "$(< "$T/$label-event.json")"
	else
		bad "T9.8 $label event nodes actions notice and nonnegative integer timings"
		bad "T9.12 $label detail keys match operations and integer sums fit parent timings"
	fi
	local nft_delta=0 xray_delta=0 dns_delta=0
	case ",$actions," in *,nft_replace,*) nft_delta=1 ;; esac
	case ",$actions," in *,restart_xray,*) xray_delta=1 ;; esac
	case ",$actions," in *,restart_chinadns,*) dns_delta=1 ;; esac
	expect "T9.8 $label actions match actual nft loads" "$((loads_before + nft_delta))" \
		"$(count_calls "$LOG" 'nft -f ')"
	expect "T9.8 $label actions match actual Xray starts" "$((xray_starts_before + xray_delta))" \
		"$(count_calls "$SYSROOT/calls.log" 'xray run -c ')"
	expect "T9.8 $label actions match actual chinadns starts" "$((dns_starts_before + dns_delta))" \
		"$(count_calls "$SYSROOT/calls.log" 'chinadns-ng -C ')"
	expect "T9.8 $label chinadns action matches dnsmasq HUP" "$((hups_before + dns_delta))" \
		"$(count_calls "$LOG" 'killall -HUP dnsmasq')"
}

mkdir -p "$T/bin" "$T/conf" "$T/data" "$T/base" "$T/custom"
cp "$STUB_SRC/"* "$T/bin/"
HOST_SHA256=$(command -v sha256sum)
# Delay exactly one live-current hash to prove elapsed_ms includes work before reload.run().
cat > "$T/bin/sha256sum" <<'EOF'
#!/bin/sh
case "$1" in
	*/current/*)
		if [ -f "$SYSROOT/delay-live-hash" ]; then
			rm "$SYSROOT/delay-live-hash"
			sleep 1
		fi
		;;
esac
exec "$HOST_SHA256" "$@"
EOF
# Capture the first startup publication before nft validation or final state commit.
mv "$T/bin/nft" "$T/bin/nft-original"
cat > "$T/bin/nft" <<'EOF'
#!/bin/sh
capture="$SYSROOT/first-startup-state.json"
if [ ! -e "$capture" ]; then
	cp "$SYSROOT/var/run/aether-proxy/state.json" "$capture" || exit 1
fi
"$(dirname "$0")/nft-original" "$@"
rc=$?
# Preserve the bytes accepted by the host stub, not just the committed artifact.
if [ "$rc" -eq 0 ] && [ "$1" = -f ]; then
	cp "$2" "$SYSROOT/nft-applied.nft" || exit 1
fi
exit "$rc"
EOF
chmod +x "$T/bin/"*
cp "$FIX/aetherproxy" "$T/conf/aetherproxy"
printf "\nconfig stats 'stats'\n\toption heatmap_enabled '1'\n" >> "$T/conf/aetherproxy"
for f in gfwlist chnlist apple; do printf 'example.com\n' > "$T/base/$f.txt"; done
printf '1.0.0.0/8\n' > "$T/base/chnroute4.txt"
printf '91.108.4.0/22\n' > "$T/base/gfw_static4.txt"

SYSROOT="$T/sysroot"
LOG="$SYSROOT/var/run/aether-proxy/calls.log"
EVENTS="$SYSROOT/var/run/aether-proxy/events.jsonl"
NODE_A=n_00000000000000000000000000000001
NODE_B=n_00000000000000000000000000000002
mkdir -p "$SYSROOT/etc/init.d" "$SYSROOT/var/etc" "$SYSROOT/tmp/dnsmasq.d" \
	"$SYSROOT/proc/net" "$SYSROOT/sys/class/net/br-lan" "$SYSROOT/etc/aether-proxy/state" \
	"$SYSROOT/var/run/aether-proxy/current" "$SYSROOT/var/lock"
cat > "$SYSROOT/var/etc/dnsmasq.conf.cfg01411c" <<'EOF'
interface=br-lan
conf-dir=/tmp/dnsmasq.d,*.conf
EOF
cat > "$SYSROOT/etc/init.d/dnsmasq" <<'EOF'
#!/bin/sh
printf 'dnsmasq %s\n' "$*" >> "$STUB_LOG"
exit 0
EOF
chmod +x "$SYSROOT/etc/init.d/dnsmasq"
: > "$LOG"
: > "$EVENTS"
: > "$SYSROOT/ip-rules"
: > "$SYSROOT/ip-routes"
: > "$SYSROOT/conflicts"
touch "$SYSROOT/nft-table"
python3 "$ROOT/tests/xray-ready/proc_fixture.py" "$SYSROOT" || exit 1
printf 'local_address rem_address st tx_queue rx_queue tr tm->when retrnsmt uid timeout inode\n' > "$SYSROOT/proc/net/tcp"
printf '  0: 0100007F:7968 00000000:0000 0A 00000000:00000000 00:00000000 00000000 0 0 0\n' >> "$SYSROOT/proc/net/tcp"
printf '  1: 0100007F:794D 00000000:0000 0A 00000000:00000000 00:00000000 00000000 0 0 0\n' >> "$SYSROOT/proc/net/tcp"

read -r today now < <(date '+%F %s')
state_path="$SYSROOT/var/run/aether-proxy/state.json"
usage_path="$SYSROOT/etc/aether-proxy/usage.json"
printf '{"state":"running","usage_today":{"date":"%s","at":%s,"tx":200050000,"rx":1800090000,"observed":1805,"healthy":1504}}\n' \
	"$today" "$now" > "$state_path"
cp "$state_path" "$T/crashed-state.json"
printf '{"schema":1,"updated_at":%s,"days":{"%s":{"tx":200000000,"rx":1800000000,"observed":1800,"healthy":1500}}}\n' \
	"$now" "$today" > "$usage_path"

args=(--sys-root "$SYSROOT" --bin-dir "$T/bin" --confdir "$T/conf" \
	--data-dir "$T/data" --baseline-dir "$T/base" --custom-dir "$T/custom")
# Use only the isolated instrumented modules; production has no counter or test switch.
python3 "$ROOT/tests/reload/instrument.py" "$ROOT/aether-proxy/src/lib" "$T/modules/aetherproxy" || exit 1
STUB_LOG="$LOG" SYSROOT="$SYSROOT" HOST_SHA256="$HOST_SHA256" PATH="$T/bin:$PATH" \
	LD_LIBRARY_PATH="$ROOT/tests/host/prefix/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
	"$ROOT/tests/host/prefix/bin/ucode" -L "$T/modules/*.uc" -S "$ENTRY" -- daemon "${args[@]}" >"$T/daemon.stdout" 2>"$T/daemon.stderr" &
DAEMON_PID=$!
for _ in {1..200}; do
	if [ -s "$SYSROOT/var/run/aether-proxy/state.json" ] && grep -q '"state": "starting"' "$SYSROOT/var/run/aether-proxy/state.json" && \
		[ -f "$SYSROOT/xray.pid" ] && [ -f "$SYSROOT/chinadns.pid" ]; then break; fi
	if ! kill -0 "$DAEMON_PID" 2>>"$T/quiet.err"; then break; fi
	sleep 0.05
done
if [ ! -f "$SYSROOT/xray.pid" ] || [ ! -f "$SYSROOT/chinadns.pid" ]; then
	bad "daemon startup before reload scenarios" "$(cat "$T/daemon.stderr")"
	if kill -0 "$DAEMON_PID" 2>>"$T/quiet.err"; then kill -TERM "$DAEMON_PID" 2>>"$T/quiet.err"; wait "$DAEMON_PID" 2>>"$T/quiet.err"; fi
	DAEMON_PID=''
	echo "reload: $pass passed, $fail failed"
	exit 1
fi

wait_field state running && ok 'T9.5 startup reaches running' || bad 'T9.5 startup reaches running'
versions_before=$("$UCODE" "$ROOT/tests/cli/jget.uc" -- components < "$SYSROOT/var/run/aether-proxy/state.json")

if python3 - "$T/crashed-state.json" "$SYSROOT/first-startup-state.json" "$state_path" <<'PYTEST'
import json
import sys
from pathlib import Path
crashed, first, live = [json.loads(Path(p).read_text()) for p in sys.argv[1:]]
assert first['state'] == 'starting' and first['usage_today'] == crashed['usage_today'], first
assert (live['usage_today']['tx'], live['usage_today']['rx']) == (200050000, 1800090000), live
print('T16.47 evidence G first startup state:', json.dumps(first))
PYTEST
then
	ok 'T16.47 G daemon first startup write preserves the last usage_today before first tick'
else
	bad 'T16.47 G daemon first startup write preserves the last usage_today before first tick'
fi

# Use the real SIGHUP path with its separate transaction and monitor state owners.
reload_checkpoint
sed -i "s/option heatmap_enabled '1'/option heatmap_enabled '0'/" "$T/conf/aetherproxy"
kill -HUP "$DAEMON_PID"
assert_completion heatmap-disabled "$NODE_A" gfw true
if python3 - "$usage_path" "$today" <<'PYTEST'
import json
import sys
from pathlib import Path
doc = json.loads(Path(sys.argv[1]).read_text())
day = doc['days'][sys.argv[2]]
assert day == dict(tx=200050000, rx=1800090000, observed=1805, healthy=1504), doc
print('T16.47 evidence reload usage.json:', json.dumps(doc))
PYTEST
then
	ok 'T16.47 disabling heatmap via SIGHUP flushes before the switch'
else
	bad 'T16.47 disabling heatmap via SIGHUP flushes before the switch'
fi

# M4-02: check published state, not merely the pure normalizer.
assert_dns_aliases() {
	if python3 - "$SYSROOT/var/run/aether-proxy/state.json" <<'PYTEST'
import json
import sys
with open(sys.argv[1]) as stream:
    components = json.load(stream)['components']
assert set(components) == {'xray', 'dns', 'chinadns-ng'}, components
assert components['dns'] == components['chinadns-ng'], components
assert components['dns']['engine'] == 'chinadns-ng', components
PYTEST
	then ok "$1"; else bad "$1"; fi
}
assert_dns_aliases 'M4-02 startup publishes deep-equal DNS aliases'


# T16.113: disable one device under unlisted=direct through real SIGHUP transactions.
cp "$T/conf/aetherproxy" "$T/before-device-rule.conf"
reload_checkpoint
sed -i "/option mode 'gfw'/a\\\toption unlisted_policy 'direct'" "$T/conf/aetherproxy"
cat >> "$T/conf/aetherproxy" <<'EOF'

config host 't16113_device'
	option name 'T16.113 device'
	option enabled '1'
	list ip '192.0.2.113'
	list mac '02:00:00:00:01:13'
	option policy 'proxy'
EOF
kill -HUP "$DAEMON_PID"
assert_completion device-enabled "$NODE_A" gfw true
assert_applied device-enabled "$NODE_A" "$NODE_A" nft_replace
cp "$SYSROOT/var/run/aether-proxy/current/aether-proxy.nft" "$T/device-enabled.nft"
cp "$SYSROOT/nft-applied.nft" "$T/device-enabled-applied.nft"

reload_checkpoint
sed -i "/config host 't16113_device'/,\$s/option enabled '1'/option enabled '0'/" "$T/conf/aetherproxy"
kill -HUP "$DAEMON_PID"
assert_completion device-disabled "$NODE_A" gfw true
assert_applied device-disabled "$NODE_A" "$NODE_A" nft_replace
assert_build_bytes device-disabled '{}'
cp "$SYSROOT/var/run/aether-proxy/current/aether-proxy.nft" "$T/device-disabled.nft"
cp "$SYSROOT/nft-applied.nft" "$T/device-disabled-applied.nft"
cp "$T/conf/aetherproxy" "$T/device-disabled.conf"
if python3 - "$T" <<'PYTEST'
import sys
from pathlib import Path
root = Path(sys.argv[1])
config = (root / 'device-disabled.conf').read_text()
assert "option unlisted_policy 'direct'" in config, config
assert "option enabled '0'" in config.split("config host 't16113_device'", 1)[1], config
for phase in ('enabled', 'disabled'):
    generated = (root / f'device-{phase}.nft').read_bytes()
    applied = (root / f'device-{phase}-applied.nft').read_bytes()
    assert generated == applied, phase
    for device in (b'192.0.2.113', b'02:00:00:00:01:13'):
        assert (device in generated) == (phase == 'enabled'), (phase, device)
    print(f'TRACE T16.113 device-{phase}: unlisted=direct generated=applied '
          f'device_present={phase == "enabled"} artifact={root / f"device-{phase}.nft"} '
          f'applied={root / f"device-{phase}-applied.nft"}')
print('TRACE T16.113 disabled success event:', (root / 'device-disabled-event.json').read_text().strip())
PYTEST
then
	ok 'T16.113 direct default disabled device disappears from generated and applied nft rules'
else
	bad 'T16.113 direct default disabled device disappears from generated and applied nft rules'
fi

reload_checkpoint
cp "$T/before-device-rule.conf" "$T/conf/aetherproxy"
kill -HUP "$DAEMON_PID"
assert_completion device-restored "$NODE_A" gfw true
assert_applied device-restored "$NODE_A" "$NODE_A" nft_replace

# No-change reload still runs prerequisites and nft validation, but neither Xray test nor actions.
reload_checkpoint
kill -HUP "$DAEMON_PID"
# A no-op has no RELOAD_APPLIED; last_reload is the terminal publication.
assert_completion external-noop "$NODE_A" gfw true
await_quiet
expect 'T9.8 unchanged reload has no success event' "$applied_before" "$(count_calls "$EVENTS" 'RELOAD_APPLIED')"
expect 'T9.8 unchanged reload skips Xray test' "$tests_before" "$(count_calls "$LOG" 'xray run -test')"
expect 'T9.8 unchanged reload validates artifact once' "$((checks_before + 1))" "$(artifact_checks)"
expect 'T9.8 unchanged reload prechecks once' "$((pre_before + 1))" "$(count_calls "$LOG" 'ip rule help')"

# Mode change: nft and chinadns outputs change; Xray's process must retain its pid.
reload_checkpoint
xray_before=$(cat "$SYSROOT/xray.pid")
nft_before=$(count_calls "$LOG" 'nft -f ')
dns_before=$(cat "$SYSROOT/chinadns.pid")
sed -i "s/option mode 'gfw'/option mode 'bypass_cn'/" "$T/conf/aetherproxy"
kill -HUP "$DAEMON_PID"
wait_count "$LOG" 'nft -f ' "$((nft_before + 1))" && ok "mode reload replaces nft" || bad "mode reload replaces nft" "$(cat "$SYSROOT/daemon.stderr")"
dns_after=''
for _ in {1..200}; do
	if [ -f "$SYSROOT/chinadns.pid" ]; then read -r dns_after < "$SYSROOT/chinadns.pid"; fi
	[ -n "$dns_after" ] && [ "$dns_after" != "$dns_before" ] && break
	if ! kill -0 "$DAEMON_PID" 2>>"$T/quiet.err"; then break; fi
	sleep 0.05
done
[ -n "$dns_after" ] && [ "$dns_after" != "$dns_before" ] && ok "mode reload restarts chinadns" \
	|| bad "mode reload restarts chinadns" "old=$dns_before new=$dns_after"
xray_after=$(cat "$SYSROOT/xray.pid")
expect "mode reload leaves xray pid unchanged" "$xray_before" "$xray_after"
assert_applied mode "$NODE_A" "$NODE_A" nft_replace,restart_chinadns
assert_completion mode "$NODE_A" bypass_cn true
expect 'T9.26 mode-only reload updates mode' bypass_cn \
	"$("$UCODE" "$ROOT/tests/cli/jget.uc" -- mode < "$SYSROOT/var/run/aether-proxy/state.json")"
expect 'T9.26 mode-only reload preserves node_id' "$NODE_A" \
	"$("$UCODE" "$ROOT/tests/cli/jget.uc" -- node_id < "$SYSROOT/var/run/aether-proxy/state.json")"
mode_status=$("$UCODE" -S "$ENTRY" -- status --json --sys-root "$SYSROOT" \
	--run-dir "$SYSROOT/var/run/aether-proxy" --confdir "$T/conf" --bin-dir "$T/bin")
expect 'T9.26 mode-only status exits successfully' 0 "$?"
expect 'T9.26 mode-only status exposes applied mode' bypass_cn \
	"$(printf '%s\n' "$mode_status" | "$UCODE" "$ROOT/tests/cli/jget.uc" -- mode)"
assert_budget mode 1
expect 'T9.9 mode reload never resolves a node' "$resolves_before" "$(count_calls "$LOG" 'resolveip ')"
assert_build_bytes mode '{}'
expect 'T9.8 mode reload skips Xray test' "$tests_before" "$(count_calls "$LOG" 'xray run -test')"
expect 'T9.8 mode reload prechecks exactly once' "$((pre_before + 1))" "$(count_calls "$LOG" 'ip rule help')"
# See TODO(design) at the second validation: mode changes nft, so both passes are mandatory.
expect 'T9.8 mode reload validates nft twice per docs/04' "$((checks_before + 2))" "$(artifact_checks)"
# Change live banners: unchanged paths must preserve the original version, not re-query.
printf 'Xray SHOULD-NOT-REFRESH\n' > "$SYSROOT/xray-version"
printf 'ChinaDNS-NG SHOULD-NOT-REFRESH\n' > "$SYSROOT/chinadns-version"

# Node-only change: the rendered Xray artifact changes, while nft/chinadns do not.
nft_before=$(count_calls "$LOG" 'nft -f ')
dns_before=$(count_calls "$SYSROOT/calls.log" 'chinadns-ng ')
xray_before=$(cat "$SYSROOT/xray.pid")
sed -i "s/option port '443'/option port '444'/" "$T/conf/aetherproxy"
kill -HUP "$DAEMON_PID"
for _ in {1..200}; do
	xray_after=''
	if [ -f "$SYSROOT/xray.pid" ]; then read -r xray_after < "$SYSROOT/xray.pid"; fi
	[ -n "$xray_after" ] && [ "$xray_after" != "$xray_before" ] && break
	if ! kill -0 "$DAEMON_PID" 2>>"$T/quiet.err"; then break; fi
	sleep 0.05
done
[ "$xray_after" != "$xray_before" ] && ok "node-only reload restarts xray" || bad "node-only reload restarts xray"
expect "node-only reload does not replace nft" "$nft_before" "$(count_calls "$LOG" 'nft -f ')"
expect "node-only reload does not restart chinadns" "$dns_before" "$(count_calls "$SYSROOT/calls.log" 'chinadns-ng ')"

# Custom list content only: chinadns.conf names the list by path, so the text is unchanged;
# the artifact hash covers the list content and chinadns-ng must still restart (04).
# Wait for the preceding port-only reload to commit before measuring this transaction.
wait_count "$EVENTS" 'RELOAD_APPLIED' "$((applied_before + 2))"
reload_checkpoint
nft_before=$(count_calls "$LOG" 'nft -f ')
dns_before=$(count_calls "$SYSROOT/calls.log" 'chinadns-ng ')
xray_before=$(cat "$SYSROOT/xray.pid")
printf 'example-proxy.test\n' >> "$T/custom/proxy_domain.txt"
kill -HUP "$DAEMON_PID"
for _ in {1..200}; do
	[ "$(count_calls "$SYSROOT/calls.log" 'chinadns-ng ')" -gt "$dns_before" ] && break
	sleep 0.05
done
[ "$(count_calls "$SYSROOT/calls.log" 'chinadns-ng ')" -gt "$dns_before" ] && ok "list-only reload restarts chinadns" || bad "list-only reload restarts chinadns"
expect "list-only reload does not replace nft" "$nft_before" "$(count_calls "$LOG" 'nft -f ')"
expect "list-only reload leaves xray pid unchanged" "$xray_before" "$(cat "$SYSROOT/xray.pid")"
assert_applied list "$NODE_A" "$NODE_A" restart_chinadns
assert_budget list 0
expect 'T9.9 list reload never resolves a node' "$resolves_before" "$(count_calls "$LOG" 'resolveip ')"
assert_build_bytes list '{}'

# Node address change: the bootstrap IP is re-resolved, so node_ip4 (nft) and Xray both change.
nft_before=$(count_calls "$LOG" 'nft -f ')
xray_before=$(cat "$SYSROOT/xray.pid")
sed -i "s/option address 'node.example.com'/option address '198.51.100.7'/" "$T/conf/aetherproxy"
kill -HUP "$DAEMON_PID"
wait_count "$LOG" 'nft -f ' $((nft_before + 1))
for _ in {1..200}; do
	xray_after=''
	if [ -f "$SYSROOT/xray.pid" ]; then read -r xray_after < "$SYSROOT/xray.pid"; fi
	[ -n "$xray_after" ] && [ "$xray_after" != "$xray_before" ] && break
	sleep 0.05
done
[ "$(count_calls "$LOG" 'nft -f ')" -gt "$nft_before" ] && ok "address reload replaces nft" || bad "address reload replaces nft"
grep -q '198.51.100.7' "$SYSROOT/var/run/aether-proxy/current/aether-proxy.nft" \
	&& ok "address reload puts the new IP in node_ip4" || bad "address reload puts the new IP in node_ip4"
grep -q '203.0.113.20' "$SYSROOT/var/run/aether-proxy/current/aether-proxy.nft" \
	&& bad "address reload drops the old node IP" || ok "address reload drops the old node IP"
[ "$xray_after" != "$xray_before" ] && ok "address reload restarts xray" || bad "address reload restarts xray"

# T9.5: switch to an unseen domain with a transient failure, then back with DNS fully down.
# Startup already seeded the original domain; applying B must not overwrite A's cache entry.
wait_field node_ip 198.51.100.7 \
	&& ok 'T9.5 previous address reload committed' || bad 'T9.5 previous address reload committed'
expect 'T9.5 reload preserves both component versions at unchanged paths' "$versions_before" \
	"$("$UCODE" "$ROOT/tests/cli/jget.uc" -- components < "$SYSROOT/var/run/aether-proxy/state.json")"
assert_dns_aliases 'M4-02 reload publishes deep-equal DNS aliases'
expect 'T9.5 unchanged paths do not query Xray version again' 1 "$(count_calls "$LOG" 'xray version')"
expect 'T9.5 unchanged paths do not query ChinaDNS version again' 1 "$(count_calls "$LOG" 'chinadns-ng -V')"

cat >> "$T/conf/aetherproxy" <<'CONF'

config node 'n_00000000000000000000000000000002'
	option protocol 'trojan'
	option security 'tls'
	option address 'new-node.example'
	option port '443'
	option password 'new-secret'
	option stale '1'
CONF
sed -i "s/option address '198.51.100.7'/option address 'node.example.com'/;\
	s/option node 'n_00000000000000000000000000000001'/option node 'n_00000000000000000000000000000002'/" \
	"$T/conf/aetherproxy"
printf '1\n' > "$SYSROOT/resolve-failures"
printf '198.51.100.8\n' > "$SYSROOT/resolve-ip"
reload_checkpoint
kill -HUP "$DAEMON_PID"
wait_field node_id n_00000000000000000000000000000002 \
	&& ok 'T9.5 unseen node switches successfully after transient DNS failure' \
	|| bad 'T9.5 unseen node switches successfully after transient DNS failure'
expect 'T9.5 unseen node uses exactly two bounded DNS attempts' 2 \
	"$(count_calls "$LOG" 'resolveip -4 -t 3 new-node.example')"
expect 'T9.5 unseen node persists its resolved IP' 198.51.100.8 \
	"$("$UCODE" "$ROOT/tests/cli/jget.uc" -- node_ip < "$SYSROOT/var/run/aether-proxy/state.json")"
expect 'T9.5 transient DNS failure emits no resolve events' 0 \
	"$(count_calls "$SYSROOT/var/run/aether-proxy/events.jsonl" 'NODE_RESOLVE_')"

expect 'T16.15 successful reload saves verified LKG' 198.51.100.8 \
	"$(python3 -c 'import json,sys; print(json.load(sys.stdin)["nodes"]["new-node.example"])' \
		< "$SYSROOT/etc/aether-proxy/state/node-ip.json")"

assert_applied node "$NODE_A" "$NODE_B" nft_replace,restart_xray
assert_completion node "$NODE_B" bypass_cn true
assert_budget node 1
assert_build_bytes node '{}'
expect 'T9.9 node configuration warning emitted once not per render' 1 \
	"$(count_calls "$EVENTS" 'NODE_STALE_IN_USE')"
expect 'T9.8 node switch tests Xray exactly once' "$((tests_before + 1))" "$(count_calls "$LOG" 'xray run -test')"
expect 'T9.8 node switch prechecks exactly once' "$((pre_before + 1))" "$(count_calls "$LOG" 'ip rule help')"
expect 'T9.8 node switch validates nft exactly twice' "$((checks_before + 2))" "$(artifact_checks)"

cp "$SYSROOT/etc/aether-proxy/state/node-ip.json" "$T/lkg-before-fallback"
lkg_inode=$(stat -c %i "$SYSROOT/etc/aether-proxy/state/node-ip.json")
touch "$SYSROOT/resolve-always-fail"
sed -i "s/option node 'n_00000000000000000000000000000002'/option node 'n_00000000000000000000000000000001'/" \
	"$T/conf/aetherproxy"
old_calls=$(count_calls "$LOG" 'resolveip -4 -t 3 node.example.com')
reload_checkpoint
touch "$SYSROOT/delay-live-hash"
# T9.12 review: no live table (nothing to export) and a measurable nft check.
rm -f "$SYSROOT/nft-table"; touch "$SYSROOT/nft-check-sleep"
kill -HUP "$DAEMON_PID"
wait_field node_id n_00000000000000000000000000000001 \
	&& ok 'T9.5 switches back to original node using retained LKG during DNS outage' \
	|| bad 'T9.5 switches back to original node using retained LKG during DNS outage'
expect 'T9.5 switch back exhausts three DNS attempts before LKG' "$((old_calls + 3))" \
	"$(count_calls "$LOG" 'resolveip -4 -t 3 node.example.com')"
expect 'T9.5 switch back persists original IP' 203.0.113.20 \
	"$("$UCODE" "$ROOT/tests/cli/jget.uc" -- node_ip < "$SYSROOT/var/run/aether-proxy/state.json")"
cmp -s "$T/lkg-before-fallback" "$SYSROOT/etc/aether-proxy/state/node-ip.json" \
	&& ok 'T16.15 reload fallback preserves LKG bytes' || bad 'T16.15 reload fallback preserves LKG bytes'
expect 'T16.15 reload fallback does not rewrite LKG' "$lkg_inode" \
	"$(stat -c %i "$SYSROOT/etc/aether-proxy/state/node-ip.json")"
expect 'T9.5 switch back records exactly one fallback' 1 \
	"$(count_calls "$SYSROOT/var/run/aether-proxy/events.jsonl" 'NODE_RESOLVE_FALLBACK')"
expect 'T9.5 switch back never records resolve failure' 0 \
	"$(count_calls "$SYSROOT/var/run/aether-proxy/events.jsonl" 'NODE_RESOLVE_FAILED')"

EXPECT_NO_EXPORT=1 NFT_CHECK_MIN=550 assert_applied signal-timing "$NODE_B" "$NODE_A" nft_replace,restart_xray 900
rm -f "$SYSROOT/nft-check-sleep"
[ ! -e "$SYSROOT/delay-live-hash" ] \
	&& ok 'T9.8 elapsed includes delayed live hashing after SIGHUP' \
	|| bad 'T9.8 elapsed includes delayed live hashing after SIGHUP'

# A new executable plus a rendered port change exercises apply_plan's fresh version lookup.
# Remove the default fixture name so later discovery can exercise both explicit and default paths.
cp "$T/bin/xray" "$T/bin/xray-original"
rm "$T/bin/xray"
cat > "$T/bin/xray-alt" <<'EOF'
#!/bin/sh
if [ "$1" = version ]; then
	printf 'xray-alt version\n' >> "$STUB_LOG"
	printf 'Xray 26.10.10 (alternate binary)\n'
	exit 0
fi
exec "$(dirname "$0")/xray-original" "$@"
EOF
chmod +x "$T/bin/xray-alt"
sed -i "/config main 'main'/a\\\toption xray_bin '$T/bin/xray-alt'" "$T/conf/aetherproxy"
sed -i "s/option port '444'/option port '445'/" "$T/conf/aetherproxy"
kill -HUP "$DAEMON_PID"
wait_field components.xray.version 26.10.10 \
	&& ok 'T9.5 changed executable path refreshes Xray version on applied reload' \
	|| bad 'T9.5 changed executable path refreshes Xray version on applied reload'
expect 'T9.5 new executable version queried exactly once' 1 "$(count_calls "$LOG" 'xray-alt version')"
expect 'T9.5 changed Xray path preserves ChinaDNS version' 2025.08.09 \
	"$("$UCODE" "$ROOT/tests/cli/jget.uc" -- components.chinadns-ng.version \
	< "$SYSROOT/var/run/aether-proxy/state.json")"

# Path-only overrides do not change rendered outputs, but must still refresh metadata.
printf 'Xray 26.11.1 (original path replaced)\n' > "$SYSROOT/xray-version"
cp "$T/bin/xray-original" "$T/bin/xray"
sed -i '/option xray_bin /d' "$T/conf/aetherproxy"
kill -HUP "$DAEMON_PID"
wait_field components.xray.version 26.11.1 \
	&& ok 'T9.5 path-only reload refreshes component metadata without renderer changes' \
	|| bad 'T9.5 path-only reload refreshes component metadata without renderer changes'
expect 'T9.5 path-only reload records discovered path' "$T/bin/xray" \
	"$("$UCODE" "$ROOT/tests/cli/jget.uc" -- components.xray.path < "$SYSROOT/var/run/aether-proxy/state.json")"

# Live gfw4 elements make the rough plan differ only in nft; the export re-render then matches,
# so the final hash plan is empty. M4-03a must retain the executable-path restart on that branch.
printf '["198.51.100.1"]\n' > "$SYSROOT/gfw4-elem"
reload_checkpoint
nft_before=$(count_calls "$LOG" 'nft -f ')
sed -i "s/option mode 'bypass_cn'/option mode 'gfw'/" "$T/conf/aetherproxy"
kill -HUP "$DAEMON_PID"
wait_count "$LOG" 'nft -f ' "$((nft_before + 1))" \
	&& ok 'T9.5 mode reload embeds live gfw4 elements' || bad 'T9.5 mode reload embeds live gfw4 elements'
grep -Fq 'elements = { 198.51.100.1 }' "$SYSROOT/var/run/aether-proxy/current/aether-proxy.nft" \
	&& ok 'T9.5 running nft carries the live element' || bad 'T9.5 running nft carries the live element'
# nft is installed before the state and event commit; do not sample the next baseline early.
wait_count "$EVENTS" 'RELOAD_APPLIED' "$((applied_before + 1))" \
	&& ok 'T9.8 live-set setup has committed' || bad 'T9.8 live-set setup has committed'
assert_build_bytes live-sets '{"gfw4":["198.51.100.1"],"udirect4":[],"uproxy4":[]}'
nft_before=$(count_calls "$LOG" 'nft -f ')
reload_checkpoint
rm "$T/bin/xray"
sed -i "/config main 'main'/a\\\toption xray_bin '$T/bin/xray-alt'" "$T/conf/aetherproxy"
kill -HUP "$DAEMON_PID"
wait_field components.xray.version 26.10.10 \
	&& ok 'T9.5 path change refreshes version when only live set elements differ' \
	|| bad 'T9.5 path change refreshes version when only live set elements differ'
expect 'T9.5 live-element reload does not replace nft' "$nft_before" "$(count_calls "$LOG" 'nft -f ')"
# The version is published before RELOAD_APPLIED. A wait timeout must fail even
# if the exact count below happens to match when sampled.
wait_count "$EVENTS" 'RELOAD_APPLIED' "$((applied_before + 1))" \
	|| bad 'M4-03a live-set path change waits for RELOAD_APPLIED' 'timed out or daemon exited'
expect 'M4-03a live-set path change emits success event' "$((applied_before + 1))" \
	"$(count_calls "$EVENTS" 'RELOAD_APPLIED')"
expect 'M4-03a live-set path change restarts Xray' "$((xray_starts_before + 1))" \
	"$(count_calls "$SYSROOT/calls.log" 'xray run -c ')"
expect 'T9.8 live-set no-op skips Xray test' "$tests_before" "$(count_calls "$LOG" 'xray run -test')"

# Failure paths now belong to the daemon, rather than init's discarded check output.
# Compare installed artifacts and child pids as well as node_id to detect partial application.
cp "$T/conf/aetherproxy" "$T/good-config"
failure_checkpoint() {
	cp "$SYSROOT/etc/aether-proxy/state/node-ip.json" "$T/lkg-before-failure"
	lkg_failure_inode=$(stat -c %i "$SYSROOT/etc/aether-proxy/state/node-ip.json")
	reload_checkpoint
	failure_events_before=$(count_calls "$EVENTS" "$1")
	failure_stderr_token="TRACE reload error: $1 "
	# Other START_FAILED lines can precede the terminal reload action error.
	[ "$1" != START_FAILED ] || failure_stderr_token+='[step=reload:actions '
	failure_stderr_before=$(count_calls "$T/daemon.stderr" "$failure_stderr_token")
	nft_loads_before=$(count_calls "$LOG" 'nft -f ')
	state_before=$("$UCODE" "$ROOT/tests/cli/jget.uc" -- node_id < "$SYSROOT/var/run/aether-proxy/state.json")
	mode_before=$("$UCODE" "$ROOT/tests/cli/jget.uc" -- mode < "$SYSROOT/var/run/aether-proxy/state.json")
	xray_before=$(< "$SYSROOT/xray.pid")
	dns_before=$(< "$SYSROOT/chinadns.pid")
	sha256sum "$SYSROOT/var/run/aether-proxy/current/"* > "$T/current-before"
}
assert_failed() {
	local code="$1" label="$2"
	wait_count "$EVENTS" "$code" "$((failure_events_before + 1))" \
		&& ok "T9.8 $label records $code" || bad "T9.8 $label records $code"
	wait_count "$T/daemon.stderr" "$failure_stderr_token" "$((failure_stderr_before + 1))" \
		|| bad "T9.8 $label waits for $code on stderr" 'timed out or daemon exited'
	# The event/stderr can precede cleanup (including failed rollback); wait for
	# this attempt's failed completion before sampling any negative assertion.
	local target_node="$NODE_A" target_mode=gfw
	[ "$label" = invalid-restored-nft ] || [ "$label" = action-failure ] && target_mode=bypass_cn
	if [ "$label" = invalid-config ]; then target_node=-; target_mode=-; fi
	assert_completion "$label" "$target_node" "$target_mode" false
	await_quiet
	# A persistent apply failure also logs the failed primitive and failed rollback.
	if [ "$label" != action-failure ]; then
		expect "T9.8 $label has exactly one $code" "$((failure_events_before + 1))" \
			"$(count_calls "$EVENTS" "$code")"
	fi
	expect "T9.8 $label has no success event" "$applied_before" "$(count_calls "$EVENTS" 'RELOAD_APPLIED')"
	expect "T9.8 $label keeps node_id" "$state_before" \
		"$("$UCODE" "$ROOT/tests/cli/jget.uc" -- node_id < "$SYSROOT/var/run/aether-proxy/state.json")"
	expect "T9.26 $label keeps applied mode" "$mode_before" \
		"$("$UCODE" "$ROOT/tests/cli/jget.uc" -- mode < "$SYSROOT/var/run/aether-proxy/state.json")"
	failure_status=$("$UCODE" -S "$ENTRY" -- status --json --sys-root "$SYSROOT" \
		--run-dir "$SYSROOT/var/run/aether-proxy" --confdir "$T/conf" --bin-dir "$T/bin")
	failure_status_rc=$?
	# Invalid UCI deliberately makes status fail; the remaining failures leave valid UCI.
	if [ "$label" != invalid-config ]; then
		expect "T9.26 $label status exits successfully" 0 "$failure_status_rc"
		expect "T9.26 $label status keeps applied mode" "$mode_before" \
			"$(printf '%s\n' "$failure_status" | "$UCODE" "$ROOT/tests/cli/jget.uc" -- mode)"
	fi
	expect "T9.8 $label keeps Xray pid" "$xray_before" "$(< "$SYSROOT/xray.pid")"
	expect "T9.8 $label keeps chinadns pid" "$dns_before" "$(< "$SYSROOT/chinadns.pid")"
	sha256sum "$SYSROOT/var/run/aether-proxy/current/"* > "$T/current-after"
	cmp -s "$T/current-before" "$T/current-after" \
		&& ok "T9.8 $label keeps current artifacts" || bad "T9.8 $label keeps current artifacts"
	if [ "$label" != action-failure ]; then
		expect "T9.8 $label never loads nft" "$nft_loads_before" "$(count_calls "$LOG" 'nft -f ')"
	fi
	# A monitor tick after failure must not overwrite the failed completion.
	local completion_before
	completion_before=$("$UCODE" "$ROOT/tests/cli/jget.uc" -- last_reload \
		< "$SYSROOT/var/run/aether-proxy/state.json")
	kill -USR1 "$DAEMON_PID"
	sleep 0.2
	expect "T10.71 $label monitor preserves last_reload" "$completion_before" \
		"$("$UCODE" "$ROOT/tests/cli/jget.uc" -- last_reload < "$SYSROOT/var/run/aether-proxy/state.json")"
	cmp -s "$T/lkg-before-failure" "$SYSROOT/etc/aether-proxy/state/node-ip.json" \
		&& ok "T16.15 $label preserves LKG bytes" || bad "T16.15 $label preserves LKG bytes"
	expect "T16.15 $label does not rewrite LKG" "$lkg_failure_inode" \
		"$(stat -c %i "$SYSROOT/etc/aether-proxy/state/node-ip.json")"
	cp "$T/good-config" "$T/conf/aetherproxy"
}

failure_checkpoint CONFIG_INVALID
sed -i "s/option mode 'gfw'/option mode 'invalid'/" "$T/conf/aetherproxy"
kill -HUP "$DAEMON_PID"
assert_failed CONFIG_INVALID invalid-config

failure_checkpoint PRECHECK_FAILED
chmod -x "$T/bin/xray-alt"
kill -HUP "$DAEMON_PID"
assert_failed PRECHECK_FAILED missing-component
chmod +x "$T/bin/xray-alt"

failure_checkpoint RENDER_INVALID
printf '1\n' > "$SYSROOT/xray-test-rc"
rm "$SYSROOT/resolve-always-fail"
sed -i -e "s/option port '445'/option port '446'/" \
	-e "s/option address 'node.example.com'/option address 'unverified.example'/" "$T/conf/aetherproxy"
kill -HUP "$DAEMON_PID"
assert_failed RENDER_INVALID invalid-xray
expect 'T9.8 failed Xray validation was attempted once' "$((tests_before + 1))" "$(count_calls "$LOG" 'xray run -test')"
rm "$SYSROOT/xray-test-rc"
touch "$SYSROOT/resolve-always-fail"

failure_checkpoint NODE_RESOLVE_FAILED
sed -i "s/option address 'node.example.com'/option address 'uncached-failure.example'/" "$T/conf/aetherproxy"
kill -HUP "$DAEMON_PID"
assert_failed NODE_RESOLVE_FAILED unresolved-node

failure_checkpoint RENDER_INVALID
printf '2\n' > "$SYSROOT/nft-check-fail-after"
sed -i "s/option mode 'gfw'/option mode 'bypass_cn'/" "$T/conf/aetherproxy"
kill -HUP "$DAEMON_PID"
assert_failed RENDER_INVALID invalid-restored-nft
expect 'T9.8 restored nft fails on second artifact check' "$((checks_before + 2))" "$(artifact_checks)"
grep 'RENDER_INVALID' "$EVENTS" | grep -Fq '"artifact": "nft"' \
	&& ok 'T9.8 restored nft error names artifact nft' || bad 'T9.8 restored nft error names artifact nft'
expect 'T9.8 restored nft failure does not repeat precheck' "$((pre_before + 1))" "$(count_calls "$LOG" 'ip rule help')"
rm "$SYSROOT/nft-check-fail-after"

failure_checkpoint START_FAILED
touch "$SYSROOT/nft-load-fail"
rm "$SYSROOT/resolve-always-fail"
sed -i -e "s/option mode 'gfw'/option mode 'bypass_cn'/" \
	-e "s/option address 'node.example.com'/option address 'unverified-action.example'/" "$T/conf/aetherproxy"
kill -HUP "$DAEMON_PID"
assert_failed START_FAILED action-failure
if python3 - "$SYSROOT/var/run/aether-proxy/state.json" <<'PY'
import json
import sys
from pathlib import Path

last = json.loads(Path(sys.argv[1]).read_text())['last_reload']
assert last['ok'] is False, last
assert last['error'].startswith('nft_replace: '), last
assert '; rollback_nft: nft -f ' in last['error'], last
PY
then
	ok 'HUP persistent nft failure publishes forward and rollback errors'
else
	bad 'HUP persistent nft failure publishes forward and rollback errors'
fi
grep 'START_FAILED' "$EVENTS" | grep -Fq '"step": "reload:actions"' \
	&& ok 'T9.8 action failure retains reload step prefix' || bad 'T9.8 action failure retains reload step prefix'
rm "$SYSROOT/nft-load-fail"
touch "$SYSROOT/resolve-always-fail"

# T9.26: change node and mode in one reload, then return to the original pair.
# B already has an LKG entry, so the active DNS-outage substitute remains unchanged.
mkdir -p "$T/savedir"
for pair in "$NODE_B global" "$NODE_A gfw"; do
	read -r target_node target_mode <<< "$pair"
	"$UCODE" -e '
		import * as uci from "uci";
		let cursor = uci.cursor(ARGV[0], ARGV[1]);
		if (!cursor.set("aetherproxy", "main", "node", ARGV[2]) ||
		    !cursor.set("aetherproxy", "main", "mode", ARGV[3]) || !cursor.commit("aetherproxy"))
			exit(1);
	' -- "$T/conf" "$T/savedir" "$target_node" "$target_mode"
	expect "T9.26 combined $target_mode configuration commits" 0 "$?"
	combined_before=$(count_calls "$EVENTS" 'RELOAD_APPLIED')
	kill -HUP "$DAEMON_PID"
	wait_count "$EVENTS" 'RELOAD_APPLIED' "$((combined_before + 1))" \
		&& ok "T9.26 combined $target_mode reload succeeds" \
		|| bad "T9.26 combined $target_mode reload succeeds"
	expect "T9.26 combined $target_mode updates mode" "$target_mode" \
		"$("$UCODE" "$ROOT/tests/cli/jget.uc" -- mode < "$SYSROOT/var/run/aether-proxy/state.json")"
	expect "T9.26 combined $target_mode updates node_id" "$target_node" \
		"$("$UCODE" "$ROOT/tests/cli/jget.uc" -- node_id < "$SYSROOT/var/run/aether-proxy/state.json")"
	combined_status=$("$UCODE" -S "$ENTRY" -- status --json --sys-root "$SYSROOT" \
		--run-dir "$SYSROOT/var/run/aether-proxy" --confdir "$T/conf" --bin-dir "$T/bin")
	expect "T9.26 combined $target_mode status exits successfully" 0 "$?"
	expect "T9.26 combined $target_mode status exposes mode" "$target_mode" \
		"$(printf '%s\n' "$combined_status" | "$UCODE" "$ROOT/tests/cli/jget.uc" -- mode)"
done

# T16.56 (audit M6): same-path atomic replacement with equal size and mtime, distinct inode.
# Create both executables simultaneously so their metadata is compared on real host files.
cp "$T/bin/chinadns-ng" "$T/bin/chinadns-ng-original"
cat > "$T/bin/chinadns-ng-v1" <<'EOF'
#!/bin/sh
if [ "$1" = -V ]; then
	printf 'chinadns-ng -V\n' >> "$STUB_LOG"
	printf 'ChinaDNS-NG 2025.09.01 1111111 | fixture\n'
	exit 0
fi
exec "$(dirname "$0")/chinadns-ng-original" "$@"
EOF
cat > "$T/bin/chinadns-ng-v2" <<'EOF'
#!/bin/sh
if [ "$1" = -V ]; then
	printf 'chinadns-ng -V\n' >> "$STUB_LOG"
	printf 'ChinaDNS-NG 2025.09.02 2222222 | fixture\n'
	exit 0
fi
exec "$(dirname "$0")/chinadns-ng-original" "$@"
EOF
chmod +x "$T/bin/chinadns-ng-v1" "$T/bin/chinadns-ng-v2"
touch -r "$T/bin/chinadns-ng-v1" "$T/bin/chinadns-ng-v2"

read -r v1_size v1_mtime v1_inode v2_size v2_mtime v2_inode < <(
	"$UCODE" -e '
		import * as fs from "fs";
		let a = fs.stat(ARGV[0]), b = fs.stat(ARGV[1]);
		if (a == null || b == null) exit(1);
		printf("%d %d %d %d %d %d\n", a.size, a.mtime, a.inode, b.size, b.mtime, b.inode);
	' -- "$T/bin/chinadns-ng-v1" "$T/bin/chinadns-ng-v2"
)
expect 'T16.56 fixture v1 and v2 have equal byte size' "$v1_size" "$v2_size"
expect 'T16.56 fixture v1 and v2 have equal mtime' "$v1_mtime" "$v2_mtime"
[ "$v1_inode" != "$v2_inode" ] \
	&& ok "T16.56 fixture v1 and v2 have distinct inodes ($v1_inode != $v2_inode)" \
	|| bad 'T16.56 fixture v1 and v2 have distinct inodes' "both $v1_inode"

# Install v1 at the unchanged runtime path and establish the baseline via a real reload.
mv "$T/bin/chinadns-ng-v1" "$T/bin/chinadns-ng"
reload_checkpoint
kill -HUP "$DAEMON_PID"
assert_completion t1656-baseline "$NODE_A" gfw true
wait_field components.chinadns-ng.version 2025.09.01 \
	&& ok 'T16.56 baseline v1 version published at unchanged path' \
	|| bad 'T16.56 baseline v1 version published at unchanged path'
expect 'T16.56 baseline keeps unchanged DNS path' "$T/bin/chinadns-ng" \
	"$("$UCODE" "$ROOT/tests/cli/jget.uc" -- components.chinadns-ng.path < "$SYSROOT/var/run/aether-proxy/state.json")"

# Atomically replace the same path with v2 (equal size, equal mtime, different inode).
reload_checkpoint
t1656_ver_before=$(count_calls "$LOG" 'chinadns-ng -V')
mv "$T/bin/chinadns-ng-v2" "$T/bin/chinadns-ng"
read -r after_size after_mtime after_inode < <(
	"$UCODE" -e '
		import * as fs from "fs";
		let st = fs.stat(ARGV[0]);
		if (st == null) exit(1);
		printf("%d %d %d\n", st.size, st.mtime, st.inode);
	' -- "$T/bin/chinadns-ng"
)
expect 'T16.56 renamed binary preserves byte size' "$v1_size" "$after_size"
expect 'T16.56 renamed binary preserves mtime' "$v1_mtime" "$after_mtime"
expect 'T16.56 renamed binary switches to v2 inode' "$v2_inode" "$after_inode"
printf 'TRACE T16.56 meta: before=(size=%s mtime=%s inode=%s) after=(size=%s mtime=%s inode=%s)\n' \
	"$v1_size" "$v1_mtime" "$v1_inode" "$after_size" "$after_mtime" "$after_inode"

kill -HUP "$DAEMON_PID"
assert_completion t1656-replace "$NODE_A" gfw true
await_quiet
t1656_ver_after_replace=$(count_calls "$LOG" 'chinadns-ng -V')
t1656_replace_delta=$((t1656_ver_after_replace - t1656_ver_before))
printf 'TRACE T16.56 reload1 -V calls: before=%d after=%d delta=%d\n' \
	"$t1656_ver_before" "$t1656_ver_after_replace" "$t1656_replace_delta"
expect 'T16.56 same-path inode replacement probes -V once' 1 "$t1656_replace_delta"
expect 'T16.56 same-path inode replacement publishes v2 version' 2025.09.02 \
	"$("$UCODE" "$ROOT/tests/cli/jget.uc" -- components.chinadns-ng.version < "$SYSROOT/var/run/aether-proxy/state.json")"
assert_dns_aliases 'T16.56 same-path inode replacement keeps DNS aliases equal'
expect 'T16.56 same-path inode replacement keeps unchanged DNS path' "$T/bin/chinadns-ng" \
	"$("$UCODE" "$ROOT/tests/cli/jget.uc" -- components.chinadns-ng.path < "$SYSROOT/var/run/aether-proxy/state.json")"
expect 'T16.56 same-path inode replacement restarts chinadns-ng' "$((dns_starts_before + 1))" \
	"$(count_calls "$SYSROOT/calls.log" 'chinadns-ng -C ')"
expect 'T16.56 same-path inode replacement emits RELOAD_APPLIED' "$((applied_before + 1))" \
	"$(count_calls "$EVENTS" 'RELOAD_APPLIED')"

# Immediate second reload without changing the file must reuse the cached signature and skip -V.
reload_checkpoint
t1656_ver_before_noop=$(count_calls "$LOG" 'chinadns-ng -V')
kill -HUP "$DAEMON_PID"
assert_completion t1656-unchanged "$NODE_A" gfw true
await_quiet
t1656_ver_after_noop=$(count_calls "$LOG" 'chinadns-ng -V')
t1656_noop_delta=$((t1656_ver_after_noop - t1656_ver_before_noop))
printf 'TRACE T16.56 reload2 -V calls: before=%d after=%d delta=%d\n' \
	"$t1656_ver_before_noop" "$t1656_ver_after_noop" "$t1656_noop_delta"
expect 'T16.56 unchanged second reload does not probe -V again' 0 "$t1656_noop_delta"
expect 'T16.56 unchanged second reload does not restart chinadns-ng' "$dns_starts_before" \
	"$(count_calls "$SYSROOT/calls.log" 'chinadns-ng -C ')"
expect 'T16.56 unchanged second reload emits no RELOAD_APPLIED' "$applied_before" \
	"$(count_calls "$EVENTS" 'RELOAD_APPLIED')"
expect 'T16.56 unchanged second reload keeps v2 version' 2025.09.02 \
	"$("$UCODE" "$ROOT/tests/cli/jget.uc" -- components.chinadns-ng.version < "$SYSROOT/var/run/aether-proxy/state.json")"

# Verify binary_signature preserves null return and FS_FAILED logging on stat failure.
t1656_stat_err_dir="$T/stat-err-run"
mkdir -p "$t1656_stat_err_dir"
t1656_missing_sig=$("$UCODE" -e '
	import * as log from "aetherproxy.log";
	import * as reload from "aetherproxy.reload";
	log.set_run_dir(ARGV[0]);
	let sig = reload.binary_signature(ARGV[1]);
	printf("%s\n", sig == null ? "null" : sig);
' -- "$t1656_stat_err_dir" "$T/bin/nonexistent-chinadns-ng")
expect 'T16.56 binary_signature returns null on stat failure' null "$t1656_missing_sig"
grep -Fq '"FS_FAILED"' "$t1656_stat_err_dir/events.jsonl" \
	&& ok 'T16.56 binary_signature logs FS_FAILED on stat failure' \
	|| bad 'T16.56 binary_signature logs FS_FAILED on stat failure'

# Disable: the pure plan returns stop alone and daemon follows the normal stop path.
sed -i "s/option enabled '1'/option enabled '0'/" "$T/conf/aetherproxy"
kill -HUP "$DAEMON_PID"
for _ in {1..150}; do
	if ! kill -0 "$DAEMON_PID" 2>>"$T/quiet.err"; then break; fi
	sleep 0.05
done
wait "$DAEMON_PID"; rc=$?; DAEMON_PID=''
expect "disable reload exits through stop" 0 "$rc"
expect "disable reload writes stopped state" stopped "$("$UCODE" "$ROOT/tests/cli/jget.uc" -- state < "$SYSROOT/var/run/aether-proxy/state.json")"
expect 'T10.71 disable reload preserves successful completion through stopping/stopped' true \
	"$("$UCODE" "$ROOT/tests/cli/jget.uc" -- last_reload.ok < "$SYSROOT/var/run/aether-proxy/state.json")"
expect 'T10.71 disable reload preserves target through stopping/stopped' "$NODE_A" \
	"$("$UCODE" "$ROOT/tests/cli/jget.uc" -- last_reload.target_node < "$SYSROOT/var/run/aether-proxy/state.json")"

if python3 "$ROOT/tests/reload/monitor-last-reload.py"; then
	ok 'T10.71 real monitor failure completions survive persist_state'
else
	bad 'T10.71 real monitor failure completions survive persist_state'
fi

if python3 "$ROOT/tests/reload/dns-ready.py"; then
	ok 'T16.91 real reload waits for formal DNS readiness (forward and rollback)'
else
	bad 'T16.91 real reload waits for formal DNS readiness (forward and rollback)'
fi

if python3 "$ROOT/tests/reload/rollback-errors.py"; then
	ok 'HUP rollback errors retain all primitive failures and clear on subsequent success'
else
	bad 'HUP rollback errors retain all primitive failures and clear on subsequent success'
fi

echo "reload: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
