'use strict';
// Executes the actual product controller/proof with a fake native boundary.
import * as revoke from 'aetherproxy.tcp_revoke';
import * as policy from 'aetherproxy.tcp_policy';
import * as config from 'aetherproxy.config';
import * as C from 'aetherproxy.const';
function check(ok, message) { if (!ok) die(message); };
function clone(value) { return json(sprintf('%J', value)); };
function contexts() {
	let old = { snapshot: { main: { enabled: true, tcp_revoke: true, port_scope: 'all', lan_ifaces: [ 'br-lan' ] },
		hosts: [ { enabled: true, ip: [ '192.168.8.2', '192.168.8.3' ], mac: [], policy: 'proxy' } ] },
		data: { direct_ip4: [] }, runtime: { node_ip: '1.1.1.1', restored: { udirect4: [] } } };
	let fresh = clone(old);
	fresh.snapshot.hosts = [ { enabled: true, ip: [ '192.168.8.2' ], mac: [], policy: 'direct' },
		{ enabled: true, ip: [ '192.168.8.3' ], mac: [], policy: 'proxy' } ];
	return { old, fresh };
};
function fixture() {
	let calls = { track: 0, capture: 0, commit: 0, release: 0, forget: 0, serial: 0, logs: [], submissions: [],
		rows: [ { index: 0, source: '192.168.8.2', destination: '8.8.8.8', port: 443 },
			{ index: 1, source: '192.168.8.3', destination: '8.8.8.8', port: 443 } ] };
	let api = {
		tcp_track: (pid, binary) => { calls.track++; return calls.track_error ?? { ok: true, token: ++calls.serial }; },
		tcp_forget: token => { calls.forget++; return true; },
		tcp_capture: token => { calls.capture++; return calls.capture_error ?? { ok: true, token: ++calls.serial, rows: clone(calls.rows) }; },
		tcp_release: token => { calls.release++; return true; },
		tcp_commit: (token, indices) => {
			calls.commit++;
			push(calls.submissions, { token, indices: slice(indices) });
			if (calls.commit_throw) die('injected binding failure');
			return calls.commit_result ?? { ok: true, state: 'complete', destroyed: length(indices), gone: 0, uncertain: 0 };
		}
	};
	let controller = revoke.create(api, (phase, result) => { calls.last = { phase, result }; push(calls.logs, calls.last); });
	controller.track(123, '/test/xray'); // No actual proc/socket access in this test.
	return { calls, controller };
};

let c = contexts(), f = fixture();
let off = clone(c.fresh); off.snapshot.main.tcp_revoke = false;
check(f.controller.prepare(c.old, off, [ 'nft_replace' ]) == null, 'off must not capture');
f.controller.stop(true);
check(f.calls.capture == 0 && f.calls.commit == 0, 'off must not enumerate/commit (identity pin is allowed)');
let normalized = config.normalize({ main: {}, hosts: [], nodes: {}, subscriptions: {} });
check(normalized.ok && normalized.snapshot.main.tcp_revoke == null, 'unset configuration stays off/omitted');
normalized = config.normalize({ main: { tcp_revoke: '1' }, hosts: [], nodes: {}, subscriptions: {} });
check(normalized.ok && normalized.snapshot.main.tcp_revoke === true, 'explicit opt-in normalized');

f = fixture(); f.controller.set_enabled(true);
let ticket = f.controller.prepare(c.old, c.fresh, [ 'nft_replace' ]);
check(ticket != null && f.calls.capture == 0, 'prepare retains proof but does not enumerate');
check(f.calls.commit == 0, 'prepare cannot destroy before apply succeeds');
f.controller.finish(ticket, true, true, false);
check(f.calls.capture == 1 && f.calls.commit == 1 && f.calls.release == 1 &&
      length(f.calls.submissions[0].indices) == 1 && f.calls.submissions[0].indices[0] === 0, 'success selects only A, preserves managed B');

f = fixture(); f.controller.set_enabled(true);
ticket = f.controller.prepare(c.old, c.fresh, [ 'nft_replace' ]);
f.controller.finish(ticket, false, true, false);
check(f.calls.capture == 0 && f.calls.commit == 0 && f.calls.release == 0, 'failed apply/rollback never enumerates');
f = fixture();
ticket = f.controller.prepare(c.old, c.fresh, [ 'nft_replace' ]);
f.controller.finish(ticket, false, true, false);
f.controller.stop(true);
check(f.calls.capture == 0 && f.calls.commit == 0, 'failed off-to-on opt-in remains off, never enumerates');
f = fixture(); ticket = f.controller.prepare(c.old, c.fresh, [ 'nft_replace' ]);
f.controller.finish(ticket, true, true, true);
check(f.calls.capture == 0 && f.calls.commit == 0 && f.calls.release == 0, 'stop cancellation suppresses reload capture/commit');
f = fixture();
check(f.controller.prepare(c.old, c.fresh, [ 'nft_replace', 'restart_xray' ]) == null && f.calls.capture == 0,
      'do not target old generation across normal Xray replacement');

