'use strict';

// Own startup, supervision and signal-driven lifecycle transitions (docs/04).

import * as fs from 'fs';
import * as uloop from 'uloop';
import * as socket from 'socket';
import * as C from 'aetherproxy.const';
import * as component_id from 'aetherproxy.component_id';
import * as sys from 'aetherproxy.sys';
import * as log from 'aetherproxy.log';
import * as state from 'aetherproxy.state';
import * as usage from 'aetherproxy.usage';
import * as pipeline from 'aetherproxy.pipeline';
import * as check from 'aetherproxy.cmd.check';
import * as apply from 'aetherproxy.apply';
import * as supervise from 'aetherproxy.supervise';
import * as tcp_revoke from 'aetherproxy.tcp_revoke';
import * as tcp_capability from 'aetherproxy.tcp_capability';
import * as config from 'aetherproxy.config';
import * as sub from 'aetherproxy.sub';
import * as net from 'aetherproxy.net';
import * as monitor from 'aetherproxy.monitor';
import * as xray_ready from 'aetherproxy.xray_ready';
import * as bootstrap from 'aetherproxy.bootstrap';
import * as reload from 'aetherproxy.reload';
import * as schedule from 'aetherproxy.schedule';
import * as updates_cache from 'aetherproxy.updates_cache';
import * as uci from 'uci';
import * as components_cmd from 'aetherproxy.cmd.components';
import * as component_version from 'aetherproxy.component_version';

const BOOT_OPTS = {
	'--confdir': 'confdir', '--data-dir': 'data_dir', '--baseline-dir': 'baseline_dir',
	'--custom-dir': 'custom_dir', '--run-dir': 'run_dir', '--sys-root': 'sys_root', '--bin-dir': 'bin_dir'
};

function parse_options(args, allow_boot, allow_wait) {
	let opts = {}, positional = [];
	for (let i = 0; i < length(args); i++) {
		let a = args[i];
		if (a == '--boot' && allow_boot) {
			opts.boot = true;
			continue;
		}
		if (a == '--wait' && allow_wait) {
			let value = args[++i];
			if (value == null || !match(value, /^[0-9]+$/) || +value > 120)
				return { error: 'option --wait needs an integer from 0 to 120' };
			opts.wait = +value;
			continue;
		}
		if (BOOT_OPTS[a] != null) {
			if (i + 1 >= length(args) || substr(args[i + 1], 0, 1) == '-')
				return { error: `option ${a} needs a value` };
			opts[BOOT_OPTS[a]] = args[++i];
			continue;
		}
		if (substr(a, 0, 1) == '-')
			return { error: `unknown option ${a}` };
		push(positional, a);
	}
	if (length(positional))
		return { error: `unexpected arguments: ${join(' ', positional)}` };
	return { opts };
};

function root_path(opts, absolute) {
	let root = opts.sys_root ?? '';
	return root == '' ? absolute : replace(root, /\/$/, '') + absolute;
};

function resolved_opts(opts) {
	let root = opts.sys_root ?? '';
	let copy = { ...opts };
	copy.confdir ??= root_path(opts, C.CONFIG_DIR);
	copy.run_dir ??= C.RUN_DIR;
	return copy;
};

function make_context(opts, lan_ifaces) {
	return {
		root: opts.sys_root ?? '',
		bin_dir: opts.bin_dir ?? null,
		run_dir: opts.run_dir ?? C.RUN_DIR,
		state_dir: C.STATE_DIR,
		lan_ifaces: lan_ifaces ?? []
	};
};

function run_dir(ctx) {
	return root_path({ sys_root: ctx.root }, ctx.run_dir ?? C.RUN_DIR);
};

function state_dir(ctx) {
	return root_path({ sys_root: ctx.root }, ctx.state_dir ?? C.STATE_DIR);
};

function cmd(ctx, name) {
	return ctx.bin_dir ? `${ctx.bin_dir}/${name}` : name;
};

function run_command(ctx, name, args, timeout, quiet) {
	return sys.run([ cmd(ctx, name), ...args ], { timeout: timeout ?? 10, quiet: quiet ?? false });
};

function setup_log(ctx) {
	log.set_run_dir(run_dir(ctx));
};

function event_failure(ctx, step, detail) {
	setup_log(ctx);
	if (ctx.stopping_requested)
		log.event('error', 'CMD_FAILED', { cmd: `stop:${step}`, rc: 1, stderr: detail });
	else
		log.event('error', 'START_FAILED', { step, detail });
};

function write_state(ctx, obj) {
	if (!sys.mkdir_p(run_dir(ctx))) {
		let detail = `cannot create ${run_dir(ctx)}: ${sys.error()}`;
		if (ctx.stopping_requested)
			log.event('error', 'FS_FAILED', { op: 'write', path: `${run_dir(ctx)}/${C.STATE_FILE}`, detail });
		else
			event_failure(ctx, 'state', detail);
		return { ok: false, detail };
	}
	// Startup writes replace the full state before the monitor can read it.
	if (ctx.startup_usage_today != null)
		obj[C.USAGE_TODAY_FIELD] = ctx.startup_usage_today;
	if (!state.write(run_dir(ctx), obj)) {
		let detail = `cannot write state: ${state.error()}`;
		if (ctx.stopping_requested)
			log.event('error', 'FS_FAILED', { op: 'write', path: `${run_dir(ctx)}/${C.STATE_FILE}`, detail });
		else
			event_failure(ctx, 'state', detail);
		return { ok: false, detail };
	}
	return { ok: true };
};

function load_snapshot(opts) {
	let cfg = config.load(uci.cursor(opts.confdir));
	return cfg;
};

function monotonic_ms() {
	let now = clock(true);
	return now == null ? null : now[0] * 1000 + now[1] / 1000000;
};

function step_elapsed(started) {
	let ended = monotonic_ms();
	return started == null || ended == null ? 0 : max(int(ended - started + 0.5), 0);
};

function record_step(ctx, name, started) {
	ctx.start_steps[name] = step_elapsed(started);
};

function split_hostport(value) {
	let p = split(value, ':');
	return length(p) == 2 ? { host: p[0], port: +p[1] } : null;
};

function connect_target(target, timeout_ms) {
	let sock = socket.create(socket.AF_INET, socket.SOCK_STREAM | socket.SOCK_NONBLOCK);
	if (sock == null)
		return false;
	if (monotonic_ms() == null) {
		sock.close();
		return false;
	}
	let connected = sock.connect(target.host, target.port);
	if (connected) {
		sock.close();
		return true;
	}
	let code = socket.error(true);
	if (code != 115 && code != 114 && index(lc(socket.error() ?? ''), 'progress') < 0) {
		sock.close();
		return false;
	}
	let polled = timeout_ms > 0
		? socket.poll(timeout_ms, [ sock, socket.POLLOUT | socket.POLLERR | socket.POLLHUP | socket.POLLNVAL, 1 ]) : null;
	connected = monitor.connect_poll_ready(polled, sock);
	sock.close();
	return connected;
};

function network_ready(ctx, snapshot, timeout_ms) {
	if (timeout_ms <= 0)
		return false;
	let route_timeout = min(5, max(1, int((timeout_ms + 999) / 1000)));
	let route = run_command(ctx, 'ip', [ '-4', 'route', 'show', 'default' ], route_timeout);
	if (route.code != 0 || trim(route.stdout) == '')
		return false;
	let deadline = monotonic_ms() + timeout_ms;
	for (let value in snapshot.main.boot_check_targets ?? []) {
		let target = split_hostport(value);
		let remaining = deadline - monotonic_ms();
		if (remaining <= 0)
			break;
		if (target != null && connect_target(target, min(3000, remaining)))
			return true;
	}
	return false;
};

function wait_network(ctx, opts, snapshot, on_signal) {
	let started = monotonic_ms();
	if (started == null)
		return false;
	let timeout = max(+(snapshot.main.boot_wait_timeout ?? 0), 0) * 1000;
	let deadline = started + timeout;
	let saved = write_state(ctx, { state: 'starting', dns_tier: snapshot.dns.direct_dns_enabled ? 'T2' : 'T1', dns_failsafe: false,
		waiting_network: true, node_id: snapshot.main.node, mode: snapshot.main.mode, node_ip: null, since: time(),
		started_at: ctx.started_at,
		degraded_mode: null, degraded_since: null });
	if (!saved.ok)
		return { ok: false, detail: saved.detail };
	while (true) {
		if (on_signal())
			return { ok: false, interrupted: true };
		let now = monotonic_ms();
		if (now == null || now >= deadline)
			break;
		if (network_ready(ctx, snapshot, deadline - now))
			return { ok: true };
		now = monotonic_ms();
		if (now == null || now >= deadline)
			break;
		let duration = min(5000, int(deadline - now));
		uloop.run(duration);
	}
	setup_log(ctx);
	log.event('warn', 'NET_WAIT_TIMEOUT', { waited: timeout / 1000 });
	return { ok: true, timed_out: true };
};

function ensure_clean_dir(ctx, path) {
	let rm = sys.run([ 'rm', '-rf', path ], { timeout: 10 });
	if (rm.code != 0)
		return { ok: false, detail: `rm -rf ${path} failed (${rm.code}): ${rm.stderr}` };
	if (!sys.mkdir_p(path))
		return { ok: false, detail: `cannot create ${path}: ${sys.error()}` };
	return { ok: true };
};

