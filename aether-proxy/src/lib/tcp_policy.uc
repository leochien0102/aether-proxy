'use strict';
// Deliberately narrow proof, not a second nft interpreter. Existing managed
// transparent inbound is the ingress witness. Unchanged interface gate plus
// source ownership and destination proof are independent of the admitted interface.
import * as C from 'aetherproxy.const';
import * as net from 'aetherproxy.net';
import { COMMON_TCP_PORTS } from 'aetherproxy.schema';
import { extra_port_entries } from 'aetherproxy.config';

function includes(list, ip) {
	if (type(list) != 'array' || type(ip) != 'string' || net.ipv4(ip) == null)
		return null;
	let value = net.cidr_parts(ip).addr;
	for (let entry in list) {
		let range = net.range_parts(entry), cidr = net.cidr_parts(entry);
		if (range == null && cidr == null)
			return null;
		let first = range != null ? range.start : cidr.addr;
		let last = range != null ? range.end : first + (1 << (32 - cidr.len)) - 1;
		if (value >= first && value <= last)
			return true;
	}
	return false;
};

function ports(main, port) {
	if (main.port_scope == 'all') return true;
	if (index([ 'common', 'common_extra' ], main.port_scope) < 0) return false;
	if (index(COMMON_TCP_PORTS, port) >= 0) return true;
	if (main.port_scope != 'common_extra') return false;
	let entries = extra_port_entries(main.extra_ports ?? '');
	if (entries == null) return false;
	for (let entry in entries) {
		let p = split(entry, '-');
		if (port >= +p[0] && port <= +(p[1] ?? p[0])) return true;
	}
	return false;
};

export function eligible(old, fresh) {
	if (old?.snapshot?.main?.enabled !== true || fresh?.snapshot?.main?.enabled !== true)
		return false;
	let a = old.snapshot.main.lan_ifaces, b = fresh.snapshot.main.lan_ifaces;
	if (type(a) != 'array' || !length(a) || type(b) != 'array' ||
	    sprintf('%J', sort(slice(a))) != sprintf('%J', sort(slice(b))))
		return false;
	for (let snapshot in [ old.snapshot, fresh.snapshot ]) {
		// XHTTP extra may describe additional outbound stream settings; do not
		// assume every transparent fd is an inbound in that configuration.
		if (snapshot.nodes?.[snapshot.main.node]?.xhttp_extra != null) return false;
	}
	return true;
};