f = fixture(); f.controller.set_enabled(true); f.controller.stop(true); f.controller.stop(true);
check(f.calls.capture == 1 && f.calls.commit == 1 && length(f.calls.submissions[0].indices) == 2 && f.calls.submissions[0].indices[0] === 0 && f.calls.submissions[0].indices[1] === 1,
      'normal stop after rule removal submits all own transparent flows once');
f = fixture(); f.controller.set_enabled(true); f.controller.stop(false);
check(f.calls.capture == 0 && f.calls.commit == 0, 'unconfirmed rule removal skips stop revoke');

f = fixture(); f.controller.set_enabled(true);
ticket = f.controller.prepare(c.old, c.fresh, [ 'nft_replace' ]);
f.controller.track(124, '/test/xray');
f.controller.finish(ticket, true, true, false);
check(f.calls.commit == 0 && f.calls.last.result.state == 'identity_mismatch', 'generation change cannot commit stale session');
f = fixture(); f.controller.set_enabled(true); f.controller.forget();
ticket = f.controller.prepare(c.old, c.fresh, [ 'nft_replace' ]);
f.controller.finish(ticket, true, true, false);
check(f.calls.capture == 0 && f.calls.commit == 0 &&
      f.calls.last.result.state == 'identity_mismatch', 'missing launch identity never rediscovered');

f = fixture(); f.calls.capture_error = { ok: false, state: 'unsupported', error: 95 };
ticket = f.controller.prepare(c.old, c.fresh, [ 'nft_replace' ]);
f.controller.finish(ticket, true, true, false);
check(f.calls.capture == 1 && f.calls.commit == 0 &&
      f.calls.last.result.state == 'unsupported', 'unsupported capture explicitly logged');
f = fixture(); f.calls.commit_result = { ok: false, state: 'unsupported', error: 95 };
ticket = f.controller.prepare(c.old, c.fresh, [ 'nft_replace' ]);
f.controller.finish(ticket, true, true, false);
check(f.calls.commit == 1 && f.calls.release == 1 && f.calls.track == 1 &&
      f.calls.last.result.state == 'unsupported', 'kernel refusal logged, no fallback/restart');
f = fixture(); f.calls.commit_result = { ok: false, state: 'partial', destroyed: 1, uncertain: 1, error: 11 };
ticket = f.controller.prepare(c.old, c.fresh, [ 'nft_replace' ]);
f.controller.finish(ticket, true, true, false);
check(f.calls.commit == 1 && f.calls.last.result.state == 'partial', 'partial result not masked/retried');
f = fixture(); f.calls.commit_throw = true;
ticket = f.controller.prepare(c.old, c.fresh, [ 'nft_replace' ]);
f.controller.finish(ticket, true, true, false);
check(f.calls.release == 1 && f.calls.last.result.state == 'failed', 'exception still releases capture');

let row = { index: 0, source: '192.168.8.2', destination: '8.8.8.8', port: 443 };
check(policy.lost(c.old, c.fresh, row), 'positive IP-only proof');
let changed = clone(c.fresh); changed.snapshot.main.lan_ifaces = [ 'br-guest' ];
check(!policy.eligible(c.old, changed), 'interface changes unprovable');
changed = clone(c.fresh); changed.snapshot.hosts[0].mac = [ '00:11:22:33:44:55' ];
check(!policy.eligible(c.old, changed), 'MAC conditions unprovable');
let old = clone(c.old); old.data.direct_ip4 = [ '8.8.8.8' ];
check(!policy.lost(old, c.fresh, row), 'old static-direct exemption is not old allow');
old = clone(c.old); old.runtime.restored.udirect4 = [ '8.8.8.0/24' ];
check(!policy.lost(old, c.fresh, row), 'old dynamic-direct exemption is not old allow');
old = clone(c.old); old.runtime.restored = null;
check(!policy.lost(old, c.fresh, row), 'missing dynamic evidence skipped');
old = clone(c.old); old.snapshot.hosts[0].policy = 'follow';
check(!policy.lost(old, c.fresh, row), 'first slice does not guess default-mode permission');
changed = clone(row); changed.destination = '192.168.8.1';
check(!policy.lost(c.old, c.fresh, changed), 'reserved destinations skipped');
changed = clone(row); changed.port = 53;
check(!policy.lost(c.old, c.fresh, changed), 'DNS skipped');
changed = clone(row); changed.port = C.TPROXY_PORT;
check(!policy.lost(c.old, c.fresh, changed), 'transparent listener-port fast path cannot prove old-only admission');
old = clone(c.old); old.snapshot.main.port_scope = 'common';
changed = clone(row); changed.port = 12345;
check(!policy.lost(old, c.fresh, changed), 'old port scope enforced');
print('tcp revoke product controller/proof: PASS (mock native; not kernel/lifecycle integration)\n');
