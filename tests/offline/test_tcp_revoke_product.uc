'use strict';
// Executes the actual product controller/proof with a fake native boundary.
import * as revoke from 'aetherproxy.tcp_revoke';
import * as policy from 'aetherproxy.tcp_policy';
import * as config from 'aetherproxy.config';
import * as C from 'aetherproxy.const';
import * as net from 'aetherproxy.net';
function check(ok, message) { if (!ok) die(message); };
function clone(value) { return json(sprintf('%J', value)); };
let arp_header = 'IP address       HW type     Flags       HW address            Mask     Device\n';
let arp_text = arp_header + '192.168.8.2 0x1 0x2 00:11:22:33:44:55 * br-lan\n' +
	'192.168.8.3 0x1 0x2 00:11:22:33:44:66 * br-lan\n';
let arp = policy.neighbors(arp_text);
function lost(old, fresh, row, table) { return policy.lost(old, fresh, row, table ?? arp); };
function contexts() {
	let old = { snapshot: { main: { enabled: true, tcp_revoke: true, port_scope: 'all', lan_ifaces: [ 'br-lan' ] },
		hosts: [ { enabled: true, ip: [ '192.168.8.2', '192.168.8.3' ], mac: [], policy: 'proxy' } ] },
		data: { direct_ip4: [], chnroute4: [ '114.114.0.0/16' ], proxy_ip4: [] },
		runtime: { node_ip: '1.1.1.1', restored: { udirect4: [], uproxy4: [] } } };
	let fresh = clone(old);
	fresh.snapshot.hosts = [ { enabled: true, ip: [ '192.168.8.2' ], mac: [], policy: 'direct' },
		{ enabled: true, ip: [ '192.168.8.3' ], mac: [], policy: 'proxy' } ];
	return { old, fresh };
};
function fixture() {
	let calls = { track: 0, capture: 0, commit: 0, release: 0, forget: 0, serial: 0, arp_reads: 0, logs: [], submissions: [],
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
	let controller = revoke.create(api, (phase, result) => { calls.last = { phase, result }; push(calls.logs, calls.last); },
		() => {
			calls.arp_reads++;
			if (calls.arp_throw) die('injected neighbor read failure');
			return calls.arp_text ?? arp_text;
		});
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
check(f.calls.capture == 1 && f.calls.commit == 1 && f.calls.release == 1 && f.calls.arp_reads == 1 &&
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
check(lost(c.old, c.fresh, row), 'positive IP-only proof');
check(!lost(c.old, c.fresh, row, policy.neighbors(arp_header)), 'unresolved neighbor retains even IP-only source');
let unrelated = clone(c.old);
push(unrelated.snapshot.hosts, { ip: [], mac: [ '00:11:22:33:44:66' ], policy: 'direct' });
check(lost(unrelated, c.fresh, row), 'unrelated enabled MAC rule does not veto IP proof');
unrelated.snapshot.hosts[1].mac = [ '00:11:22:33:44:55' ];
unrelated.snapshot.hosts[1].enabled = false;
check(lost(unrelated, c.fresh, row), 'disabled competing MAC rule ignored');
let changed = clone(c.fresh); changed.snapshot.main.lan_ifaces = [ 'br-guest' ];
check(!policy.eligible(c.old, changed), 'interface changes unprovable');
changed = clone(c.fresh); changed.snapshot.hosts[0].mac = [ '00:11:22:33:44:55' ];
check(policy.eligible(c.old, changed) && lost(c.old, changed, row), 'UI IP plus MAC rule is attributable');
let old = clone(c.old); old.snapshot.hosts[0].ip = []; old.snapshot.hosts[0].mac = [ '00:11:22:33:44:55' ];
check(lost(old, changed, row), 'MAC-only source has resolved kernel witness');
check(!lost(old, changed, row, policy.neighbors(arp_header)), 'missing neighbor cannot prove MAC ownership');
check(!lost(old, changed, row, policy.neighbors(replace(arp_text, '0x2', '0x0'))), 'incomplete neighbor retained');
check(!lost(old, changed, row, policy.neighbors(replace(arp_text, '00:11:22:33:44:55', '00:11:22:33:44:66'))), 'other MAC is not this device');
check(!policy.lost(old, changed, row, policy.neighbors(null)) &&
      !policy.lost(old, changed, row, policy.neighbors('garbage')), 'unreadable/malformed ARP retained');
check(!policy.lost(old, changed, row, policy.neighbors(arp_text + 'bad row\n')), 'malformed neighbor row retained');
check(!lost(old, changed, row, policy.neighbors(arp_text + '192.168.8.2 0x1 0x2 00:11:22:33:44:55 * br-guest\n')), 'duplicate neighbor address retained');
push(old.snapshot.hosts, { ip: [ '192.168.8.2' ], policy: 'proxy' });
check(!lost(old, changed, row), 'IP and MAC claims by different rules are ambiguous even with same policy');
old = clone(c.old); push(old.snapshot.hosts, { ip: [ '192.168.8.0/24' ], policy: 'direct' });
check(!lost(old, c.fresh, row), 'overlapping IP claims retained');
changed = clone(c.fresh);
push(changed.snapshot.hosts, { ip: [], mac: [ '00:11:22:33:44:55' ], policy: 'direct' });
check(!lost(c.old, changed, row), 'fresh IP and MAC double claim retained');
old = clone(c.old); old.snapshot.hosts[0].ip = []; old.snapshot.hosts[0].mac = [ '00:11:22:33:44:55' ];
push(old.snapshot.hosts, { ip: [], mac: [ '00:11:22:33:44:55' ], policy: 'proxy' });
check(!lost(old, c.fresh, row), 'two MAC rules claiming same source retained');
old = clone(c.old); old.snapshot.hosts[0].ip = [ '192.168.8.1-192.168.8.9' ];
check(lost(old, c.fresh, row), 'host IP range ownership');
for (let mode in [ 'proxy', 'bypass_cn', 'follow' ]) {
	old = clone(c.old); old.snapshot.main.mode = 'bypass_cn'; old.snapshot.hosts[0].policy = mode;
	check(lost(old, c.fresh, row), mode + ' external node to direct');
}
old = clone(c.old); old.snapshot.hosts = []; old.snapshot.main.mode = 'global'; old.snapshot.main.unlisted_policy = 'follow';
check(lost(old, c.fresh, row), 'unlisted follows main global mode');
old.snapshot.main.unlisted_policy = 'direct';
check(!lost(old, c.fresh, row), 'unlisted direct cannot be old node');
old = clone(c.old); old.snapshot.hosts[0].policy = 'bypass_cn';
changed = clone(row); changed.destination = '114.114.114.114';
check(!lost(old, c.fresh, changed), 'domestic bypass connection retained');
old.runtime.degraded_mode = 'gfw';
check(!lost(old, c.fresh, row), 'degraded bypass cannot prove node');
old = clone(c.old); old.snapshot.hosts[0].policy = 'gfw';
check(!lost(old, c.fresh, row), 'gfw domain route is unknown');
changed = clone(c.fresh); changed.snapshot.hosts[0].policy = 'gfw';
check(!lost(c.old, changed, row), 'fresh gfw cannot prove direct');
for (let mode in [ 'global', 'bypass_cn', 'gfw' ]) {
	old = clone(c.old); old.snapshot.hosts[0].policy = 'follow'; old.snapshot.main.mode = mode;
	check(lost(old, c.fresh, row) == (mode != 'gfw'), 'follow uses main mode: ' + mode);
	changed = clone(c.fresh); changed.snapshot.hosts = [];
	changed.snapshot.main.unlisted_policy = 'follow'; changed.snapshot.main.mode = mode;
	check(!lost(c.old, changed, row), 'unlisted node/unknown destination retained: ' + mode);
}
changed = clone(c.fresh); changed.snapshot.hosts[0].policy = 'bypass_cn';
check(!lost(c.old, changed, row), 'external still uses node');
let domestic = clone(row); domestic.destination = '114.114.114.114';
check(lost(c.old, changed, domestic), 'proxy to domestic bypass is direct');
changed.runtime.restored.uproxy4 = [ '114.114.114.114' ];
check(!lost(c.old, changed, domestic), 'user proxy exception precedes domestic bypass');
changed.runtime.restored.uproxy4 = []; changed.data.proxy_ip4 = [ '114.114.0.0/16' ];
check(!lost(c.old, changed, domestic), 'static proxy exception precedes domestic bypass');
for (let field in [ 'direct_ip4', 'udirect4' ]) {
	old = clone(c.old);
	if (field == 'direct_ip4') old.data.direct_ip4 = [ '8.8.8.8' ];
	else old.runtime.restored.udirect4 = [ '8.8.8.0/24' ];
	check(!lost(old, c.fresh, row), 'old direct exclusion: ' + field);
}
// reload.uc builds the candidate runtime with restored: {}, unlike the old effective sets.
let reload_old = clone(c.old), reload_fresh = clone(c.fresh);
reload_old.snapshot.hosts[0].policy = 'bypass_cn';
reload_fresh.runtime.restored = {};
check(lost(reload_old, reload_fresh, row), 'reload empty restored: bypass_cn to direct revokes foreign flow');
check(!lost(reload_old, reload_fresh, domestic), 'reload empty restored: domestic bypass flow retained');
for (let mode in [ 'proxy', 'bypass_cn' ]) {
	let reverse = clone(reload_fresh); reverse.snapshot.hosts[0].policy = mode;
	check(!lost(reload_fresh, reverse, row) && !lost(reload_fresh, reverse, domestic),
	      'reload empty restored: direct to ' + mode + ' never revokes');
}
f = fixture(); f.calls.rows[1] = { ...domestic, index: 1 };
ticket = f.controller.prepare(reload_old, reload_fresh, [ 'nft_replace' ]);
f.controller.finish(ticket, true, true, false);
check(f.calls.commit == 1 && length(f.calls.submissions[0].indices) == 1 &&
      f.calls.submissions[0].indices[0] === 0, 'reload empty restored: finish submits foreign flow only');
for (let missing in [ null, {} ]) {
	old = clone(c.old); old.runtime.restored = missing;
	check(lost(old, reload_fresh, row), 'absent dynamic direct set is empty');
}
for (let value in [ 'invalid', {}, [ 'invalid' ] ]) {
	changed = clone(reload_fresh); changed.runtime.restored.udirect4 = value;
	check(!lost(reload_old, changed, row), 'malformed dynamic direct set remains unknown');
}
for (let value in [ null, [ 'invalid' ] ]) {
	changed = clone(reload_fresh); changed.data.direct_ip4 = value;
	check(!lost(reload_old, changed, row), 'unknown fresh static direct set retained');
	old = clone(reload_old); old.data.chnroute4 = value;
	check(!lost(old, reload_fresh, row), 'unknown old chnroute retained');
	changed = clone(reload_fresh); changed.snapshot.hosts[0].policy = 'bypass_cn';
	changed.data.chnroute4 = value;
	check(!lost(c.old, changed, domestic), 'unknown fresh chnroute retained');
}
old = clone(reload_old); old.runtime.degraded_mode = 'gfw';
check(!lost(old, reload_fresh, row), 'reload empty restored: degraded bypass remains unknown');
check(!policy.lost(reload_old, reload_fresh, row, policy.neighbors('garbage')),
      'reload empty restored: malformed neighbor table retained');
changed = clone(reload_fresh);
push(changed.snapshot.hosts, { ip: [], mac: [ '00:11:22:33:44:55' ], policy: 'direct' });
check(!lost(reload_old, changed, row), 'reload empty restored: conflicting IP/MAC ownership retained');
old = clone(c.old); old.data.direct_ip4 = [ 'invalid' ];
check(!lost(old, c.fresh, row), 'malformed exclusion retained');
for (let destination in [ '192.168.8.1', '1.1.1.1' ]) {
	changed = clone(row); changed.destination = destination;
	check(!lost(c.old, c.fresh, changed), 'reserved/node destinations skipped');
}
changed = clone(row); changed.source = '1.1.1.1';
check(!lost(c.old, c.fresh, changed), 'node source skipped');
for (let port in [ 0, -1, 65536, '443', 53, C.TPROXY_PORT ]) {
	changed = clone(row); changed.port = port;
	check(!lost(c.old, c.fresh, changed), 'invalid or protected port skipped');
}
old = clone(c.old); old.snapshot.main.port_scope = 'common';
changed = clone(row); changed.port = 12345;
check(!lost(old, c.fresh, changed), 'old port scope enforced');
old.snapshot.main.port_scope = 'common_extra'; old.snapshot.main.extra_ports = '12340-12350';
check(lost(old, c.fresh, changed), 'extra port range admitted');
f = fixture(); f.calls.arp_text = 'broken';
ticket = f.controller.prepare(c.old, c.fresh, [ 'nft_replace' ]);
f.controller.finish(ticket, true, true, false);
check(f.calls.arp_reads == 1 && f.calls.commit == 0 && f.calls.release == 1, 'bad ARP preserves all rows and releases ticket');
f = fixture(); f.calls.arp_throw = true;
ticket = f.controller.prepare(c.old, c.fresh, [ 'nft_replace' ]);
f.controller.finish(ticket, true, true, false);
check(f.calls.arp_reads == 1 && f.calls.commit == 0 && f.calls.release == 1 &&
      f.calls.last.result.state == 'failed', 'neighbor read exception retains rows and releases ticket');
// These rows simulate only candidates already admitted by native, not arbitrary
// sockets: native owns transparent-inbound enumeration and cookie revalidation.
function device_contexts() {
	let pair = contexts();
	pair.old.snapshot.main.mode = 'bypass_cn';
	pair.old.snapshot.main.unlisted_policy = 'follow';
	pair.old.snapshot.hosts = [
		{ enabled: true, name: 'A', ip: [ '192.168.8.2' ], mac: [], policy: 'follow', udp: false },
		{ enabled: true, name: 'B', ip: [ '192.168.8.3' ], mac: [], policy: 'follow', udp: false }
	];
	pair.fresh = clone(pair.old);
	pair.fresh.snapshot.hosts[0].enabled = false;
	return pair;
};
function device_run(pair, applied, enabled) {
	let test = fixture();
	let pending = test.controller.prepare(pair.old, pair.fresh, [ 'nft_replace' ]);
	test.controller.finish(pending, applied ?? true, enabled ?? true, false);
	return test;
};
let device = device_contexts();
f = device_run(device);
check(f.calls.commit == 1 && length(f.calls.submissions[0].indices) == 1 && f.calls.submissions[0].indices[0] === 0,
      'T16.132: disabled A still proxies under both policies, revoke A only');
// Calibrate the observable parser trap: scanning its entry must throw.
let trapped = false;
try { net.range_parts('T16.132-NO-DESTINATION-SCAN'); }
catch (e) { trapped = e.message == 'destination table scanned'; }
check(trapped, 'T16.132: destination scan trap is active');
for (let ctx in [ device.old, device.fresh ]) {
	ctx.data.chnroute4 = [ 'T16.132-NO-DESTINATION-SCAN' ];
	ctx.data.direct_ip4 = [ 'T16.132-NO-DESTINATION-SCAN' ];
	ctx.data.proxy_ip4 = null;
}
f = device_run(device);
check(f.calls.commit == 1 && length(f.calls.submissions[0].indices) == 1 && f.calls.submissions[0].indices[0] === 0,
      'T16.132: destination access trap untouched, including bystander B');
for (let ctx in [ device.old, device.fresh ]) ctx.data = null;
check(device_run(device).calls.commit == 1, 'T16.132: unreadable destination data irrelevant');
for (let binding in [ 'mac', 'range' ]) {
	device = device_contexts();
	for (let ctx in [ device.old, device.fresh ]) {
		ctx.snapshot.hosts[0].ip = binding == 'range' ? [ '192.168.8.1-192.168.8.2' ] : [];
		ctx.snapshot.hosts[0].mac = binding == 'mac' ? [ '00:11:22:33:44:55' ] : [];
	}
	check(device_run(device).calls.commit == 1, 'T16.132: ' + binding + ' ownership');
}
for (let mutation in [ 'delete', 'reorder', 'rename', 'add', 'binding', 'policy', 'enable', 'overlap', 'mac_overlap' ]) {
	device = device_contexts();
	let hosts = device.fresh.snapshot.hosts;
	if (mutation == 'delete') shift(hosts);
	if (mutation == 'reorder') device.fresh.snapshot.hosts = reverse(hosts);
	if (mutation == 'rename') hosts[0].name = 'renamed';
	if (mutation == 'add') push(hosts, { enabled: true, ip: [ '192.168.8.4' ], policy: 'follow' });
	if (mutation == 'binding') hosts[0].ip = [ '192.168.8.4' ];
	if (mutation == 'policy') hosts[0].policy = 'proxy';
	if (mutation == 'enable') {
		device.old.snapshot.hosts[0].enabled = false;
		hosts[0].enabled = true;
	}
	if (mutation == 'overlap' || mutation == 'mac_overlap')
		for (let ctx in [ device.old, device.fresh ])
			push(ctx.snapshot.hosts, { enabled: true, ip: mutation == 'overlap' ? [ '192.168.8.1-192.168.8.9' ] : [],
				mac: mutation == 'mac_overlap' ? [ '00:11:22:33:44:55' ] : [], policy: 'follow' });
	check(device_run(device).calls.commit == 0, 'T16.132: not a proven disable: ' + mutation);
}
device = device_contexts();
check(device_run(device, false).calls.capture == 0, 'T16.132: failed apply/rollback never enumerates');
check(device_run(device, true, false).calls.capture == 0, 'T16.132: disabled switch never enumerates');
device.fresh.snapshot.main.tcp_revoke = false;
check(device_run(device).calls.capture == 0, 'T16.132: off switch no prepare');
device = device_contexts();
f = fixture(); f.calls.arp_text = 'broken';
ticket = f.controller.prepare(device.old, device.fresh, [ 'nft_replace' ]);
f.controller.finish(ticket, true, true, false);
check(f.calls.commit == 0 && f.calls.release == 1, 'T16.132: unknown source retained');
print('T16.132: disable still-proxy, no destination scan, ownership and failure guards PASS (mock native)\n');
print('tcp revoke product controller/proof: PASS (mock native; not kernel/lifecycle integration)\n');
