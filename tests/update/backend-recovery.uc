'use strict';

import * as fs from 'fs';
import * as sys from 'aetherproxy.sys';
import * as production_constants from 'aetherproxy.const';
import * as production_update from 'aetherproxy.update';
import * as recovery from 'aetherproxy.update_recovery';

assert(production_constants.UPDATE_RESTART_TIMEOUT_SECS == 90, 'unsafe init command timeout');

// Exercise the real transaction with deterministic network, clock and package database failures.
let source = fs.readfile(ARGV[0]);
let fixture_test = replace(fs.realpath(ARGV[0]), /aether-proxy\/src\/lib\/update\.uc$/, 'tests/update/instance-fixture-test.py');
assert(fixture_test != fs.realpath(ARGV[0]), 'cannot resolve fixture regression');
let fixture_result = sys.run([ 'python3', fixture_test ], { timeout: 10, quiet: true });
assert(fixture_result.code == 0, 'instance fixture monotonic regression: ' + fixture_result.stderr);
print(fixture_result.stdout);
for (let suite in [ 'luci', 'rpcd', 'job' ]) {
	let runner = replace(fixture_test, /tests\/update\/instance-fixture-test\.py$/, `tests/${suite}/run.sh`);
	let result = sys.run([ 'bash', runner ], { timeout: 180, quiet: true });
	assert(result.code == 0, suite + ' regression: ' + result.stdout + result.stderr);
	print('PASS complete ', suite, ' regression\n');
}
let start = index(source, 'function install_with_rollback(');
let end = index(source, '\n// UI packages follow');
let diagnostic = recovery.backend_diagnostic;
let hostile_diagnostic = diagnostic({ pid: {}, start: [], state: { state: { secret: 'SENSITIVE' }, version: { secret: 'SENSITIVE' }, last_probe: { ok: {} } }, rc: {} });
assert(hostile_diagnostic.state == null && hostile_diagnostic.version == null, 'nested state entered scalar diagnostics');
let dependencies = [ 'budget_ready', 'incomplete', 'installed_version', 'service_state',
	'download_asset', 'package_asset', 'discard_asset', 'install_package',
	'verify_package', 'verify_installed_version', 'activate_rollback', 'wait_for',
	'wait_limit', 'file_sha256', 'fs', 'log', 'C', 'backend_instance', 'backend_verify', 'backend_preserve', 'backend_healthy', 'backend_same', 'backend_diagnostic', 'version_newer', 'config', 'uci' ];
let factory = loadstring('(function(' + join(', ', dependencies) + ') { ' +
	substr(source, start, end - start) + ' return install_with_rollback; })')();
let hash = join('', map([1,2,3,4,5,6,7,8], () => 'abcdef01'));
let compare_start = index(source, 'function version_parts(');
let real_version_newer = loadstring(substr(source, compare_start,
	index(source, '\nfunction file_sha256(') - compare_start) + '\nreturn version_newer;')();
for (let pair in [ [ '1.3.6-r1', '1.3.5-1', true ], [ '1.3.5-r2', '1.3.5-1', true ],
	[ '1.3.5-r1', '1.3.5-1', false ], [ '1.3.4-r9', '1.3.5-1', false ], [ '1.3.6-r1', null, false ] ])
	assert(real_version_newer(pair[0], pair[1]) == pair[2], 'real forward version comparison');
let current = { url: 'backend.apk', size: 10, sha256: hash, version: '2' };
// Deliberately collide with the first cache candidate to test disjoint local filenames.
let prior = { url: 'backend.apk', size: 10, sha256: hash, version: '1' };
let cases = [ 'offline', 'success', 'prefetch-fails', 'no-space', 'budget', 'snapshot-budget', 'install-fails',
	'corrupt', 'hash-corrupt', 'missing', 'wrong-version', 'restart-fails', 'unhealthy', 'no-rollback', 'previous', 'collision', 'xray',
	'unchanged', 'unchanged-mismatch', 'unchanged-install-fails', 'recovered-before-rollback', 'recovery-protected', 'rollback-protected' ];
