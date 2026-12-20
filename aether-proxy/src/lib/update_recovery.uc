'use strict';

// Instance identity, non-disruption protection and bounded activation policy.
// Independent of update transactions and their admission budget: recovery must
// keep its own timeouts even after a forward install exhausts that budget.
import * as fs from 'fs';
import * as uci from 'uci';
import * as C from 'aetherproxy.const';
import * as config from 'aetherproxy.config';
import * as log from 'aetherproxy.log';
import * as sys from 'aetherproxy.sys';

import { system_path } from 'aetherproxy.sys';

export function service_state(ctx) {
	let text = fs.readfile(`${ctx.run_dir}/${C.STATE_FILE}`);
	if (text == null)
		return null;
	try {
		let value = json(text);
		return type(value) == 'object' ? value : null;
	}
	catch (e) {
		return null;
	}
};

function wait_seconds() {
	let value = getenv(C.UPDATE_TEST_WAIT_ENV);
	return match(value ?? '', /^[0-9]+$/) ? +value : null;
}

function poll_seconds() {
	let value = getenv(C.UPDATE_TEST_POLL_ENV);
	return match(value ?? '', /^[0-9]+$/) && +value > 0 ? +value : C.UPDATE_PACKAGE_POLL_SECS;
}

export function wait_limit(default_value) {
	let value = wait_seconds();
	return value == null ? default_value : value;
};

function monotonic_seconds() {
	let value = clock(true);
	return value == null ? null : value[0] + value[1] / 1000000000;
}

export function wait_for(ctx, timeout, predicate) {
	let started = monotonic_seconds();
	if (started == null)
		return false;
	let deadline = started + timeout;
	while (true) {
		if (predicate())
			return true;
		let now = monotonic_seconds();
		if (now == null || now >= deadline)
			break;
		let duration = min(poll_seconds(), deadline - now);
		let sleep = sys.run([ 'sleep', `${duration}` ], { timeout: poll_seconds() + 1, quiet: true });
		if (sleep.code != 0) {
			log.event('error', 'CMD_FAILED', { cmd: 'sleep', rc: sleep.code, stderr: trim(sleep.stderr) });
			return false;
		}
	}
	return predicate();
};

// Read only procd's named daemon and its stat, never enumerate /proc or sockets.
export function backend_instance(ctx, prior) {
	let ubus = ctx.bin_dir ? `${ctx.bin_dir}/ubus` : 'ubus';
	let result = sys.run([ ubus, 'call', 'service', 'list', sprintf('%.J', { name: C.UPDATE_SERVICE_NAME, verbose: true }) ],
		{ timeout: 5, quiet: true });
	let state = service_state(ctx);
	let sample = { state, pid: null, start: null, known: false, rc: result.code,
		manual_stop: fs.stat(`${ctx.run_dir}/${C.STOPPED_BY_USER_FILE}`) != null };
	if (result.code != 0)
		return sample;
	let services = null;
	try { services = json(result.stdout); } catch (e) { return sample; }
	if (type(services) != 'object')
		return sample;
	let service = services[C.UPDATE_SERVICE_NAME];
	if (service != null && (type(service) != 'object' || type(service.instances) != 'object'))
		return sample;
	let instance = service?.instances?.[C.PROG];
	if (instance != null && (type(instance) != 'object' || type(instance.running) != 'bool'))
		return sample;
	if (instance == null || (instance.running == false && instance.pid == null)) {
		sample.known = true;
		// Removing a procd registration is not proof that its old daemon exited.
		if (prior?.known && prior.pid != null) {
			let stat = fs.readfile(system_path(ctx.root, `${C.PROC_DIR}/${prior.pid}/stat`));
			if (stat == null) {
				sample.known = fs.error() == 'No such file or directory';
				return sample;
			}
			let fields = split(trim(substr(stat, rindex(stat, ')') + 1)), /[[:space:]]+/);
			if (rindex(stat, ')') < 0 || length(fields) < 20 || !match(fields[19], /^[0-9]+$/)) {
				sample.known = false;
				return sample;
			}
			// A reused PID proves the old identity exited, not that its replacement is ours.
			if (index([ 'Z', 'X' ], fields[0]) >= 0 || fields[19] != prior.start) return sample;
			sample.pid = prior.pid;
			sample.start = prior.start;
			sample.unregistered = true;
		}
		return sample;
	}
	if (type(instance.pid) != 'int' || instance.pid <= 0 ||
		instance.command?.[0] != C.PROG_EXEC || instance.command?.[1] != 'daemon')
		return sample;
	sample.pid = instance.pid;
	sample.registered_running = instance.running;
	let stat = fs.readfile(system_path(ctx.root, `${C.PROC_DIR}/${sample.pid}/stat`));
	// comm may contain spaces and ')'; starttime is field 22, after the last ')'.
	let fields = stat == null ? [] : split(trim(substr(stat, rindex(stat, ')') + 1)), /[[:space:]]+/);
	if (stat == null || rindex(stat, ')') < 0 || length(fields) < 20 ||
		!match(fields[19], /^[0-9]+$/) || index([ 'Z', 'X' ], fields[0]) >= 0)
		return sample;
	let args = split(fs.readfile(system_path(ctx.root, `${C.PROC_DIR}/${sample.pid}/cmdline`)) ?? '', sprintf('%c', 0));
	let daemon = false;
	for (let i = 0; i + 1 < length(args); i++)
		if (args[i] == C.PROG_EXEC && args[i + 1] == 'daemon') daemon = true;
	let again = fs.readfile(system_path(ctx.root, `${C.PROC_DIR}/${sample.pid}/stat`));
	let next = again == null ? [] : split(trim(substr(again, rindex(again, ')') + 1)), /[[:space:]]+/);
	if (!daemon || next[19] != fields[19] || index([ 'Z', 'X' ], next[0]) >= 0)
		return sample;
	sample.start = fields[19];
	sample.known = true;
	return sample;
};

