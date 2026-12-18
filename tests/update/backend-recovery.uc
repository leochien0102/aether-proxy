'use strict';

import * as fs from 'fs';

// Exercise the real transaction with deterministic network, clock and package database failures.
let source = fs.readfile(ARGV[0]);
let start = index(source, 'function install_with_rollback(');
let end = index(source, '\n// UI packages follow');
let dependencies = [ 'budget_ready', 'incomplete', 'installed_version', 'service_state',
	'download_asset', 'package_asset', 'discard_asset', 'install_package',
	'verify_package', 'verify_installed_version', 'activate_rollback', 'wait_for',
	'wait_limit', 'file_sha256', 'fs', 'log', 'C' ];
let factory = loadstring('(function(' + join(', ', dependencies) + ') { ' +
	substr(source, start, end - start) + ' return install_with_rollback; })')();
let hash = join('', map([1,2,3,4,5,6,7,8], () => 'abcdef01'));
let current = { url: 'backend.apk', size: 10, sha256: hash, version: '2' };
// Deliberately collide with the first cache candidate to test disjoint local filenames.
let prior = { url: 'backend.apk', size: 10, sha256: hash, version: '1' };
let cases = [ 'offline', 'success', 'prefetch-fails', 'no-space', 'budget', 'install-fails',
	'corrupt', 'hash-corrupt', 'missing', 'wrong-version', 'restart-fails', 'unhealthy', 'no-rollback', 'previous', 'collision', 'xray' ];
for (let scenario in cases) {
	let files = {}, downloads = [], installs = [], events = [], budgets = 0, activated = false;
	let backend = scenario != 'xray';
	let forward = scenario == 'collision' ? { ...current, url: 'new-backend.apk' } : current;
	let env = {
		C: { PROG: 'aether-proxy', UPDATE_SERVICE_WAIT_SECS: 0 },
		budget_ready: () => { budgets++; return scenario != 'budget' || budgets < 3; },
		incomplete: () => ({ ok: false, code: 'BRIDGE_INCOMPLETE' }),
		installed_version: () => ({ ok: true, version: '1' }),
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
			return { ok: scenario != 'install-fails', detail: 'install failed' };
		},
		verify_package: () => scenario == 'success',
		verify_installed_version: () => scenario != 'wrong-version',
		activate_rollback: () => { activated = true; return scenario != 'restart-fails'; },
		wait_for: (ctx, timeout, predicate) => predicate(),
		wait_limit: timeout => timeout,
		file_sha256: () => scenario == 'hash-corrupt' ? 'bad-hash' : hash,
		fs: { stat: path => files[path], unlink: path => { delete files[path]; return true; } },
		log: { event: (level, code) => push(events, code) }
	};
	let result = factory(...map(dependencies, name => env[name]))({}, { download_dir: '/dl' }, { urls: [], manifest: {} },
		backend ? 'aether-proxy' : 'aether-xray', 'x86_64', 'apk', forward, scenario == 'previous');
	assert(!length(keys(files)), scenario + ': leaked cache or forward package');
	if (index([ 'prefetch-fails', 'no-space', 'budget' ], scenario) >= 0)
		assert(!length(installs), scenario + ': wrote package despite failed preflight');
	else if (index([ 'success', 'install-fails', 'corrupt', 'hash-corrupt', 'missing', 'no-rollback' ], scenario) >= 0)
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
	print('PASS backend recovery: ', scenario, '\n');
}
