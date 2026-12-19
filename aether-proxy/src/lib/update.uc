'use strict';

// Device-side update discovery, PATH package-manager lookup and shared local-data hashes
// (docs/08 "检查", "本机数据的哈希" and "软件包安装 / 更新一起更新").
// Downloaded metadata is never trusted before usign succeeds.
// DNS prerequisites and recovery follow docs/design/engine-dependency-20261109 §4.3–4.6.
// Fresh-CLI bridge handoffs follow docs/design/update-chain-20261111 §3.

import * as fs from 'fs';
import * as check_cmd from 'aetherproxy.cmd.check';
import * as component_id from 'aetherproxy.component_id';
import * as component_version from 'aetherproxy.component_version';
import * as uci from 'uci';
import * as C from 'aetherproxy.const';
import * as config from 'aetherproxy.config';
import * as data from 'aetherproxy.data';
import * as log from 'aetherproxy.log';
import * as net from 'aetherproxy.net';
import * as sys from 'aetherproxy.sys';

// Internal handoff state is scheduling metadata, never a substitute for signed policy.
let chain_deadline = null;

function budget_left() {
	let now = clock(true);
	return now == null ? 0 : chain_deadline - now[0] - now[1] / 1000000000.0;
}

function budget_ready() {
	return chain_deadline == null || budget_left() >= C.UPDATE_CHAIN_MIN_BUDGET_SECS;
}

function run(argv, opts) {
	// Budget is admission control, not a cancellation deadline. Once admitted,
	// verification and recovery retain their own timeouts, just like flash writes.
	return sys.run(argv, opts);
}

function group_failure(code, detail) {
	let companions = {};
	for (let name in C.UPDATE_COMPANIONS)
		companions[name] = 'skipped';
	return { ok: false, code, detail, exit: 1,
		value: { ok: false, package: C.PROG, from: null, to: null,
			rolled_back: false, code, detail, companions } };
}

function incomplete() {
	let detail = 'Update chain incomplete: time budget exhausted; retry to continue from the installed version';
	log.event('error', 'BRIDGE_INCOMPLETE', { detail });
	return group_failure('BRIDGE_INCOMPLETE', detail);
}

function fs_error() {
	return fs.error() ?? 'unknown error';
}

function system_path(root, path) {
	return root == '' ? path : replace(root, /\/$/, '') + path;
}

function read_object(path) {
	let text = fs.readfile(path);
	if (text == null)
		return null;
	try {
		let value = json(text);
		return type(value) == 'object' ? value : null;
	}
	catch (e) {
		return null;
	}
}

function proxy_running(ctx) {
	let state = read_object(`${ctx.run_dir}/${C.STATE_FILE}`);
	if (state == null || index([ 'running', 'degraded' ], state.state) < 0)
		return false;
	for (let file in [ C.PROC_NET_TCP, C.PROC_NET_TCP6 ])
		if (net.tcp_listening(fs.readfile(system_path(ctx.root, file)), C.HTTP_PORT))
			return true;
	return false;
}

function curl(ctx, url, output, max_size, via_proxy) {
	let bin = 'curl';
	// GitHub release downloads answer 302 to a storage host; without --location curl saves the
	// redirect body and exits 0, and every manifest would look like a bad signature.
	// Restrict initial requests and every redirect to HTTP(S), and separate the URL with `--`.
	let argv = [ bin, '--fail', '--silent', '--show-error', '--location', '--max-redirs', '5',
		'--proto', '=http,https', '--proto-redir', '=http,https',
		'--max-time', `${C.UPDATE_DOWNLOAD_MAX_SECS}`, '--max-filesize', `${max_size}` ];
	if (via_proxy)
		push(argv, '-x', `http://${C.HTTP_LISTEN}:${C.HTTP_PORT}`);
	push(argv, '-o', output, '--', url);
	let result = run(argv, { timeout: C.UPDATE_COMMAND_TIMEOUT_SECS, quiet: true });
	if (result.code != 0)
		log.event('error', 'CMD_FAILED', { cmd: join(' ', argv), rc: result.code, stderr: trim(result.stderr) });
	return result;
}

function unlink_file(path) {
	if (fs.stat(path) == null) {
		let detail = fs_error();
		return detail == 'No such file or directory' ? true : null;
	}
	return fs.unlink(path) ? true : null;
}

// A signed manifest may still carry a bad or hostile asset name, so an asset
// name must be a published file name and never a path (security review F2,
// decision 6.1). 08 "发布仓库的实现" only publishes [A-Za-z0-9._-]; the device
// enforces the same set, so a name with a separator, a space, a '~' or any
// other character is rejected.
function asset_filename(value) {
	if (type(value) != 'string' || match(value, /^[A-Za-z0-9._-]+$/) == null)
		return null;
	return value == '.' || value == '..' ? null : value;
}

// A manifest entry is only usable when its verification fields have the
// documented types (复核 6.4): size is a non-negative int and sha256 is 64 hex
// digits. Anything else is rejected before a download starts, so a wrong type
// cannot reach the size arithmetic, curl or the comparison.
function asset_verifiable(asset) {
	return type(asset.size) == 'int' && asset.size >= 0
		&& type(asset.sha256) == 'string' && match(asset.sha256, /^[0-9a-fA-F]{64}$/) != null;
}

function fetch_file(ctx, url, path, max_size, proxied_first) {
	if (!sys.mkdir_p(ctx.download_dir))
		return false;
	if (unlink_file(path) == null)
		return false;
	let routes = proxied_first ? [ true, false ] : [ false ];
	for (let via_proxy in routes) {
		let result = curl(ctx, url, path, max_size, via_proxy);
		if (result.code == 0) {
			let stat = fs.stat(path);
			if (stat != null && stat.size <= max_size)
				return true;
		}
		if (unlink_file(path) == null)
			return false;
	}
	return false;
}

function channel_url(base, file) {
	return `${replace(base, /\/$/, '')}/${file}`;
}

function download_manifest(ctx, base, proxied_first, index) {
	let manifest_path = `${ctx.download_dir}/manifest-${index}.json`;
	let sig_path = `${ctx.download_dir}/manifest-${index}.json.sig`;
	if (!fetch_file(ctx, channel_url(base, 'manifest.json'), manifest_path, C.UPDATE_MANIFEST_MAX, proxied_first) ||
		!fetch_file(ctx, channel_url(base, 'manifest.json.sig'), sig_path, C.UPDATE_MANIFEST_MAX, proxied_first))
		return { reached: false };
	// Verify before parsing: nothing from an unverified file is interpreted.
	let usign = ctx.bin_dir ? `${ctx.bin_dir}/usign` : 'usign';
	let verified = run([ usign, '-V', '-q', '-m', manifest_path, '-P', ctx.keys_dir ], { timeout: 10, quiet: true });
	let manifest = verified.code == 0 ? read_object(manifest_path) : null;
	if (manifest == null || manifest.schema != 2) {
		log.event('error', 'MANIFEST_BAD_SIGNATURE', { url: base });
		return { reached: true };
	}
	return { manifest, path: manifest_path };
}

function load_channel_urls(confdir) {
	let cursor = uci.cursor(confdir);
	let loaded = config.load(cursor);
	if (!loaded.ok) {
		let first = loaded.errors?.[0] ?? {};
		log.event('error', 'CONFIG_INVALID', { field: first.field ?? '-', reason: first.code ?? first.detail ?? 'invalid configuration' });
		return { ok: false, detail: 'configuration is invalid' };
	}
	return { ok: true, urls: loaded.snapshot.update.channel_urls };
}

// Manifest assets are keyed by package format (08 `manifest.json`: "ipk"/"apk"), not by the
// package manager's name.
function asset_format(pm) {
	return pm == 'opkg' ? 'ipk' : pm;
}

function package_manager(bin_dir) {
	let dirs = bin_dir != null ? [ bin_dir ] : split(getenv('PATH') || C.UPDATE_DEFAULT_PATH, ':');
	// Search every directory for apk before trying opkg: format preference outranks PATH order.
	for (let name in [ 'apk', 'opkg' ]) {
		for (let dir in dirs) {
			let candidate = `${dir || '.'}/${name}`;
			if (!fs.access(candidate, 'x') || fs.stat(candidate)?.type != 'file')
				continue;
			// PATH may contain relative/empty entries; pin the actual command for all later calls.
			let path = fs.realpath(candidate);
			if (path != null)
				return { name, path };
		}
	}
	return null;
}