// Diagnostics are deliberately scalar-only: state may contain credentials and large objects.
export function backend_diagnostic(sample) {
	return { pid: type(sample?.pid) == 'int' ? sample.pid : null,
		start: type(sample?.start) == 'string' ? sample.start : null,
		state: type(sample?.state?.state) == 'string' ? sample.state.state : null,
		version: type(sample?.state?.version) == 'string' ? sample.state.version : null,
		probe_ok: type(sample?.state?.last_probe?.ok) == 'bool' ? sample.state.last_probe.ok : null,
		rc: type(sample?.rc) == 'int' ? sample.rc : null };
};

export function backend_healthy(sample) {
	return index([ 'running', 'degraded' ], sample.state?.state) >= 0 && sample.state?.last_probe?.ok == true;
};

export function backend_same(a, b) {
	return a.known && b.known && a.pid != null && a.pid == b.pid && a.start == b.start;
};

export function backend_preserve(before, after) {
	// Missing/ambiguous samples cannot authorize killing a possibly healthy old daemon.
	if (!before.known || !after.known)
		return true;
	if (!backend_same(before, after))
		return false;
	if (after.unregistered || after.state == null || (index([ 'running', 'degraded' ], after.state.state) >= 0 &&
		after.state.last_probe?.ok != false))
		return true;
	let possibly_healthy = index([ 'running', 'degraded' ], before.state?.state) >= 0 &&
		before.state.last_probe?.ok != false;
	return backend_healthy(after) || (possibly_healthy &&
		!(after.state?.last_probe?.ok == false && type(after.state.last_probe.at) == 'int' &&
			after.state.last_probe.at > (before.state?.last_probe?.at ?? 0)));
};

function backend_check(ctx, opts) {
	let check_bin = ctx.bin_dir ? `${ctx.bin_dir}/${C.PROG}` : C.PROG;
	let argv = [ check_bin, 'check', '--json', '--run-dir', ctx.run_dir, '--sys-root', ctx.root ];
	if (opts.confdir != null) push(argv, '--confdir', opts.confdir);
	if (ctx.bin_dir != null) push(argv, '--bin-dir', ctx.bin_dir);
	return sys.run(argv, { timeout: 35, quiet: true }).code == 0;
}

// C.VERSION includes the package release: only apk's optional 'r' is equivalent.
export function runtime_version_key(version) {
	let release = match(version, /^(.*)-r?([0-9]+)$/);
	return release ? release[1] + '-' + release[2] : version;
};

// Explicit activation must not inherit the legacy missing-version success contract.
export function backend_runtime_version(sample) {
	let state = sample?.state;
	return sample?.known && sample.registered_running == true && !sample.unregistered &&
		type(state?.version) == 'string' && length(state.version) <= 128 &&
		match(state.version, /^[0-9]+\.[0-9]+\.[0-9]+(_beta[0-9]+)?-r?[0-9]+$/) != null &&
		type(state.daemon_pid) == 'int' && state.daemon_pid == sample.pid &&
		type(state.daemon_start) == 'string' && state.daemon_start == sample.start ? state.version : null;
};

