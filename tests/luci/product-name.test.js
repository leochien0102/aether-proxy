'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { loadModule, createDocument, element } = require('./loader');
const resources = path.resolve(__dirname, '../../luci-app-aether-proxy/htdocs/luci-static/resources');
const baseclass = { extend: object => object };
const { spawnSync } = require('node:child_process');
const ROOT = path.resolve(__dirname, '../..');
const UCODE = path.join(ROOT, 'tests/host/ucode');
const uiRoot = path.join(ROOT, 'luci-app-aether-proxy/root');

function ucode(source) {
	return spawnSync(UCODE, ['-e', source], { cwd: ROOT, encoding: 'utf8' });
}

function ucodeFile(file, compile = false) {
	return spawnSync(UCODE, [...(compile ? ['-c', '-o', '/dev/null'] : []), file], { cwd: ROOT, encoding: 'utf8' });
}

test('product name: compile the actual installed sync module with its unchanged relative import', () => {
	const result = ucodeFile(path.join(uiRoot, 'usr/share/aether-proxy-ui/sync.uc'), true);
	assert.equal(result.status, 0, result.stderr);
});

test('product name: real ucode server validator agrees with browser on Unicode and malformed UTF-8', () => {
	const samples = ['', '　 name 🚀　', '🚀'.repeat(24), '🚀'.repeat(25), '👩‍💻', 'System', 'Network',
		'Aether Proxy', '%s $&', '<script>', '&lt;', 'x\u0000', '\nfoo', 'x\u0085', 'x\u202e', 'x\u2060', [], 1];
	const p = product();
	const result = ucode(`import { normalize } from '${uiRoot}/usr/share/aether-proxy-ui/name.uc';
		let samples = json(${JSON.stringify(JSON.stringify(samples))});
		printf('%J', map(samples, normalize));`);
	assert.equal(result.status, 0, result.stderr);
	assert.deepEqual(JSON.parse(result.stdout), samples.map(p.normalize));
	const invalid = ucode(`import { normalize } from '${uiRoot}/usr/share/aether-proxy-ui/name.uc';
		printf('%J', map([chr(0xc0, 0x80), chr(0xed, 0xa0, 0x80), chr(0xf4, 0x90, 0x80, 0x80), chr(0xe2)], normalize));`);
	assert.equal(invalid.status, 0, invalid.stderr);
	assert.deepEqual(JSON.parse(invalid.stdout), [null, null, null, null]);
});

test('product name: real server sync is atomic, idempotent, default-safe and reads only committed UI config', t => {
	const dir = fs.mkdtempSync(path.join(require('node:os').tmpdir(), 'ap-product-name-'));
	t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
	const configdir = path.join(dir, 'config');
	fs.mkdirSync(configdir);
	const target = path.join(dir, 'menu.json');
	const template = path.join(dir, 'template.json');
	const original = fs.readFileSync(path.join(uiRoot, 'usr/share/luci/menu.d/luci-app-aether-proxy.json'), 'utf8');
	fs.writeFileSync(template, original);
	fs.writeFileSync(target, original);
	const moduleDir = path.join(dir, 'module');
	fs.cpSync(path.join(uiRoot, 'usr/share/aether-proxy-ui'), moduleDir, { recursive: true });
	const script = path.join(moduleDir, 'sync.uc');
	const source = fs.readFileSync(script, 'utf8')
		.replace("'/usr/share/luci/menu.d/luci-app-aether-proxy.json'", JSON.stringify(target))
		.replace("'/usr/share/aether-proxy-ui/menu.json'", JSON.stringify(template))
		.replace('cursor()', `cursor(${JSON.stringify(configdir)})`);
	fs.writeFileSync(script, source);
	assert.match(source, /from '\.\/name\.uc'/);
	const run = value => {
		fs.writeFileSync(path.join(configdir, 'aetherproxy_ui'), "config ui 'main'\n" +
			(value == null ? '' : " option display_name '" + value + "'\n"));
		const result = ucodeFile(script);
		assert.equal(result.status, 0, result.stderr);
		return JSON.parse(fs.readFileSync(target, 'utf8'));
	};
	for (const name of ['System', 'Network', 'Aether Proxy', '中文 English 123 🚀']) {
		const before = fs.statSync(target).ino;
		const menu = run('　' + name + ' ');
		assert.equal(menu['admin/services/aether-proxy'].title, '\u2060' + name);
		assert.notEqual(fs.statSync(target).ino, before, 'dispatcher file-list hash changes even in the same second');
		const stable = fs.statSync(target).ino;
		run(name);
		assert.equal(fs.statSync(target).ino, stable, 'unchanged sync does not write flash');
		menu['admin/services/aether-proxy'].title = 'Aether Proxy';
		assert.deepEqual(menu, JSON.parse(original), 'all internal paths, actions, ACLs and other titles stay intact');
	}
	for (const value of [null, '', '　 ', '<img>', 'x'.repeat(25)])
		assert.equal(run(value)['admin/services/aether-proxy'].title, 'Aether Proxy');
	const good = fs.readFileSync(target, 'utf8');
	fs.unlinkSync(template);
	const failed = ucodeFile(script);
	assert.notEqual(failed.status, 0);
	assert.equal(fs.readFileSync(target, 'utf8'), good, 'generation failure preserves a valid default entry');
	assert.equal(fs.readdirSync(dir).some(file => file.endsWith('.tmp')), false);
});

