'use strict';
// Only the running kernel's own config is evidence. No boot/SDK config,
// uname-based guess, module autoload or destructive runtime probe.
import * as fs from 'fs';
import * as log from 'aetherproxy.log';
import * as sys from 'aetherproxy.sys';

const MAX_CONFIG_BYTES = 2097152;
const SYMBOLS = [ 'CONFIG_INET_DIAG', 'CONFIG_INET_TCP_DIAG', 'CONFIG_INET_DIAG_DESTROY' ];
const MODULES = { CONFIG_INET_DIAG: 'inet_diag', CONFIG_INET_TCP_DIAG: 'tcp_diag' };
function result(status, detail, symbols) {
	return { supported: status == 'supported', status, source: '/proc/config.gz',
		detail, symbols: symbols ?? {}, disconnect_attempted: false };
};

export function parse(text, loaded) {
	if (type(text) != 'string' || !length(text) || length(text) > MAX_CONFIG_BYTES)
		return result('unknown', 'Running kernel config is empty or invalid');
	let values = {}, invalid = false;
	for (let raw in split(text, '\n')) {
		let line = trim(raw);
		// POSIX ERE: explicit capture indices and identifier boundary, no PCRE escapes.
		let token = match(line, /^(#[[:space:]]*)?(CONFIG_[A-Z0-9_]+)($|[^A-Z0-9_])/);
		if (token == null || index(SYMBOLS, token[2]) < 0) continue;
		let name = token[2];
		let set = match(line, /^(CONFIG_[A-Z0-9_]+)=([ymn])$/);
		let unset = match(line, /^# (CONFIG_[A-Z0-9_]+) is not set$/);
		if (values[name] != null || (set == null && unset == null)) { invalid = true; continue; }
		values[name] = set != null ? set[2] : 'n';
		if (name == 'CONFIG_INET_DIAG_DESTROY' && values[name] == 'm') invalid = true;
	}
	if (invalid || length(filter(SYMBOLS, name => values[name] == null)))
		return result('unknown', 'Required running-kernel symbols are missing, duplicate or malformed', values);
	if (values.CONFIG_INET_DIAG_DESTROY != 'y' || values.CONFIG_INET_DIAG == 'n' || values.CONFIG_INET_TCP_DIAG == 'n')
		return result('unsupported', 'Requires CONFIG_INET_DIAG_DESTROY=y and TCP inet_diag', values);
	for (let name, module in MODULES)
		if (values[name] == 'm' && (type(loaded) != 'object' || loaded[module] !== true))
			return result('unknown', `Running TCP diag module is not confirmed: ${module}`, values);
	return result('supported', 'Running-kernel compile support confirmed; native permission and ACK checks still apply', values);
};

export function current() {
	try {
		if (fs.stat('/proc/config.gz') == null)
			return result('unknown', 'Running kernel config unavailable; CONFIG_IKCONFIG_PROC is required');
		let decoded = sys.read_kernel_config();
		if (decoded.status != null) return result(decoded.status, decoded.detail);
		return parse(decoded.text, {
			inet_diag: fs.stat('/sys/module/inet_diag')?.type == 'directory',
			tcp_diag: fs.stat('/sys/module/tcp_diag')?.type == 'directory'
		});
	}
	catch (e) { return result('error', 'Cannot inspect the running kernel config'); }
};

export function supported(evidence) {
	return type(evidence) == 'object' && evidence.supported === true && evidence.status == 'supported' &&
		evidence.source == '/proc/config.gz' && evidence.disconnect_attempted === false && type(evidence.symbols) == 'object' &&
		evidence.symbols?.CONFIG_INET_DIAG_DESTROY == 'y' &&
		index([ 'y', 'm' ], evidence.symbols?.CONFIG_INET_DIAG) >= 0 &&
		index([ 'y', 'm' ], evidence.symbols?.CONFIG_INET_TCP_DIAG) >= 0;
};

function read_evidence(reader) {
	try {
		let evidence = (reader ?? current)();
		return type(evidence) == 'object' ? evidence : result('unknown', 'No running-kernel evidence');
	}
	catch (e) { return result('error', 'Cannot inspect the running kernel config'); }
};

// Transition guard, not a config syntax validator: do not break existing UCI
// or service startup, and do not require any evidence to turn the feature off.
export function enabling(old_main, new_main, reader) {
	if (new_main?.tcp_revoke !== true || old_main?.tcp_revoke === true) return null;
	let evidence = read_evidence(reader);
	return supported(evidence) ? null : evidence;
};

export function configure(controller, requested, reader) {
	let enabled = false, evidence = null;
	if (requested === true) {
		evidence = read_evidence(reader);
		enabled = supported(evidence);
	}
	controller.set_enabled(enabled);
	if (requested === true && !enabled)
		log.event('warn', 'TCP_REVOKE', { phase: 'capability', state: evidence?.status ?? 'unknown',
			detail: evidence?.detail ?? 'No running-kernel evidence', destroyed: 0, gone: 0, uncertain: 0 });
	return enabled;
};
