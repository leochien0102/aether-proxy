'use strict';

// `aether-proxy status`: prints state.json plus the probe summary, the update summary and
// the pending notices for the LuCI overview page (docs/10 「概览页」). The notices are
// detected live on every call: read-only, and unlike apply they never log events — the
// page polls this every few seconds, so the event log must stay untouched.

import * as fs from 'fs';
import * as uci from 'uci';
import * as C from 'aetherproxy.const';
import * as component_id from 'aetherproxy.component_id';
import * as log from 'aetherproxy.log';
import * as pipeline from 'aetherproxy.pipeline';
import * as config from 'aetherproxy.config';
import * as state from 'aetherproxy.state';
import * as check from 'aetherproxy.cmd.check';
import * as apply from 'aetherproxy.apply';
import * as conflicts from 'aetherproxy.conflicts';
import * as updates_cache from 'aetherproxy.updates_cache';
import * as tcp_capability from 'aetherproxy.tcp_capability';

function usage(args, detail) {
	let json = index(args, '--json') >= 0;
	let result = { ok: false, code: 'USAGE', detail, errors: [] };
	return pipeline.finish({ json }, result, 2, detail);
};

function human_status(value) {
	let lines = [ `state: ${value.state ?? 'unknown'}` ];

	for (let field in [ 'dns_tier', 'dns_failsafe', 'node_id', 'mode', 'node_ip',
		'degraded_mode', 'degraded_since', 'since', 'last_probe', 'last_error', 'probe', 'updates_available', 'components', 'render_hash', 'notices' ])
		if (value[field] != null)
			push(lines, `${field}: ${sprintf('%J', value[field])}`);

	return join('\n', lines);
}

// probe.json summary for status (10): null when there is no usable probe result yet.
function probe_summary(run_dir) {
	let text = fs.readfile(`${run_dir}/${C.PROBE_FILE}`);
	if (text == null)
		return null;
	let data = null;
	try {
		data = json(text);
	}
	catch (e) {
		return null;	// a half-written or damaged file is not worth failing status for
	}
	if (type(data) != 'object' || type(data.nodes) != 'object')
		return null;
	let total = 0, reachable = 0;
	for (let id, node in data.nodes) {
		total++;
		if (type(node) == 'object' && (node.ok ?? 0) > 0)
			reachable++;
	}
	return { at: data.at ?? null, total, reachable };
}

// --sys-root prefix for absolute system paths (docs/10 「仅供测试的选项」).
function root_prefix(opts) {
	let root = opts.sys_root ?? '';
	return root == '' ? '' : replace(root, /\/$/, '');
}

// COMPONENT_MISSING notices for the components the lookup of docs/01
// 「组件二进制的查找顺序」 cannot find — the same function `check` uses.
function component_notices(snapshot, opts) {
	let notices = [];
	let lookup = { bin_dir: opts.bin_dir };

	for (let name, key in { [C.XRAY_COMPONENT]: 'xray_bin', [C.CHINADNS_COMPONENT]: 'chinadns_bin' })
		if (check.find_component(name, snapshot.main[key], lookup) == null)
			push(notices, { code: 'COMPONENT_MISSING', args: { component: name == C.CHINADNS_COMPONENT ? C.DNS_COMPONENT : name } });

	return notices;
}

// UPDATE_AVAILABLE notices from the already-read updates.json; the xray-core entry is
// muted while update.xray_auto is 'off' (docs/10 「概览页」).
function update_notices(snapshot, updates) {
	let notices = [];

	if (type(updates) != 'object' || type(updates.packages) != 'object')
		return notices;

	let mute_xray = snapshot.update?.xray_auto == 'off';

	for (let name in C.UPDATE_PACKAGES) {
		let entry = updates.packages[name];

		if (type(entry) != 'object' || entry.newer !== true)
			continue;
		if (name == C.XRAY_CORE_PACKAGE && mute_xray)
			continue;

		push(notices, { code: 'UPDATE_AVAILABLE', args: { package: name, available: entry.available } });
	}

	return notices;
}

// IPV6_PRESENT notice: the first LAN interface (in lan_ifaces order) that has a global
// address (scope 00) in /proc/net/if_inet6, docs/03 「IPv4-only 的泄漏处理」. No file and
// no matching interface mean nothing to report; reading is silent by design.
function ipv6_notice(opts, lan_ifaces) {
	let text = fs.readfile(root_prefix(opts) + C.IF_INET6_PATH);
	if (text == null)
		return null;

	for (let iface in (lan_ifaces ?? [])) {
		for (let line in split(text, '\n')) {
			let fields = split(trim(line), /[ \t]+/);

			if (length(fields) >= 6 && fields[3] == C.IPV6_SCOPE_GLOBAL && fields[5] == iface)
				return { code: 'IPV6_PRESENT', args: { iface } };
		}
	}

	return null;
}

