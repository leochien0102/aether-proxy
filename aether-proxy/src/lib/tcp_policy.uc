'use strict';
// Deliberately narrow proof, not a second nft interpreter. Existing managed
// transparent inbound is the ingress witness. Unchanged interface gate plus
// IP-only proxy -> direct is independent of which admitted interface it used.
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
		for (let host in snapshot.hosts ?? [])
			if (host.enabled !== false && length(host.mac ?? [])) return false;
	}
	return true;
};

function host_ips(snapshot, policy) {
	let out = [];
	for (let host in snapshot.hosts ?? [])
		if (host.enabled !== false && host.policy == policy)
			push(out, ...(host.ip ?? []));
	return out;
};

export function lost(old, fresh, row) {
	if (!eligible(old, fresh) || type(row.source) != 'string' || net.ipv4(row.source) == null ||
	    type(row.destination) != 'string' || net.ipv4(row.destination) == null ||
	    type(row.port) != 'int' || row.port < 1 || row.port > 65535 ||
	    row.port == C.DNS_PORT || row.port == C.TPROXY_PORT)
		return false;
	// direct IP has highest host precedence. No MAC assumptions, no default/
	// per-host mode changes, no mutable DNS-domain set membership as permission.
	if (includes(host_ips(old.snapshot, 'direct'), row.source) !== false ||
	    includes(host_ips(old.snapshot, 'proxy'), row.source) !== true ||
	    includes(host_ips(fresh.snapshot, 'direct'), row.source) !== true ||
	    !ports(old.snapshot.main, row.port)) return false;
	if (includes(C.RESERVED4, row.destination) !== false ||
	    includes(old.data?.direct_ip4, row.destination) !== false ||
	    includes(old.runtime?.restored?.udirect4, row.destination) !== false ||
	    type(old.runtime?.node_ip) != 'string' || net.ipv4(old.runtime.node_ip) == null ||
	    row.destination == old.runtime.node_ip || row.source == old.runtime.node_ip) return false;
	return true;
};