// A malformed table cannot establish absence of a competing MAC claim.
export function neighbors(text) {
	if (type(text) != 'string') return null;
	let lines = split(trim(text), '\n'), out = {};
	if (match(lines[0] ?? '', /^IP address[[:space:]]+HW type[[:space:]]+Flags[[:space:]]+HW address[[:space:]]+Mask[[:space:]]+Device$/) == null)
		return null;
	for (let i = 1; i < length(lines); i++) {
		let f = split(trim(lines[i]), /[[:space:]]+/);
		if (length(f) != 6 || net.ipv4(f[0]) == null ||
		    match(f[1], /^0x[0-9a-fA-F]+$/) == null ||
		    match(f[2], /^0x[0-9a-fA-F]+$/) == null ||
		    match(f[3], /^([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}$/) == null)
			return null;
		let mac = lc(f[3]);
		out[f[0]] = (f[0] in out) || hex(f[1]) != 1 || !(hex(f[2]) & 2) ||
			mac == '00:00:00:00:00:00' ? null : mac;
	}
	return out;
};

function source_policy(snapshot, source, arp) {
	if (arp == null || arp[source] == null) return null;
	let selected = null;
	for (let host in snapshot.hosts ?? []) {
		if (host.enabled === false) continue;
		let ip = includes(host.ip ?? [], source), mac = false;
		if (ip == null) return null;
		if (length(host.mac ?? [])) {
			for (let address in host.mac)
				if (lc(address) == arp[source]) mac = true;
		}
		if (ip || mac) {
			if (selected != null) return null;
			selected = host;
		}
	}
	let mode = selected == null ? (snapshot.main.unlisted_policy == 'follow' ? 'follow' : 'direct') : selected.policy;
	return mode == 'follow' ? snapshot.main.mode : mode;
};

// true = node, false = direct, null = not provable from address evidence.
function outlet(ctx, row, arp) {
	let mode = source_policy(ctx.snapshot, row.source, arp);
	if (mode == null) return null;
	let direct = includes(ctx.data?.direct_ip4, row.destination);
	// Reload candidates omit dynamic direct additions; malformed sets stay unknown.
	let dynamic = includes(ctx.runtime?.restored?.udirect4 ?? [], row.destination);
	if (direct == null || dynamic == null) return null;
	if (direct || dynamic) return false;
	if (mode == 'direct') return false;
	if (!ports(ctx.snapshot.main, row.port)) return null;
	if (mode == 'proxy' || mode == 'global') return true;
	if (mode != 'bypass_cn' || ctx.runtime?.degraded_mode == 'gfw') return null;
	let domestic = includes(ctx.data?.chnroute4, row.destination);
	if (domestic == null) return null;
	if (!domestic) return true;
	// Proxy exceptions precede chnroute in the actual mode chain.
	let proxy = includes(ctx.data?.proxy_ip4, row.destination);
	let user = includes(ctx.runtime?.restored?.uproxy4, row.destination);
	if (proxy == null || user == null) return null;
	return proxy || user;
};

// Snapshots have no persistent host section ID. Require the entire ordered
// binding/metadata list unchanged, with only explicit enabled -> disabled edits.
export function disabled_devices(old, fresh) {
	let a = old.snapshot.hosts ?? [], b = fresh.snapshot.hosts ?? [], disabled = [];
	if (length(a) != length(b)) return [];
	for (let i, host in a) {
		let before = {}, after = {};
		for (let key in sort(keys(host)))
			if (key != 'enabled') before[key] = host[key];
		for (let key in sort(keys(b[i])))
			if (key != 'enabled') after[key] = b[i][key];
		if (sprintf('%J', before) != sprintf('%J', after)) return [];
		if (host.enabled === b[i].enabled) continue;
		if (host.enabled !== true || b[i].enabled !== false) return [];
		push(disabled, i);
	}
	return disabled;
};

function device_owner(snapshot, source, arp) {
	if (arp == null || arp[source] == null) return null;
	let selected = null;
	// Include disabled claims: overlapping bindings are not reliable identity.
	for (let i, host in snapshot.hosts ?? []) {
		let ip = includes(host.ip ?? [], source), mac = false;
		if (ip == null) return null;
		for (let address in host.mac ?? [])
			if (lc(address) == arp[source]) mac = true;
		if (ip || mac) {
			if (selected != null) return null;
			selected = i;
		}
	}
	return selected;
};

export function lost(old, fresh, row, arp, disabled) {
	if (!eligible(old, fresh) || type(row.source) != 'string' || net.ipv4(row.source) == null ||
	    type(row.destination) != 'string' || net.ipv4(row.destination) == null ||
	    type(row.port) != 'int' || row.port < 1 || row.port > 65535 ||
	    row.port == C.DNS_PORT || row.port == C.TPROXY_PORT)
		return false;
	if (includes(C.RESERVED4, row.destination) !== false) return false;
	for (let ctx in [ old, fresh ])
		if (type(ctx.runtime?.node_ip) != 'string' || net.ipv4(ctx.runtime.node_ip) == null ||
		    row.destination == ctx.runtime.node_ip || row.source == ctx.runtime.node_ip) return false;
	if (length(disabled ?? [])) {
		let device = device_owner(old.snapshot, row.source, arp);
		return device != null && index(disabled, device) >= 0 &&
			device_owner(fresh.snapshot, row.source, arp) === device;
	}
	return outlet(old, row, arp) === true && outlet(fresh, row, arp) === false;
};