function write_artifacts(dir, artifacts) {
	for (let name, filename in C.ARTIFACT_FILES) {
		let path = `${dir}/${filename}`;
		if (!sys.write_atomic(path, artifacts[name]))
			return { ok: false, detail: `cannot write ${path}: ${sys.error()}`, artifact: name };
	}
	return { ok: true };
};

function validate_render(ctx, snapshot, staging, components) {
	let dns_issues = check.dns_upstream_issues(snapshot, components[C.CHINADNS_COMPONENT]?.path);
	if (length(dns_issues))
		return { ok: false, code: 'PRECHECK_FAILED',
			missing: map(dns_issues, i => i.item),
			detail: join('; ', map(dns_issues, i => i.detail)) };
	let nft = run_command(ctx, 'nft', [ '-c', '-f', `${staging}/${C.ARTIFACT_FILES.nft}` ], 10, true);
	if (nft.code != 0)
		return { ok: false, code: 'RENDER_INVALID', artifact: 'nft', detail: `nft -c -f failed (${nft.code}): ${nft.stderr}` };
	let xray = sys.run([ components[C.XRAY_COMPONENT].path, 'run', '-test', '-c', `${staging}/${C.ARTIFACT_FILES.xray}` ], { timeout: 10, quiet: true });
	if (xray.code != 0)
		return { ok: false, code: 'RENDER_INVALID', artifact: 'xray', detail: `xray run -test failed (${xray.code}): ${pipeline.xray_validation_detail(snapshot, xray)}` };
	return { ok: true };
};

function publish_staging(ctx, staging, current) {
	let previous = `${run_dir(ctx)}/${C.DAEMON_PREVIOUS_DIR}`;
	let clear = sys.run([ 'rm', '-rf', previous ], { timeout: 10 });
	if (clear.code != 0)
		return { ok: false, detail: `rm -rf ${previous} failed (${clear.code}): ${clear.stderr}` };
	let exists = fs.stat(current) != null;
	if (exists && !fs.rename(current, previous))
		return { ok: false, detail: `rename ${current} to ${previous}: ${fs.error() ?? 'unknown error'}` };
	if (!fs.rename(staging, current)) {
		let detail = `rename ${staging} to ${current}: ${fs.error() ?? 'unknown error'}`;
		if (exists && !fs.rename(previous, current))
			detail += `; rollback rename failed: ${fs.error() ?? 'unknown error'}`;
		return { ok: false, detail };
	}
	return { ok: true };
};

function hash_artifacts(ctx, current) {
	return apply.artifact_hashes(ctx, current);
};

function child_options(ctx, name, argv) {
	return supervise.create({ name, argv, run_dir: run_dir(ctx), backoff: [ 5, 10, 30, 60 ], stable_secs: 300,
		tcp_revoke: name == C.XRAY_COMPONENT ? ctx.tcp_revoke : null });
};

function restart_xray(ctx, children, service_state, done) {
	if (ctx.stopping_requested) {
		done(null);
		return;
	}
	let binary = service_state.components?.[C.XRAY_COMPONENT]?.path ??
		(ctx.bin_dir ? `${ctx.bin_dir}/${C.XRAY_COMPONENT}` : C.XRAY_COMPONENT);
	let config_path = `${run_dir(ctx)}/${C.DAEMON_CURRENT_DIR}/${C.ARTIFACT_FILES.xray}`;
	let start_again = () => {
		if (ctx.stopping_requested) {
			done(null);
			return;
		}
		children.xray = child_options(ctx, C.XRAY_COMPONENT, [ binary, 'run', '-c', config_path ]);
		children.xray.start();
		let ready = xray_ready.published(ctx, children.xray);
		if (!ready.ok) {
			done(ready.cancelled && ctx.stopping_requested ? null : ready.detail);
			return;
		}
		if (ctx.stopping_requested) {
			done(null);
			return;
		}
		service_state.components[C.XRAY_COMPONENT] = {
			path: binary, version: components_cmd.read_component_version(binary, 'version')
		};
		write_state(ctx, service_state);
		done(children.xray.pid() == null ? `cannot restart ${C.XRAY_COMPONENT}` : null);
	};
	if (children.xray != null)
		children.xray.stop(start_again);
	else
		start_again();
};

function pid_path(ctx, name) {
	return `${run_dir(ctx)}/${name}.pid`;
};

// Include the legacy name so the first start after upgrading can still clean it up.
const supervised_names = [ C.XRAY_COMPONENT, C.CHINADNS_COMPONENT, C.AETHER_DNS_COMPONENT ];

function remove_pidfiles(ctx) {
	for (let name in supervised_names) {
		let path = pid_path(ctx, name);
		if (fs.stat(path) != null && !fs.unlink(path))
			event_failure(ctx, 'cleanup', `cannot unlink ${path}: ${fs.error() ?? 'unknown error'}`);
	}
};

function has_output(text) {
	let value = trim(text ?? '');
	return value != '' && value != '__EMPTY__';
};

// Same steps as the daemon's stop (04), for when the daemon could not run them itself.
function apply_cleanup(ctx, release_handoff) {
	// Never use kill_stale on private generations: a missing PID is uncertain,
	// not permission to discard the evidence and fork another child (8e4d6a2).
	let private_cleanup = bootstrap.recover(ctx);
	if (!private_cleanup.ok) {
		let retained = [ private_cleanup.detail ];
		// Explicit cleanup must still honor T15.1: init stop/disable has cleared
		// intent, so release the owned handoff even if private residue needs an
		// administrator. With restart intent present dnsmasq_remove is a no-op.
		if (release_handoff) {
			let removed = apply.dnsmasq_remove(ctx);
			if (!removed.ok)
				push(retained, removed.detail);
		}
		return retained;
	}
	let failures = [];
	let table = apply.nft_table_exists(ctx);
	if (!table.ok)
		push(failures, `nft_table_exists: ${table.detail}`);
	else if (table.exists) {
		// Save the dynamic sets before the table goes (stop step 2), so a crashed or
		// SIGKILLed daemon's sets survive. sys.run logs command failures as CMD_FAILED;
		// an export error must not keep the rest of the cleanup from running.
		let exported = apply.sets_export(ctx, { on_stop: true });
		if (exported.ok)
			apply.sets_save(ctx, exported.sets);
		let r = apply.nft_delete(ctx);
		if (!r.ok)
			push(failures, `nft_delete: ${r.detail}`);
	}
	let rule = run_command(ctx, 'ip', [ 'rule', 'show' ], 5);
	// Not `show table 233`: that fails while the table has never existed (apply.table_routes).
	let route = apply.table_routes(ctx);
	if (rule.code != 0 || !route.ok) {
		// Query failure is logged by sys.run(); still attempt the idempotent deletion path.
		let removed = apply.route_del(ctx);
		if (!removed.ok)
			push(failures, `route_del: ${removed.detail}`);
	}
	else if (has_output(rule.stdout) || length(route.routes)) {
		let removed = apply.route_del(ctx);
		if (!removed.ok)
			push(failures, `route_del: ${removed.detail}`);
	}
	let dnsmasq = apply.dnsmasq_remove(ctx);
	if (!dnsmasq.ok)
		push(failures, `dnsmasq_remove: ${dnsmasq.detail}`);
	for (let name in supervised_names) {
		let r = supervise.kill_stale(run_dir(ctx), name, run_dir(ctx));
		if (!r.ok)
			push(failures, `kill_stale ${name}: ${r.detail}`);
	}
	remove_pidfiles(ctx);
	return failures;
};

function lan_ifaces_from_config(opts) {
	let loaded = config.load(uci.cursor(opts.confdir));
	return loaded.ok ? (loaded.snapshot.main.lan_ifaces ?? []) : [];
};