function installed_metadata(ctx, pm, name, with_provides) {
	let bin = ctx.pm_bin;
	let argv = pm == 'opkg' ? [ bin, 'status', name ]
		: with_provides ? [ bin, 'query', '--from', 'installed', '--format', 'json',
			'--fields', 'name,version,provides', name ] : [ bin, 'list', '-I', name ];
	let result = run(argv, { timeout: 10, quiet: true });
	if (result.code != 0) {
		log.event('error', 'CMD_FAILED', { cmd: join(' ', argv), rc: result.code, stderr: trim(result.stderr) });
		return { ok: false, version: null, provides: [], detail: `${pm} exited ${result.code}: ${trim(result.stderr)}` };
	}
	if (pm == 'opkg') {
		let match_version = match(result.stdout, /(^|\n)Version:[ \t]*([^\r\n]+)/);
		let provided = match(result.stdout, /(^|\n)Provides:[ \t]*([^\r\n]+)/);
		let provides = provided ? map(split(provided[2], ','), item =>
			replace(trim(item), /[ \t]+\(.*$/, '')) : [];
		let status = match(result.stdout, /(^|\n)Status:[ \t]*([^\r\n]+)/);
		if (status != null && match(trim(status[2]), /(^| )installed$/) == null)
			return { ok: true, version: null, provides: [] };
		return { ok: true, version: match_version ? trim(match_version[2]) : null, provides };
	}
	if (with_provides) {
		// Query only the installed database; repository candidates are not evidence.
		let records = null;
		try { records = json(result.stdout); }
		catch (e) {
			return { ok: false, version: null, provides: [], detail: 'invalid apk installed JSON for ' + name };
		}
		if (type(records) == 'array' && length(records) == 0)
			return { ok: true, version: null, provides: [] };
		let item = type(records) == 'array' && length(records) == 1 ? records[0] : null;
		if (type(item) != 'object' || item.name != name || type(item.version) != 'string'
			|| !length(item.version) || (item.provides != null && type(item.provides) != 'array'))
			return { ok: false, version: null, provides: [], detail: 'invalid apk installed metadata for ' + name };
		let provides = [];
		for (let capability in item.provides ?? []) {
			if (type(capability) != 'string')
				return { ok: false, version: null, provides: [], detail: 'invalid apk Provides for ' + name };
			push(provides, replace(capability, /[<>=~].*$/, ''));
		}
		return { ok: true, version: item.version, provides };
	}
	let token = split(trim(split(trim(result.stdout), '\n')[0] ?? ''), /[[:space:]]+/)[0] ?? '';
	let prefix = `${name}-`;
	// Ordinary version lookups need no capability query.
	return { ok: true, provides: [],
		version: substr(token, 0, length(prefix)) == prefix ? substr(token, length(prefix)) : null };
}

function installed_version(ctx, pm, name) {
	return installed_metadata(ctx, pm, name);
}

function version_parts(version) {
	// Firmware and SDK packages use both suffixes; treating -N as upstream loses its release order.
	let m = match(version, /^(.*)-r?([0-9]+)$/);
	let upstream = m ? m[1] : version;
	let release = m ? +m[2] : 0;
	let beta = match(upstream, /_beta([0-9]+)$/);
	let parts = [];
	for (let part in split(upstream, '.')) {
		let n = match(part, /^([0-9]+)/);
		push(parts, n ? +n[1] : 0);
	}
	return { parts, beta: beta ? +beta[1] : null, release };
}

function version_newer(available, installed) {
	if (installed == null)
		return false;
	let a = version_parts(available), b = version_parts(installed);
	for (let i = 0; i < max(length(a.parts), length(b.parts)); i++) {
		let av = a.parts[i] ?? 0, bv = b.parts[i] ?? 0;
		if (av != bv)
			return av > bv;
	}
	// For the same upstream version, a final outranks every beta, regardless of release.
	if (a.beta != b.beta)
		return a.beta == null || (b.beta != null && a.beta > b.beta);
	return a.release > b.release;
}

function file_sha256(path, quiet) {
	let argv = [ 'sha256sum', path ];
	let hash = run(argv, { timeout: 10, quiet: true });
	if (hash.code != 0) {
		if (!quiet)
			log.event('error', 'CMD_FAILED', { cmd: join(' ', argv), rc: hash.code, stderr: trim(hash.stderr) });
		return null;
	}
	let m = match(hash.stdout, /^([0-9a-fA-F]{64})[ \t]/);
	return m ? lc(m[1]) : null;
}

// The one local-data hash of 08 "本机数据的哈希": the downloaded .sha256 if present,
// otherwise the packaged baseline file's sha256. `update check` (changed), `update data`
// (download decision) and `data status` (version and changed) must all compare through this function,
// so a freshly installed device without .sha256 files does not report its baseline data
// as changed forever. Returns { ok, hash } or { ok: false, kind, detail } with kind
// 'read' (unexpected I/O error), 'invalid' (garbage in .sha256) or 'baseline' (baseline
// could not be hashed). Read-only status passes quiet=true and reports errors in
// its reply; update callers retain the existing command-failure event behavior.
export function local_data_hash(root, name, filename, quiet) {
	let hash_path = system_path(root, `${C.DATA_DIR}/${name}.sha256`);
	let local_hash = fs.readfile(hash_path);

	if (local_hash != null) {
		local_hash = trim(local_hash);
		if (match(local_hash, /^[0-9a-fA-F]{64}$/) == null)
			return { ok: false, kind: 'invalid', path: hash_path, detail: 'invalid local content hash' };
		return { ok: true, hash: local_hash };
	}

	let err = fs_error();
	if (err != 'No such file or directory')
		return { ok: false, kind: 'read', path: hash_path, detail: `cannot read ${hash_path}: ${err}` };

	let baseline = system_path(root, `${C.BASELINE_DATA_DIR}/${filename}`);
	let baseline_hash = file_sha256(baseline, quiet);
	if (baseline_hash == null)
		return { ok: false, kind: 'baseline', path: baseline, detail: `cannot hash baseline ${baseline}` };

	return { ok: true, hash: baseline_hash };
};

function data_status(ctx, manifest) {
	let result = {};
	for (let name in sort(keys(manifest.data ?? {}))) {
		let filename = C.DATA_DOMAIN_FILES[name] ?? C.DATA_IP_FILES[name];
		// An item this version does not know (added by a later channel) has no baseline to
		// hash; report it as changed without running sha256sum on a nonexistent file
		// (and without the CMD_FAILED event that would log), as before the shared hash.
		if (filename == null) {
			result[name] = { changed: true, sha256: manifest.data[name].content_sha256 };
			continue;
		}
		let local = local_data_hash(ctx.root, name, filename);
		if (!local.ok && local.kind == 'read')
			log.event('error', 'FS_FAILED', { op: 'read', path: local.path, detail: local.detail });
		// An undeterminable local hash keeps reporting changed (the previous behavior
		// whenever no comparison was possible); only the missing-.sha256 case was fixed
		// to consult the baseline (08 "本机数据的哈希").
		// Retain the content hash so status can compare again after a data update (docs/08 "检查").
		result[name] = {
			changed: !local.ok || local.hash != manifest.data[name].content_sha256,
			sha256: manifest.data[name].content_sha256
		};
	}
	return result;
}

// Shared by check and install so rollback availability follows identical asset fallback rules (docs/10 updates).
function package_asset(manifest, name, arch, pm, previous) {
	let entry = manifest.packages?.[name];
	let version = previous ? entry?.previous?.version : entry?.current?.version;
	let release = previous ? entry?.previous : entry?.current;
	if (type(release) != 'object' || type(release.assets) != 'object')
		return null;
	let asset_set = release.assets[arch] ?? release.assets.all;
	let asset = asset_set?.[asset_format(pm)] ?? null;
	if (type(asset) != 'object' || type(version) != 'string')
		return null;
	let url = asset_filename(asset.url);
	return url == null || !asset_verifiable(asset) ? null : { ...asset, url, version };
}

// The signed itinerary is independent of steps: deleting a step and rejoining
// min_from must not silently authorize a shortcut. Never infer numeric releases.
function bridge_plan(manifest, installed, arch, pm) {
	if (index(keys(manifest), 'compatibility') < 0)
		return { ok: true, active: false };
	let invalid = { ok: false, active: true, code: 'BRIDGE_UNAVAILABLE',
		detail: '兼容链无效、步骤缺失或本机所需资产不可用' };
	let chain = manifest.compatibility?.[C.PROG];
	if (type(manifest.compatibility) != 'object' || type(chain) != 'object')
		return { ...invalid, detail: 'compatibility.aether-proxy must be an object' };
	let steps = chain.steps, required = chain.required_steps;
	if (type(steps) != 'array' || length(steps) == 0 || type(required) != 'array' || length(required) != length(steps))
		return { ...invalid, detail: 'bridge steps missing or required_steps itinerary length mismatch' };
	let predecessor = steps[0]?.min_from, next = null, remaining = 0;
	if (chain.from != null && chain.from != predecessor)
		return { ...invalid, detail: 'bridge source does not match first min_from' };
	let rollback = null;
	for (let i = 0; i < length(steps); i++) {
		let step = steps[i];
		if (type(step) != 'object' || type(step.version) != 'string'
			|| match(step.version, /^\d+\.\d+\.\d+(-(r)?\d+)?$/) == null
			|| type(step.min_from) != 'string' || match(step.min_from, /^\d+\.\d+\.\d+(-(r)?\d+)?$/) == null
			|| step.min_from != predecessor || !version_newer(step.version, predecessor)
			|| required[i] != step.version || type(step.reason) != 'string' || length(trim(step.reason)) == 0
			|| type(step.assets) != 'object' || length(keys(step.assets)) == 0)
			return { ...invalid, detail: `bridge step ${i + 1}: invalid version/order/min_from/itinerary/reason/assets` };
		for (let a, formats in step.assets) {
			if (match(a, /^[A-Za-z0-9_][A-Za-z0-9_.-]*$/) == null || type(formats) != 'object' || length(keys(formats)) == 0)
				return { ...invalid, detail: `bridge ${step.version}: invalid architecture or empty formats` };
			for (let fmt, asset in formats)
				if ((fmt != 'ipk' && fmt != 'apk') || type(asset) != 'object'
					|| asset_filename(asset.url) == null || match(asset.url, /^[A-Za-z0-9_][A-Za-z0-9_.-]*\.(ipk|apk)$/) == null
					|| substr(asset.url, -length(fmt) - 1) != '.' + fmt || !asset_verifiable(asset) || asset.size <= 0)
					return { ...invalid, detail: `bridge ${step.version}: invalid ${a}/${fmt} url/hash/size` };
		}
		let asset = package_asset({ packages: { [C.PROG]: { current: step } } }, C.PROG, arch, pm, false);
		if (asset == null)
			return { ...invalid, detail: `bridge ${step.version}: no ${pm} asset for ${arch}` };
		// Package release suffixes are significant; the installed predecessor must
		// be exactly the signed version, not merely numerically near it.
		if (installed == step.min_from) {
			next = { ...step, asset };
			remaining = length(steps) - i;
		}
		if (installed == step.version)
			rollback = step;
		predecessor = step.version;
	}
	if (predecessor != manifest.packages?.[C.PROG]?.current?.version)
		return { ...invalid, detail: 'bridge terminal version does not match target current version' };
	if (installed == predecessor)
		return { ok: true, active: false };
	if (next == null) {
		// A newer installed version is not a request to downgrade through a chain.
		if (type(installed) == 'string' && version_newer(installed, predecessor))
			return { ok: true, active: false };
		return { ...invalid, detail: `installed version ${installed} is not an exact bridge predecessor` };
	}
	return { ok: true, active: true, next, remaining, rollback };
}

function build_result(ctx, manifest, base, arch, pm) {
	let packages = {};
	let prior = read_object(`${ctx.run_dir}/${C.UPDATE_FILE}`);
	let backend = { ok: true, version: null };
	if (index(keys(manifest), 'compatibility') >= 0) {
		backend = installed_version(ctx, pm, C.PROG);
		if (!backend.ok)
			return backend;
	}
	let plan = bridge_plan(manifest, backend.version, arch, pm);
	for (let name in C.UPDATE_PACKAGES) {
		let entry = manifest.packages?.[name];
		if (type(entry) != 'object' || type(entry.current) != 'object')
			continue;
		let current = entry.current;
		// Same validation as package_update: an unusable name is not offered as an asset.
		let asset = package_asset(manifest, name, arch, pm, false);
		let installed = installed_version(ctx, pm, name);
		if (!installed.ok)
			return { ok: false, detail: installed.detail };
		let bridge = plan.active && (name == C.PROG || index(C.UPDATE_COMPANIONS, name) >= 0);
		if (bridge) {
			current = plan.ok ? plan.next : current;
			// All application entry points select this same backend-only step.
			// Never expose a target page asset while the backend is on a bridge.
			asset = plan.ok ? plan.next.asset : null;
		}
		let newer = asset != null && version_newer(current.version, bridge ? backend.version : installed.version);
		if (asset == null)
			log.event('error', 'ARCH_UNSUPPORTED', { arch });
		let was_reported = prior?.packages?.[name]?.available == current.version && prior?.packages?.[name]?.newer == true;
		if (newer && !was_reported)
			log.event('notice', 'UPDATE_AVAILABLE', { package: name, current: installed.version, latest: current.version });
		packages[name] = {
			installed: installed.version,
			previous: package_asset(manifest, name, arch, pm, true)?.version ?? null,
			available: current.version,
			newer,
			asset: asset == null ? null : asset.url,
			...(bridge ? { bridge_required: true,
				next_step: plan.ok ? { version: plan.next.version, reason: plan.next.reason } : null,
				steps_remaining: plan.ok ? plan.remaining : 0,
				code: plan.ok ? null : plan.code, detail: plan.ok ? plan.next.reason : plan.detail } : {})
		};
	}
	return {
		ok: true,
		value: {
			checked: time(), url: base, arch, pm,
			packages,
			data: data_status(ctx, manifest)
		}
	};
}

function free_bytes(ctx) {
	let override = getenv('AETHER_PROXY_TEST_TMP_FREE');
	if (override != null && match(override, /^[0-9]+$/) != null)
		return +override;
	let argv = [ 'df', '-Pk', ctx.tmp_dir ];
	let result = run(argv, { timeout: 5, quiet: true });
	if (result.code != 0) {
		log.event('error', 'CMD_FAILED', { cmd: join(' ', argv), rc: result.code, stderr: trim(result.stderr) });
		return null;
	}
	let lines = split(trim(result.stdout), '\n');
	let fields = split(trim(lines[length(lines) - 1] ?? ''), /[[:space:]]+/);
	if (length(fields) < 4 || match(fields[3], /^[0-9]+$/) == null)
		return null;
	return +fields[3] * 1024;
}

// Fetch one signed asset for T7.4/T7.5. Failure never leaves a partial file.
export function download_asset(opts, base, asset, name) {
	opts ??= {};
	let root = opts.sys_root ?? '';
	let ctx = {
		root,
		bin_dir: opts.bin_dir ?? null,
		run_dir: opts.run_dir ?? system_path(root, C.RUN_DIR),
		tmp_dir: system_path(root, C.TMP_DIR),
		download_dir: system_path(root, C.DOWNLOAD_DIR)
	};
	// Both names are validated: the URL comes from the manifest, the target name
	// from the caller. Neither may become a path (security review F2).
	let remote = asset_filename(asset?.url), target = asset_filename(name);
	if (remote == null || target == null)
		return { ok: false, code: 'UPDATE_VERIFY_FAILED', detail: 'asset name is not a plain file name' };
	// Defence in depth for direct callers: package_asset() already drops such
	// entries, but download_asset() must not trust its argument's types either.
	if (!asset_verifiable(asset))
		return { ok: false, code: 'UPDATE_VERIFY_FAILED', detail: 'asset size or sha256 in the manifest is invalid' };
	let path = `${ctx.download_dir}/${target}`;
	// Download beside the target and only rename after size and sha256 match, so a
	// failed attempt never deletes or overwrites what is already at `path`.
	let temp = `${path}.part`;
	let free = free_bytes(ctx);
	if (free == null || free < asset.size + C.UPDATE_SPACE_RESERVE) {
		log.event('error', 'NO_SPACE', { need: asset.size + C.UPDATE_SPACE_RESERVE, free: free ?? 0 });
		return { ok: false, code: 'NO_SPACE' };
	}
	let proxied = proxy_running(ctx);
	let bases = type(base) == 'array' ? base : [ base ];
	for (let channel in bases) {
		let routes = proxied ? [ true, false ] : [ false ];
		for (let via_proxy in routes) {
			if (!fetch_file(ctx, channel_url(channel, remote), temp, asset.size, via_proxy))
				continue;
			let stat = fs.stat(temp), hash = file_sha256(temp);
			if (stat != null && stat.size == asset.size && hash == lc(asset.sha256)) {
				if (!fs.rename(temp, path)) {
					let detail = `rename ${temp} -> ${path}: ${fs_error()}`;
					unlink_file(temp);
					return { ok: false, code: 'FS_FAILED', detail };
				}
				return { ok: true, path };
			}
			if (unlink_file(temp) == null)
				return { ok: false, code: 'FS_FAILED', detail: `cannot remove invalid asset ${temp}: ${fs_error()}` };
		}
	}
	return { ok: false, code: 'UPDATE_VERIFY_FAILED', detail: 'asset size or sha256 mismatch, or download failed' };
};

// Shared by `update check` and `update data`: download and verify the first valid manifest.
// Failure codes follow 08 "检查": unreachable -> UPDATE_FETCH_FAILED (1), bad signature -> 4.
function fetch_manifest(opts) {
	let root = opts.sys_root ?? '';
	let run_dir = opts.run_dir ?? system_path(root, C.RUN_DIR);
	let ctx = {
		root,
		bin_dir: opts.bin_dir ?? null,
		run_dir,
		tmp_dir: system_path(root, C.TMP_DIR),
		download_dir: system_path(root, C.DOWNLOAD_DIR),
		keys_dir: system_path(root, C.KEYS_DIR)
	};
	log.set_run_dir(run_dir);
	let loaded = load_channel_urls(opts.confdir ?? system_path(root, C.CONFIG_DIR));
	if (!loaded.ok)
		return { ok: false, code: 'CONFIG_INVALID', exit: 2, detail: loaded.detail };
	// An empty channel list is a configuration problem (08 "检查"), not a usage error.
	if (!length(loaded.urls)) {
		log.event('error', 'CONFIG_INVALID', { field: 'update.channel_urls', reason: 'empty' });
		return { ok: false, code: 'CONFIG_INVALID', exit: 2, detail: 'no update channel URLs are configured' };
	}
	if (!sys.mkdir_p(ctx.download_dir)) {
		let detail = sys.error() ?? 'unknown error';
		log.event('error', 'FS_FAILED', { op: 'mkdir', path: ctx.download_dir, detail });
		return { ok: false, code: 'FS_FAILED', exit: 1, detail: `cannot create ${ctx.download_dir}: ${sys.error()}` };
	}
	let proxied = proxy_running(ctx), selected = null, reached = false;
	for (let i = 0; i < length(loaded.urls); i++) {
		let base = loaded.urls[i];
		let candidate = download_manifest(ctx, base, proxied, i);
		if (candidate.manifest != null) {
			selected = { ...candidate, base };
			break;
		}
		reached ||= candidate.reached;
	}
	let download_names = fs.lsdir(ctx.download_dir);
	if (download_names == null) {
		let detail = fs_error();
		log.event('error', 'FS_FAILED', { op: 'list', path: ctx.download_dir, detail });
		return { ok: false, code: 'FS_FAILED', exit: 1, detail };
	}
	for (let name in download_names)
		if (match(name, /^manifest-[0-9]+\.json(\.sig)?$/) != null && unlink_file(`${ctx.download_dir}/${name}`) == null) {
			let detail = `cannot remove ${ctx.download_dir}/${name}: ${fs_error()}`;
			log.event('error', 'FS_FAILED', { op: 'unlink', path: `${ctx.download_dir}/${name}`, detail });
			return { ok: false, code: 'FS_FAILED', exit: 1, detail };
		}
	// 08: some address served a manifest that failed verification -> 4; none answered at all
	// -> 1 with UPDATE_FETCH_FAILED (LuCI tells "cannot reach the channel" from "bad signature").
	if (selected == null && reached)
		return { ok: false, code: 'MANIFEST_BAD_SIGNATURE', exit: 4, detail: 'no channel provided a valid signed schema 2 manifest' };
	if (selected == null) {
		log.event('error', 'UPDATE_FETCH_FAILED', { urls: loaded.urls });
		return { ok: false, code: 'UPDATE_FETCH_FAILED', exit: 1, detail: 'no update channel could be reached' };
	}
	return { ok: true, ctx, manifest: selected.manifest, base: selected.base, urls: loaded.urls };
}

function platform(ctx) {
	let release_path = system_path(ctx.root, C.UPDATE_RELEASE_FILE);
	let release = fs.readfile(release_path);
	if (release == null) {
		let detail = fs_error();
		log.event('error', 'FS_FAILED', { op: 'read', path: release_path, detail });
		return { ok: false, code: 'FS_FAILED', exit: 1, detail: `cannot read ${release_path}: ${detail}` };
	}
	let architecture = match(release, /(^|\n)DISTRIB_ARCH=['"]?([^'"\r\n]+)['"]?/);
	if (!architecture)
		return { ok: false, code: 'CONFIG_INVALID', exit: 1, detail: 'DISTRIB_ARCH is missing from /etc/openwrt_release' };
	let manager = package_manager(ctx.bin_dir);
	if (manager == null)
		return { ok: false, code: 'CMD_FAILED', exit: 1, detail: 'neither apk nor opkg is available' };
	ctx.pm_bin = manager.path;
	return { ok: true, arch: architecture[2], pm: manager.name };
}

// Compare the manifest with what is installed and store the result as updates.json.
function write_updates(ctx, fetched, plat) {
	let built = build_result(ctx, fetched.manifest, fetched.base, plat.arch, plat.pm);
	if (!built.ok)
		return { ok: false, code: 'CMD_FAILED', exit: 1, detail: built.detail };
	let update_path = `${ctx.run_dir}/${C.UPDATE_FILE}`;
	if (!sys.write_atomic(update_path, sprintf('%.J', built.value) + '\n')) {
		let detail = sys.error() ?? 'unknown write error';
		log.event('error', 'FS_FAILED', { op: 'write', path: update_path, detail });
		return { ok: false, code: 'FS_FAILED', exit: 1, detail };
	}
	return { ok: true, value: built.value, exit: 0 };
}

export function check(opts) {
	opts ??= {};
	let fetched = fetch_manifest(opts);
	if (!fetched.ok)
		return fetched;
	let plat = platform(fetched.ctx);
	if (!plat.ok)
		return plat;
	return write_updates(fetched.ctx, fetched, plat);
};

function line_count(text) {
	let count = 0;
	for (let line in split(text, '\n')) {
		let value = trim(line);
		if (value != '' && substr(value, 0, 1) != '#')
			count++;
	}
	return count;
}

function data_parser(name, text) {
	if (C.DATA_DOMAIN_FILES[name] != null)
		return data.parse_domains(text);
	if (C.DATA_IP_FILES[name] != null)
		return data.parse_cidrs(text);
	return null;
}

function set_data_failure(result, name, detail) {
	result.failed[name] = detail;
	log.event('error', 'UPDATE_VERIFY_FAILED', { item: name });
}

// Stream-decompress one rule-data gzip asset to `dst` while capping output at
// `max_bytes` (reading at most `max_bytes + 1` bytes to distinguish exact limit
// from overflow). Terminates and reaps gunzip immediately on overflow or signal,
// never capturing unbounded stdout in sys.run or leaving temp artifacts behind.
const GUNZIP_BOUNDED_SCRIPT = join('\n', [
	'src=$1; dst=$2; limit=$3; cap=$((limit + 1));',
	'fifo=$dst.fifo; helper=$dst.err; gpid=; hpid=;',
	'reap_child() {',
	'  p=$1;',
	'  [ -n "$p" ] || return 0;',
	'  if kill -0 "$p" 2>>"$helper"; then',
	'    kill -TERM "$p" 2>>"$helper";',
	'    kill -KILL "$p" 2>>"$helper";',
	'  fi;',
	'  wait "$p" 2>>"$helper";',
	'}',
	'cleanup_abort() {',
	'  reap_child "$hpid";',
	'  reap_child "$gpid";',
	'  rm -f "$fifo" "$dst" "$helper";',
	'}',
	'trap \'cleanup_abort; exit 143\' TERM INT HUP;',
	'rm -f "$fifo" "$dst" "$helper";',
	': >"$helper";',
	'mkfifo -m 0600 "$fifo" || { rm -f "$helper"; exit 1; };',
	'( exec gunzip -c "$src" >"$fifo" ) & gpid=$!;',
	'( exec head -c "$cap" <"$fifo" >"$dst" ) & hpid=$!;',
	'wait "$hpid"; hrc=$?; hpid=;',
	'if [ "$hrc" -ne 0 ]; then',
	'  reap_child "$gpid"; gpid=;',
	'  rm -f "$fifo" "$dst" "$helper";',
	'  exit "$hrc";',
	'fi;',
	'size=$(wc -c < "$dst");',
	'if [ "$size" -gt "$limit" ]; then',
	'  reap_child "$gpid"; gpid=;',
	'  rm -f "$fifo" "$dst" "$helper";',
	'  printf "LIMIT_EXCEEDED\\n";',
	'  printf "decompressed size exceeds limit of %s bytes\\n" "$limit" >&2;',
	'  exit 27;',
	'fi;',
	'wait "$gpid"; grc=$?; gpid=;',
	'rm -f "$fifo" "$helper";',
	'if [ "$grc" -ne 0 ]; then',
	'  rm -f "$dst";',
	'  exit "$grc";',
	'fi;',
	'exit 0'
]);

function decompress_data_file(src, dst, max_bytes) {
	let fifo = `${dst}.fifo`;
	let helper = `${dst}.err`;
	for (let path in [ dst, fifo, helper ]) {
		if (unlink_file(path) == null)
			return { ok: false, detail: `cannot remove stale temp file ${path}: ${fs_error()}` };
	}
	let gunzip = sys.run(
		[ 'sh', '-c', GUNZIP_BOUNDED_SCRIPT, 'sh', src, dst, `${max_bytes}` ],
		{ timeout: C.UPDATE_COMMAND_TIMEOUT_SECS }
	);
	for (let path in [ fifo, helper ]) {
		if (unlink_file(path) == null)
			log.event('error', 'FS_FAILED', { op: 'unlink', path, detail: fs_error() });
	}
	if (gunzip.code != 0) {
		if (unlink_file(dst) == null)
			log.event('error', 'FS_FAILED', { op: 'unlink', path: dst, detail: fs_error() });
		if (trim(gunzip.stdout) == 'LIMIT_EXCEEDED')
			return { ok: false, detail: `decompressed size exceeds ${max_bytes} bytes` };
		if (gunzip.timed_out)
			return { ok: false, detail: `gunzip timed out after ${C.UPDATE_COMMAND_TIMEOUT_SECS}s` };
		return { ok: false, detail: `gunzip exited ${gunzip.code}: ${trim(gunzip.stderr)}` };
	}
	let st = fs.stat(dst);
	if (st == null || st.type != 'file' || st.size > max_bytes) {
		if (unlink_file(dst) == null)
			log.event('error', 'FS_FAILED', { op: 'unlink', path: dst, detail: fs_error() });
		if (st != null && st.size > max_bytes)
			return { ok: false, detail: `decompressed size exceeds ${max_bytes} bytes` };
		return { ok: false, detail: `decompressed file missing or invalid: ${fs_error()}` };
	}
	return { ok: true, size: st.size };
}

function update_data_item(opts, ctx, base_urls, name, item) {
	if (type(item) != 'object' ||
		type(item.url) != 'string' || match(item.url, /^[A-Za-z0-9._-]+\.txt\.gz$/) == null ||
		type(item.sha256) != 'string' || match(item.sha256, /^[0-9a-fA-F]{64}$/) == null ||
		type(item.content_sha256) != 'string' || match(item.content_sha256, /^[0-9a-fA-F]{64}$/) == null ||
		type(item.size) != 'int' || item.size < 0 || type(item.lines) != 'int' || item.lines < 0)
		return { ok: false, detail: 'invalid data manifest entry' };
	let filename = C.DATA_DOMAIN_FILES[name] ?? C.DATA_IP_FILES[name];
	let current_path = system_path(ctx.root, `${C.DATA_DIR}/${filename}`);
	let hash_path = system_path(ctx.root, `${C.DATA_DIR}/${name}.sha256`);
	let local = local_data_hash(ctx.root, name, filename);
	if (!local.ok)
		return { ok: false, detail: local.detail };
	let local_hash = local.hash;
	if (lc(local_hash) == lc(item.content_sha256))
		return { ok: true, unchanged: true };

	let downloaded = download_asset(opts, base_urls, item, `data-${name}.txt.gz`);
	if (!downloaded.ok)
		return { ok: false, detail: downloaded.detail ?? downloaded.code ?? 'asset download failed' };
	let plain_path = `${ctx.download_dir}/data-${name}.plain`;
	let decompressed = decompress_data_file(downloaded.path, plain_path, C.UPDATE_DATA_MAX_BYTES);
	if (!decompressed.ok) {
		if (unlink_file(downloaded.path) == null)
			log.event('error', 'FS_FAILED', { op: 'unlink', path: downloaded.path, detail: fs_error() });
		return { ok: false, detail: decompressed.detail };
	}
	if (unlink_file(downloaded.path) == null) {
		if (unlink_file(plain_path) == null)
			log.event('error', 'FS_FAILED', { op: 'unlink', path: plain_path, detail: fs_error() });
		return { ok: false, detail: `cannot remove downloaded data asset ${downloaded.path}: ${fs_error()}` };
	}
	let actual_hash = file_sha256(plain_path);
	if (actual_hash == null || actual_hash != lc(item.content_sha256)) {
		if (unlink_file(plain_path) == null)
			log.event('error', 'FS_FAILED', { op: 'unlink', path: plain_path, detail: fs_error() });
		return { ok: false, detail: 'decompressed content sha256 mismatch' };
	}
	let content = fs.readfile(plain_path);
	let read_err = content == null ? fs_error() : null;
	if (unlink_file(plain_path) == null)
		log.event('error', 'FS_FAILED', { op: 'unlink', path: plain_path, detail: fs_error() });
	if (content == null)
		return { ok: false, detail: `cannot read decompressed data ${plain_path}: ${read_err}` };
	let count = line_count(content);
	if (count * 100 < item.lines * C.UPDATE_DATA_MIN_PERCENT)
		return { ok: false, detail: `line count ${count} is below ${C.UPDATE_DATA_MIN_PERCENT}% of ${item.lines}` };
	let parsed = data_parser(name, content);
	if (parsed == null || length(parsed.errors))
		return { ok: false, detail: parsed == null ? 'unknown data item' : `invalid list line ${parsed.errors[0].line}` };
	let data_dir = system_path(ctx.root, C.DATA_DIR);
	if (!sys.mkdir_p(data_dir))
		return { ok: false, detail: `cannot create ${data_dir}: ${sys.error() ?? 'unknown error'}` };
	let temp_path = `${current_path}.tmp`;
	let previous = fs.readfile(current_path);
	let previous_missing = previous == null && fs_error() == 'No such file or directory';
	if (previous == null && !previous_missing)
		return { ok: false, detail: `cannot read ${current_path}: ${fs_error()}` };
	if (!sys.write_atomic(temp_path, content))
		return { ok: false, detail: `cannot stage ${temp_path}: ${sys.error() ?? 'unknown error'}` };
	let moved = sys.run([ 'mv', temp_path, current_path ]);
	if (moved.code != 0) {
		unlink_file(temp_path);
		return { ok: false, detail: `mv ${temp_path} exited ${moved.code}: ${trim(moved.stderr)}` };
	}
	if (!sys.write_atomic(hash_path, `${lc(item.content_sha256)}\n`)) {
		let detail = sys.error() ?? 'unknown error';
		if (previous_missing) {
			if (!fs.unlink(current_path))
				log.event('error', 'FS_FAILED', { op: 'unlink', path: current_path, detail: fs_error() });
		}
		else if (!sys.write_atomic(current_path, previous))
			log.event('error', 'FS_FAILED', { op: 'restore', path: current_path, detail: sys.error() ?? 'unknown error' });
		return { ok: false, detail: `cannot write ${hash_path}: ${detail}` };
	}
	return { ok: true, updated: true };
}

export function data_update(opts) {
	opts ??= {};
	let loaded = fetch_manifest(opts);
	let result = { ok: false, updated: [], unchanged: [], failed: {} };
	// Manifest-level failures keep the `update check` codes and exit statuses (08 "检查").
	if (!loaded.ok)
		return { ...result, code: loaded.code, detail: loaded.detail, exit: loaded.exit };
	let entries = loaded.manifest.data;
	if (type(entries) != 'object') {
		set_data_failure(result, 'manifest', 'manifest data section is missing');
		return { ...result, exit: 1 };
	}
	for (let name in sort(keys(entries))) {
		// Items this version does not know (added by a later channel) are ignored, not failures.
		if (index(C.DATA_UPDATE_ITEMS, name) < 0)
			continue;
		let outcome = update_data_item(opts, loaded.ctx, loaded.urls, name, entries[name]);
		if (!outcome.ok)
			set_data_failure(result, name, outcome.detail);
		else if (outcome.unchanged)
			push(result.unchanged, name);
		else
			push(result.updated, name);
	}
	if (length(result.updated)) {
		let state = read_object(`${loaded.ctx.run_dir}/${C.STATE_FILE}`);
		if (state != null && index([ 'starting', 'running', 'degraded' ], state.state) >= 0) {
			let init = system_path(loaded.ctx.root, C.UPDATE_INIT);
			let reload = sys.run([ init, 'reload' ], { timeout: 120 });
			if (reload.code != 0) {
				// TODO(design): 08 specifies reload after a successful data write, but not rollback
				// semantics when init reload itself fails. Keep the verified data and report failure.
				result.failed.reload = `init reload exited ${reload.code}: ${trim(reload.stderr)}`;
				log.event('error', 'UPDATE_VERIFY_FAILED', { item: 'reload' });
			}
		}
		log.event('notice', 'DATA_UPDATED', { items: result.updated });
	}
	result.ok = !length(keys(result.failed));
	return { ...result, exit: result.ok ? 0 : 1 };
};

function wait_seconds() {
	let value = getenv(C.UPDATE_TEST_WAIT_ENV);
	return match(value ?? '', /^[0-9]+$/) ? +value : null;
}

function poll_seconds() {
	let value = getenv(C.UPDATE_TEST_POLL_ENV);
	return match(value ?? '', /^[0-9]+$/) && +value > 0 ? +value : C.UPDATE_PACKAGE_POLL_SECS;
}

function wait_limit(default_value) {
	let value = wait_seconds();
	return value == null ? default_value : value;
}

function install_package(ctx, pm, path, previous) {
	let bin = ctx.pm_bin;
	let argv = pm == 'opkg'
		? [ bin, 'install', ...(previous ? [ '--force-downgrade' ] : []), path ]
		: [ bin, 'add', '--allow-untrusted', path ];
	// Never shorten a flash write to the remaining scheduling budget. The caller
	// admits forward installs; rollback must remain possible even after expiry.
	let result = sys.run(argv, { timeout: C.JOB_TIMEOUT_SECS });
	if (result.code == 0)
		return { ok: true };
	let stderr = trim(result.stderr);
	let lower_stderr = lc(stderr);
	if (index(lower_stderr, 'no space') >= 0 || index(lower_stderr, 'not enough space') >= 0 ||
	    index(lower_stderr, 'disk full') >= 0 || index(lower_stderr, 'insufficient space') >= 0)
		log.event('error', 'NO_SPACE', { need: 0, free: 0 });
	return { ok: false, detail: `${pm} install exited ${result.code}: ${stderr}`, code: result.code };
}

function xray_binary(ctx) {
	// Verify the package we just installed, never a feeds fallback or explicit runtime override.
	return ctx.bin_dir ? `${ctx.bin_dir}/${C.XRAY_CORE_PACKAGE}` : C.XRAY_BINARY;
}

function port_listening(ctx) {
	for (let file in [ C.PROC_NET_TCP, C.PROC_NET_TCP6 ])
		if (net.tcp_listening(fs.readfile(system_path(ctx.root, file)), C.TPROXY_PORT))
			return true;
	return false;
}

function monotonic_seconds() {
	let value = clock(true);
	return value == null ? null : value[0] + value[1] / 1000000000;
}

function wait_for(ctx, timeout, predicate) {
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
		let sleep = run([ 'sleep', `${duration}` ], { timeout: poll_seconds() + 1, quiet: true });
		if (sleep.code != 0) {
			log.event('error', 'CMD_FAILED', { cmd: 'sleep', rc: sleep.code, stderr: trim(sleep.stderr) });
			return false;
		}
	}
	return predicate();
}

