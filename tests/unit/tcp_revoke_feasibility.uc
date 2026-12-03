'use strict';

// These characterize the r9 counterexample, not successful session revocation.
import * as nft from 'aetherproxy.render.nft';
import * as xray from 'aetherproxy.render.xray';
import * as reload from 'aetherproxy.reload';

function snapshot(hosts) {
	return {
		main: { enabled: true, mode: 'global', unlisted_policy: 'direct',
			lan_ifaces: [ 'br-lan' ], port_scope: 'all', sniffing: true },
		hosts, nodes: {}, dns: {}
	};
};

function host(enabled, policy, ip, mac) {
	return { enabled, policy, ip: ip ?? [], mac: mac ?? [] };
};

function fast_path_precedes_policy(text) {
	let fast = index(text, 'meta l4proto tcp socket transparent 1 meta mark set');
	let local = index(text, 'fib daddr type local return');
	let policy = index(text, 'jump host_policy');
	return fast >= 0 && local > fast && policy > local;
};

export const cases = [
	{ name: '02 disabled A loses new-flow proxy membership but retains old-socket fast path', kind: 'disable', expect: true },
	{ name: '02 explicit direct A still follows the old-socket fast path', kind: 'direct', expect: true },
	{ name: '02 host-only change leaves Xray bytes unchanged', kind: 'xray', expect: true },
	{ name: '03 overlapping IP permission survives removal of one host', kind: 'overlap', expect: true },
	{ name: '04 destination exception is after the old-socket fast path', kind: 'destination', expect: true },
	{ name: '04 MAC-only permission does not annotate the accepted socket', kind: 'mac', expect: true },
	{ name: '01 unchanged renderer identities plan no action', kind: 'noop', expect: [] },
	{ name: '02 changed nft identity alone plans only nft replacement', kind: 'plan', expect: [ 'nft_replace' ] }
];

export function run(c) {
	let a = host(true, 'proxy', [ '192.168.1.10' ]);
	let b = host(true, 'proxy', [ '192.168.1.20' ]);
	let old = snapshot([ a, b ]);
	let disabled = snapshot([ { ...a, enabled: false }, b ]);
	let rendered = nft.render(disabled, {});
	if (c.kind == 'disable')
		return fast_path_precedes_policy(rendered) &&
			index(rendered, 'elements = { 192.168.1.20 }') >= 0 &&
			index(rendered, '192.168.1.10') < 0 &&
			nft.render(old, {}) != rendered;
	if (c.kind == 'direct') {
		let text = nft.render(snapshot([ { ...a, policy: 'direct' }, b ]), {});
		return fast_path_precedes_policy(text) &&
			index(text, 'set host_direct4 { type ipv4_addr; flags interval; auto-merge; elements = { 192.168.1.10 } }') >= 0;
	}
	if (c.kind == 'xray')
		return xray.render(old, {}) == xray.render(disabled, {});
	if (c.kind == 'overlap') {
		let text = nft.render(snapshot([ { ...a, enabled: false }, b,
			host(true, 'proxy', [ '192.168.1.0/24' ]) ]), {});
		let proxy = match(text, /set host_proxy4 \{[^\n]*elements = \{ ([^}]*) \}/);
		let members = proxy == null ? [] : split(proxy[1], ', ');
		return fast_path_precedes_policy(text) &&
			index(members, '192.168.1.0/24') >= 0 &&
			index(members, '192.168.1.20') >= 0 &&
			index(members, '192.168.1.10') < 0;
	}
	if (c.kind == 'destination') {
		let text = nft.render(old, { data: { direct_ip4: [ '8.8.8.8' ] } });
		return fast_path_precedes_policy(text) &&
			index(text, 'elements = { 8.8.8.8 }') >= 0 &&
			index(text, 'ip daddr @direct_ip4 return') > index(text, 'socket transparent 1');
	}
	if (c.kind == 'mac') {
		let text = nft.render(snapshot([ host(true, 'proxy', [], [ '02:00:00:00:00:0a' ]), b ]), {});
		return fast_path_precedes_policy(text) &&
			index(text, 'elements = { 02:00:00:00:00:0a }') >= 0 &&
			index(text, 'ether saddr @host_proxy_mac goto proxy') > index(text, 'socket transparent 1');
	}
	// Synthetic identities isolate planning; they are not computed artifact hashes.
	let hashes = { nft: 'old-nft', xray: 'same-xray', chinadns: 'same-dns', dnsmasq: 'same-dnsmasq' };
	return reload.plan({ enabled: true, hashes }, {
		enabled: true, hashes: { ...hashes, nft: c.kind == 'noop' ? hashes.nft : 'new-nft' }
	});
};