function product(menu, document = createDocument(), window = {}) {
	return loadModule(path.join(resources, 'aether-proxy/product-name.js'), { baseclass, ui: { menu } }, { window, document });
}

function menuFor(value) {
	return { load: async () => ({ children: { admin: { children: { services: { children: {
		'aether-proxy': { title: value, satisfied: true }
	} } } } } }) };
}

global._ = text => text === 'Aether Proxy' ? '以太跃迁' : text;

test('product name: Unicode code points, whitespace, controls, injection and malformed strings', () => {
	const p = product();
	for (const name of ['中文 English 123 🚀', 'System', 'Network', 'Aether Proxy', '%s %d', '👩‍💻'])
		assert.equal(p.normalize('　 ' + name + '  '), name);
	assert.equal(p.normalize('🚀'.repeat(24)), '🚀'.repeat(24));
	assert.equal(p.normalize('🚀'.repeat(25)), null);
	assert.equal(p.normalize('　 '), '');
	for (const name of ['x\ny', '\tname', 'a\x00', 'a\x7f', 'a\x85', '<img src=x>', '&lt;', 'x\u202ey', 'x\u2060', '\ud800', ['name']])
		assert.equal(p.normalize(name), null, JSON.stringify(name));
});

test('product name: reuse the native menu promise without fetches or timeout timers', async () => {
	let calls = 0, resolve;
	const existing = new Promise(done => { resolve = done; });
	const document = { title: 'router | Overview | LuCI' };
	assert.doesNotMatch(fs.readFileSync(path.join(resources, 'aether-proxy/product-name.js'), 'utf8'), /\b(?:fetch|setTimeout|AbortController)\s*\(/);
	const p = product({ load: () => { calls++; return existing; } }, document,
		{ fetch: () => { throw new Error('must not fetch'); }, setTimeout: () => { throw new Error('must not set timeout'); } });
	const first = p.load();
	assert.equal(p.load(), first);
	resolve(await menuFor('\u2060System').load());
	await first;
	assert.equal(calls, 1);
	assert.equal(p.name(), 'System');
	assert.equal(document.title, 'router | Overview | LuCI | System');
	assert.equal(p.format('%s conflicts with %s.', '%s $&', 'System'), '%s $& conflicts with System.');
});

test('product name: config loading starts in parallel with the existing menu promise', async () => {
	let ready, loads = 0;
	const waiting = new Promise(resolve => { ready = resolve; });
	const ap = loadModule(path.join(resources, 'aether-proxy/common.js'), {
		baseclass, rpc: { declare: () => () => {} }, ui: {},
		uci: { load: async () => { loads++; return 'loaded'; } },
		'aether-proxy.product-name': { load: () => waiting }
	}, { window: {}, document: createDocument() });
	const loading = ap.load_config();
	await new Promise(resolve => setImmediate(resolve));
	assert.equal(loads, 1, 'UCI is not serialized behind menu loading');
	ready();
	assert.equal(await loading, 'loaded');
});

test('product name: append once without rewriting any theme ordering or a colliding hostname/page', async () => {
	for (const initial of ['Aether Proxy | Overview | 以太跃迁 | LuCI', 'router | Aether Proxy | Logs | LuCI',
		'Overview | Aether Proxy | LuCI', 'Network | System | LuCI']) {
		for (const name of ['%s', 'Aether Proxy', 'System', 'Network']) {
			const document = { title: initial };
			let navigated;
			const p = product(menuFor('\u2060' + name), document, { addEventListener: (type, fn) => { navigated = fn; } });
			await p.load();
			await p.load();
			navigated();
			assert.equal(document.title, initial + ' | ' + name);
		}
	}
});

test('product name: missing, illegal or failed applied menu safely uses translated default', async () => {
	for (const value of [null, 'Aether Proxy', '\u2060<img>', '\u2060' + 'x'.repeat(25)]) {
		const p = product(menuFor(value));
		await p.load();
		assert.equal(p.name(), '以太跃迁');
	}
	const p = product({ load: async () => { throw new Error('offline'); } });
	await p.load();
	assert.equal(p.name(), '以太跃迁');
});

test('product name: related notices use literal custom text, never a translation key or format string', async t => {
	const original = global._;
	t.after(() => { global._ = original; });
	const name = 'System %s';
	global._ = text => { assert.notEqual(text, name); return text; };
	const p = product(menuFor('\u2060' + name));
	await p.load();
	const modules = { baseclass, 'aether-proxy.product-name': p };
	for (const name of ['conflicts', 'logs', 'latency'])
		modules['aether-proxy.model.' + name] = loadModule(path.join(resources, 'aether-proxy/model/' + name + '.js'), modules, {});
	const model = loadModule(path.join(resources, 'aether-proxy/model/overview.js'), modules, {});
	const view = model.build({ state: 'running', notices: [{ code: 'CONFLICT_ENABLED', args: { plugin: 'passwall' } }] });
	assert.ok(view.notices[0].endsWith('conflict with System %s.'), view.notices[0]);
});

test('product name: UI-only Save/clear touch only the independent configuration, never proxy defaults', async () => {
	const { renderPage } = require('./form-defaults-harness');
	for (const [saved, input, expected] of [
		[undefined, '　中文 English 123 🚀 ', ['set', 'aetherproxy_ui', 'main', 'display_name', '中文 English 123 🚀']],
		['System', '', ['unset', 'aetherproxy_ui', 'main', 'display_name']],
		['Network', '　 ', ['unset', 'aetherproxy_ui', 'main', 'display_name']]
	]) {
		const h = await renderPage('advanced', false, undefined, { uiData: { main: { display_name: saved } } });
		const option = h.options.find(o => o.option === 'display_name');
		assert.deepEqual(h.sections[0].map.parsechain, ['aetherproxy', 'aetherproxy_ui']);
		option.inputs.main = input;
		await h.parse();
		assert.deepEqual(h.calls, [expected]);
	}
	const h = await renderPage('advanced', false, undefined, { uiData: { main: { display_name: 'System' } } });
	await h.parse();
	assert.deepEqual(h.calls, [], 'untouched name never stages a change');
	const option = h.options.find(o => o.option === 'display_name');
	option.inputs.main = '<img>';
	await assert.rejects(h.parse(), /invalid input/);
	assert.deepEqual(h.calls, [], 'invalid name never stages a change');
});

test('product name: native apply flushes persisted menu; Save/revert do not publish a name', () => {
	const document = createDocument();
	let flushes = 0;
	loadModule(path.join(resources, 'aether-proxy/common.js'), {
		baseclass, rpc: { declare: () => () => {} }, uci: {},
		ui: { menu: { flushCache: () => flushes++ } }
	}, { window: {}, document });
	document.emit('uci-saved');
	document.emit('uci-reverted');
	assert.equal(flushes, 0);
	document.emit('uci-applied');
	assert.equal(flushes, 1, 'next ordinary document, including a non-product page, reloads the menu');
	const acl = JSON.parse(fs.readFileSync(path.join(uiRoot, 'usr/share/rpcd/acl.d/luci-app-aether-proxy.json')));
	for (const permission of ['read', 'write'])
		assert.deepEqual(acl['luci-app-aether-proxy'][permission].uci, ['aetherproxy', 'aetherproxy_ui']);
	const init = fs.readFileSync(path.join(uiRoot, 'etc/init.d/aether-proxy-ui'), 'utf8');
	assert.match(init, /procd_add_reload_trigger aetherproxy_ui/);
	assert.doesNotMatch(init, /(?:restart|reload).*aether-proxy\b|aetherproxy\s/);
	assert.match(fs.readFileSync(path.join(ROOT, 'luci-app-aether-proxy/Makefile'), 'utf8'),
		/\/etc\/config\/aetherproxy_ui/);
});

test('product name: simulated persisted menu survives refresh until apply, then reloads on another page', async () => {
	let persisted = null, backend = await menuFor('Aether Proxy').load(), requests = 0;
	const title = tree => tree.children.admin.children.services.children['aether-proxy'].title;
	function make() {
		let current;
		return {
			load() {
				if (current) return Promise.resolve(current);
				if (persisted) return Promise.resolve(current = persisted);
				requests++;
				return current = Promise.resolve().then(() => {
					persisted = JSON.parse(JSON.stringify(backend));
					return current = persisted;
				});
			},
			flushCache() { persisted = null; }
		};
	}
	const first = make(), themeLoading = first.load(), p = product(first);
	await p.load();
	assert.equal(title(await themeLoading), 'Aether Proxy');
	assert.equal(requests, 1, 'theme and product share one in-flight menu request');
	backend = await menuFor('\u2060System').load();
	assert.equal(title(await make().load()), 'Aether Proxy', 'old-red: a plain refresh retains the stale cache');
	const document = createDocument();
	loadModule(path.join(resources, 'aether-proxy/common.js'), {
		baseclass, rpc: { declare: () => () => {} }, uci: {}, ui: { menu: first }
	}, { window: {}, document });
	document.emit('uci-saved');
	assert.equal(title(await make().load()), 'Aether Proxy', 'Save does not publish the name');
	document.emit('uci-applied');
	const fresh = make();
	assert.equal(title(await fresh.load()), '\u2060System');
	const applied = product(fresh);
	await applied.load();
	assert.equal(applied.name(), 'System');
	assert.equal(requests, 2);
});

test('product name: simulated theme translation boundary leaves colliding custom names literal', async () => {
	const translate = value => ({ System: '系统', Network: '网络', 'Aether Proxy': '以太跃迁' })[value] || value;
	for (const name of ['System', 'Network', 'Aether Proxy', '中文 123 🚀']) {
		const tree = await menuFor('\u2060' + name).load();
		const menuTitle = tree.children.admin.children.services.children['aether-proxy'].title;
		const link = element('a', {}, [translate(menuTitle)]);
		assert.equal(link.textContent, '\u2060' + name);
		const p = product({ load: async () => tree });
		await p.load();
		assert.equal(p.name(), name, 'the menu-only marker never reaches product text');
	}
});

test('product name: all user-facing product references go through the shared name', () => {
	const errors = [];
	function visit(dir) {
		for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
			const file = path.join(dir, entry.name);
			if (entry.isDirectory()) visit(file);
			else if (file.endsWith('.js') && entry.name !== 'product-name.js') {
				const source = fs.readFileSync(file, 'utf8');
				for (const match of source.matchAll(/'([^'\n]*Aether Proxy[^'\n]*)'/g))
					errors.push(path.relative(resources, file) + ': ' + match[1]);
			}
		}
	}
	visit(resources);
	assert.deepEqual(errors, []);
});
