'use strict';

import * as fs from 'fs';
import * as C from 'aetherproxy.const';
import * as state from 'aetherproxy.state';

export const cases = [ { name: 'daemon identity survives monitor/reload; CLI cannot impersonate', expect: true } ];

export function run(test) {
	let dir = '/tmp/aether-runtime-version-' + fs.readlink('/proc/self') + '-' + clock()[1];
	assert(fs.mkdir(dir), 'cannot create runtime fixture');
	let path = dir + '/' + C.STATE_FILE;
	// Load a separate module instance to model a CLI started from newer disk files.
	let source = fs.realpath(sourcepath(0, true) + '/../../aether-proxy/src/lib/state.uc');
	let cli = loadstring('import * as m from ' + sprintf('%J', source) + '; return m;')();
	assert(cli.write(dir, { state: 'running' }), 'legacy CLI write failed');
	assert(index(keys(cli.read(dir)), 'version') < 0, 'CLI invented its disk version');
	let library = replace(source, /state\.uc$/, '');
	let startup_source = fs.readfile(library + 'daemon.uc');
	let start = index(startup_source, 'let daemon_started_at = time();');
	let end = index(startup_source, '\n\tlet recovered = state.usage_today_of', start);
	let bind = loadstring('(function(fs, state, C, ctx, run_dir, time, event_failure, release_instance_lock) {' +
		substr(startup_source, start, end - start) + ' return { pid: +pid, start: fields[19] }; })')();
	let identity = bind(fs, state, { PROC_DIR: '/proc', VERSION: '1.0.0' }, {}, () => dir, () => 10,
		() => die('startup identity failed'), () => die('startup unexpectedly released instance'));
	assert(identity.pid == +fs.readlink('/proc/self'), 'startup did not bind its own PID');
	assert(cli.write(dir, { state: 'starting' }), 'independent CLI write failed');
	assert(index(keys(cli.read(dir)), 'version') < 0, 'daemon binding escaped into another process');
	let initial = { state: 'starting', started_at: 99, version: '2.0.0' };
	assert(state.write(dir, initial), 'startup write failed');
	assert(initial.version == '1.0.0' && initial.started_at == 10, 'startup did not pin identity in memory');
	let monitor_source = fs.readfile(library + 'monitor.uc');
	start = index(monitor_source, 'function persist_state(');
	end = index(monitor_source, '\nfunction finish_tick(', start);
	let persist = loadstring('(function(state_file, run_dir, C, log_failure) {' +
		substr(monitor_source, start, end - start) + ' return persist_state; })')()(state, () => dir, C,
		() => die('monitor state write failed'));
	let daemon = { ctx: {}, state: initial, snapshot: {} };
	assert(persist(daemon, { state: 'running', started_at: 10, last_probe: { ok: true, at: 11 } }), 'monitor failed');
	assert(daemon.state.version == '1.0.0', 'monitor replaced runtime version');
	let reload_source = fs.readfile(library + 'reload.uc');
	start = index(reload_source, 'function record_reload(');
	end = index(reload_source, '\n// One cleanup boundary', start);
	let record = loadstring('(function(state_file, run_dir, log) {' +
		substr(reload_source, start, end - start) + ' return record_reload; })')()(state, () => dir,
		{ event: () => {} });
	let reloaded = record(daemon, { ok: true, state: { ...daemon.state, node_id: 'new-node' } }, { node: 'new-node' });
	assert(reloaded.state.version == '1.0.0' && state.read(dir).version == '1.0.0', 'reload lost version');
	let current = cli.read(dir);
	assert(cli.write(dir, { ...current, custom: true }), 'CLI metadata write failed');
	assert(cli.read(dir).version == '1.0.0', 'new CLI impersonated daemon');
	assert(state.write(dir, { state: 'error' }), 'full replacement failed');
	current = state.read(dir);
	assert(current.version == '1.0.0' && current.daemon_pid == identity.pid && current.daemon_start == identity.start && current.started_at == 10,
		'full state replacement lost instance binding');
	assert(state.hold_stopping(dir, { state: 'stopping' }), 'stop write failed');
	assert(state.read(dir).version == '1.0.0', 'stop lost version');
	assert(state.write(dir, { state: 'stopped' }), 'final stop failed');
	assert(state.read(dir).version == '1.0.0', 'final stop lost version');
	assert(fs.unlink(path) && fs.rmdir(dir), 'runtime fixture cleanup failed');
	return true;
};