// DNSMASQ_EXTRA_SERVERS notice: `server=` lines outside our own fragment, via the same
// event-free detection apply runs at start (docs/10 「概览页」). A failed scan (for example
// no dnsmasq conf-dir) means nothing to report.
function dnsmasq_notice(snapshot, opts) {
	let prefix = root_prefix(opts);
	let scan = apply.scan_extra_servers({
		root: prefix,
		lan_ifaces: snapshot.main.lan_ifaces,
		dnsmasq_instance: snapshot.dns?.dnsmasq_instance ?? null
	});

	if (!scan.ok || !length(scan.servers))
		return null;

	return { code: 'DNSMASQ_EXTRA_SERVERS', args: { servers: scan.servers } };
}

function collect_notices(snapshot, opts, updates, cursor) {
	let notices = component_notices(snapshot, opts);

	for (let n in update_notices(snapshot, updates))
		push(notices, n);

	let v6 = ipv6_notice(opts, snapshot.main.lan_ifaces);
	if (v6 != null)
		push(notices, v6);

	let extra = dnsmasq_notice(snapshot, opts);
	if (extra != null)
		push(notices, extra);

	if (snapshot.main.enabled)
		for (let notice in conflicts.notices({ root: root_prefix(opts), bin_dir: opts.bin_dir }, cursor))
			push(notices, notice);

	return notices;
}

export function run(args) {
	let parsed = pipeline.parse_args(args);
	if (parsed.error)
		return usage(args, parsed.error);

	if (length(parsed.positional))
		return usage(args, 'status takes no arguments');

	for (let key in keys(parsed.opts))
		if (key != 'json' && key != 'run_dir' && key != 'confdir' && key != 'sys_root' && key != 'bin_dir')
			return usage(args, `option --${replace(key, /_/g, '-')} is not supported by status`);

	// Running-kernel evidence is independent of saved service/config state.
	let tcp_revoke_capability = tcp_capability.current();
	let run_dir = pipeline.run_dir(parsed.opts);
	let current = state.read(run_dir);
	if (current == null) {
		let detail = state.error() ?? 'unknown state read error';
		log.event('error', 'FS_FAILED', { op: 'read', path: run_dir + '/' + C.STATE_FILE, detail });
		return pipeline.finish(parsed.opts,
			{ ok: false, code: 'FS_FAILED', detail, tcp_revoke_capability }, 1, `cannot read status: ${detail}`);
	}

	// Candidates must remain available to repair invalid explicit-proxy configuration.
	// Notice detection can ignore those fields; neither fallback writes UCI or exposes it.
	let cursor = uci.cursor(parsed.opts.confdir);
	let cfg = config.load(cursor);
	let explicit_lan = pipeline.read_explicit_lan(parsed.opts);
	if (!cfg.ok && !length(filter(cfg.errors, e => !match(e.field ?? '', /^main\.(socks|http|proxy)_/)))) {
		let raw = config.read_raw(cursor, C.UCI_PACKAGE);
		for (let key in keys(raw.main ?? {}))
			if (match(key, /^(socks|http|proxy)_/))
				delete raw.main[key];
		cfg = config.normalize(raw);
	}
	if (!cfg.ok)
		return pipeline.finish(parsed.opts,
			{ ok: false, code: 'CONFIG_INVALID', detail: `${length(cfg.errors)} configuration error(s)`, errors: cfg.errors, explicit_lan, tcp_revoke_capability },
			2, pipeline.describe_errors({ code: 'CONFIG_INVALID', detail: 'configuration invalid', errors: cfg.errors }));
	// Keep the overview warning visible even if monitor probes refresh last_error.
	// last_reload is cleared/replaced only by the next reload completion.
	if (current.last_reload?.applied == false)
		current.last_error = `RELOAD_NOT_APPLIED: ${current.last_reload.error ?? 'reload failed'}`;
	current.explicit_lan = explicit_lan;
	current.tcp_revoke_capability = tcp_revoke_capability;

	// Old or stopped state files predate the runtime-only fields (docs/02).
	if (index(keys(current), 'components') >= 0)
		current.components = component_id.with_aliases(current.components);
	current.degraded_mode ??= null;
	current.degraded_since ??= null;
	current.probe = probe_summary(run_dir);
	let updates = updates_cache.read(run_dir, parsed.opts.sys_root);
	current.updates_available = updates.stale ? null : updates.value;
	current.notices = collect_notices(cfg.snapshot, parsed.opts, current.updates_available, cursor);

	return pipeline.finish(parsed.opts, current, 0, human_status(current));
};
