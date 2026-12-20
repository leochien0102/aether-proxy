'use strict';

// Runtime state is volatile and preserves fields added by newer daemon versions.
// Live-day validation follows docs/design/b25-quota-heatmap-20261116.md §2.1.

import * as fs from 'fs';
import * as C from 'aetherproxy.const';
import * as sys from 'aetherproxy.sys';

let last_error = null;
// A process-local stop barrier also covers reloads which finish while pumping uloop.
// No completion may change any published stopping field before the final stopped write (04).
let stopping = {};
// Only the daemon binds an instance; CLI read/modify/write never uses its own C.VERSION.
let instances = {};

export function bind_instance(run_dir, version, pid, start, started_at) {
	instances[run_dir] = { version, daemon_pid: pid, daemon_start: start, started_at };
};

function fs_err() {
	return fs.error() ?? 'unknown error';
}

// Returns the state object, the stopped default when absent, or null on an I/O/format error.
// TODO(design): docs/04 defines the missing-file default but not corrupt/unreadable state handling;
// report the error rather than silently treating it as stopped.
function read(run_dir) {
	let path = run_dir + '/' + C.STATE_FILE;
	let stat = fs.stat(path);

	if (stat == null) {
		let detail = fs_err();
		if (detail == 'No such file or directory') {
			last_error = null;
			return { state: 'stopped' };
		}

		last_error = `stat ${path}: ${detail}`;
		return null;
	}

	let text = fs.readfile(path);
	if (text == null) {
		last_error = `read ${path}: ${fs_err()}`;
		return null;
	}

	let obj = null;
	try {
		obj = json(text);	// throws on bad input
	}
	catch (e) {
		obj = null;
	}
	if (type(obj) != 'object') {
		last_error = `parse ${path}: expected a JSON object`;
		return null;
	}

	last_error = null;
	return obj;
}

function write_value(run_dir, obj) {
	if (type(obj) != 'object') {
		last_error = 'state.write: obj must be an object';
		return null;
	}

	// Pin every daemon publication, including monitor/reload and full replacement states.
	for (let key, value in instances[run_dir] ?? {})
		obj[key] = value;
	let path = run_dir + '/' + C.STATE_FILE;
	// TODO(design): docs/04 does not say whether state.write should create a missing run directory.
	let result = sys.write_atomic(path, sprintf('%.J', obj) + '\n');
	last_error = result ? null : sys.error();
	return result;
}

function write(run_dir, obj) {
	if (stopping[run_dir] && obj?.state != 'stopped')
		return true;
	return write_value(run_dir, obj);
}

function hold_stopping(run_dir, obj) {
	// Latch even on I/O failure: a later completion must not resurrect running.
	stopping[run_dir] = true;
	return write_value(run_dir, obj);
}

function error() {
	return last_error;
}

// Old daemons omit this optional field; malformed data is equally unavailable.
// Keep read/write transparent so unrelated state consumers remain compatible.
export function usage_today_of(obj, now) {
	let entry = obj?.[C.USAGE_TODAY_FIELD];
	if (type(entry) != 'object' || type(entry.date) != 'string')
		return null;
	if (!match(entry.date, /^[0-9]{4}-[0-9]{2}-[0-9]{2}$/) ||
		type(entry.at) != 'int' || entry.at < 0)
		return null;
	for (let key in [ 'tx', 'rx', 'observed', 'healthy' ]) {
		let value = entry[key];
		if ((type(value) != 'int' && type(value) != 'double') || !(value >= 0))
			return null;
	}
	if (max(now, entry.at) - min(now, entry.at) > C.USAGE_TODAY_MAX_AGE)
		return null;
	return entry.healthy <= entry.observed ? entry : null;
};

export { read, write, hold_stopping, error };