function cleanup_run(parsed_opts) {
	let opts = resolved_opts(parsed_opts);
	let ctx = make_context(opts, lan_ifaces_from_config(opts));
	setup_log(ctx);
	function daemon_alive() {
		let text = fs.readfile(`${run_dir(ctx)}/${C.DAEMON_PID_FILE}`);
		if (text == null)
			return fs.error() != 'No such file or directory';
		let pid = trim(text);
		// docs/04: an unreadable or corrupt pid/cmdline counts as busy, never as exited.
		if (!match(pid, /^[1-9][0-9]*$/))
			return true;
		// Process identity is real even with --sys-root, just like supervise.kill_stale().
		let cmdline = fs.readfile(`${C.PROC_DIR}/${pid}/cmdline`);
		if (cmdline == null)
			return fs.error() != 'No such file or directory';
		let argv = split(cmdline, '\x00');
		for (let i = 0; i < length(argv); i++) {
			if (replace(argv[i], /^.*\//, '') != C.PROG)
				continue;
			// Host ucode needs -- before the subcommand; the installed shebang does not.
			let next = i + 1;
			if (argv[next] == '--') next++;
			if (argv[next] == 'daemon') return true;
		}
		return false;
	};

	let lock_path = root_path(opts, C.LOCK_FILE);
	let lock = null, detail = null;
	// Never hold the lock while waiting for exit: the daemon may still need it to finish a round.
	// Without --wait keep the original immediate, lock-only cleanup behavior (docs/04).
	for (let remaining = opts.wait ?? 0; ; remaining--) {
		lock = sys.lock(lock_path);
		detail = sys.error();
		let alive = opts.wait != null && daemon_alive();
		if (lock != null && !alive)
			break;
		if (lock != null) {
			lock.close();
			lock = null;
		}
		if (alive) detail = 'daemon is still running or its identity is unreadable';
		if (remaining <= 0) {
			log.event('warn', 'BUSY', { holder: 'daemon' });
			return { ok: false, code: 3, detail: `BUSY: ${detail}` };
		}
		sleep(1000);
	}
	let previous = state.read(run_dir(ctx));
	if (previous == null)
		log.event('error', 'FS_FAILED', { op: 'read', path: `${run_dir(ctx)}/${C.STATE_FILE}`,
			detail: state.error() ?? 'unknown error' });
	let failures = apply_cleanup(ctx, true);
	let saved = write_state(ctx, { state: length(failures) ? 'error' : 'stopped', since: time(), dns_tier: 'T2', dns_failsafe: false,
		degraded_mode: null, degraded_since: null });
	if (!saved.ok)
		push(failures, saved.detail);
	else if (previous?.degraded_mode == 'gfw')
		log.event(null, 'MODE_RESTORED', { mode: previous.mode });
	lock.close();
	return length(failures) ? { ok: false, code: 1, detail: join('; ', failures) } : { ok: true, code: 0 };
};

function read_lan_ifaces(opts, snapshot) {
	return snapshot.main.lan_ifaces ?? [];
};

function start_sequence(ctx, opts, signal_pending) {
	let total_started = monotonic_ms();
	ctx.start_started_ms = total_started;
	ctx.start_steps = {};
	let step_started = monotonic_ms();
	let locked = sys.lock(root_path(opts, C.LOCK_FILE));
	record_step(ctx, 'lock', step_started);
	if (locked == null) {
		setup_log(ctx);
		log.event('warn', 'BUSY', { holder: 'daemon' });
		return { ok: false, code: 3, step: 'lock', detail: sys.error(), lock_busy: true };
	}

	// A retained live handle must be rechecked before any command/child is
	// started by a retry. The first attempt still cleans disk residue only after
	// preflight validation, preserving the existing no-system-change boundary.
	let pending = bootstrap.recover(ctx, true);
	if (!pending.ok) {
		locked.close();
		return { ok: false, code: 1, step: 'bootstrap_stop', detail: pending.detail, untouched: true };
	}
	step_started = monotonic_ms();
	let integrity = sub.prepare_config({ root: ctx.root,
		opts: { ...opts, run_dir: run_dir(ctx) } });
	if (!integrity.ok) {
		locked.close();
		if (integrity.code != 'CONFIG_INVALID')
			log.event(integrity.code == 'BUSY' ? 'warn' : 'error', integrity.code,
				integrity.code == 'BUSY' ? { holder: 'config' }
					: { op: 'restore', path: `${opts.confdir}/${C.UCI_PACKAGE}`, detail: integrity.detail });
		return { ok: false, code: integrity.code == 'BUSY' ? 3 : 2,
			step: 'config', detail: integrity.detail, errors: integrity.errors,
			untouched: true, lock_busy: integrity.code == 'BUSY' };
	}
	let cfg = pipeline.build(opts);
	record_step(ctx, 'config', step_started);
	if (!cfg.ok) {
		locked.close();
		return { ok: false, code: cfg.exit ?? 2, step: 'config', detail: `${cfg.code}: ${cfg.detail}`, errors: cfg.errors, untouched: true };
	}
	let snapshot = cfg.snapshot;
	if (!log.set_level(snapshot.main.log_level))
		log.set_level('notice');
	ctx.service_mode = snapshot.main.mode;
	ctx.service_node = snapshot.main.node;
	ctx.lan_ifaces = read_lan_ifaces(opts, snapshot);
	ctx.dnsmasq_instance = snapshot.dns?.dnsmasq_instance ?? null;
	let staging = `${run_dir(ctx)}/${C.STAGING_SUBDIR}`;
	if (!sys.mkdir_p(run_dir(ctx))) {
		locked.close();
		return { ok: false, code: 1, step: 'precheck', detail: `cannot create run dir: ${sys.error()}`, untouched: true };
	}
	if (!sys.mkdir_p(staging)) {
		locked.close();
		return { ok: false, code: 1, step: 'precheck', detail: `cannot create ${staging}: ${sys.error()}`, untouched: true };
	}
	step_started = monotonic_ms();
	let pre = check.precheck(snapshot, staging, { sys_root: ctx.root, bin_dir: ctx.bin_dir });
	let failed_pre = filter(pre.items, item => !item.ok);
	for (let name in [ C.XRAY_COMPONENT, C.CHINADNS_COMPONENT ]) {
		if (!pre.components[name]?.found) {
			// Keep discovery keys internal; public diagnostics use the logical DNS id (M4-02b2).
			let component = name == C.CHINADNS_COMPONENT ? C.DNS_COMPONENT : name;
			log.event('error', 'COMPONENT_MISSING', { component });
			push(failed_pre, { item: `component:${component}`, ok: false, detail: `${component} missing` });
		}
	}
	record_step(ctx, 'precheck', step_started);
	if (length(failed_pre)) {
		locked.close();
		setup_log(ctx);
		let missing = map(failed_pre, item => item.item);
		log.event('error', 'PRECHECK_FAILED', { missing });
		return { ok: false, code: 1, step: 'precheck', detail: join(',', missing), missing, untouched: true };
	}

	step_started = monotonic_ms();
	let conflicts = apply.conflicts(ctx);
	record_step(ctx, 'conflicts', step_started);
	if (!conflicts.ok || length(conflicts.conflicts)) {
		locked.close();
		let missing = map(conflicts.conflicts ?? [], name => `conflict:${name}`);
		if (!conflicts.ok)
			push(missing, `conflict-check:${conflicts.detail}`);
		setup_log(ctx);
		log.event('error', 'PRECHECK_FAILED', { missing });
		return { ok: false, code: 1, step: 'precheck', detail: join(',', missing), missing, untouched: true };
	}

	let components = {};
	for (let name in [ C.XRAY_COMPONENT, C.CHINADNS_COMPONENT ]) {
		let path = pre.components[name].path;
		components[name] = {
			path, version: components_cmd.read_component_version(path, name == C.XRAY_COMPONENT ? 'version' : '-V')
		};
	}

	// Reject known-old binaries before boot waiting, validation, cleanup or any takeover.
	// Unknown versions deliberately remain informational (docs/04 components).
	let too_old = [];
	// Keep the fingerprint private; components JSON describes the running process only.
	ctx.dns_binary_signature = reload.binary_signature(components[C.CHINADNS_COMPONENT].path);
	let minimums = {
		[C.XRAY_COMPONENT]: C.XRAY_MIN_VERSION,
		[C.CHINADNS_COMPONENT]: component_id.min_version(component_id.engine(components[C.CHINADNS_COMPONENT].path))
	};
	for (let name, min in minimums) {
		if (min == null)
			continue;
		let version = components[name].version;
		let order = component_version.version_cmp(version, min);
		if (order != null && order < 0)
			push(too_old, { component: name == C.CHINADNS_COMPONENT ? C.DNS_COMPONENT : name, version, min });
	}
	if (length(too_old)) {
		locked.close();
		setup_log(ctx);
		for (let args in too_old)
			log.event('error', 'COMPONENT_TOO_OLD', args);
		return { ok: false, code: 1, step: 'component_version',
			detail: join('; ', map(too_old, c => `${c.component} ${c.version} < ${c.min}`)), untouched: true };
	}

	if (opts.boot) {
		step_started = monotonic_ms();
		let waiting = wait_network(ctx, opts, snapshot, signal_pending);
		record_step(ctx, 'wait_network', step_started);
		if (!waiting.ok) {
			locked.close();
			return waiting.interrupted
				? { ok: false, code: 1, step: 'signal', detail: 'shutdown requested while waiting for network', interrupted: true }
				: { ok: false, code: 1, step: 'wait_network', detail: waiting.detail };
		}
	}

	step_started = monotonic_ms();
	// docs/03: do not send direct foreign queries unless the user opted into T2.
	let initial_tier = snapshot.dns.direct_dns_enabled ? 'T2' : 'T1';
	let initial_runtime = { node_ip: null, dns_tier: initial_tier, restored: {} };
	// Refresh after boot waiting, as before, then pin all published artifacts to this
	// read. Later node resolution and set restoration must not mix another generation.
	let applied_context = pipeline.read(opts);
	if (applied_context.ok) {
		// Boot domains must exist in the same frozen generation before chinadns starts.
		let domains = [];
		for (let id, node in applied_context.snapshot.nodes)
			if (node.address && net.ipv4(node.address) == null)
				push(domains, node.address);
		let boot_started = monotonic_ms();
		let boot_list = apply.write_boot_list(ctx, domains);
		record_step(ctx, 'write_boot_list', boot_started);
		if (!boot_list.ok) {
			locked.close();
			return { ok: false, code: 1, step: 'write_boot_list', detail: boot_list.detail };
		}
		applied_context = pipeline.freeze(applied_context, ctx, null);
	}
	let initial = pipeline.render(applied_context, initial_runtime);
	if (!initial.ok) {
		record_step(ctx, 'render_validate', step_started);
		locked.close();
		return { ok: false, code: initial.exit ?? 1, step: 'render', detail: initial.detail };
	}
	snapshot = applied_context.snapshot;
	ctx.tcp_revoke ??= tcp_revoke.create();
	tcp_capability.configure(ctx.tcp_revoke, snapshot.main.tcp_revoke);
	let prepared = ensure_clean_dir(ctx, staging);
	if (!prepared.ok) {
		record_step(ctx, 'render_validate', step_started);
		locked.close();
		return { ok: false, code: 1, step: 'render', detail: prepared.detail };
	}
	let written = write_artifacts(staging, initial.artifacts);
	if (!written.ok) {
		record_step(ctx, 'render_validate', step_started);
		locked.close();
		return { ok: false, code: 1, step: 'render', detail: written.detail, artifact: written.artifact };
	}
	let valid = validate_render(ctx, snapshot, staging, pre.components);
	record_step(ctx, 'render_validate', step_started);
	if (!valid.ok) {
		locked.close();
		if (valid.code == 'PRECHECK_FAILED') {
			setup_log(ctx);
			log.event('error', 'PRECHECK_FAILED', { missing: valid.missing });
			return { ok: false, code: 1, step: 'precheck', detail: valid.detail, missing: valid.missing, untouched: true };
		}
		return { ok: false, code: 1, step: 'render', detail: valid.detail, artifact: valid.artifact };
	}

	// TODO(design): 04 says clean crash residue before startup, but also forbids system changes
	// when render validation fails; clean after validation to preserve the no-change failure path.
	step_started = monotonic_ms();
	let cleanup_failures = apply_cleanup(ctx);
	record_step(ctx, 'cleanup_previous', step_started);
	if (length(cleanup_failures)) {
		locked.close();
		return { ok: false, code: 1, step: 'cleanup', detail: join('; ', cleanup_failures) };
	}

	if (ctx.stopping_requested || signal_pending()) {
		locked.close();
		return { ok: false, code: 1, step: 'signal', detail: 'startup cancelled', interrupted: true };
	}
	if (ctx.start_collector != null)
		ctx.start_collector(signal_pending);
	if (ctx.stopping_requested || signal_pending()) {
		locked.close();
		return { ok: false, code: 1, step: 'signal', detail: 'startup cancelled', interrupted: true };
	}
	let current = `${run_dir(ctx)}/${C.DAEMON_CURRENT_DIR}`;
	step_started = monotonic_ms();
	let published = publish_staging(ctx, staging, current);
	record_step(ctx, 'publish', step_started);
	if (!published.ok) {
		locked.close();
		return { ok: false, code: 1, step: 'publish', detail: published.detail };
	}
	step_started = monotonic_ms();
	let hashed = hash_artifacts(ctx, current);
	record_step(ctx, 'hash_initial', step_started);
	if (!hashed.ok) {
		locked.close();
		return { ok: false, code: 1, step: 'hash', detail: hashed.detail };
	}

	let children = { xray: null, dns: null };
	let dns_path = pre.components[C.CHINADNS_COMPONENT].path;
	function stop_requested() {
		uloop.run(1);
		return ctx.stopping_requested || signal_pending();
	};
	function interrupted(step) {
		locked.close();
		return { ok: false, code: 1, step, detail: 'startup cancelled', children, interrupted: true };
	};
	if (stop_requested())
		return interrupted('bootstrap');
	let node_id = snapshot.main.node;
	step_started = monotonic_ms();
	let resolution = bootstrap.resolve(ctx, snapshot, dns_path, signal_pending);
	record_step(ctx, 'resolve_node', step_started);
	if (stop_requested() || resolution.cancelled)
		return interrupted('bootstrap');
	if (resolution.fatal || resolution.cleanup_failed) {
		locked.close();
		return { ok: false, code: 1, step: 'bootstrap', detail: resolution.detail, children,
			untouched: resolution.cleanup_failed == true };
	}
	let node_ip = resolution.ok ? resolution.ip : null;
	let degraded = !resolution.ok;

	if (!degraded) {
		step_started = monotonic_ms();
		let runtime = { node_ip, dns_tier: initial_tier, restored: {} };
		let resolved = pipeline.render(applied_context, runtime, 'xray');
		if (!resolved.ok) {
			record_step(ctx, 'xray_render_validate', step_started);
			locked.close();
			return { ok: false, code: 1, step: 'xray_render', detail: resolved.detail, children };
		}
		let xray_file = `${current}/${C.ARTIFACT_FILES.xray}`;
		if (!sys.write_atomic(xray_file, resolved.artifacts.xray)) {
			record_step(ctx, 'xray_render_validate', step_started);
			locked.close();
			return { ok: false, code: 1, step: 'xray_render', detail: sys.error(), children };
		}
		let test = sys.run([ pre.components[C.XRAY_COMPONENT].path, 'run', '-test', '-c', xray_file ], { timeout: 10, quiet: true });
		if (test.code != 0) {
			record_step(ctx, 'xray_render_validate', step_started);
			locked.close();
			return { ok: false, code: 1, step: 'xray_test', detail: `xray run -test failed (${test.code}): ${pipeline.xray_validation_detail(snapshot, test)}`, children };
		}
		record_step(ctx, 'xray_render_validate', step_started);
	}

	if (!degraded) {
		if (stop_requested())
			return interrupted('xray_start');
		step_started = monotonic_ms();
		children.xray = child_options(ctx, C.XRAY_COMPONENT,
			[ pre.components[C.XRAY_COMPONENT].path, 'run', '-c', `${current}/${C.ARTIFACT_FILES.xray}` ]);
		children.xray.start();
		if (children.xray.pid() == null) {
			record_step(ctx, 'start_xray_listen', step_started);
			locked.close();
			return { ok: false, code: 1, step: 'xray_start', detail: 'xray process could not be started', children };
		}
		let ready = xray_ready.published(ctx, children.xray, signal_pending);
		if (!ready.ok) {
			record_step(ctx, 'start_xray_listen', step_started);
			locked.close();
			return { ok: false, code: 1, step: 'xray_listen', detail: ready.detail, children, interrupted: ready.cancelled || signal_pending() };
		}
		record_step(ctx, 'start_xray_listen', step_started);
	}

	if (stop_requested())
		return interrupted('xray_ready');
	// Node unresolved (degraded): with fail_open=0 the interception is still installed, so
	// proxy targets fail instead of leaking out directly (04 step 9). Xray stays down.
	if (!degraded || snapshot.main.fail_open == false) {
		step_started = monotonic_ms();
		let saved_sets = apply.sets_load(ctx);
		if (!saved_sets.ok) {
			record_step(ctx, 'restore_nft_route', step_started);
			locked.close();
			return { ok: false, code: 1, step: 'sets_load', detail: saved_sets.detail, children };
		}
		let dataplane = pipeline.render(applied_context,
			{ node_ip, dns_tier: initial_tier, restored: saved_sets.sets }, 'nft');
		if (!dataplane.ok) {
			record_step(ctx, 'restore_nft_route', step_started);
			locked.close();
			return { ok: false, code: 1, step: 'nft_render', detail: dataplane.detail, children };
		}
		let nft_file = `${current}/${C.ARTIFACT_FILES.nft}`;
		if (!sys.write_atomic(nft_file, dataplane.artifacts.nft)) {
			record_step(ctx, 'restore_nft_route', step_started);
			locked.close();
			return { ok: false, code: 1, step: 'nft_render', detail: sys.error(), children };
		}
		if (stop_requested())
			return interrupted('nft_load');
		let nft = apply.nft_load(ctx, nft_file);
		if (!nft.ok) {
			record_step(ctx, 'restore_nft_route', step_started);
			locked.close();
			return { ok: false, code: 1, step: 'nft_load', detail: nft.detail, children };
		}
		// Removal errors are logged, but cannot undo an already loaded ruleset (docs/04).
		apply.sets_remove(ctx);
		if (stop_requested())
			return interrupted('route_add');
		let route = apply.route_add(ctx);
		if (!route.ok) {
			record_step(ctx, 'restore_nft_route', step_started);
			locked.close();
			return { ok: false, code: 1, step: 'route_add', detail: route.detail, children };
		}
		record_step(ctx, 'restore_nft_route', step_started);
		step_started = monotonic_ms();
		hashed = hash_artifacts(ctx, current);
		if (!hashed.ok) {
			record_step(ctx, 'hash_final', step_started);
			locked.close();
			return { ok: false, code: 1, step: 'hash', detail: hashed.detail, children };
		}
		record_step(ctx, 'hash_final', step_started);
	}

	if (stop_requested())
		return interrupted('chinadns_start');
	step_started = monotonic_ms();
	children.dns = child_options(ctx, supervise.dns_name(dns_path),
		[ dns_path, '-C', `${current}/${C.ARTIFACT_FILES.chinadns}` ]);
	children.dns.start();
	let dns_required = map([ 'udp', 'tcp' ], protocol => ({
		address: C.DNS_TUNNEL_ADDR, port: C.CHINADNS_PORT, protocol, role: 'dns'
	}));
	let dns_ready = xray_ready.wait(ctx, children.dns, dns_required, signal_pending, { label: 'formal DNS' });
	record_step(ctx, 'start_chinadns', step_started);
	if (!dns_ready.ok) {
		locked.close();
		return { ok: false, code: 1, step: 'chinadns_listen', detail: dns_ready.detail,
			children, interrupted: dns_ready.cancelled || signal_pending() };
	}
	if (stop_requested())
		return interrupted('dnsmasq_install');
	step_started = monotonic_ms();
	let dnsmasq = apply.dnsmasq_install(ctx, initial.artifacts.dnsmasq);
	record_step(ctx, 'dnsmasq_install', step_started);
	if (!dnsmasq.ok) {
		locked.close();
		return { ok: false, code: 1, step: 'dnsmasq_install', detail: dnsmasq.detail, children };
	}
	if (stop_requested())
		return interrupted('restart_intent_clear');
	// T15.1: only successful handoff installation permits clearing restart intent.
	let intent = apply.restart_intent_clear(ctx);
	if (!intent.ok) {
		locked.close();
		return { ok: false, code: 1, step: 'restart_intent_clear', detail: intent.detail, children };
	}
	if (stop_requested())
		return interrupted('state');
	let initial_state = {
		state: degraded ? 'degraded' : 'starting', dns_tier: initial_tier, dns_failsafe: false,
		node_id, mode: snapshot.main.mode, node_ip, since: time(), started_at: ctx.started_at, waiting_network: false,
		degraded_mode: null, degraded_since: null,
		last_error: degraded ? 'NODE_RESOLVE_FAILED' : null,
		components: component_id.with_aliases(components),
		wan_dns: initial.wan_dns,
		render_hash: hashed.hashes
	};
	step_started = monotonic_ms();
	let state_result = write_state(ctx, initial_state);
	record_step(ctx, 'state_write', step_started);
	if (!state_result.ok) {
		locked.lock('u');
		locked.close();
		return { ok: false, code: 1, step: 'state', detail: state_result.detail, children };
	}
	setup_log(ctx);
	log.event('notice', 'SERVICE_STARTED', {
		mode: snapshot.main.mode,
		node: node_id,
		elapsed_ms: step_elapsed(total_started),
		steps: { ...ctx.start_steps }
	});
	// uloop.process children inherit open descriptors across exec; unlock explicitly so their
	// inherited references cannot extend the startup flock into the monitor phase.
	if (!locked.lock('u')) {
		let detail = `cannot release startup lock: ${fs.error() ?? 'unknown error'}`;
		locked.close();
		return { ok: false, code: 1, step: 'lock_release', detail, children };
	}
	locked.close();
	bootstrap.applied(ctx, snapshot.nodes[node_id].address, resolution);
	return { ok: true, children, state: initial_state, snapshot, applied_context };
};

function stop_children(ctx, children) {
	let waiting = 0;
	for (let key in [ 'xray', 'dns', 'raw_log' ])
		if (children?.[key] != null)
			waiting++;
	if (waiting == 0)
		return;
	let remaining = waiting;
	for (let key in [ 'xray', 'dns', 'raw_log' ])
		if (children?.[key] != null)
			children[key].stop(() => {
				remaining--;
				if (remaining == 0)
					uloop.end();
			});
	if (remaining > 0)
		uloop.run();
};

// docs/04 stop step 0: publish `stopping` (other fields kept) before any cleanup so a page
// polling state.json no longer sees the old process as running. A failed write is only logged.
function write_stopping(ctx) {
	if (ctx.stopping_requested)
		return ctx.stopping_state;
	// Set intent before publishing or pumping uloop; timers must not start more work.
	ctx.stopping_requested = true;
	let received_at = time();
	let current = state.read(run_dir(ctx));
	let obj = type(current) == 'object' ? { ...current } : {};
	obj.state = 'stopping';
	obj.since = received_at;
	ctx.stopping_state = obj;
	// Not write_state(): that records START_FAILED, which a stop must never emit (docs/04).
	let directory_ready = sys.mkdir_p(run_dir(ctx));
	let saved = state.hold_stopping(run_dir(ctx), obj);
	if (!directory_ready || !saved) {
		setup_log(ctx);
		log.event('error', 'FS_FAILED', { op: 'write', path: `${run_dir(ctx)}/${C.STATE_FILE}`,
			detail: state.error() ?? sys.error() ?? 'unknown error' });
	}
	return obj;
};

function retire_interval(ctx, interval) {
	if (interval == null)
		return;
	// The minimum libubox epoll timer_remove bypasses uloop_fd_delete's queued
	// event invalidation. cancel closes/zeros the FD, but dropping the last ucode
	// reference before the next nested run can leave cur_fds pointing to freed
	// native memory. Retain only the cancelled object until uloop.done(), not an
	// active timer or its FD. This also preserves stop priority during draining.
	ctx.retired_intervals ??= [];
	push(ctx.retired_intervals, interval);
	if (!interval.cancel()) {
		setup_log(ctx);
		log.event('error', 'CMD_FAILED', { cmd: 'stop:interval_cancel', rc: 1,
			stderr: 'uloop interval cancellation failed' });
	}
};

function shutdown(ctx, children, normal_stop) {
	let failures = [];
	let private_cleanup = bootstrap.recover(ctx);
	ctx.bootstrap_cleanup_failed = !private_cleanup.ok;
	if (!private_cleanup.ok)
		push(failures, private_cleanup.detail);
	// Startup rollback (normal_stop false) is not a stop: its state stays starting/error.
	let stopping_state = normal_stop ? write_stopping(ctx) : null;
	// Stop takes priority over one-shot commands and never waits for their lock (docs/04).
	if (ctx.monitor != null) {
		retire_interval(ctx, ctx.monitor);
		ctx.monitor = null;
	}
	let table = apply.nft_table_exists(ctx);
	if (table.ok && table.exists) {
		let exported = apply.sets_export(ctx, { on_stop: true });
		if (exported.ok) {
			let saved = apply.sets_save(ctx, exported.sets);
			if (!saved.ok)
				push(failures, `sets_save: ${saved.detail}`);
		}
		// Export failure is already CMD_FAILED, not a startup failure; keep cleaning (04).
		// docs/04: undecodable nft output on stop is returned without an extra event.
	}
	else if (!table.ok)
		push(failures, `nft_table_exists: ${table.detail}`);
	let deleted = table.ok && table.exists ? apply.nft_delete(ctx) : { ok: true };
	if (!deleted.ok) push(failures, `nft_delete: ${deleted.detail}`);
	let routed = apply.route_del(ctx);
	if (!routed.ok) push(failures, `route_del: ${routed.detail}`);
	let dnsmasq = apply.dnsmasq_remove(ctx);
	if (!dnsmasq.ok) push(failures, `dnsmasq_remove: ${dnsmasq.detail}`);
	// Never revoke during startup rollback or stale-pid cleanup. Retain the
	// supervised generation until rules/routes are confirmed removed.
	if (normal_stop && ctx.tcp_revoke != null)
		ctx.tcp_revoke.stop(table.ok && deleted.ok && routed.ok);
	stop_children(ctx, children);
	remove_pidfiles(ctx);
	// Startup rollback also uses shutdown; keep the pid while waiting in error/retrying.
	if (normal_stop) {
		let path = `${run_dir(ctx)}/${C.DAEMON_PID_FILE}`;
		if (fs.stat(path) != null && !fs.unlink(path))
			log.event('error', 'FS_FAILED', { op: 'unlink', path, detail: fs.error() ?? 'unknown error' });
	}
	let final_state = { state: private_cleanup.ok ? 'stopped' : 'error',
		dns_tier: 'T2', dns_failsafe: false, since: time(),
		degraded_mode: null, degraded_since: null,
		...(stopping_state?.last_reload != null ? { last_reload: stopping_state.last_reload } : {}) };
	// Keep the stop write barrier, but do not falsely publish stopped when the
	// private child's real exit is unconfirmed. No late callback may revive it.
	let saved = normal_stop && !private_cleanup.ok
		? { ok: !!state.hold_stopping(run_dir(ctx), final_state), detail: state.error() }
		: write_state(ctx, final_state);
	// Stop writes already report FS_FAILED; do not relabel the same I/O error as a command failure.
	if (!saved.ok && !normal_stop)
		push(failures, saved.detail);
	if (normal_stop) {
		setup_log(ctx);
		// Stopping exits the runtime override too (docs/02), but never emits a second
		// restoration when healthy recovery or switch-off already cleared it.
		if (saved.ok && stopping_state?.degraded_mode == 'gfw')
			log.event(null, 'MODE_RESTORED', { mode: stopping_state.mode });
		if (private_cleanup.ok)
			log.event('notice', 'SERVICE_STOPPED', { mode: ctx.service_mode ?? '', node: ctx.service_node ?? '',
				...(ctx.usage_deferred != null ? { usage_pending: ctx.usage_deferred } : {}) });
	}
	return failures;
};

function retry_delay(index) {
	// This test-only environment override shortens integration tests without adding a CLI option.
	let override = getenv('AETHER_PROXY_TEST_RETRY_DELAY');
	if (match(override ?? '', /^[1-5]$/) != null)
		return +override;
	return C.START_RETRY_DELAYS[min(index, length(C.START_RETRY_DELAYS) - 1)];
};

function numeric(value) {
	return type(value) == 'int' || type(value) == 'double';
};

function subscription_jitter_value() {
	let fp = fs.open(C.RANDOM_DEVICE, 'r');
	if (fp == null)
		return { ok: false, detail: `open ${C.RANDOM_DEVICE}: ${fs.error() ?? 'unknown error'}` };
	let bytes = fp.read(4);
	let read_error = fs.error();
	let closed = fp.close();
	if (bytes == null || length(bytes) != 4 || !closed)
		return { ok: false, detail: `read ${C.RANDOM_DEVICE}: ${read_error ?? fs.error() ?? 'unknown error'}` };
	let value = ord(bytes, 0) * 16777216 + ord(bytes, 1) * 65536 + ord(bytes, 2) * 256 + ord(bytes, 3);
	return { ok: true, value: value / C.SCHEDULE_RANDOM_RANGE * C.SCHEDULE_MAX_JITTER };
};

function reconcile_subscription_jitter(ctx, subs, current) {
	let jitter = { ...(current ?? {}) };
	for (let name in keys(jitter))
		if (subs[name] == null)
			delete jitter[name];
	for (let name, sub in subs) {
		if (sub.enabled != true || !numeric(sub.interval_hours) || sub.interval_hours <= 0 || index(keys(jitter), name) >= 0)
			continue;
		let sampled = subscription_jitter_value();
		if (!sampled.ok) {
			// Jitter only spreads load; without a random source schedule without it (06).
			jitter[name] = 0;
			setup_log(ctx);
			log.event('error', 'FS_FAILED', { op: 'read', path: C.RANDOM_DEVICE, detail: sampled.detail });
		}
		else
			jitter[name] = sampled.value;
	}
	return jitter;
};

function schedule_interval_ms() {
	let value = getenv(C.SCHEDULE_TEST_INTERVAL_ENV);
	if (match(value ?? '', /^[0-9]+$/) == null)
		return C.SCHEDULE_INTERVAL_MS;
	let ms = +value;
	return ms >= 10 && ms < C.SCHEDULE_INTERVAL_MS ? ms : C.SCHEDULE_INTERVAL_MS;
};

function schedule_test_hour_seconds() {
	let value = getenv(C.SCHEDULE_TEST_HOUR_ENV);
	if (match(value ?? '', /^[0-9]+(\.[0-9]+)?$/) == null)
		return C.SCHEDULE_HOUR_SECS;
	let seconds = +value;
	return seconds > 0 && seconds < C.SCHEDULE_HOUR_SECS ? seconds : C.SCHEDULE_HOUR_SECS;
};

function schedule_subs(subs) {
	let test_seconds = schedule_test_hour_seconds();
	if (test_seconds == C.SCHEDULE_HOUR_SECS)
		return subs;
	let scale = test_seconds / C.SCHEDULE_HOUR_SECS;
	let adjusted = {};
	for (let name, sub in subs)
		adjusted[name] = numeric(sub.interval_hours)
			? { ...sub, interval_hours: sub.interval_hours * scale }
			: sub;
	return adjusted;
};

function read_subscription_status(ctx) {
	let path = `${state_dir(ctx)}/${C.SUB_STATE_FILE}`;
	let text = fs.readfile(path);
	if (text == null) {
		let detail = fs.error() ?? 'unknown error';
		if (detail == 'No such file or directory')
			return {};
		log.event('error', 'FS_FAILED', { op: 'read', path, detail });
		return null;
	}
	let status = null, parse_error = null;
	try {
		status = json(text);
	}
	catch (e) {
		parse_error = e.message ?? `${e}`;
	}
	if (type(status) != 'object') {
		// Same as sub update (06 step 7): a corrupt status record counts as empty, so every
		// subscription is timed from daemon start; the next update rewrites the file. Logged
		// once per bad file, not on every 60 s tick.
		if (ctx.sub_status_corrupt != text) {
			ctx.sub_status_corrupt = text;
			log.event('error', 'FS_FAILED', { op: 'parse', path, detail: `invalid ${path}: ${parse_error ?? 'expected a JSON object'}; treated as empty` });
		}
		return {};
	}
	ctx.sub_status_corrupt = null;
	return status;
};

function read_update_schedule(ctx) {
	let path = `${state_dir(ctx)}/${C.UPDATE_SCHEDULE_FILE}`;
	let text = fs.readfile(path);
	if (text == null) {
		let detail = fs.error() ?? 'unknown error';
		if (detail == 'No such file or directory')
			return {};
		log.event('error', 'FS_FAILED', { op: 'read', path, detail });
		return null;
	}
	let record = null, parse_error = null;
	try { record = json(text); }
	catch (e) { parse_error = e.message ?? `${e}`; }
	let valid = type(record) == 'object';
	if (valid) {
		for (let name in [ 'data', 'check' ])
			if (record[name] != null && (type(record[name]) != 'object' || !numeric(record[name].last_attempt)))
				valid = false;
		if (record.auto_install != null && (type(record.auto_install) != 'object' ||
		    type(record.auto_install.version) != 'string' || !numeric(record.auto_install.at)))
			valid = false;
	}
	if (!valid) {
		if (ctx.update_schedule_corrupt != text) {
			ctx.update_schedule_corrupt = text;
			log.event('error', 'FS_FAILED', { op: 'parse', path, detail: `invalid ${path}: ${parse_error ?? 'expected a JSON object'}; treated as empty` });
		}
		return {};
	}
	ctx.update_schedule_corrupt = null;
	return record;
};

function write_update_schedule(ctx, record) {
	let path = `${state_dir(ctx)}/${C.UPDATE_SCHEDULE_FILE}`;
	if (!sys.write_atomic(path, sprintf('%.J', record))) {
		log.event('error', 'FS_FAILED', { op: 'write', path, detail: sys.error() });
		return false;
	}
	return true;
};

function update_job(ctx, opts, argv) {
	let args = [ cmd(ctx, C.PROG), 'job', 'start', ...argv,
		'--confdir', opts.confdir, '--run-dir', run_dir(ctx) ];
	if (ctx.root != '')
		push(args, '--sys-root', ctx.root);
	if (ctx.bin_dir != null)
		push(args, '--bin-dir', ctx.bin_dir);
	return sys.run(args, { timeout: 10, quiet: true });
};

function schedule_update_jobs(ctx, opts, started_at, daemon) {
	let service_state = daemon.machine.state;
	if (index([ 'running', 'degraded' ], service_state) < 0)
		return;
	let cfg = daemon.snapshot.update ?? {};
	let record = read_update_schedule(ctx);
	if (record == null)
		return;
	let now = time();
	let slot = schedule.last_slot(now, cfg.data_hour, cfg.data_minute, localtime(now));
	let due = schedule.update_due(cfg, record, slot, started_at, now);
	if (due != null) {
		let result = update_job(ctx, opts, [ 'update', due ]);
		if (result.code == 3)
			return;
		if (result.code != 0) {
			let args = { cmd: `job start update ${due}`, rc: result.code, stderr: trim(result.stderr) };
			if (result.timed_out) args.timed_out = true;
			log.event('error', 'CMD_FAILED', args);
		}
		if (now != 0) {
			record[due] = { last_attempt: now };
			write_update_schedule(ctx, record);
		}
		else
			log.event('error', 'CMD_FAILED', { cmd: `job start update ${due}`, rc: result.code, stderr: 'time() returned zero; attempt not recorded' });
		return;
	}
	if (service_state != 'running')
		return;
	let updates = updates_cache.read(run_dir(ctx), ctx.root);
	// A direct package-manager install invalidates cached versions; leave the attempt
	// record untouched so a later update check can make the version eligible again.
	if (updates.stale)
		return;
	let version = schedule.auto_install_due(cfg, updates.value, record);
	if (version == null)
		return;
	let result = update_job(ctx, opts, [ 'update', 'package', C.XRAY_CORE_PACKAGE ]);
	if (result.code == 3)
		return;
	if (result.code != 0) {
		let args = { cmd: `job start update package ${C.XRAY_CORE_PACKAGE}`, rc: result.code, stderr: trim(result.stderr) };
		if (result.timed_out) args.timed_out = true;
		log.event('error', 'CMD_FAILED', args);
	}
	let at = time();
	if (at != 0) {
		record.auto_install = { version, at };
		write_update_schedule(ctx, record);
	}
	else
		log.event('error', 'CMD_FAILED', { cmd: `job start update package ${C.XRAY_CORE_PACKAGE}`, rc: result.code, stderr: 'time() returned zero; attempt not recorded' });
};

function schedule_subscription_job(ctx, opts, name) {
	let argv = [ cmd(ctx, C.PROG), 'job', 'start', 'sub', 'update', name,
		'--confdir', opts.confdir, '--run-dir', run_dir(ctx) ];
	if (ctx.root != '')
		push(argv, '--sys-root', ctx.root);
	if (ctx.bin_dir != null)
		push(argv, '--bin-dir', ctx.bin_dir);
	let result = sys.run(argv, { timeout: 10, quiet: true });
	if (result.code == 3)
		return;
	if (result.code != 0) {
		let args = { cmd: join(' ', argv), rc: result.code, stderr: trim(result.stderr) };
		if (result.timed_out)
			args.timed_out = true;
		log.event('error', 'CMD_FAILED', args);
	}
};

function run(args) {
	let parsed = parse_options(args, true);
	if (parsed.error) {
		warn(`daemon: ${parsed.error}\n`);
		return 2;
	}
	let opts = resolved_opts(parsed.opts);
	let ctx = make_context(opts, []);
	setup_log(ctx);
	// Acquire the per-instance lock before any shared state/PID write or startup step.
	// Never unlink this lock file; closing/unlocking on exit or process death releases it.
	let instance_lock_path = `${run_dir(ctx)}/${C.DAEMON_LOCK_FILE}`;
	let instance_lock = sys.lock(instance_lock_path);
	if (instance_lock == null) {
		let detail = sys.error() ?? 'unknown error';
		// ucode's fs.error() only exposes text (no numeric errno). Separate setup failures
		// (mkdir/open -> exit 1) from non-blocking flock failures on a valid handle (exit 3),
		// without claiming a known holder or matching strerror text.
		if (sys.lock_retryable()) {
			log.event('warn', 'START_FAILED', { step: 'instance_lock', detail });
			warn(`daemon: instance lock not acquired: ${detail}\n`);
			return 3;
		}
		log.event('error', 'START_FAILED', { step: 'instance_lock', detail });
		warn(`daemon: cannot establish instance lock: ${detail}\n`);
		return 1;
	}
	function release_instance_lock() {
		if (instance_lock != null) {
			instance_lock.lock('u');
			instance_lock.close();
			instance_lock = null;
		}
	};
	let daemon_started_at = time();
	ctx.started_at = daemon_started_at;
	let pid = fs.readlink(`${C.PROC_DIR}/self`);
	let stat = fs.readfile(`${C.PROC_DIR}/self/stat`);
	let fields = stat == null ? [] : split(trim(substr(stat, rindex(stat, ')') + 1)), /[[:space:]]+/);
	if (!match(pid ?? '', /^[1-9][0-9]*$/) || stat == null || rindex(stat, ')') < 0 ||
		!match(fields[19] ?? '', /^[0-9]+$/)) {
		event_failure(ctx, 'identity', 'cannot read own process identity');
		release_instance_lock();
		return 1;
	}
	state.bind_instance(run_dir(ctx), C.VERSION, +pid, fields[19], daemon_started_at);
	let recovered = state.usage_today_of(state.read(run_dir(ctx)), daemon_started_at);
	if (recovered?.date === usage.local_date(daemon_started_at))
		ctx.startup_usage_today = recovered;
	// Publish before validation or component checks, including an invalid configuration (04).
	let raw = uci.cursor(opts.confdir);
	let early = write_state(ctx, { state: 'starting', since: daemon_started_at, started_at: ctx.started_at,
		dns_tier: raw.get(C.UCI_PACKAGE, 'dns', 'direct_dns_enabled') == '1' ? 'T2' : 'T1',
		node_id: raw.get(C.UCI_PACKAGE, 'main', 'node'), mode: raw.get(C.UCI_PACKAGE, 'main', 'mode'),
		degraded_mode: null, degraded_since: null });
	if (!early.ok) {
		release_instance_lock();
		return 1;
	}
	let pid_file = `${run_dir(ctx)}/${C.DAEMON_PID_FILE}`;
	if (pid == null || !sys.write_atomic(pid_file, `${pid}\n`)) {
		// docs/04: without a pid file cleanup --wait cannot see us, so do not start.
		log.event('error', 'FS_FAILED', { op: 'write', path: pid_file,
			detail: pid == null ? (fs.error() ?? 'cannot read own pid') : sys.error() });
		release_instance_lock();
		return 1;
	}
	if (!uloop.init()) {
		event_failure(ctx, 'uloop_init', 'cannot initialize uloop');
		if (!fs.unlink(pid_file))
			log.event('error', 'FS_FAILED', { op: 'unlink', path: pid_file, detail: fs.error() ?? 'unknown error' });
		release_instance_lock();
		return 1;
	}
	let pending = { stop: false, reload: false, tick: false, xray_restart: false };
	let stopping = false;
	let reload_started_ms = null;
	let signals = {};
	let monitor_daemon = null;
	let tick = () => monitor_daemon == null ? null : monitor.tick(monitor_daemon);
	let on_signal = () => pending.stop;
	function has_pending_control() {
		return pending.reload || pending.xray_restart || pending.tick;
	};
	function clear_non_stop_pending() {
		pending.reload = false;
		pending.tick = false;
		pending.xray_restart = false;
		reload_started_ms = null;
	};
	for (let item in [ [ 'SIGTERM', 'stop' ], [ 'SIGINT', 'stop' ], [ 'SIGHUP', 'reload' ], [ 'SIGUSR1', 'tick' ], [ 'SIGUSR2', 'xray_restart' ] ]) {
		let name = item[0], kind = item[1];
		signals[kind + name] = uloop.signal(name, () => {
			if (kind == 'stop') {
				// TERM wins over a queued HUP/USR signal, including inside readiness waits.
				write_stopping(ctx);
				pending.stop = true;
				clear_non_stop_pending();
			}
			else if (!ctx.stopping_requested && !pending.stop) {
				if (kind == 'reload' && !pending.reload)
					reload_started_ms = monotonic_ms();
				pending[kind] = true;
			}
			uloop.end();
		});
	}

	// Separate from dataplane children: start only after residue/preflight gates,
	// otherwise a blocked private generation would still fork a new collector.
	let collector_script = getenv('AETHER_PROXY_TEST_RAW_LOG_COLLECTOR') ?? C.RAW_LOG_COLLECTOR;
	let raw_collector = supervise.create({ name: 'raw-log', raw_log: true,
		run_dir: run_dir(ctx), backoff: [ 0 ],
		argv: [ '/bin/sh', collector_script,
			run_dir(ctx), cmd(ctx, 'logread'), cmd(ctx, 'logger') ] });
	let collector_started = false;
	ctx.start_collector = (signal_pending) => {
		if (collector_started || ctx.stopping_requested)
			return;
		let dir = run_dir(ctx);
		let ready = `${dir}/raw-log.ready`;
		supervise.kill_stale(dir, 'raw-log', dir);
		let marker_cleared = fs.lstat(ready) == null || fs.unlink(ready);
		raw_collector.start();
		collector_started = true;
		// On uninstalled hosts there is no marker to wait for; the supervisor reports
		// the failed exec as before.
		if (!fs.access(collector_script, 'r'))
			return;
		let deadline = (monotonic_ms() ?? 0) + 2000;
		for (let polls = 0; marker_cleared && polls <= 40; polls++) {
			if (signal_pending())
				return;
			if (fs.lstat(ready)?.type == 'file')
				return;
			let remaining = deadline - (monotonic_ms() ?? 0);
			if (remaining < 1 || polls == 40)
				break;
			sleep(int(min(50, remaining)));
		}
		log.event('warn', 'FS_FAILED', { op: marker_cleared ? 'wait' : 'unlink', path: ready,
			detail: marker_cleared ? 'raw-log readiness timed out; continuing startup'
				: 'cannot clear stale raw-log.ready; continuing startup' });
	};
	let exit_code = 0, retry_index = 0, retry_attempt = 0, finished = false;

	function run_monitor(result, children) {
		// Drain a TERM queued during post-commit frozen-file cleanup before
		// creating schedulers or issuing the initial successful-route probe.
		uloop.run(1);
		if (ctx.stopping_requested || pending.stop) {
			let errors = shutdown(ctx, children, true);
			if (length(errors))
				event_failure(ctx, 'stop', join('; ', errors));
			finished = true;
			return;
		}
		ctx.service_mode = result.snapshot.main.mode;
		ctx.service_node = result.snapshot.main.node;
		monitor_daemon = monitor.create_daemon({ ctx, opts, snapshot: result.snapshot, children,
			applied_context: result.applied_context, state: result.state, reload: reload.run_live,
			usage_recovery: ctx.startup_usage_today });
		delete ctx.startup_usage_today;
		tick = () => monitor.tick(monitor_daemon);
		ctx.monitor = uloop.interval(monitor.interval_ms(monitor_daemon.machine), tick);
		monitor_daemon.interval = ctx.monitor;
		let schedule_started_at = daemon_started_at;
		let subscription_jitter = reconcile_subscription_jitter(ctx, result.snapshot.subscriptions, {});
		let subscription_timer = null;

		function cancel_subscription_timer() {
			if (subscription_timer != null) {
				retire_interval(ctx, subscription_timer);
				subscription_timer = null;
			}
		};

		function schedule_tick() {
			if (ctx.stopping_requested)
				return;
			if (index([ 'running', 'degraded' ], monitor_daemon.machine.state) < 0)
				return;
			let status = read_subscription_status(ctx);
			if (status != null) {
				let name = schedule.due(schedule_subs(monitor_daemon.snapshot.subscriptions), status,
					subscription_jitter, time(), schedule_started_at);
				if (name != null)
					schedule_subscription_job(ctx, opts, name);
			}
			schedule_update_jobs(ctx, opts, schedule_started_at, monitor_daemon);
		};

		subscription_timer = uloop.interval(schedule_interval_ms(), schedule_tick);
		if (subscription_timer == null) {
			// TODO(design): there is no scheduler-specific event code for timer allocation failure.
			setup_log(ctx);
			log.event('error', 'START_FAILED', { step: 'subscription_schedule', detail: 'uloop.interval returned null' });
		}

		// Startup has released its lock: do not leave DNS on direct upstreams for a
		// full non-running interval before the first probe (03/04).
		if (!ctx.stopping_requested && !pending.stop)
			tick();
		while (!ctx.stopping_requested && !pending.stop) {
			if (monitor_daemon?.busy) {
				if (has_pending_control())
					uloop.run(C.DAEMON_POLL_MS);
				else
					uloop.run();
				continue;
			}
			if (pending.reload) {
				let started_ms = reload_started_ms;
				pending.reload = false;
				reload_started_ms = null;
				// External SIGHUP shares C.LOCK_FILE with standalone cleanup and monitor ticks;
				// monitor.uc already holds this lock when calling reload.run_live().
				let reload_lock = sys.lock(root_path(opts, C.LOCK_FILE));
				if (reload_lock == null) {
					let detail = sys.error() ?? 'unknown error';
					setup_log(ctx);
					// Separate mkdir/open setup failures (error) from flock failures on a valid
					// handle (warn) without matching strerror text or claiming a known holder.
					// Never read-modify-write state.json without holding C.LOCK_FILE; keep
					// last_reload in memory so only a later lock-held publication can merge it.
					log.event(sys.lock_retryable() ? 'warn' : 'error', 'START_FAILED', {
						step: 'reload:lock',
						detail
					});
					if (!ctx.stopping_requested) {
						let stamp = clock();
						monitor_daemon.state.last_reload = {
							at: stamp[0] + stamp[1] / 1000000000.0,
							target_node: null,
							target_mode: null,
							ok: false,
							error: detail
						};
					}
					continue;
				}
				function release_reload_lock() {
					if (reload_lock != null) {
						if (!reload_lock.lock('u'))
							event_failure(ctx, 'reload_unlock', fs.error() ?? 'unknown error');
						reload_lock.close();
						reload_lock = null;
					}
				};
				let base = { ...monitor_daemon.state, dns_tier: monitor_daemon.machine.dns_tier,
					node_ip: monitor_daemon.machine.node_ip ?? monitor_daemon.state.node_ip };
				let old_node = monitor_daemon.snapshot.main.node;
				let old_ip = base.node_ip;
				// Reload pumps uloop while stopping/starting children. Timer callbacks must
				// not sample the intentional listener gap or mutate current/ mid-transaction.
				monitor_daemon.busy = true;
				let changed = reload.run_live({ ctx, opts, snapshot: monitor_daemon.snapshot,
					applied_context: monitor_daemon.applied_context, state: base, children,
					usage_owner: monitor_daemon }, started_ms);
				// Keep failed reload completion across subsequent monitor state writes (T10.71).
				if (changed.last_reload != null)
					monitor_daemon.state.last_reload = changed.last_reload;
				if (changed.stop) {
					if (ctx.tcp_revoke != null)
						tcp_capability.configure(ctx.tcp_revoke, changed.snapshot.main.tcp_revoke);
					stopping = true;
					clear_non_stop_pending();
					cancel_subscription_timer();
					// The sampled days must reach usage.json before teardown discards them (T12.4).
					if (!monitor.stop_usage(monitor_daemon).ok)
						exit_code = 1;
					let stop_errors = shutdown(ctx, children, true);
					if (length(stop_errors))
						event_failure(ctx, 'reload_stop', join('; ', stop_errors));
					release_reload_lock();
					monitor_daemon.busy = false;
					finished = true;
					break;
				}
				let probe_new_route = false;
				if (changed.ok) {
					let old_log_level = result.snapshot.main.log_level;
					result.snapshot = changed.snapshot;
					result.applied_context = changed.applied_context;
					result.state = changed.state;
					if (result.snapshot.main.log_level != old_log_level && !log.set_level(result.snapshot.main.log_level))
						log.set_level('notice');
					ctx.service_mode = result.snapshot.main.mode;
					ctx.service_node = result.snapshot.main.node;
					monitor_daemon.snapshot = changed.snapshot;
					monitor_daemon.applied_context = changed.applied_context;
					monitor_daemon.state = changed.state;
					monitor_daemon.machine.node_ip = changed.state.node_ip;
					monitor_daemon.machine.degraded_mode = changed.state.degraded_mode;
					monitor_daemon.machine.degraded_since = changed.state.degraded_since;
					subscription_jitter = reconcile_subscription_jitter(ctx,
						changed.snapshot.subscriptions, subscription_jitter);
					probe_new_route = old_node != changed.snapshot.main.node || old_ip != changed.state.node_ip;
				}
				release_reload_lock();
				monitor_daemon.busy = false;
				// docs/10 Dashboard part 2: measure the new route after it is fully applied
				// and the operation lock has been released so monitor.tick() can acquire it.
				if (probe_new_route && !ctx.stopping_requested && !pending.stop)
					tick();
				continue;
			}
			if (pending.xray_restart) {
				pending.xray_restart = false;
				if (monitor_daemon.machine.state != 'failsafe') {
					monitor_daemon.busy = true;
					restart_xray(ctx, children, monitor_daemon.state, error => {
						monitor_daemon.busy = false;
						if (error != null)
							event_failure(ctx, 'sigusr2', error);
						else if (!ctx.stopping_requested && !pending.stop)
							tick();
						if (ctx.stopping_requested || pending.stop || has_pending_control())
							uloop.end();
					});
				}
				continue;
			}
			if (pending.tick) {
				pending.tick = false;
				tick();
				continue;
			}
			uloop.run();
		}
		cancel_subscription_timer();

		if ((pending.stop || ctx.stopping_requested) && !stopping) {
			while (monitor_daemon?.busy)
				uloop.run(C.DAEMON_POLL_MS);
			stopping = true;
			// The final tick's samples must reach usage.json before teardown (T12.4).
			if (!monitor.stop_usage(monitor_daemon).ok)
				exit_code = 1;
			let stop_errors = shutdown(ctx, children, true);
			if (length(stop_errors))
				event_failure(ctx, 'stop', join('; ', stop_errors));
			finished = true;
		}
	};

	function save_start_failure(result) {
		if (!result.untouched) {
			let rollback = shutdown(ctx, result.children ?? { xray: null, dns: null }, false);
			if (length(rollback))
				result.detail += `; rollback: ${join('; ', rollback)}`;
		}
		// An unresolved private lifetime is a recheck-only error, not permission
		// to fork cleanup commands or delete candidate evidence on each retry.
		if (result.step != 'bootstrap_stop' &&
		    !length(filter(ctx.bootstrap_handles ?? [], h => !h.cleaned)))
			pipeline.prune_frozen(ctx, null);
		let configuration_error = result.step == 'config';
		let saved = write_state(ctx, {
			state: 'error', dns_tier: 'T2', dns_failsafe: false, since: time(),
			degraded_mode: null, degraded_since: null,
			last_error: configuration_error ? 'CONFIG_INVALID' : 'START_FAILED',
			failed_step: result.step,
			steps: { ...ctx.start_steps },
			elapsed_ms: step_elapsed(ctx.start_started_ms)
		});
		if (!saved.ok)
			result.detail += `; ${saved.detail}`;
		setup_log(ctx);
		if (configuration_error) {
			let first = result.errors?.[0] ?? {};
			log.event('error', 'CONFIG_INVALID', { field: first.field ?? '-', reason: first.code ?? result.detail });
		}
		else
			log.event('error', 'START_FAILED', { step: result.step, detail: result.detail });
	};

	function wait_retry(delay) {
		let due = false, timer = null;
		timer = uloop.timer(delay * 1000, () => { due = true; timer = null; uloop.end(); });
		while (!due && !pending.stop && !pending.reload) {
			pending.tick = false;
			pending.xray_restart = false;
			uloop.run();
		}
		if (timer != null)
			timer.cancel();
		if (pending.stop)
			return 'stop';
		if (pending.reload) {
			clear_non_stop_pending();
			return 'reload';
		}
		return 'retry';
	};

	while (!finished) {
		let result = start_sequence(ctx, opts, on_signal);
		let children = result.children ?? { xray: null, dns: null };
		if (result.ok) {
			pipeline.prune_frozen(ctx, result.applied_context);
			retry_index = 0;
			retry_attempt = 0;
			run_monitor(result, children);
			continue;
		}
		if (result.lock_busy) {
			exit_code = 3;
			finished = true;
			continue;
		}
		if (result.interrupted && (pending.stop || ctx.stopping_requested)) {
			let errors = shutdown(ctx, children, true);
			pipeline.prune_frozen(ctx, null);
			if (length(errors)) event_failure(ctx, 'stop', join('; ', errors));
			exit_code = 0;
			finished = true;
			continue;
		}
		if (pending.stop || ctx.stopping_requested) {
			let errors = shutdown(ctx, children, true);
			pipeline.prune_frozen(ctx, null);
			if (length(errors)) event_failure(ctx, 'stop', join('; ', errors));
			exit_code = 0;
			finished = true;
			continue;
		}
		save_start_failure(result);
		if (result.step == 'config') {
			retry_index = 0;
			if (pending.reload) {
				clear_non_stop_pending();
				continue;
			}
			while (!pending.stop && !pending.reload) {
				pending.tick = false;
				pending.xray_restart = false;
				uloop.run();
			}
			if (pending.stop) {
				let errors = shutdown(ctx, { xray: null, dns: null }, true);
				if (length(errors)) event_failure(ctx, 'stop', join('; ', errors));
				exit_code = 0;
				finished = true;
			}
			else {
				clear_non_stop_pending();
				retry_index = 0;
			}
			continue;
		}
		if (pending.reload) {
			clear_non_stop_pending();
			retry_index = 0;
			continue;
		}

		let delay = retry_delay(retry_index);
		let attempt = ++retry_attempt;
		retry_index = min(retry_index + 1, length(C.START_RETRY_DELAYS) - 1);
		setup_log(ctx);
		log.event('warn', 'START_RETRY', { attempt, in_secs: delay });
		let wake = wait_retry(delay);
		if (wake == 'stop') {
			let errors = shutdown(ctx, { xray: null, dns: null }, true);
			if (length(errors)) event_failure(ctx, 'stop', join('; ', errors));
			exit_code = 0;
			finished = true;
		}
		else if (wake == 'reload')
			retry_index = 0;
	}

	// An unstarted deferred handle does not own a historical collector PID/FIFO.
	if (collector_started)
		stop_children(ctx, { raw_log: raw_collector });
	for (let key, handler in signals)
		if (handler != null)
			handler.delete();
	uloop.done();
	ctx.retired_intervals = [];
	release_instance_lock();
	return ctx.bootstrap_cleanup_failed ? 1 : exit_code;
};

export { run, cleanup_run, parse_options };