for (let pm in [ 'opkg', 'apk' ]) {
for (let scenario in cases) {
	let files = {}, downloads = [], installs = [], events = [], logs = [], budgets = 0, activated = false;
	let backend = scenario != 'xray';
	let forward = scenario == 'collision' ? { ...current, url: 'new-backend.apk' } : current;
	let env = {
		C: { PROG: 'aether-proxy', UPDATE_SERVICE_WAIT_SECS: 0 },
		version_newer: (a, b) => +a > +b,
		config: { load: () => ({ ok: true, snapshot: { main: { enabled: true } } }) },
		uci: { cursor: () => ({}) },
		budget_ready: () => { budgets++; return (scenario != 'budget' || budgets < 3) && (scenario != 'snapshot-budget' || budgets < 4); },
		incomplete: () => ({ ok: false, code: 'BRIDGE_INCOMPLETE' }),
		installed_version: () => ({ ok: true, version: length(installs) == 1 && scenario != 'unchanged-mismatch' ? '2' : '1' }),
		backend_preserve: () => scenario == 'recovered-before-rollback',
		backend_healthy: () => false,
		backend_same: () => true,
		backend_diagnostic: diagnostic,
		backend_instance: () => ({ known: true, pid: 100, start: '1', state: {
			state: scenario == 'unhealthy' ? 'error' : 'degraded', last_probe: { ok: false, at: 2 }, credentials: 'SENSITIVE' } }),
		backend_verify: (ctx, opts, before, admissible, target, permission) => {
			assert(!ctx.backend_actions, scenario + ': installation inherited an exhausted verification budget');
			ctx.backend_actions = 1;
			let authorized = length(installs) == 1 && scenario != 'previous' &&
				scenario != 'install-fails' && scenario != 'unchanged-install-fails' && scenario != 'unchanged-mismatch';
			assert((permission != null) == authorized, scenario + ': forward authorization escaped its transaction');
			assert(target == (length(installs) == 1 ? forward.version : scenario == 'previous' ? current.version : prior.version),
				scenario + ': transaction lost exact runtime target');
			if (length(installs) == 1) return { ok: scenario == 'success', after: {},
				preserve: index(scenario, 'unchanged') == 0 || scenario == 'recovery-protected',
				unchanged: index(scenario, 'unchanged') == 0,
				recovery_rc: scenario == 'recovery-protected' ? 124 : null };
			activated = true;
			return { ok: index([ 'restart-fails', 'unhealthy', 'rollback-protected' ], scenario) < 0,
				preserve: scenario == 'rollback-protected', unchanged: scenario == 'rollback-protected', after: {} };
		},
		service_state: () => ({ state: scenario == 'unhealthy' ? 'error' : 'running' }),
		package_asset: (m, n, a, p, previous) => previous ? (scenario == 'no-rollback' ? null : prior) : current,
		download_asset: (opts, urls, asset, name) => {
			// A backend failure must never need DNS after the first flash write.
			assert(!backend || !length(installs), scenario + ': network after install');
			push(downloads, name);
			if (length(downloads) == 2 && (scenario == 'prefetch-fails' || scenario == 'no-space'))
				return { ok: false, code: scenario == 'no-space' ? 'NO_SPACE' : 'UPDATE_VERIFY_FAILED' };
			let path = '/dl/' + name;
			assert(files[path] == null, scenario + ': filename collision');
			files[path] = { type: 'file', size: 10 };
			return { ok: true, path };
		},
		discard_asset: path => { if (path != null) delete files[path]; },
		install_package: (ctx, pm, path, previous) => {
			push(installs, { path, previous });
			if (length(installs) == 1) {
				for (let cached in keys(files)) {
					if (cached == path) continue;
					if (scenario == 'corrupt') files[cached].size = 9;
					if (scenario == 'missing') delete files[cached];
				}
			}
			return { ok: scenario != 'install-fails' && scenario != 'unchanged-install-fails', code: scenario == 'unchanged-install-fails' ? 7 : 0, detail: 'install failed' };
		},
		verify_package: () => scenario == 'success',
		verify_installed_version: () => scenario != 'wrong-version',
		activate_rollback: () => { activated = true; return scenario != 'restart-fails'; },
		wait_for: (ctx, timeout, predicate) => predicate(),
		wait_limit: timeout => timeout,
		file_sha256: () => scenario == 'hash-corrupt' ? 'bad-hash' : hash,
		fs: { stat: path => files[path], unlink: path => { delete files[path]; return true; } },
		log: { event: (level, code, args) => { push(events, code); push(logs, { code, args }); } }
	};
	let result = factory(...map(dependencies, name => env[name]))({}, { download_dir: '/dl' }, { urls: [], manifest: {} },
		backend ? 'aether-proxy' : 'aether-xray', 'x86_64', pm, forward, scenario == 'previous');
	assert(!length(keys(files)), scenario + ': leaked cache or forward package');
	if (index([ 'prefetch-fails', 'no-space', 'budget', 'snapshot-budget' ], scenario) >= 0)
		assert(!length(installs), scenario + ': wrote package despite failed preflight');
	else if (scenario == 'recovered-before-rollback' || scenario == 'recovery-protected' || index(scenario, 'unchanged') == 0 || index([ 'success', 'install-fails', 'corrupt', 'hash-corrupt', 'missing', 'no-rollback' ], scenario) >= 0)
		assert(length(installs) == 1, scenario + ': unexpected recovery write');
	else
		assert(length(installs) == 2 && installs[1].previous, scenario + ': recovery missing');
	if (scenario == 'wrong-version')
		assert(!activated && index(events, 'UPDATE_ROLLED_BACK') < 0, 'wrong installed version reported restored');
	if (scenario == 'restart-fails' || scenario == 'unhealthy')
		assert(result.value.rolled_back && index(result.value.detail, 'service recovery failed') >= 0,
			'package rollback must distinguish service failure');
	if (scenario == 'offline' || scenario == 'previous' || scenario == 'collision')
		assert(result.value.rolled_back && length(downloads) == 2, scenario + ': offline rollback failed');
	if (scenario == 'success') assert(result.ok, 'forward success failed');
	if (scenario == 'no-rollback') assert(length(downloads) == 1, 'no rollback changed download policy');
	if (index(scenario, 'unchanged') == 0)
		assert(result.code == 'UPDATE_VERIFY_FAILED' && index(result.detail, 'INSTANCE_UNCHANGED:') == 0 &&
			!result.value.rolled_back && !activated, scenario + ': healthy old instance recovery was not suppressed');
	if (index([ 'recovered-before-rollback', 'recovery-protected', 'rollback-protected' ], scenario) >= 0)
		assert(index(result.detail, 'INSTANCE_UNCONFIRMED:') == 0, 'intervened/uncertain result mislabeled unchanged');
	assert(index(sprintf('%.J', { result, logs }), 'SENSITIVE') < 0, 'state leaked into diagnostics');
	for (let event in logs)
		if (event.code == 'UPDATE_INSTALLED')
			assert(join(',', sort(keys(event.args))) == 'package,version', 'UPDATE_INSTALLED contract changed');
	print('PASS backend recovery: ', pm, ' ', scenario, '\n');
}
}

// Import the complete real module with fixture I/O; no policy source slicing.
let recovery_path = replace(fs.realpath(ARGV[0]), /update\.uc$/, 'update_recovery.uc');
let deps_path = replace(fixture_test, /instance-fixture-test\.py$/, 'recovery-mocks/*.uc');
global.recovery_constants = production_constants;
global.recovery_system_path = sys.system_path;
let policy_module = loadstring('import * as policy from ' + sprintf('%J', recovery_path) + '; return policy;',
	{ module_search_path: [ deps_path ] })();
function policy_factory(env) {
	global.recovery_env = env;
	let scope = {
		clock: () => [ env.monotonic_seconds(), 0 ],
		getenv: name => name == production_constants.UPDATE_TEST_WAIT_ENV ? '8' :
			name == production_constants.UPDATE_TEST_POLL_ENV ? '1' : null
	};
	return {
		observe: (ctx, prior) => call(policy_module.backend_instance, null, scope, ctx, prior),
		verify: (ctx, opts, before, admissible, target, permission) => call(policy_module.backend_verify, null, scope, ctx, opts, before, admissible, target, permission)
	};
}
// T16.178 RPC/ACL forwarding contract: validate the new kind, preserve existing write authorization.
let rpc_path = replace(fixture_test, /tests\/update\/instance-fixture-test\.py$/, 'luci-app-aether-proxy/root/usr/share/rpcd/ucode/aetherproxy.uc');
let rpc_source = fs.readfile(rpc_path);
let argv_start = index(rpc_source, 'function job_argv(');
let rpc_argv = loadstring('(function(C, schema) {' + substr(rpc_source, argv_start,
	index(rpc_source, '\n// `args` values') - argv_start) + 'return job_argv;})')()(production_constants, {});
assert(join(' ', rpc_argv('update_activate', [ '2.0.0-r3', '100', '1000' ])) ==
	'job start update activate 2.0.0-r3 100 1000', 'activation RPC did not forward exact argv');
for (let args in [ [], [ '2.0.0-r3', '100' ], [ '--previous', '100', '1000' ],
	[ '2.0.0-r3', '-1', '1000' ], [ '2.0.0-r3', '100', '../x' ], [ '2.0.0-r3', '100', '1000', '--sys-root' ] ])
	assert(rpc_argv('update_activate', args) == null, 'unsafe activation RPC args accepted');
let acl = json(fs.readfile(replace(rpc_path, /ucode\/aetherproxy\.uc$/, 'acl.d/luci-app-aether-proxy.json')))['luci-app-aether-proxy'];
assert(index(acl.read.ubus.aetherproxy, 'update_diagnostic') >= 0 &&
	index(acl.read.ubus.aetherproxy, 'job_start') < 0 && index(acl.write.ubus.aetherproxy, 'job_start') >= 0,
	'activation bypassed existing write authorization');
let cmd_source = fs.readfile(replace(rpc_path, /luci-app-aether-proxy\/root\/usr\/share\/rpcd\/ucode\/aetherproxy\.uc$/,
	'aether-proxy/src/lib/cmd/update.uc'));