function backend_version(sample, target) {
	let state = sample.state;
	// Absence alone is the legacy contract; null, empty and wrong types are not legacy.
	if (index(keys(state ?? {}), 'version') < 0)
		return true;
	if (type(state.version) != 'string' || trim(state.version) == '' ||
		type(state.daemon_pid) != 'int' || state.daemon_pid != sample.pid ||
		type(state.daemon_start) != 'string' || state.daemon_start != sample.start)
		return false;
	return target == null || type(target) == 'string' &&
		runtime_version_key(state.version) == runtime_version_key(target);
}

export function backend_verify(ctx, opts, before, admissible, target, forward_restart) {
	let after = backend_instance(ctx, before);
	let protected_result = () => ({ ok: false, preserve: true,
		unchanged: !ctx.backend_actions && !after.unregistered && backend_same(before, after) && backend_healthy(before) && backend_healthy(after), after });
	// One bounded observation window for both package-hook startup and controlled recovery.
	let started = monotonic_seconds();
	let limit = wait_limit(C.UPDATE_SERVICE_WAIT_SECS);
	if (started == null) return { ...protected_result(), unchanged: false };
	let remaining = () => max(0, started + limit - (monotonic_seconds() ?? (started + limit)));
	// Package hooks may return while procd is still draining the old daemon.
	// A cached successful probe is not evidence that shutdown has finished.
	let draining = admissible && before.known && before.pid != null &&
		(after.state?.state == 'stopping' ||
			backend_same(before, after) && after.unregistered && index([ 'running', 'degraded' ], after.state?.state) >= 0);
	if (draining && !wait_for(ctx, remaining(), () => {
		after = backend_instance(ctx, before);
		return after.known && !after.unregistered && after.state?.state != 'stopping' &&
			(!backend_same(before, after) || index([ 'running', 'degraded', 'error' ], after.state?.state) >= 0);
	}))
		return { ...protected_result(), unchanged: false };
	// Only an explicitly authorized forward backend install may replace a stable
	// healthy old daemon. Any handoff signal permanently cancels this permission.
	let enabled = () => {
		let loaded = config.load(uci.cursor(opts.confdir));
		return loaded.ok && loaded.snapshot?.main?.enabled == true;
	};
	let stable = () => before.known && before.registered_running == true && !before.unregistered && !before.manual_stop &&
		backend_healthy(before) && backend_same(before, after) && after.registered_running == true && !after.unregistered &&
		!after.manual_stop && backend_healthy(after);
	let fresh = sample => sample.known && sample.registered_running == true && !sample.unregistered &&
		sample.pid != null && !backend_same(before, sample) &&
		backend_healthy(sample) && type(sample.state.started_at) == 'int' && type(sample.state.last_probe.at) == 'int' &&
		sample.state.started_at > (before.state?.started_at ?? 0) &&
		sample.state.last_probe.at >= sample.state.started_at &&
		sample.state.last_probe.at > (before.state?.last_probe?.at ?? 0) && backend_version(sample, target) &&
		(!forward_restart?.explicit || backend_runtime_version(sample) != null);
	let handoff = () => after.unregistered || after.state?.state == 'stopping' || !backend_same(before, after);
	let finish_handoff = () => {
		// A hook may begin during either recheck. Observe it, never add a restart.
		wait_for(ctx, remaining(), () => {
			if (fresh(after) || !after.known || after.manual_stop || !enabled() ||
				backend_same(before, after) && !after.unregistered && after.state?.state != 'stopping' && backend_healthy(after))
				return true;
			after = backend_instance(ctx, before);
			return fresh(after) || !after.known || after.manual_stop || !enabled();
		});
		return fresh(after) && !after.manual_stop && enabled() &&
			(!forward_restart?.explicit || forward_restart.ready()) ? { ok: true, after } : protected_result();
	};
	let controlled = false;
	let window_observed = false;
	if (admissible && forward_restart != null && !draining && stable() && enabled() &&
		!ctx.backend_actions && forward_restart.ready()) {
		window_observed = true;
		let window_start = monotonic_seconds();
		let interrupted = false;
		let completed = wait_for(ctx, min(2, remaining()), () => {
			after = backend_instance(ctx, before);
			if (!stable() || !enabled() || !forward_restart.ready() || ctx.backend_actions) {
				interrupted = true;
				return true;
			}
			return (monotonic_seconds() ?? window_start) - window_start >= 2;
		});
		controlled = completed && !interrupted && window_start != null &&
			(monotonic_seconds() ?? window_start) - window_start >= 2;
	}
	if (window_observed && (after.manual_stop || !enabled()))
		return protected_result();
	if (window_observed && !controlled && handoff())
		return finish_handoff();
	if (forward_restart?.explicit && !controlled)
		return protected_result();
	if (!controlled && backend_preserve(before, after))
		return protected_result();
	if (!admissible)
		return after.pid != null && (after.state == null || backend_healthy(after))
			? { ...protected_result(), unchanged: false } : { ok: false, after };
	let loaded = config.load(uci.cursor(opts.confdir));
	if (!loaded.ok)
		return { ok: false, after };
	if (!loaded.snapshot.main.enabled || before.state == null ||
		index([ 'stopped', 'error' ], before.state.state) >= 0 ||
		before.manual_stop == true)
		return { ok: backend_check(ctx, opts), after };
	if (!before.known || !after.known)
		return protected_result();
	if (after.pid == null) {
		wait_for(ctx, min((draining ? 2 : 1) * poll_seconds(), remaining()), () => {
			after = backend_instance(ctx, before);
			return !after.known || after.pid != null;
		});
	}
	if (after.pid != null && !backend_same(before, after)) {
		if (wait_for(ctx, min(limit / 2, remaining()), () => {
			after = backend_instance(ctx, before);
			return fresh(after) || backend_preserve(before, after) || !after.known;
		}) && fresh(after))
			return { ok: true, after };
	}
	if ((!controlled && backend_preserve(before, after)) || !after.known)
		return protected_result();
	// Never restart a healthy instance merely because freshness could not be established.
	if (!controlled && after.pid != null && (after.state == null ||
		index([ 'running', 'degraded' ], after.state.state) >= 0 && after.state.last_probe?.ok != false))
		return protected_result();
	if (draining && !remaining()) return { ...protected_result(), unchanged: false };
	if (controlled) {
		// Recheck immediately before dispatch, not merely at the window boundary.
		after = backend_instance(ctx, before);
		if (handoff()) return finish_handoff();
		if (!stable() || !enabled() || !forward_restart.ready() || remaining() <= 0)
			return protected_result();
	}
	if (ctx.backend_actions)
		return { ...protected_result(), unchanged: false };
	if (forward_restart?.explicit && !forward_restart.claim())
		return protected_result();
	ctx.backend_actions = 1;
	let init = system_path(ctx.root, C.UPDATE_INIT);
	let action = after.pid == null ? 'start' : 'restart';
	let recovered = sys.run([ init, action ], { timeout: C.UPDATE_RESTART_TIMEOUT_SECS });
	if (recovered.code != 0)
		log.event('error', 'CMD_FAILED', { cmd: `${init} ${action}`, rc: recovered.code, stderr: trim(recovered.stderr ?? '') });
	// A timed-out init may still have changed the daemon. Always resample before fallback.
	after = backend_instance(ctx, before);
	let ok = recovered.code == 0 && wait_for(ctx, remaining(), () => {
		after = backend_instance(ctx, before);
		return fresh(after) && (!forward_restart?.explicit || !after.manual_stop && enabled() && forward_restart.ready());
	});
	let preserve = !ok && (backend_preserve(before, after) ||
		after.pid != null && (after.state == null || backend_healthy(after)));
	if (!ok && !preserve && !backend_same(before, after) && before.known && before.pid != null && backend_healthy(before)) {
		// A failed/timed-out restart may register a new PID without reaping the old one.
		let stat = fs.readfile(system_path(ctx.root, `${C.PROC_DIR}/${before.pid}/stat`));
		if (stat == null)
			preserve = fs.error() != 'No such file or directory';
		else {
			let fields = split(trim(substr(stat, rindex(stat, ')') + 1)), /[[:space:]]+/);
			preserve = rindex(stat, ')') < 0 || length(fields) < 20 ||
				(fields[19] == before.start && index([ 'Z', 'X' ], fields[0]) < 0);
		}
	}
	return { ok, preserve, unchanged: false, after, recovery_rc: recovered.code };
};
