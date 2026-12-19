'use strict';

// Compile-time I/O substitutes only. The policy and shared path helper stay unchanged.
export function system_path(root, path) { return global.recovery_system_path(root, path); };
export function run(argv, opts) { return global.recovery_env.run(argv, opts); };
export function readfile(path) {
	if (path == '/run/state.json') {
		let state = global.recovery_env.service_state();
		return state == null ? null : sprintf('%.J', state);
	}
	return global.recovery_env.fs.readfile(path);
};
export function stat(path) { return global.recovery_env.fs.stat(path); };
export function error() { return global.recovery_env.fs.error(); };
export function cursor(path) { return global.recovery_env.uci.cursor(path); };
export function load(cursor) { return global.recovery_env.config.load(cursor); };
export function event(...args) { return global.recovery_env.log.event(...args); };