function service_state(ctx) {
	return read_object(`${ctx.run_dir}/${C.STATE_FILE}`);
}

// Read only procd's named daemon and its stat, never enumerate /proc or sockets.
function backend_instance(ctx, prior) {
	let ubus = ctx.bin_dir ? `${ctx.bin_dir}/ubus` : 'ubus';
	let result = run([ ubus, 'call', 'service', 'list', sprintf('%.J', { name: C.UPDATE_SERVICE_NAME, verbose: true }) ],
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
}

// Diagnostics are deliberately scalar-only: state may contain credentials and large objects.
function backend_diagnostic(sample) {
	return { pid: type(sample?.pid) == 'int' ? sample.pid : null,
		start: type(sample?.start) == 'string' ? sample.start : null,
		state: type(sample?.state?.state) == 'string' ? sample.state.state : null,
		probe_ok: type(sample?.state?.last_probe?.ok) == 'bool' ? sample.state.last_probe.ok : null,
		rc: type(sample?.rc) == 'int' ? sample.rc : null };
}

function backend_healthy(sample) {
	return index([ 'running', 'degraded' ], sample.state?.state) >= 0 && sample.state?.last_probe?.ok == true;
}

function backend_same(a, b) {
	return a.known && b.known && a.pid != null && a.pid == b.pid && a.start == b.start;
}

function backend_preserve(before, after) {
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
}

function backend_check(ctx, opts) {
	let check_bin = ctx.bin_dir ? `${ctx.bin_dir}/${C.PROG}` : C.PROG;
	let argv = [ check_bin, 'check', '--json', '--run-dir', ctx.run_dir, '--sys-root', ctx.root ];
	if (opts.confdir != null) push(argv, '--confdir', opts.confdir);
	if (ctx.bin_dir != null) push(argv, '--bin-dir', ctx.bin_dir);
	return run(argv, { timeout: 35, quiet: true }).code == 0;
}

function backend_verify(ctx, opts, before, admissible) {
	let after = backend_instance(ctx, before);
	let protected_result = () => ({ ok: false, preserve: true,
		unchanged: !after.unregistered && backend_same(before, after) && backend_healthy(before) && backend_healthy(after), after });
	// One bounded observation window for both package-hook startup and controlled recovery.
	let started = monotonic_seconds();
	let limit = wait_limit(C.UPDATE_SERVICE_WAIT_SECS);
	if (started == null) return { ...protected_result(), unchanged: false };
	let remaining = () => max(0, started + limit - (monotonic_seconds() ?? (started + limit)));
	// Package hooks may return while procd is still draining the old daemon.
	// A cached successful probe is not evidence that shutdown has finished.
	let draining = admissible && before.known && before.pid != null &&
		(after.state?.state == 'stopping' ||
			backend_same(before, after) && after.unregistered && after.state?.state == 'running');
	if (draining && !wait_for(ctx, remaining(), () => {
		after = backend_instance(ctx, before);
		return after.known && !after.unregistered && after.state?.state != 'stopping' &&
			(!backend_same(before, after) || index([ 'running', 'degraded', 'error' ], after.state?.state) >= 0);
	}))
		return { ...protected_result(), unchanged: false };
	if (backend_preserve(before, after))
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
	let fresh = sample => sample.known && sample.pid != null && !backend_same(before, sample) &&
		backend_healthy(sample) && type(sample.state.started_at) == 'int' && type(sample.state.last_probe.at) == 'int' &&
		sample.state.started_at > (before.state?.started_at ?? 0) &&
		sample.state.last_probe.at >= sample.state.started_at &&
		sample.state.last_probe.at > (before.state?.last_probe?.at ?? 0);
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
	if (backend_preserve(before, after) || !after.known)
		return protected_result();
	// Never restart a healthy instance merely because freshness could not be established.
	if (after.pid != null && (after.state == null ||
		index([ 'running', 'degraded' ], after.state.state) >= 0 && after.state.last_probe?.ok != false))
		return protected_result();
	if (draining && !remaining()) return { ...protected_result(), unchanged: false };
	let init = system_path(ctx.root, C.UPDATE_INIT);
	let action = after.pid == null ? 'start' : 'restart';
	let recovered = run([ init, action ], { timeout: C.UPDATE_RESTART_TIMEOUT_SECS });
	if (recovered.code != 0)
		log.event('error', 'CMD_FAILED', { cmd: `${init} ${action}`, rc: recovered.code, stderr: trim(recovered.stderr ?? '') });
	// A timed-out init may still have changed the daemon. Always resample before fallback.
	after = backend_instance(ctx, before);
	let ok = recovered.code == 0 && wait_for(ctx, remaining(), () => {
		after = backend_instance(ctx, before);
		return fresh(after);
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
}

function verify_installed_version(ctx, pm, name, version) {
	let installed = installed_version(ctx, pm, name);
	return installed.ok && installed.version == version;
}

// Share the exact activation commands between post-install verification and rollback:
// reinstalling files alone leaves the failed version running in memory (docs/08 step 4).
function signal_xray(ctx) {
	let ubus = ctx.bin_dir ? `${ctx.bin_dir}/ubus` : 'ubus';
	// procd's `service signal` policy: name string, signal int32; no instance = all instances.
	let request = sprintf('%.J', { name: C.UPDATE_SERVICE_NAME, signal: C.UPDATE_SIGUSR2 });
	let signal = run([ ubus, 'call', 'service', 'signal', request ], { timeout: 5 });
	if (signal.code != 0) {
		log.event('error', 'CMD_FAILED', {
			cmd: `ubus call service signal ${request}`, rc: signal.code, stderr: trim(signal.stderr)
		});
		return false;
	}
	return true;
}

function activate_rollback(ctx, name, before_state) {
	if (index([ 'starting', 'running', 'degraded' ], before_state?.state) < 0)
		return true;
	if (name == C.XRAY_CORE_PACKAGE)
		return signal_xray(ctx);
	return true;
}

function verify_package(ctx, opts, pm, name, version, before_state, before_probe) {
	if (name == 'luci-app-aether-proxy' || name == 'luci-i18n-aether-proxy-zh-cn')
		return true;
	if (name == C.XRAY_CORE_PACKAGE) {
		if (before_state?.state == 'running') {
			if (!signal_xray(ctx))
				return false;
			let wait = wait_limit(C.UPDATE_XRAY_WAIT_SECS);
			return wait_for(ctx, wait, () => {
				let state = service_state(ctx);
				return state?.last_probe?.ok == true && type(state.last_probe.at) == 'int' && state.last_probe.at > before_probe;
			});
		}
		if (index([ 'starting', 'degraded', 'failsafe' ], before_state?.state) >= 0)
			return wait_for(ctx, wait_limit(C.UPDATE_PORT_WAIT_SECS), () => port_listening(ctx));
		if (before_state == null || index([ 'stopped', 'error' ], before_state.state) >= 0) {
			let result = run([ xray_binary(ctx), 'version' ], { timeout: 10, quiet: true });
			if (result.code != 0)
				return false;
			let found = split(trim(result.stdout), /[[:space:]]+/)[1] ?? null;
			let expected = replace(version, /-r?[0-9]+$/, '');
			return found == expected;
		}
		// TODO(design): 08 defines xray checks for running, unhealthy, and stopped states, but not failsafe.
		return false;
	}
	return false;
}

function discard_asset(path) {
	if (path != null && unlink_file(path) == null)
		log.event('error', 'FS_FAILED', { op: 'unlink', path, detail: fs_error() });
}

// Install one manifest-selected package. All package-manager calls happen only after the
// signed manifest and downloaded asset have both been verified.
function install_with_rollback(opts, ctx, selected, name, arch, pm, asset, previous) {
	if (!budget_ready())
		return incomplete();
	let from = installed_version(ctx, pm, name);
	if (!from.ok)
		return { ok: false, code: 'CMD_FAILED', exit: 1, detail: from.detail };
	let before_state = service_state(ctx);
	let before_probe = before_state?.last_probe?.at ?? 0;
	let downloaded = download_asset(opts, selected.urls, asset, asset.url);
	if (!downloaded.ok) {
		let code = selected.bridge_step && downloaded.code == 'UPDATE_VERIFY_FAILED' ? 'BRIDGE_UNAVAILABLE' : downloaded.code;
		return { ok: false, code, exit: 1, detail: downloaded.detail ?? downloaded.code };
	}
	let prior = package_asset(selected.manifest, name, arch, pm, false);
	let previous_asset = package_asset(selected.manifest, name, arch, pm, true);
	// --previous restores current on failure; bridge callers supply their signed predecessor.
	let rollback = previous == true ? prior : previous_asset;
	let cached = null;
	if (name == C.PROG && rollback != null) {
		if (!budget_ready()) {
			discard_asset(downloaded.path);
			return incomplete();
		}
		// Keep the package extension, but never collide with the forward asset or its .part.
		let cache_name = `new-${rollback.url}`;
		while (cache_name == asset.url || cache_name + '.part' == asset.url || cache_name == asset.url + '.part')
			cache_name = `new-${cache_name}`;
		cached = download_asset(opts, selected.urls, rollback, cache_name);
		if (!cached.ok) {
			discard_asset(downloaded.path);
			discard_asset(`${ctx.download_dir}/${cache_name}`);
			discard_asset(`${ctx.download_dir}/${cache_name}.part`);
			return { ok: false, code: cached.code, exit: 1,
				detail: `rollback asset unavailable before install: ${cached.detail ?? cached.code}` };
		}
	}
	if (!budget_ready()) {
		discard_asset(downloaded.path);
		discard_asset(cached?.path);
		return incomplete();
	}
	let before_instance = name == C.PROG ? backend_instance(ctx) : null;
	if (before_instance != null) {
		before_state = before_instance.state;
		before_probe = before_state?.last_probe?.at ?? 0;
		if (!budget_ready()) {
			discard_asset(downloaded.path);
			discard_asset(cached?.path);
			return incomplete();
		}
	}
	log.event('notice', 'UPDATE_STARTED', { package: name, version: asset.version });
	let installed = install_package(ctx, pm, downloaded.path, previous == true);
	if (fs.stat(downloaded.path) != null && !fs.unlink(downloaded.path))
		log.event('error', 'FS_FAILED', { op: 'unlink', path: downloaded.path, detail: fs_error() });
	let activation = null;
	let actual = null;
	let protected_result = observation => {
		discard_asset(cached?.path);
		let untouched = observation.unchanged && activation?.recovery_rc == null;
		let detail = (untouched ? 'INSTANCE_UNCHANGED: ' : 'INSTANCE_UNCONFIRMED: ') + sprintf('%.J', {
			before: backend_diagnostic(before_instance), after: backend_diagnostic(observation.after), from: from.version,
			target: asset.version, installed: actual?.version, install_rc: installed.code ?? 0,
			recovery_rc: observation.recovery_rc ?? activation?.recovery_rc });
		log.event('error', 'UPDATE_VERIFY_FAILED', { package: name, version: asset.version, detail });
		return { ok: false, code: 'UPDATE_VERIFY_FAILED', exit: 1, detail,
			value: { ok: false, package: name, from: from.version, to: asset.version,
				rolled_back: false, code: 'UPDATE_VERIFY_FAILED', detail } };
	};
	if (name == C.PROG) {
		actual = installed_version(ctx, pm, name);
		activation = backend_verify(ctx, opts, before_instance,
			installed.ok && actual.ok && actual.version == asset.version);
		if (activation.preserve)
			return protected_result(activation);
	}
	if (!installed.ok) {
		discard_asset(cached?.path);
		return { ok: false, code: 'CMD_FAILED', exit: 1, detail: installed.detail };
	}
	let verified = name == C.PROG ? activation.ok
		: verify_package(ctx, opts, pm, name, asset.version, before_state, before_probe)
			&& verify_installed_version(ctx, pm, name, asset.version);
	if (verified) {
		discard_asset(cached?.path);
		log.event('notice', 'UPDATE_INSTALLED', { package: name, version: asset.version });
		return { ok: true, exit: 0, value: { ok: true, package: name, from: from.version, to: asset.version, rolled_back: false, code: null } };
	}
	log.event('error', 'UPDATE_VERIFY_FAILED', { package: name, version: asset.version,
		before: backend_diagnostic(before_instance), after: backend_diagnostic(activation?.after), installed: actual?.version,
		install_rc: installed.code ?? 0, recovery_rc: activation?.recovery_rc });
	if (rollback == null)
		return { ok: false, code: 'UPDATE_VERIFY_FAILED', exit: 1, detail: 'no rollback version is available',
			value: { ok: false, package: name, from: from.version, to: asset.version, rolled_back: false, code: 'UPDATE_VERIFY_FAILED', detail: '无可回滚的版本' } };
	let rollback_file = cached ?? download_asset(opts, selected.urls, rollback, rollback.url);
	if (!rollback_file.ok)
		return { ok: false, code: 'UPDATE_VERIFY_FAILED', exit: 1, detail: `rollback asset unavailable: ${rollback_file.code}` };
	// Recheck the retained bytes immediately before recovery, without any network fallback.
	if (cached != null) {
		let stat = fs.stat(cached.path);
		if (stat == null || stat.type != 'file' || stat.size != rollback.size || file_sha256(cached.path) != lc(rollback.sha256)) {
			discard_asset(cached.path);
			return { ok: false, code: 'UPDATE_VERIFY_FAILED', exit: 1, detail: 'rollback cache size or sha256 mismatch' };
		}
	}
	let rollback_before = name == C.PROG ? backend_instance(ctx, before_instance) : null;
	if (name == C.PROG && (backend_preserve(before_instance, rollback_before) ||
		rollback_before.pid != null && (rollback_before.state == null ||
			index([ 'running', 'degraded' ], rollback_before.state.state) >= 0 && rollback_before.state.last_probe?.ok != false))) {
		discard_asset(rollback_file.path);
		return protected_result({ after: rollback_before, unchanged:
			!rollback_before.unregistered && backend_same(before_instance, rollback_before) &&
				backend_healthy(before_instance) && backend_healthy(rollback_before) });
	}
	let rolled = install_package(ctx, pm, rollback_file.path, true);
	if (fs.stat(rollback_file.path) != null && !fs.unlink(rollback_file.path))
		log.event('error', 'FS_FAILED', { op: 'unlink', path: rollback_file.path, detail: fs_error() });
	if (!rolled.ok)
		return { ok: false, code: 'UPDATE_VERIFY_FAILED', exit: 1, detail: `rollback failed: ${rolled.detail}` };
	if (name == C.PROG && !verify_installed_version(ctx, pm, name, rollback.version))
		return { ok: false, code: 'UPDATE_VERIFY_FAILED', exit: 1, detail: 'rollback installed version mismatch' };
	log.event('error', 'UPDATE_ROLLED_BACK', { package: name, version: rollback.version });
	let recovery = name == C.PROG ? backend_verify(ctx, opts,
		{ ...rollback_before, manual_stop: before_instance.manual_stop,
			state: before_state == null ? null : { ...rollback_before.state, state: before_state.state } }, true) : null;
	let activated = name == C.PROG ? recovery.ok : activate_rollback(ctx, name, before_state);
	if (name == C.PROG && !activated) {
		let detail = (recovery?.preserve ? 'INSTANCE_UNCONFIRMED: ' : '') +
			`package rolled back to ${rollback.version}; service recovery failed`;
		detail += '; ' + sprintf('%.J', { before: backend_diagnostic(rollback_before),
			after: backend_diagnostic(recovery.after), installed: rollback.version, recovery_rc: recovery.recovery_rc });
		return { ok: false, code: 'UPDATE_VERIFY_FAILED', exit: 1, detail,
			value: { ok: false, package: name, from: from.version, to: asset.version,
				rolled_back: true, code: 'UPDATE_VERIFY_FAILED', detail } };
	}
	return { ok: false, code: 'UPDATE_VERIFY_FAILED', exit: 1, detail: `verification failed; rolled back to ${rollback.version}`,
		value: { ok: false, package: name, from: from.version, to: asset.version, rolled_back: true, code: 'UPDATE_VERIFY_FAILED' } };
}

// UI packages follow only a verified (or unchanged) backend. Their failures never
// trigger backend recovery: the new backend still serves the old UI (docs/08).
function companion_candidate(ctx, selected, plat, name) {
	let installed = installed_version(ctx, plat.pm, name);
	if (!installed.ok)
		return { ok: false, code: 'CMD_FAILED', detail: installed.detail };
	// Eligibility is independent of asset usability: a terminal must not call a
	// declared newer version "up to date" just because its asset is unusable.
	let available = selected.manifest.packages?.[name]?.current?.version;
	let needed = installed.version != null && type(available) == 'string'
		&& version_newer(available, installed.version);
	let asset = package_asset(selected.manifest, name, plat.arch, plat.pm, false);
	// Keep the ordinary optional-companion skip policy unchanged.
	return { ok: true, needed, asset: installed.version != null && asset != null
		&& version_newer(asset.version, installed.version) ? asset : null };
}

function update_companion(opts, ctx, selected, plat, name) {
	let candidate = companion_candidate(ctx, selected, plat, name);
	if (!candidate.ok)
		return { status: 'failed', code: candidate.code, detail: candidate.detail };
	let asset = candidate.asset;
	if (asset == null)
		return { status: 'skipped' };
	let downloaded = download_asset(opts, selected.urls, asset, asset.url);
	if (!downloaded.ok)
		return { status: 'failed', code: downloaded.code, detail: downloaded.detail ?? downloaded.code };
	if (!budget_ready()) {
		if (unlink_file(downloaded.path) == null)
			log.event('error', 'FS_FAILED', { op: 'unlink', path: downloaded.path, detail: fs_error() });
		let failure = incomplete();
		return { status: 'failed', code: failure.code, detail: failure.detail };
	}
	log.event('notice', 'UPDATE_STARTED', { package: name, version: asset.version });
	let result = install_package(ctx, plat.pm, downloaded.path, false);
	if (fs.stat(downloaded.path) != null && !fs.unlink(downloaded.path))
		log.event('error', 'FS_FAILED', { op: 'unlink', path: downloaded.path, detail: fs_error() });
	if (!result.ok)
		return { status: 'failed', code: 'CMD_FAILED', detail: result.detail };
	log.event('notice', 'UPDATE_INSTALLED', { package: name, version: asset.version });
	return { status: 'installed' };
}

function update_together(opts, ctx, selected, plat, asset) {
	let from = installed_version(ctx, plat.pm, C.PROG);
	if (!from.ok)
		return group_failure('CMD_FAILED', from.detail);
	let result = version_newer(asset.version, from.version)
		? install_with_rollback(opts, ctx, selected, C.PROG, plat.arch, plat.pm, asset, false)
		: { ok: true, exit: 0, value: { ok: true, package: C.PROG, from: from.version,
			to: from.version, rolled_back: false, code: null } };
	let companions = {}, failure = null;
	for (let name in C.UPDATE_COMPANIONS) {
		// Do not change page files after any backend failure, including automatic recovery.
		let outcome = result.ok ? update_companion(opts, ctx, selected, plat, name) : { status: 'skipped' };
		companions[name] = outcome.status;
		if (outcome.status != 'failed')
			continue;
		log.event('error', 'CMD_FAILED', { cmd: `update package ${name}`, rc: 1, stderr: outcome.detail });
		if (failure == null)
			failure = outcome;
	}
	if (failure != null)
		result = { ...result, ok: false, exit: 1, code: failure.code, detail: failure.detail,
			value: { ...result.value, ok: false, code: failure.code, detail: failure.detail } };
	result.value ??= { ok: false, package: C.PROG, from: from.version, to: asset.version,
		rolled_back: false, code: result.code, detail: result.detail };
	result.value.companions = companions;
	return result;
}

// Only an exact, validated bridge terminal may repair its own companions.
// Preflight the request scope with the ordinary companion decision, then reuse
// the existing group/single installers. null preserves the legacy terminal no-op.
function terminal_companions(opts, ctx, selected, plat, name, together, version) {
	let pending = null;
	for (let companion in together ? C.UPDATE_COMPANIONS : [ name ]) {
		let candidate = companion_candidate(ctx, selected, plat, companion);
		if (!candidate.ok)
			return group_failure(candidate.code, candidate.detail);
		if (candidate.needed && candidate.asset == null) {
			log.event('error', 'ARCH_UNSUPPORTED', { arch: plat.arch });
			return group_failure('ARCH_UNSUPPORTED', `no ${plat.pm} asset for ${companion} on ${plat.arch}`);
		}
		if (candidate.asset != null)
			pending = candidate.asset;
	}
	if (pending == null)
		return null;
	// No backend mutation (or DNS prerequisite transaction) is needed: the
	// backend is already exactly this terminal. Its version alone is sufficient
	// for update_together's unchanged-backend decision; no backend asset is fetched.
	let result = together
		? update_together(opts, ctx, selected, plat, { version })
		: install_with_rollback(opts, ctx, selected, name, plat.arch, plat.pm, pending, false);
	let refreshed = write_updates(ctx, selected, plat);
	if (!refreshed.ok)
		log.event('error', 'CMD_FAILED', { cmd: 'update check (refresh after install)', rc: refreshed.exit, stderr: refreshed.detail });
	return result;
}

// Pure decision: runtime capability never substitutes for package Provides.
export function prerequisite_satisfied(found, metadata) {
	let floor = component_id.min_version(component_id.engine(found?.path));
	let order = component_version.version_cmp(found?.version, floor);
	let run_ok = found != null && (floor == null || (order != null && order >= 0));
	let pkg_ok = false;
	for (let item in metadata)
		if (item.ok && item.version != null && index(item.provides ?? [], 'dns-engine') >= 0)
			pkg_ok = true;
	return run_ok && pkg_ok;
};

function prerequisite_result(result, prerequisite) {
	result.prerequisite = prerequisite;
	result.exit ??= result.ok ? 0 : 1;
	result.value ??= { ok: result.ok, package: C.PROG, from: null, to: null,
		rolled_back: false, code: result.code, detail: result.detail };
	result.value.prerequisite = prerequisite;
	return result;
}

function prerequisite_manual(detail) {
	return { ok: false, exit: 1, code: 'PREREQ_MANUAL_REQUIRED',
		detail: detail + '; back up the engine binary and installed package metadata, '
			+ 'verify an exact restore path, then migrate aether-dns manually' };
}

function prerequisite_asset(manifest, plat, previous) {
	let asset = package_asset(manifest, 'aether-dns', plat.arch, plat.pm, previous);
	let extension = '.' + asset_format(plat.pm);
	return asset != null && substr(asset.url, -length(extension)) == extension ? asset : null;
}

function prerequisite_prepare(opts, selected, plat) {
	let ctx = selected.ctx;
	let cursor = uci.cursor(opts.confdir);
	let loaded = config.load(cursor);
	if (!loaded.ok)
		return { ok: false, exit: 1, code: 'CONFIG_INVALID', detail: 'configuration is invalid' };
	let found = check_cmd.find_component(C.CHINADNS_COMPONENT, loaded.snapshot.main.chinadns_bin, ctx);
	if (found != null) {
		let banner = run([ found.path, '-V' ], { timeout: 10 });
		found = { ...found, version: banner.code == 0
			? component_version.parse_version(banner.stdout + banner.stderr) : null };
	}
	let installed = installed_metadata(ctx, plat.pm, 'aether-dns', true);
	let legacy = installed_metadata(ctx, plat.pm, C.CHINADNS_COMPONENT, true);
	let prerequisite = { package: 'aether-dns', version: installed.version, action: 'skipped' };
	if (prerequisite_satisfied(found, [ installed, legacy ]))
		return { ok: true, prerequisite, changed: false };
	// TODO(design): no failed/not-started action exists; before mutation use manual_required
	// alongside the original failure code, rather than falsely claiming installation.
	prerequisite.action = 'manual_required';
	if (plat.pm == 'apk' && (!installed.ok || !legacy.ok))
		return { ok: false, exit: 1, code: 'CMD_FAILED',
			detail: !installed.ok ? installed.detail : legacy.detail, prerequisite };
	if (!installed.ok)
		return { ...prerequisite_manual('cannot determine installed aether-dns'), prerequisite };
	let asset = prerequisite_asset(selected.manifest, plat, false);
	if (asset == null)
		return { ...prerequisite_manual('no verifiable engine asset for this platform'), prerequisite };
	let recovery = null;
	if (installed.version != null) {
		let prior = prerequisite_asset(selected.manifest, plat, true);
		if (prior == null || prior.version != installed.version)
			return { ...prerequisite_manual('no exact engine recovery asset (including package revision)'), prerequisite };
		recovery = download_asset(opts, selected.urls, prior, prior.url);
		if (!recovery.ok)
			return { ...prerequisite_manual('exact engine recovery asset failed verification'), prerequisite };
	}
	let downloaded = download_asset(opts, selected.urls, asset, `new-${asset.url}`);
	if (!downloaded.ok)
		return { ...downloaded, prerequisite, recovery };
	if (!budget_ready()) {
		discard_asset(downloaded.path);
		discard_asset(recovery?.path);
		return { ...incomplete(), prerequisite };
	}
	log.event('notice', 'UPDATE_STARTED', { package: 'aether-dns', version: asset.version });
	let installed_new = install_package(ctx, plat.pm, downloaded.path, installed.version != null);
	discard_asset(downloaded.path);
	let transaction = { ok: true, changed: true, prerequisite, recovery, original: installed.version };
	prerequisite.version = asset.version;
	prerequisite.action = 'installed';
	if (!installed_new.ok || !verify_installed_version(ctx, plat.pm, 'aether-dns', asset.version))
		return { ...transaction, ok: false, exit: 1, code: 'UPDATE_VERIFY_FAILED',
			detail: installed_new.detail ?? 'engine installed version mismatch' };
	log.event('notice', 'UPDATE_INSTALLED', { package: 'aether-dns', version: asset.version });
	return transaction;
}

function prerequisite_rollback(ctx, plat, transaction) {
	let restored;
	if (transaction.original != null) {
		restored = install_package(ctx, plat.pm, transaction.recovery.path, true).ok
			&& verify_installed_version(ctx, plat.pm, 'aether-dns', transaction.original);
	}
	else {
		let argv = [ ctx.pm_bin, plat.pm == 'opkg' ? 'remove' : 'del', 'aether-dns' ];
		restored = run(argv, { timeout: C.JOB_TIMEOUT_SECS }).code == 0
			&& verify_installed_version(ctx, plat.pm, 'aether-dns', null);
	}
	if (restored) {
		transaction.prerequisite.action = 'rolled_back';
		transaction.prerequisite.version = transaction.original;
	}
	return restored;
}

function install_target(opts, selected, plat, target, install) {
	// Gate on this hop, not manifest current: a legacy bridge can lead to a >=1.0.0 terminal.
	if (!budget_ready())
		return incomplete();
	let order = component_version.version_cmp(target, C.PREREQ_ENGINE_FROM_VERSION);
	if (order == null || order < 0)
		return install();
	let ctx = selected.ctx;
	let fallback = { package: 'aether-dns', version: null, action: 'manual_required' };
	let before = backend_instance(ctx);
	let transaction = prerequisite_prepare(opts, selected, plat);
	let prerequisite = transaction.prerequisite ?? fallback;
	let result = transaction.ok ? install() : transaction;
	// Companion failures leave the verified backend installed: never remove its dependency.
	let companion_failed = false;
	for (let package, status in result.value?.companions ?? {})
		if (status == 'failed')
			companion_failed = true;
	if (result.ok && transaction.changed && result.value?.from == result.value?.to) {
		let activation = backend_verify(ctx, opts, before, true);
		if (!activation.ok) {
			let detail = (activation.preserve ? (activation.unchanged ? 'INSTANCE_UNCHANGED: ' : 'INSTANCE_UNCONFIRMED: ') : '') +
				'engine-only installation not activated; ' + sprintf('%.J', {
					before: backend_diagnostic(before), after: backend_diagnostic(activation.after),
					installed: result.value.to, recovery_rc: activation.recovery_rc });
			result = { ...result, ok: false, exit: 1, code: 'UPDATE_VERIFY_FAILED', detail,
				value: { ...result.value, ok: false, code: 'UPDATE_VERIFY_FAILED', detail } };
			log.event('error', 'UPDATE_VERIFY_FAILED', { package: C.PROG, detail });
		}
		else {
			result.value.code = null;
			result.code = null;
		}
	}
	let protected_instance = index(result.detail ?? '', 'INSTANCE_UNCHANGED:') == 0 ||
		index(result.detail ?? '', 'INSTANCE_UNCONFIRMED:') == 0;
	if (!result.ok && transaction.changed && !companion_failed && !protected_instance) {
		if (!prerequisite_rollback(ctx, plat, transaction))
			result.detail = (result.detail ?? result.code) + '; engine rollback failed';
		// Dependency recovery must obey the same no-disruption instance policy.
		backend_verify(ctx, opts, before, true);
	}
	if (transaction.recovery?.path != null)
		discard_asset(transaction.recovery.path);
	if (result.ok && !transaction.changed && result.value?.from == target && result.value?.to == target) {
		if (index(values(result.value.companions ?? {}), 'installed') < 0) {
			result.code = 'UPDATE_UP_TO_DATE';
			result.value.code = 'UPDATE_UP_TO_DATE';
		}
	}
	return prerequisite_result(result, prerequisite);
}

function continue_chain(opts, ctx, name, before, installed, remaining) {
	while (true) {
		// Check actual progress independently of bridge_plan: even a changed signed chain
		// must not authorize a repeated/non-forward handoff or extend the original hop cap.
		if (!version_newer(installed, before) || remaining <= 0)
			return group_failure('BRIDGE_UNAVAILABLE', 'bridge did not advance or hop limit exhausted');
		if (!budget_ready())
			return incomplete();
		let cli = ctx.bin_dir ? `${ctx.bin_dir}/${C.PROG}` : C.UPDATE_CHAIN_CLI;
		// Preserve subsecond precision explicitly across the process boundary;
		// rounding a deadline must never silently replenish an exhausted budget.
		let deadline_text = sprintf('%.9f', chain_deadline);
		let argv = [ 'env', `AETHER_PROXY_CHAIN_DEADLINE=${deadline_text}`,
			`AETHER_PROXY_CHAIN_LEFT=${remaining}`, `AETHER_PROXY_CHAIN_FROM=${before}`,
			cli, 'update', 'package', name, '--json' ];
		for (let option, key in { '--confdir': 'confdir', '--run-dir': 'run_dir',
			'--sys-root': 'sys_root', '--bin-dir': 'bin_dir' })
			if (opts[key] != null)
				push(argv, option, opts[key]);
		// The installed CLI owns all subsequent semantics, including a new verified manifest.
		// Do not put an ancestor deadline around the child's admitted flash writes.
		// The fresh CLI owns admission and each command keeps its original timeout.
		let child = run(argv, { quiet: true });
		if (child.timed_out || budget_left() <= 0)
			return incomplete();
		let value = null;
		try { value = json(child.stdout); }
		catch (e) {
			log.event('error', 'CMD_FAILED', { cmd: 'update package (handoff)', rc: child.code,
				stderr: `invalid CLI result: ${e}` });
		}
		if (type(value) != 'object' || type(value.ok) != 'bool')
			return group_failure('CMD_FAILED', `installed CLI exited ${child.code}: ${trim(child.stderr)}`);
		if (!value.ok || child.code != 0 || value.code != 'BRIDGE_INSTALLED')
			return { ok: value.ok && child.code == 0, exit: child.code, code: value.code,
				detail: value.detail, value };
		// Released CLIs may still return after a single hop. Schedule their successor,
		// rather than requiring old published code to understand our internal context.
		let plat = platform(ctx);
		if (!plat.ok)
			return plat;
		let actual = installed_version(ctx, plat.pm, C.PROG);
		if (!actual.ok || type(actual.version) != 'string' || !version_newer(actual.version, installed))
			return group_failure('BRIDGE_UNAVAILABLE', 'cannot verify handoff progress');
		if (!(value.steps_remaining > 0))
			return { ok: true, exit: 0, code: value.code, detail: value.detail, value };
		before = installed;
		installed = actual.version;
		remaining--;
	}
}

function package_update_selected(opts, name, previous, selected) {
	opts ??= {};
	if (index(C.UPDATE_PACKAGES, name) < 0) {
		log.set_run_dir(opts.run_dir ?? system_path(opts.sys_root ?? '', C.RUN_DIR));
		return { ok: false, code: 'USAGE', exit: 2, detail: `unsupported package '${name}'` };
	}
	// Reject before fetching anything, including for callers that bypass the CLI parser.
	// Older backend/UI packages may not understand the current configuration (docs/08).
	if (previous == true && name != C.XRAY_CORE_PACKAGE)
		return { ok: false, code: 'USAGE', exit: 2,
			detail: `--previous is only supported for ${C.XRAY_CORE_PACKAGE}` };
	if (!selected.ok)
		return selected;
	let ctx = selected.ctx;
	let plat = platform(ctx);
	if (!plat.ok)
		return plat;
	let arch = plat.arch, pm = plat.pm;
	let together = previous != true && (name == C.PROG || name == C.UPDATE_COMPANIONS[0]);
	let primary = together ? C.PROG : name;
	if (previous != true && index(keys(selected.manifest), 'compatibility') >= 0
		&& (primary == C.PROG || index(C.UPDATE_COMPANIONS, name) >= 0)) {
		let installed = installed_version(ctx, pm, C.PROG);
		if (!installed.ok)
			return group_failure('CMD_FAILED', installed.detail);
		let plan = bridge_plan(selected.manifest, installed.version, arch, pm);
		if (!plan.ok)
			return group_failure(plan.code, plan.detail);
		if (!plan.active) {
			// A newer backend is unknown to this terminal's pages: retain the
			// original no-op rather than pairing it with older companion assets.
			if (installed.version == selected.manifest.packages[C.PROG].current.version) {
				let result = terminal_companions(opts, ctx, selected, plat, name, together, installed.version);
				if (result != null)
					return result;
			}
			return { ok: true, exit: 0, value: { ok: true, package: C.PROG,
				from: installed.version, to: installed.version, rolled_back: false, code: 'UPDATE_UP_TO_DATE' } };
		}
		if (plan.active) {
			// Even direct CLI requests for a page/translation cannot pull target
			// assets across a pending backend bridge. Intermediate steps contain
			// only a backend; old pages remain compatible with the new backend.
			let old = selected.manifest.packages[C.PROG];
			let rollback = plan.rollback ?? (old.previous?.version == installed.version ? old.previous : null);
			let staged = { ...selected, bridge_step: true, manifest: { ...selected.manifest,
				packages: { ...selected.manifest.packages, [C.PROG]: { current: plan.next, previous: rollback } } } };
			let remaining = getenv('AETHER_PROXY_CHAIN_LEFT');
			let limit = remaining == null ? plan.remaining : min(+remaining, plan.remaining);
			if (limit <= 0)
				return group_failure('BRIDGE_UNAVAILABLE', 'bridge hop limit exhausted');
			let result = install_target(opts, selected, plat, plan.next.version,
				() => plan.remaining == 1
					? update_together(opts, ctx, staged, plat, plan.next.asset)
					: install_with_rollback(opts, ctx, staged, C.PROG, arch, pm, plan.next.asset, false));
			if (result.ok) {
				result.value.code = 'BRIDGE_INSTALLED';
				result.value.steps_remaining = plan.remaining - 1;
				log.event('notice', 'BRIDGE_INSTALLED', { package: C.PROG, version: plan.next.version });
			}
			write_updates(ctx, selected, plat);
			if (!result.ok)
				return result;
			if (plan.remaining > 1)
				return continue_chain(opts, ctx, name, installed.version, plan.next.version, limit - 1);
			return result;
		}
	}
	let asset = package_asset(selected.manifest, primary, arch, pm, previous == true);
	if (asset == null) {
		log.event('error', 'ARCH_UNSUPPORTED', { arch });
		let detail = `no ${pm} asset for ${primary} on ${arch}`;
		// No usable backend asset: refuse the whole group rather than update pages against an
		// unknown backend (docs/08 "更新一起更新", settled in the T9.38 review).
		return together ? group_failure('ARCH_UNSUPPORTED', detail)
			: { ok: false, code: 'ARCH_UNSUPPORTED', exit: 1, detail };
	}
	let result = together
		? install_target(opts, selected, plat, asset.version,
			() => update_together(opts, ctx, selected, plat, asset))
		: install_with_rollback(opts, ctx, selected, name, arch, pm, asset, previous);
	// Installed versions changed (or were restored): refresh updates.json so LuCI does not keep
	// offering what was just installed. The install outcome stands even if the refresh fails.
	let refreshed = write_updates(ctx, selected, plat);
	if (!refreshed.ok)
		log.event('error', 'CMD_FAILED', { cmd: 'update check (refresh after install)', rc: refreshed.exit, stderr: refreshed.detail });
	return result;
}

export function package_update(opts, name, previous) {
	opts ??= {};
	// Argument rejection stays ahead of manifest IO, including --previous policy.
	if (index(C.UPDATE_PACKAGES, name) < 0 || (previous == true && name != C.XRAY_CORE_PACKAGE))
		return package_update_selected(opts, name, previous, null);
	log.set_run_dir(opts.run_dir ?? system_path(opts.sys_root ?? '', C.RUN_DIR));
	let now = clock(true);
	if (now == null)
		return incomplete();
	let inherited = getenv('AETHER_PROXY_CHAIN_DEADLINE');
	let left = getenv('AETHER_PROXY_CHAIN_LEFT');
	if (inherited != null && match(inherited, /^[0-9]+(\.[0-9]+)?$/) == null)
		return group_failure('BRIDGE_UNAVAILABLE', 'invalid bridge deadline');
	if (left != null && match(left, /^[0-9]+$/) == null)
		return group_failure('BRIDGE_UNAVAILABLE', 'invalid bridge hop limit');
	chain_deadline = now[0] + now[1] / 1000000000.0 + C.JOB_TIMEOUT_SECS;
	if (inherited != null)
		chain_deadline = min(chain_deadline, +inherited);
	if (budget_left() <= 0) {
		chain_deadline = null;
		return incomplete();
	}
	let selected = fetch_manifest(opts);
	let before = getenv('AETHER_PROXY_CHAIN_FROM');
	if (selected.ok && before != null) {
		let plat = platform(selected.ctx);
		if (!plat.ok)
			return plat;
		let installed = installed_version(selected.ctx, plat.pm, C.PROG);
		if (!installed.ok || type(installed.version) != 'string' || !version_newer(installed.version, before))
			return group_failure('BRIDGE_UNAVAILABLE', 'installed backend did not strictly advance');
	}
	// Budget gates admission; once package_update_selected() returns, preserve the
	// completed success or failure (and rollback details) even if the deadline passed.
	let result = package_update_selected(opts, name, previous, selected);
	chain_deadline = null;
	return result;
};
