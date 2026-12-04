'use strict';
// Only the running kernel's own config is evidence. No boot/SDK config,
// uname-based guess, module autoload or destructive runtime probe.
import * as fs from 'fs';
import * as log from 'aetherproxy.log';

const MAX_CONFIG_BYTES = 2097152;
const READ_BYTES = 8192;
// Fixed input and argv; exec leaves pclose waiting for gzip itself, not a wrapper.
const CONFIG_COMMAND = 'exec gzip -dc /proc/config.gz';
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

// fs.popen resources expose pclose() on implementations with a separate
// process wait API; some expose the integer wait result through close(). A
// file-style boolean close result proves neither wait nor successful exit.
function close_process(pipe) {
	try {
		let status;
		if (type(pipe.pclose) == 'function') status = pipe.pclose();
		else status = pipe.close();
		return type(status) == 'int' ? status : null;
	}
	catch (e) { return null; } // Caller reports unconfirmed cleanup/exit as failure.
};

function read_config(pipe) {
	let chunks = [], bytes = 0, eof = false, overflow = false, failure = null;
	try {
		for (;;) {
			// fs.error() consumes stale errors. A null/empty read with a fresh
			// error (including EINTR) is not a trustworthy EOF.
			fs.error();
			let chunk = pipe.read(min(READ_BYTES, MAX_CONFIG_BYTES - bytes + 1));
			let error = fs.error();
			if (error != null) { failure = 'Cannot read the running kernel config'; break; }
			if (chunk == null || chunk == '') { eof = true; break; }
			if (type(chunk) != 'string') { failure = 'Invalid running kernel config stream'; break; }
			bytes += length(chunk);
			if (bytes > MAX_CONFIG_BYTES) { overflow = true; break; }
			push(chunks, chunk);
		}
	}
	catch (e) { failure = 'Cannot read the running kernel config'; }
	// Close/reap even on overflow or read failure. pclose closes the read end
	// before waiting, so gzip cannot remain blocked writing an over-limit pipe.
	let status = close_process(pipe);
	if (overflow)
		return { error: result('unknown', status == null
			? 'Running kernel config exceeds size limit; process exit unconfirmed'
			: 'Running kernel config exceeds size limit') };
	if (failure != null || !eof || type(status) != 'int' || status != 0)
		return { error: result('error', failure ?? (status == null
			? 'Running kernel config process exit is unconfirmed'
			: 'Cannot decode the running kernel config')) };
	return { text: join('', chunks) };
};

export function current() {
	try {
		if (fs.stat('/proc/config.gz') == null)
			return result('unknown', 'Running kernel config unavailable; CONFIG_IKCONFIG_PROC is required');
		let pipe = fs.popen(CONFIG_COMMAND, 'r');
		if (pipe == null) return result('error', 'Cannot open the running kernel config decoder');
		let decoded = read_config(pipe);
		if (decoded.error != null) return decoded.error;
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