cmd_source = replace(cmd_source, "import * as update from 'aetherproxy.update';",
	"const update = { backend_status: () => ({ ok: true, state: 'unknown' }), " +
	"backend_activate: (opts, version, pid, start) => ({ ok: false, code: 'ACTIVATION_REFUSED', exit: 1, version, pid, start }) };");
cmd_source = replace(cmd_source, "import * as pipeline from 'aetherproxy.pipeline';",
	"const pipeline = { finish: (opts, result, exit) => ({ opts, result, exit }) };");
let cmd = loadstring(replace(cmd_source, /export function run\(/, 'function run(') + '\nreturn run;')();
let activated = cmd([ 'activate', '2.0.0-r3', '100', '1000', '--json' ]);
assert(activated.exit == 1 && activated.opts.json && activated.result.code == 'ACTIVATION_REFUSED' &&
	activated.result.version == '2.0.0-r3' && activated.result.pid == '100' && activated.result.start == '1000',
	'actual update command lost activation arguments/result');
assert(cmd([ 'diagnostic', '--json' ]).result.state == 'unknown', 'diagnostic CLI dispatch');
print('PASS backend activation RPC/ACL/CLI contract\n');

// T16.178: real activation entry + complete recovery policy, no package installation.
let activation_names = [ 'package_manager', 'installed_version', 'read_object', 'config', 'uci', 'C',
	'backend_instance', 'backend_healthy', 'backend_runtime_version', 'runtime_version_key',
	'backend_verify', 'backend_same', 'sys', 'fs', 'system_path', 'fs_error' ];
let activation_factory = loadstring('(function(' + join(', ', activation_names) + ') { ' +
	replace(substr(source, index(source, 'function activation_context('),
		index(source, 'function version_parts(') - index(source, 'function activation_context(')), /export /g, '') +
	' return { status: backend_status, activate: backend_activate }; })')();
for (let scenario in [ 'ok', 'timeout', 'wrong-version', 'legacy-new', 'legacy-old', 'unbound', 'same',
	'disabled', 'manual', 'unknown', 'unhealthy', 'stale-request', 'stale-installed', 'receipt-fails', 'receipt-corrupt',
	'window-unhealthy', 'window-disabled', 'window-manual', 'window-switch', 'window-installed', 'final-switch', 'busy' ]) {
	let now = 0, actions = [], receipt = null, pid = 100, ticks = '1000', lock_closed = false;
	let installed = scenario == 'same' ? '1.0.0-1' : '2.0.0-r3';
	let state = { state: 'running', version: '1.0.0-1', daemon_pid: pid, daemon_start: ticks,
		started_at: 10, last_probe: { ok: true, at: 11 }, secret: 'SENSITIVE' };
	if (scenario == 'legacy-old') delete state.version;
	if (scenario == 'unbound') state.daemon_start = 'stale';
	if (scenario == 'unhealthy') state.last_probe.ok = false;
	let env = {
		monotonic_seconds: () => now,
		service_state: () => state,
		uci: { cursor: () => ({}) },
		config: { load: () => ({ ok: true, snapshot: { main: { enabled: scenario != 'disabled' &&
			!(scenario == 'window-disabled' && now >= 1) } } }) },
		log: { event: () => {} },
		fs: { error: () => 'No such file or directory',
			stat: path => index(path, 'stopped-by-user') >= 0 && (scenario == 'manual' || scenario == 'window-manual' && now >= 1) ? {} : null,
			readfile: path => index(path, '/stat') >= 0 ? `${pid} (daemon) S ` + join(' ', map([1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18], () => '0')) + ' ' + ticks :
				index(path, '/cmdline') >= 0 ? production_constants.PROG_EXEC + '\x00daemon\x00' : null },
		run: argv => {
			if (argv[0] == 'sleep') {
				now += +argv[1];
				if (now >= 1) {
					if (scenario == 'window-unhealthy') state = { ...state, last_probe: { ok: false, at: 12 } };
					if (scenario == 'window-installed') installed = '3.0.0-r1';
					if (scenario == 'window-switch') { pid = 200; ticks = '2000'; }
				}
				return { code: 0 };
			}
			if (argv[2] == 'service') return scenario == 'unknown' ? { code: 1 } : { code: 0, stdout: sprintf('%.J', {
				'aether-proxy': { instances: { 'aether-proxy': { running: true, pid, command: [production_constants.PROG_EXEC, 'daemon'] } } } }) };
			push(actions, argv[1]);
			assert(now >= 2, scenario + ': skipped stability window');
			if (scenario == 'timeout') return { code: 124 };
			pid = 200; ticks = '2000';
			state = { state: 'running', version: scenario == 'wrong-version' ? '1.0.0-1' : '2.0.0-3',
				daemon_pid: pid, daemon_start: ticks, started_at: 20, last_probe: { ok: true, at: 21 } };
			if (scenario == 'legacy-new') delete state.version;
			return { code: 0 };
		}
	};
	let policy = policy_factory(env);
	let reads = 0;
	let dependencies = {
		package_manager: () => ({ path: 'opkg', name: 'opkg' }),
		installed_version: () => {
			if (scenario == 'final-switch' && ++reads >= 5) { pid = 200; ticks = '2000'; }
			return { ok: true, version: installed };
		},
		read_object: () => scenario == 'receipt-corrupt' ? {} : receipt,
		config: env.config, uci: env.uci, C: { ...production_constants, VERSION: '2.0.0-3' },
		backend_instance: policy.observe, backend_verify: policy.verify,
		backend_healthy: recovery.backend_healthy, backend_same: recovery.backend_same,
		backend_runtime_version: recovery.backend_runtime_version, runtime_version_key: recovery.runtime_version_key,
		sys: { mkdir_p: () => true, lock: () => scenario == 'busy' ? null : { close: () => { lock_closed = true; } },
			write_atomic: (path, value) => { if (scenario == 'receipt-fails') return false; receipt = json(value); return true; } },
		fs: env.fs, fs_error: env.fs.error, system_path: sys.system_path
	};
	let entry = activation_factory(...map(activation_names, name => dependencies[name]));
	let opts = { run_dir: '/run' };
	let diagnostic = entry.status(opts);
	assert(index(sprintf('%J', diagnostic), 'SENSITIVE') < 0, 'activation leaked state');
	assert(!length(filter(keys(diagnostic), key => index([ 'ok', 'installed', 'runtime', 'pid', 'start', 'healthy', 'enabled', 'state', 'can_activate' ], key) < 0)), 'diagnostic whitelist');
	let result = entry.activate(opts, scenario == 'stale-installed' ? '9.0.0-1' : '2.0.0-r3', scenario == 'stale-request' ? '999' : '100', '1000');
	let dispatched = index([ 'ok', 'timeout', 'wrong-version', 'legacy-new' ], scenario) >= 0;
	assert(length(actions) == (dispatched ? 1 : 0), scenario + ': explicit restart count');
	assert(result.ok == (scenario == 'ok'), scenario + ': false activation success');
	assert(result.action == (dispatched ? 'restart' : 'none'), scenario + ': incorrect action result');
	assert(scenario == 'busy' || lock_closed, 'activation lock leaked');
	if (scenario == 'timeout') {
		assert(!entry.status(opts).can_activate, 'failed attempt offered again');
		entry.activate(opts, '2.0.0-r3', '100', '1000');
		assert(length(actions) == 1, 'replayed activation restarted twice');
	}
	print('PASS backend explicit activation: ', scenario, '\n');
}

let integration_checks = [];
for (let scenario in [ 'handoff', 'stop-timeout', 'stop-cancelled', 'hook', 'healthy-degraded', 'unchanged', 'wrong-version-healthy', 'install-failed-healthy',
	'unknown', 'old-unhealthy', 'old-recovery-failed', 'absent', 'delayed', 'starting', 'new-failed', 'recovery-failed',
	'stopped', 'stopped-check-fails', 'disabled', 'manual-stop', 'invalid-config', 'pid-reused', 'stale-state',
	'missing-probe', 'new-missing-probe', 'missing-state', 'unregistered',
	'unregistered-handoff', 'unregistered-stopping', 'unregistered-reregister', 'unregistered-inadmissible', 'unregistered-unhealthy', 'unregistered-disabled',
	'unregistered-degraded-handoff', 'unregistered-degraded-timeout', 'unregistered-degraded-inadmissible',
	'wrong-command', 'zombie', 'pid-race', 'hook-stopmark', 'absent-stopmark',
	'probe-before-start', 'recovery-timeout-old', 'malformed-list', 'malformed-service', 'malformed-instance', 'recovery-survivor', 'new-wrong-version',
	'runtime-match', 'runtime-opkg', 'runtime-apk', 'runtime-release-mismatch', 'runtime-mismatch', 'runtime-empty', 'runtime-blank', 'runtime-object', 'runtime-null',
	'runtime-unbound', 'runtime-stale-pid', 'runtime-stale-start', 'runtime-pid-object', 'runtime-start-int', 'runtime-unchanged', 'runtime-not-running',
	'runtime-legacy', 'runtime-recovery-match', 'runtime-recovery-mismatch',
	'controlled-ok', 'controlled-timeout', 'controlled-wrong-version', 'controlled-switch', 'controlled-stopping',
	'controlled-unregistered', 'controlled-manual', 'controlled-disabled', 'controlled-budget', 'controlled-shared', 'controlled-final-race',
	'controlled-stop-late', 'controlled-unregister-late', 'controlled-final-stop', 'controlled-final-unregister',
	'controlled-final-stop-timeout', 'controlled-final-unregister-timeout', 'controlled-final-manual', 'controlled-final-disabled',
	'controlled-not-running', 'controlled-manual-unhealthy', 'controlled-disabled-unhealthy' ]) {
	let now = 0, actions = [], reads = [], samples = 0, final_samples = 0;
	let controlled = index(scenario, 'controlled-') == 0;
	let old = { state: index(scenario, 'unregistered-degraded-') == 0 ? 'degraded' : 'running',
		started_at: 10, last_probe: { ok: true, at: 11 } };
	let state = old, pid = 100, ticks = '1000', switched = false;
	let uncertain = index([ 'unknown', 'wrong-command', 'zombie', 'pid-race', 'malformed-list', 'malformed-service', 'malformed-instance' ], scenario) >= 0;
	if (scenario == 'stopped' || scenario == 'stopped-check-fails') state = { state: 'stopped' };
	if (scenario == 'old-unhealthy') state = { ...old, state: 'error', last_probe: { ok: false, at: 12 } };
	let constants = { PROG: 'aether-proxy', PROG_EXEC: '/usr/bin/aether-proxy', PROC_DIR: '/proc',
		UPDATE_SERVICE_NAME: 'aether-proxy', UPDATE_INIT: '/etc/init.d/aether-proxy',
		UPDATE_RESTART_TIMEOUT_SECS: production_constants.UPDATE_RESTART_TIMEOUT_SECS, UPDATE_SERVICE_WAIT_SECS: 8, STOPPED_BY_USER_FILE: 'stopped-by-user' };
	let make_new = healthy => {
		let restored = index(scenario, 'rollback-') == 0 && length(actions) >= 2;
		pid = restored ? 300 : scenario == 'pid-reused' ? 100 : 200;
		ticks = restored ? '3000' : '2000';
		state = { state: healthy ? 'running' : 'starting', started_at: restored ? 30 : 20,
			last_probe: { ok: healthy, at: restored ? 31 : 21 } };
		if (controlled) {
			state.version = restored || scenario == 'controlled-wrong-version' ? '1.0.0-3' : '2.0.0-r3';
			state.daemon_pid = pid;
			state.daemon_start = ticks;
		}
		if (index(scenario, 'runtime-') == 0 && scenario != 'runtime-legacy') {
			state.version = index(scenario, 'mismatch') >= 0 ? '1.0.0-3' : '2.0.0-3';
			if (scenario == 'runtime-release-mismatch') state.version = '2.0.0-2';
			if (scenario == 'runtime-apk') state.version = '2.0.0-r3';
			state.daemon_pid = pid;
			state.daemon_start = ticks;
			if (scenario == 'runtime-empty') state.version = '';
			if (scenario == 'runtime-blank') state.version = '  ';
			if (scenario == 'runtime-object') state.version = {};
			if (scenario == 'runtime-null') state.version = null;
			if (scenario == 'runtime-unbound') delete state.daemon_pid;
			if (scenario == 'runtime-stale-pid') state.daemon_pid = 100;
			if (scenario == 'runtime-stale-start') state.daemon_start = '1000';
			if (scenario == 'runtime-pid-object') state.daemon_pid = {};
			if (scenario == 'runtime-start-int') state.daemon_start = 2000;
		}
	};
	let env = {
		C: constants, log: { event: () => {} },
		monotonic_seconds: () => now, wait_limit: v => v, poll_seconds: () => 1,
		system_path: (root, path) => root + path,
		service_state: () => state,
		config: { load: () => ({ ok: scenario != 'invalid-config', snapshot: { main: { enabled: scenario != 'disabled' && scenario != 'unregistered-disabled' && !(index([ 'controlled-disabled', 'controlled-disabled-unhealthy' ], scenario) >= 0 && now >= 1) && !(scenario == 'controlled-final-disabled' && final_samples >= 2) } } }) },
		uci: { cursor: () => ({}) },
		fs: {
			stat: () => scenario == 'manual-stop' || index([ 'controlled-manual', 'controlled-manual-unhealthy' ], scenario) >= 0 && now >= 1 || scenario == 'controlled-final-manual' && final_samples >= 2 || switched && index([ 'hook-stopmark', 'absent-stopmark' ], scenario) >= 0 ? { type: 'file' } : null,
			error: () => 'No such file or directory',
			readfile: path => {
				push(reads, path);
				if (pid != 100 && path == '/fixture/proc/100/stat') {
					if (scenario == 'recovery-survivor') return '100 (old) S ' + join(' ', map([1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18], () => '0')) + ' 1000';
					return null;
				}
				assert(index(path, '/fixture/proc/' + pid + '/') == 0, 'non-targeted proc read: ' + path);
				if (index(path, 'cmdline') >= 0)
					return join(sprintf('%c', 0), [ '/usr/bin/ucode', scenario == 'wrong-command' && switched ? '/other' : constants.PROG_EXEC, 'daemon', '' ]);
				samples++;
				return pid + ' (a tricky ) daemon) ' + join(' ', [ scenario == 'zombie' && switched ? 'Z' : 'S',
					...map([1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18], () => '0'),
					scenario == 'pid-race' && switched && samples % 2 == 0 ? '9999' : ticks ]) + '\n';
			}
		},
		run: (argv, opts) => {
			if (argv[0] == 'sleep') {
				now += +argv[1];
				if (scenario == 'controlled-switch' && now >= 1) make_new(true);
				if (index([ 'controlled-manual-unhealthy', 'controlled-disabled-unhealthy' ], scenario) >= 0 && now >= 1)
					state = { ...old, state: 'error', last_probe: { ok: false, at: 12 } };
				if ((scenario == 'controlled-stopping' || scenario == 'controlled-stop-late') && now >= 1) state = { ...old, state: 'stopping' };
				if (index([ 'controlled-stop-late', 'controlled-unregister-late', 'controlled-final-stop', 'controlled-final-unregister' ], scenario) >= 0 && now >= 4)
					make_new(now >= 6);
				if (scenario == 'handoff') {
					if (now == 2) state = { state: 'stopped' };
					if (now == 3) pid = null;
					if (now >= 5) make_new(now >= 7);
				}
				if (scenario == 'stop-cancelled' && now >= 2) state = old;
				if (scenario == 'unregistered-stopping' && now == 1) state = { ...old, state: 'stopping' };
				if (index([ 'unregistered-handoff', 'unregistered-stopping', 'unregistered-degraded-handoff' ], scenario) >= 0 && now >= 2) make_new(true);
				if (index([ 'delayed', 'starting', 'hook-stopmark' ], scenario) >= 0) make_new(true);
				return { code: 0 };
			}
			if (argv[2] == 'service') {
				if (now >= 2 && index(scenario, 'controlled-final-') == 0) {
					final_samples++;
					if (final_samples >= 2) {
						if (scenario == 'controlled-final-race') make_new(true);
						if ((scenario == 'controlled-final-stop' && now < 4) || scenario == 'controlled-final-stop-timeout') state = { ...old, state: 'stopping' };
					}
				}
				let request = json(argv[4]);
				assert(request.name == 'aether-proxy' && request.verbose == true, 'procd list request');
				if (switched && scenario == 'malformed-list') return { code: 0, stdout: '[]' };
				if (switched && scenario == 'malformed-service') return { code: 0, stdout: '{"aether-proxy":{}}' };
				if (switched && scenario == 'malformed-instance') return { code: 0, stdout: '{"aether-proxy":{"instances":{"aether-proxy":[]}}}' };
				if (scenario == 'unknown' && switched) return { code: 7 };
				return { code: 0, stdout: sprintf('%.J', { 'aether-proxy': { instances: {
					'aether-proxy': pid == null || scenario == 'controlled-unregistered' && now >= 1 ||
						scenario == 'controlled-unregister-late' && now >= 1 && now < 4 ||
						(scenario == 'controlled-final-unregister' && now < 4 || scenario == 'controlled-final-unregister-timeout') && final_samples >= 2 || index(scenario, 'unregistered') == 0 && switched &&
						(index([ 'unregistered-handoff', 'unregistered-stopping', 'unregistered-reregister', 'unregistered-degraded-handoff' ], scenario) < 0 || now < 2) ? { running: false } : {
						running: !(scenario == 'controlled-not-running' && switched || scenario == 'runtime-not-running' && pid == 200), pid, command: [ constants.PROG_EXEC, 'daemon' ] }
				} } }) };
			}
			push(actions, argv[1]);
			if (argv[1] == 'check') return { code: scenario == 'stopped-check-fails' ? 1 : 0 };
			assert(argv[0] == '/fixture/etc/init.d/aether-proxy' && opts.timeout == 90,
				'controlled recovery lost its init path or safe timeout');
			if (scenario == 'recovery-timeout-old' || scenario == 'controlled-timeout') {
				state = old;
				return { code: 124 };
			}
			if (scenario == 'recovery-survivor') return { code: 124 };
			if (scenario == 'old-recovery-failed' || scenario == 'recovery-failed') return { code: 7 };
			make_new(index(scenario, 'rollback-') != 0 || length(actions) >= 2);
			return { code: 0 };
		}
	};
	let policy = policy_factory(env);
	let ctx = { root: '/fixture', run_dir: '/run' };
	if (scenario == 'controlled-shared') ctx.backend_actions = 1;
	let before = policy.observe(ctx);
	assert(before.known && before.pid == 100 && before.start == '1000', scenario + ': bad initial stat parsing');
	switched = true;
	if (index([ 'handoff', 'stop-timeout', 'stop-cancelled' ], scenario) >= 0)
		state = { ...old, state: 'stopping' };
	if (index([ 'hook', 'healthy-degraded', 'pid-reused', 'stale-state', 'starting', 'new-failed', 'recovery-failed', 'new-missing-probe', 'hook-stopmark', 'probe-before-start', 'recovery-survivor', 'new-wrong-version' ], scenario) >= 0) make_new(true);
	if (scenario == 'healthy-degraded') state.state = 'degraded';
	if (scenario == 'stale-state') state = old;
	if (scenario == 'missing-probe' || scenario == 'new-missing-probe') state = { state: 'running', started_at: 20 };
	if (scenario == 'missing-state') state = null;
	if (index([ 'starting', 'new-failed', 'recovery-failed', 'recovery-survivor' ], scenario) >= 0) state = { ...state, state: 'starting', last_probe: { ok: false, at: 21 } };
	if (scenario == 'probe-before-start') state.last_probe.at = 19;
	if (scenario == 'hook-stopmark') state.state = 'starting';
	if (scenario == 'old-recovery-failed' || scenario == 'old-unhealthy' || scenario == 'recovery-timeout-old') {
		// A genuinely unhealthy old instance, not an originally stopped service.
		before.state = old;
		state = { ...old, state: 'degraded', last_probe: { ok: false, at: 12 } };
	}
	if (index([ 'absent', 'delayed', 'disabled', 'manual-stop', 'absent-stopmark' ], scenario) >= 0) pid = null;
	if (scenario == 'unregistered-unhealthy') state = { ...old, last_probe: { ok: false, at: 12 } };
	let admissible = index([ 'wrong-version-healthy', 'install-failed-healthy', 'new-wrong-version', 'unregistered-inadmissible', 'unregistered-degraded-inadmissible' ], scenario) < 0;
	if (index(scenario, 'runtime-') == 0) {
		if (index(scenario, 'runtime-recovery-') == 0) pid = null;
		else if (scenario == 'runtime-unchanged') state = { ...old, version: '2.0.0-3', daemon_pid: pid, daemon_start: ticks };
		else make_new(true);
	}
	let result = policy.verify(ctx, {}, before, admissible,
		controlled ? '2.0.0-3' : index(scenario, 'runtime-') == 0 ? scenario == 'runtime-opkg' ? '2.0.0-3' : '2.0.0-r3' : null,
		controlled ? { ready: () => scenario != 'controlled-budget' || now < 1 } : null);
	if (controlled) {
		let dispatched = index([ 'controlled-ok', 'controlled-timeout', 'controlled-wrong-version' ], scenario) >= 0;
		assert(length(actions) == (dispatched ? 1 : 0), scenario + ': unsafe restart count');
		if (dispatched) assert(now >= 2 && actions[0] == 'restart', scenario + ': skipped full stability window');
		assert(result.ok == (index([ 'controlled-ok', 'controlled-switch', 'controlled-final-race', 'controlled-stop-late', 'controlled-unregister-late', 'controlled-final-stop', 'controlled-final-unregister' ], scenario) >= 0), scenario + ': incorrect verification');
		if (scenario == 'controlled-timeout') assert(result.preserve && !result.unchanged && result.recovery_rc == 124,
			'timed-out action mislabeled untouched');
		if (index([ 'controlled-stopping', 'controlled-unregistered', 'controlled-final-stop-timeout', 'controlled-final-unregister-timeout' ], scenario) >= 0)
			assert(now == 8, scenario + ': did not observe the remaining handoff budget');
		if (index([ 'controlled-stop-late', 'controlled-unregister-late', 'controlled-final-stop', 'controlled-final-unregister' ], scenario) >= 0)
			assert(now == 6, scenario + ': missed delayed fresh health');
		if (dispatched) {
			assert(now <= 8, scenario + ': exceeded first observation budget');
			let again = policy.verify(ctx, {}, before, true, '2.0.0-3', { ready: () => true });
			assert(length(actions) == 1, scenario + ': recovery replenished shared action budget');
		}
	}
	else if (index(scenario, 'runtime-') == 0) {
		let success = index([ 'runtime-match', 'runtime-opkg', 'runtime-apk', 'runtime-legacy', 'runtime-recovery-match' ], scenario) >= 0;
		assert(result.ok == success, scenario + ': running version verification bypassed');
		let recovering = index(scenario, 'runtime-recovery-') == 0;
		assert(length(actions) == (recovering ? 1 : 0), scenario + ': changed activation policy');
		if (!success) assert(result.preserve, scenario + ': disturbed healthy mismatching daemon');
	}
	else if (index(scenario, 'unregistered') == 0) {
		let fresh = index([ 'unregistered-handoff', 'unregistered-stopping', 'unregistered-degraded-handoff' ], scenario) >= 0;
		assert(!length(actions), scenario + ': intervened during unregistered handoff');
		assert(result.ok == fresh && result.preserve == (fresh ? null : true), scenario + ': incorrect handoff result');
		assert(result.unchanged == (fresh ? null : scenario == 'unregistered-reregister'), scenario + ': unregistered identity mislabeled unchanged');
		assert(now == (index([ 'unregistered-inadmissible', 'unregistered-degraded-inadmissible' ], scenario) >= 0 ? 0 : fresh || scenario == 'unregistered-reregister' ? 2 : 8), scenario + ': incorrect observation window');
	}
	else if (scenario == 'stop-timeout' || scenario == 'stop-cancelled') {
		assert(result.preserve && !result.ok && !length(actions), scenario + ': intervened during stop');
		assert(now == (scenario == 'stop-timeout' ? 8 : 2) && result.unchanged == (scenario == 'stop-cancelled'), scenario + ': incorrect final sample');
	}
	else if (index([ 'unchanged', 'wrong-version-healthy', 'install-failed-healthy', 'stale-state', 'missing-probe', 'new-missing-probe', 'missing-state', 'probe-before-start', 'new-wrong-version' ], scenario) >= 0 || uncertain) {
		assert(result.preserve && !result.ok && !length(actions), scenario + ': disturbed healthy/uncertain instance');
		let confirmed = index([ 'unchanged', 'wrong-version-healthy', 'install-failed-healthy' ], scenario) >= 0;
		assert(result.unchanged == confirmed, scenario + ': uncertain identity mislabeled unchanged');
	}
	else if (scenario == 'invalid-config') assert(!result.ok && !length(actions), 'invalid config activated');
	else if (scenario == 'recovery-survivor') assert(result.preserve && !result.unchanged && !result.ok &&
		result.after.pid == 200 && length(actions) == 1, 'timeout missed surviving old PID behind a new registration');
	else if (scenario == 'recovery-timeout-old') assert(result.preserve && !result.unchanged && !result.ok &&
		result.after.pid == 100 && length(actions) == 1, 'timeout did not protect resampled healthy old daemon');
	else if (scenario == 'old-recovery-failed') assert(!result.ok && !result.preserve && length(actions) == 1 && actions[0] == 'restart', 'confirmed unhealthy old daemon blocked rollback');
	else if (scenario == 'recovery-failed') assert(!result.ok && length(actions) == 1, 'failed recovery retried');
	else if (scenario == 'stopped-check-fails') assert(!result.ok && length(actions) == 1 && actions[0] == 'check', 'invalid stopped config activated');
	else {
		assert(result.ok, scenario + ': expected verification success');
		if (index([ 'old-unhealthy', 'new-failed' ], scenario) >= 0)
			assert(length(actions) == 1 && actions[0] == 'restart', scenario + ': controlled restart count');
		else if (scenario == 'absent' || scenario == 'absent-stopmark') assert(length(actions) == 1 && actions[0] == 'start', 'absent did not start once');
		else if (scenario == 'stopped' || scenario == 'disabled' || scenario == 'manual-stop') assert(length(actions) == 1 && actions[0] == 'check', 'stopped/disabled activated');
		else assert(!length(actions), scenario + ': redundant activation');
	}
	if (scenario == 'controlled-ok') push(integration_checks, (bridge_env, bridge_factory, bridge_names) => {
		for (let pm in [ 'opkg', 'apk' ]) {
		for (let entry in [ 'aether-proxy', 'luci-app-aether-proxy', 'bridge' ]) {
		for (let outcome in [ 'controlled-ok', 'hook', 'controlled-timeout', 'controlled-wrong-version',
			'controlled-switch', 'controlled-stopping', 'controlled-unregistered', 'controlled-manual',
			'controlled-disabled', 'controlled-budget', 'controlled-final-race', 'install-failed', 'target-mismatch',
			'controlled-stop-late', 'controlled-unregister-late', 'controlled-final-stop', 'controlled-final-unregister',
			'controlled-final-stop-timeout', 'controlled-final-unregister-timeout', 'controlled-final-manual', 'controlled-final-disabled',
			'rollback-recovery', 'rollback-healthy', 'controlled-manual-unhealthy', 'controlled-disabled-unhealthy',
			'same-version', 'downgrade', 'unknown-version' ]) {
			let nonforward = index([ 'same-version', 'downgrade', 'unknown-version' ], outcome) >= 0;
			if (nonforward && entry == 'bridge') continue;
			scenario = outcome;
			now = 0; actions = []; pid = 100; ticks = '1000'; state = old; final_samples = 0;
			let io = policy_factory(env), files = {}, writes = 0, companions = 0;
			let transaction_ctx = { root: '/fixture', run_dir: '/run', download_dir: '/dl' };
			let target = { ...current, version: '2.0.0-r3' }, previous = { ...prior, version: '1.0.0-3' };
			let origin = outcome == 'same-version' ? target.version : outcome == 'downgrade' ? '3.0.0-r1' :
				outcome == 'unknown-version' ? null : previous.version;
			let installed_version = () => ({ ok: true, version: !writes ? origin : writes == 1 && outcome != 'target-mismatch' ? target.version : previous.version });
			let transaction_env = {
				C: production_constants, config: env.config, uci: env.uci,
				version_newer: real_version_newer,
				budget_ready: () => outcome != 'controlled-budget' || now < 1,
				incomplete: () => die('unexpected admission failure'), installed_version,
				service_state: () => state, backend_instance: io.observe, backend_verify: io.verify,
				backend_same: recovery.backend_same, backend_preserve: recovery.backend_preserve,
				backend_healthy: recovery.backend_healthy, backend_diagnostic: diagnostic,
				package_asset: (m, n, a, p, prev) => prev ? previous : target,
				download_asset: (opts, urls, asset, name) => {
					files['/dl/' + name] = { type: 'file', size: asset.size };
					return { ok: true, path: '/dl/' + name };
				},
				discard_asset: path => { if (path != null) delete files[path]; },
				verify_installed_version: (ctx, pm, name, version) => installed_version().version == version,
				install_package: () => {
					writes++;
					if (index(outcome, 'rollback-') == 0) {
						state = { ...state, state: 'error', last_probe: { ok: false, at: writes == 1 ? 12 : 22 } };
						if (writes == 2 && outcome == 'rollback-healthy') state = { ...state, state: 'running', last_probe: { ok: true, at: 23 } };
					}
					if (outcome == 'hook') make_new(true);
					return { ok: outcome != 'install-failed', code: outcome == 'install-failed' ? 7 : 0 };
				},
				file_sha256: () => hash,
				fs: { stat: path => files[path], unlink: path => { delete files[path]; return true; } },
				log: { event: () => {} }
			};
			let transaction = factory(...map(dependencies, key => transaction_env[key]));
			let together_factory = loadstring('(function(C, installed_version, version_newer, install_with_rollback, update_companion, log) {' +
				substr(source, index(source, 'function update_together('), index(source, '\n// Only an exact, validated bridge terminal') - index(source, 'function update_together(')) +
				' return update_together; })')();
			let together = together_factory(production_constants, installed_version, transaction_env.version_newer, transaction,
				() => { companions++; return { status: 'installed' }; }, transaction_env.log);
			let hop = entry == 'bridge';
			let selected_env = { ...bridge_env, C: production_constants, installed_version,
				platform: () => ({ ok: true, arch: 'all', pm }),
				bridge_plan: () => ({ ok: true, active: true, remaining: 1, next: { version: target.version, asset: target } }),
				package_asset: transaction_env.package_asset,
				install_target: (opts, selected, plat, version, install) => install(),
				update_together: together, install_with_rollback: transaction };
			let entrypoint = bridge_factory(...map(bridge_names, key => selected_env[key]));
			let result = entrypoint({}, hop ? 'luci-app-aether-proxy' : entry, false,
				{ ok: true, ctx: transaction_ctx, urls: [], manifest: {
					...(hop ? { compatibility: {} } : {}), packages: { 'aether-proxy': { current: target, previous } } } });
			let success = nonforward || index([ 'controlled-ok', 'hook', 'controlled-switch', 'controlled-final-race', 'controlled-stop-late',
				'controlled-unregister-late', 'controlled-final-stop', 'controlled-final-unregister' ], outcome) >= 0;
			let rollback_case = index(outcome, 'rollback-') == 0;
			assert(result.ok == success && writes == (nonforward ? 0 : rollback_case ? 2 : 1), pm + '/' + entry + '/' + outcome + ': transaction result');
			assert(length(actions) == (outcome == 'rollback-recovery' ? 2 : outcome == 'rollback-healthy' ||
				index([ 'controlled-ok', 'controlled-timeout', 'controlled-wrong-version' ], outcome) >= 0 ? 1 : 0),
				pm + '/' + entry + '/' + outcome + ': unexpected init action');
			assert(companions == (success ? 2 : 0) && !length(keys(files)), 'companions/cache escaped backend decision');
			if (outcome == 'controlled-timeout') assert(index(result.detail, 'INSTANCE_UNCONFIRMED:') == 0, 'timeout called untouched');
			if (rollback_case) {
				assert(result.value.rolled_back, outcome + ': old package was not restored');
				assert((index(result.detail, 'service recovery failed') < 0) == (outcome == 'rollback-recovery'),
					outcome + ': independent rollback recovery result');
			}
			print('PASS backend integrated: ', pm, ' ', entry, ' ', outcome, '\n');
		}
		}
		}
	});
	assert(now <= (controlled ? 16 : 8), scenario + ': exceeded observation budget');
	print('PASS backend instance: ', scenario, '\n');
}

// An unregistered PID is only evidence about the old identity, never a trusted replacement.
for (let scenario in [ 'same', 'zombie', 'dead', 'missing', 'reused', 'malformed', 'bad-start', 'short-stat', 'permission' ]) {
	let fields = [ scenario == 'zombie' ? 'Z' : scenario == 'dead' ? 'X' : 'S',
		...map([1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18], () => '0'),
		scenario == 'reused' ? '2000' : scenario == 'bad-start' ? 'invalid' : '1000' ];
	let reads = [];
	let env = {
		C: { UPDATE_SERVICE_NAME: 'aether-proxy', PROG: 'aether-proxy', PROC_DIR: '/proc', STOPPED_BY_USER_FILE: 'stopped-by-user' },
		run: () => ({ code: 0, stdout: '{}' }), service_state: () => ({ state: 'running' }),
		system_path: (root, path) => root + path,
		fs: { stat: () => null, error: () => scenario == 'permission' ? 'Permission denied' : 'No such file or directory',
			readfile: path => {
				push(reads, path);
				assert(path == '/fixture/proc/100/stat', scenario + ': inspected unrelated process');
				if (scenario == 'missing' || scenario == 'permission') return null;
				if (scenario == 'malformed') return '100 broken S 1000';
				if (scenario == 'short-stat') return '100 (daemon) S 1000';
				return '100 (a tricky ) daemon) ' + join(' ', fields);
			} }
	};
	let policy = policy_factory(env);
	let sample = policy.observe({ root: '/fixture', run_dir: '/run' }, { known: true, pid: 100, start: '1000' });
	let known = index([ 'same', 'zombie', 'dead', 'missing', 'reused' ], scenario) >= 0;
	assert(sample.known == known && sample.pid == (scenario == 'same' ? 100 : null), scenario + ': incorrect old identity evidence');
	assert(sample.unregistered == (scenario == 'same' ? true : null) && length(reads) == 1, scenario + ': trusted an unregistered replacement');
	print('PASS backend unregistered observer: ', scenario, '\n');
}

// Actual group and prerequisite/bridge callers must not turn protected failure into recovery.
let protected = { ok: false, exit: 1, code: 'UPDATE_VERIFY_FAILED', detail: 'INSTANCE_UNCHANGED: fixture',
	value: { ok: false, from: '1', to: '2', rolled_back: false, code: 'UPDATE_VERIFY_FAILED', detail: 'INSTANCE_UNCHANGED: fixture' } };
start = index(source, 'function update_together(');
end = index(source, '\n// Only an exact, validated bridge terminal');
let group = loadstring('(function(C, installed_version, version_newer, install_with_rollback, update_companion, log) {' +
	substr(source, start, end - start) + ' return update_together; })')()(
	{ PROG: 'aether-proxy', UPDATE_COMPANIONS: [ 'luci-app-aether-proxy', 'luci-i18n-aether-proxy-zh-cn' ] },
	() => ({ ok: true, version: '1' }), () => true, () => protected,
	() => die('protected backend installed a companion'), { event: () => {} });
let grouped = group({}, {}, {}, { pm: 'opkg', arch: 'all' }, { version: '2' });
assert(!grouped.ok && grouped.value.companions['luci-app-aether-proxy'] == 'skipped' &&
	grouped.value.companions['luci-i18n-aether-proxy-zh-cn'] == 'skipped', 'protected group did not skip pages');
print('PASS backend caller: companions skipped\n');

start = index(source, 'function install_target(');
end = index(source, '\nfunction continue_chain(');
let caller_names = [ 'budget_ready', 'incomplete', 'component_version', 'C', 'backend_instance',
	'prerequisite_prepare', 'backend_verify', 'prerequisite_rollback', 'discard_asset', 'prerequisite_result', 'log', 'backend_diagnostic' ];
let caller_factory = loadstring('(function(' + join(', ', caller_names) + ') {' +
	substr(source, start, end - start) + ' return install_target; })')();
for (let prefix in [ 'INSTANCE_UNCHANGED:', 'INSTANCE_UNCONFIRMED:' ]) {
for (let engine_only in [ false, true ]) {
	let discarded = false, observations = 0;
	let env = {
		budget_ready: () => true, incomplete: () => die('unexpected budget failure'),
		component_version: { version_cmp: () => 1 }, C: { PROG: 'aether-proxy', PREREQ_ENGINE_FROM_VERSION: '1' },
		backend_instance: () => ({ known: true, pid: 100, start: '1000', state: { state: 'running' } }),
		prerequisite_prepare: () => ({ ok: true, changed: true, prerequisite: { action: 'installed' }, recovery: { path: '/cache' } }),
		backend_verify: (ctx, opts, before, admissible, target) => {
			assert(target == '2', 'engine-only caller lost runtime target');
			observations++; return { ok: false, preserve: true, unchanged: prefix == 'INSTANCE_UNCHANGED:', after: { pid: 100 } };
		},
		prerequisite_rollback: () => die('protected instance rolled back its engine'),
		discard_asset: () => { discarded = true; },
		prerequisite_result: (result, prerequisite) => ({ ...result, prerequisite }), log: { event: () => {} }, backend_diagnostic: diagnostic
	};
	let caller = caller_factory(...map(caller_names, key => env[key]));
	let result = caller({}, { ctx: {} }, {}, '2', () => engine_only
		? { ok: true, value: { ok: true, from: '2', to: '2' } } : { ...protected, detail: prefix + ' fixture' });
	assert(!result.ok && index(result.detail, prefix) == 0 &&
		result.prerequisite.action == 'installed' && discarded && observations == (engine_only ? 1 : 0),
		'prerequisite caller bypassed no-disruption policy');
}
}
print('PASS backend caller: prerequisite and engine-only protection\n');

let dependency_recovered = false;
let recovery_caller_env = {
	budget_ready: () => true, incomplete: () => die('unexpected budget failure'),
	component_version: { version_cmp: () => 1 }, C: { PROG: 'aether-proxy', PREREQ_ENGINE_FROM_VERSION: '1' },
	backend_instance: () => ({ known: true, pid: 100, start: '1000', state: { state: 'running', version: '1.0.0-3' } }),
	prerequisite_prepare: () => ({ ok: true, changed: true, prerequisite: {}, recovery: { path: '/cache' } }),
	backend_verify: (ctx, opts, before, admissible, target) => {
		assert(target == '1.0.0-3', 'dependency recovery used updater/forward version');
		dependency_recovered = true;
		return { ok: true };
	},
	prerequisite_rollback: () => true, discard_asset: () => {},
	prerequisite_result: result => result, log: { event: () => {} }, backend_diagnostic: diagnostic
};
let dependency_caller = caller_factory(...map(caller_names, key => recovery_caller_env[key]));
dependency_caller({}, { ctx: {} }, {}, '2', () => ({ ok: false, detail: 'fixture failure' }));
assert(dependency_recovered, 'dependency recovery did not verify its running target');
print('PASS backend caller: dependency recovery runtime target\n');

start = index(source, 'function package_update_selected(');
end = index(source, '\nexport function package_update(');
let bridge_names = [ 'C', 'log', 'system_path', 'platform', 'installed_version', 'bridge_plan',
	'group_failure', 'terminal_companions', 'getenv', 'install_target', 'update_together',
	'install_with_rollback', 'write_updates', 'continue_chain', 'package_asset' ];
let bridge_factory = loadstring('(function(' + join(', ', bridge_names) + ') {' +
	substr(source, start, end - start) + ' return package_update_selected; })')();
let bridge_env = {
	C: { PROG: 'aether-proxy', UPDATE_PACKAGES: [ 'aether-proxy' ], UPDATE_COMPANIONS: [ 'luci-app-aether-proxy' ] },
	log: { event: () => {} }, system_path: () => '', platform: () => ({ ok: true, arch: 'all', pm: 'apk' }),
	installed_version: () => ({ ok: true, version: '1' }),
	bridge_plan: () => ({ ok: true, active: true, remaining: 2, next: { version: '2', asset: {} } }),
	group_failure: () => die('unexpected group failure'), terminal_companions: () => die('unexpected terminal'),
	getenv: () => null, install_target: (opts, selected, plat, target) => {
		assert(target == '2', 'bridge caller lost per-hop runtime target');
		return protected;
	},
	update_together: () => die('unexpected group'), install_with_rollback: () => die('unexpected install'),
	write_updates: () => ({ ok: true }), continue_chain: () => die('protected bridge handed off'),
	package_asset: () => die('unexpected direct asset')
};
let bridge = bridge_factory(...map(bridge_names, key => bridge_env[key]));
let stopped = bridge({}, 'aether-proxy', false, { ok: true, ctx: {}, manifest: {
	compatibility: {}, packages: { 'aether-proxy': { current: {}, previous: { version: '1' } } } } });
assert(!stopped.ok && index(stopped.detail, 'INSTANCE_UNCHANGED:') == 0, 'bridge swallowed protected failure');
print('PASS backend caller: bridge handoff suppressed\n');
for (let check in integration_checks) check(bridge_env, bridge_factory, bridge_names);
