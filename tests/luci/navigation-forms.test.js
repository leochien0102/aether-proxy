'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { execFileSync } = require('node:child_process');
const { loadModule, createRpc, element } = require('./loader');
const COMMON = path.resolve(__dirname, '../../luci-app-aether-proxy/htdocs/luci-static/resources/aether-proxy/common.js');
const SDK = '/workspace/openwrt/openwrt-actions/shared/feeds/luci/modules/luci-base/htdocs/luci-static/resources/';
const flush = () => new Promise(resolve => setImmediate(resolve));
function deferred() {
	let resolve, reject;
	const promise = new Promise((a, b) => { resolve = a; reject = b; });
	return { promise, resolve, reject };
}
function target() {
	const listeners = new Map();
	return {
		addEventListener(type, fn) {
			if (!listeners.has(type)) listeners.set(type, new Set());
			listeners.get(type).add(fn);
		},
		removeEventListener(type, fn) { listeners.get(type)?.delete(fn); },
		emit(type, event = {}) { for (const fn of [...(listeners.get(type) || [])]) fn(event); }
	};
}
function setup(t) {
	t.mock.timers.enable({ apis: ['setTimeout', 'setInterval', 'Date'] });
	const window = { ...target(), navigation: target(), setTimeout() {} };
	const document = target();
	const ap = loadModule(COMMON, { baseclass: { extend: value => value }, rpc: createRpc(), ui: {}, uci: {} },
		{ window, document });
	return { ap, window, document, navigate() {
		const controller = new AbortController();
		window.navigation.emit('navigate', { destination: { sameDocument: false }, downloadRequest: null,
			signal: controller.signal });
		return controller;
	} };
}

test('shared module initializes without a browser window (unchanged offline regression)', () => {
	assert.match(execFileSync(process.execPath, [path.resolve(__dirname, '../offline/test_tcp_revoke_events.js')],
		{ encoding: 'utf8' }), /TCP_REVOKE user event visibility: PASS/);
});

test('initial form permission rejection stays pending while departing, then checks permissions again', async t => {
	const h = setup(t), first = deferred();
	let attempts = 0, notifications = 0, rendered;
	const map = { render() { return ++attempts === 1 ? first.promise : Promise.resolve({ readonly: true }); } };
	const original = map.render;
	const request = h.ap.render_form(map).then(node => { rendered = node; }, error => { notifications++; throw error; });
	await flush(); const nav = h.navigate();
	first.reject(new Error('No related RPC reply'));
	await flush();
	assert.equal(notifications, 0, 'LuCI.view must not receive the navigation rejection');
	assert.equal(attempts, 1, 'no background render/access retry while leaving');
	assert.equal(rendered, undefined);
	nav.abort(); await request;
	assert.deepEqual(rendered, { readonly: true });
	assert.equal(attempts, 2);
	assert.equal(map.render, original, 'the helper never patches the instance or its prototype');
});

test('normal form rejection, persistent permission error and synchronous render failures are not swallowed', async t => {
	const h = setup(t);
	for (const error of [new Error('Permission denied'), new Error('No related RPC reply'), new SyntaxError('bad JSON')]) {
		let attempts = 0;
		await assert.rejects(h.ap.render_form({ render() { attempts++; throw error; } }), value => value === error);
		assert.equal(attempts, 1, 'staying on the page never adds a generic retry');
	}
	const first = deferred(), error = new Error('still denied');
	let attempts = 0;
	const request = h.ap.render_form({ render() { return ++attempts === 1 ? first.promise : Promise.reject(error); } });
	const rejected = assert.rejects(request, value => value === error);
	await flush(); const nav = h.navigate(); first.reject(new Error('aborted'));
	await flush(); nav.abort(); await rejected;
	assert.equal(attempts, 2);
});

test('first rendering waits before dispatch and resumes after blocked navigation or BFCache', async t => {
	const h = setup(t);
	for (const restore of ['blocked', 'bfcache']) {
		let attempts = 0;
		h.navigate();
		const request = h.ap.render_form({ render() { attempts++; return Promise.resolve('form'); } });
		await flush(); assert.equal(attempts, 0);
		if (restore === 'bfcache') {
			h.window.emit('pagehide', { persisted: true });
			t.mock.timers.tick(60000); await flush();
			assert.equal(attempts, 0);
			h.window.emit('pageshow', { persisted: true });
		}
		else t.mock.timers.tick(10000);
		assert.equal(await request, 'form');
		assert.equal(attempts, 1);
	}
});

test('successful form rendering across navigation is delivered once without re-rendering or changing save/reset', async t => {
	const h = setup(t), first = deferred();
	let renders = 0, writes = 0, resets = 0, delivered;
	const map = {
		render() { renders++; return first.promise; },
		save() { writes++; return Promise.reject(new Error('save failed')); },
		reset() { resets++; return 'reset'; }
	};
	const save = map.save, reset = map.reset;
	const request = h.ap.render_form(map).then(node => { delivered = node; });
	await flush(); const nav = h.navigate();
	first.resolve('form with drafts'); await flush();
	assert.equal(delivered, undefined);
	await assert.rejects(map.save(), /save failed/);
	assert.equal(map.reset(), 'reset');
	nav.abort(); await request;
	assert.equal(delivered, 'form with drafts');
	assert.equal(renders, 1);
	assert.equal(writes, 1);
	assert.equal(resets, 1);
	assert.equal(map.save, save); assert.equal(map.reset, reset);
});

// Load native Map.load/render rather than assuming session.access is in ap.call.
function nativeForm(access) {
	function Base() {}
	Base.extend = function(methods) {
		function Class() {}
		Class.prototype = Object.assign(Object.create(this.prototype), methods);
		Class.extend = this.extend;
		return Object.assign(Class, methods);
	};
	return loadModule(path.join(SDK, 'form.js'), {
		baseclass: Base, rpc: { declare: options => (...args) => {
			assert.equal(options.object, 'session'); assert.equal(options.method, 'access');
			assert.deepEqual(args, ['uci', 'aetherproxy', 'write']);
			return access();
		} }, uci: {}, ui: {}, dom: {}
	}, { L: { env: {}, bind: (fn, self, ...args) => fn.bind(self, ...args),
		resolveDefault: promise => Promise.resolve(promise).catch(() => null) } });
}

// Execute the read-only SDK's actual error reporter, without booting LuCI's DOM.
function nativeErrorReporter(notifications) {
	const source = fs.readFileSync(path.join(SDK, 'luci.js'), 'utf8');
	const start = source.indexOf('\n\t\terror(type, fmt');
	const end = source.indexOf('\n\t\t},', start);
	assert.ok(start >= 0 && end > start);
	const method = source.slice(start, end + 4);
	const LuCI = { prototype: { raise(error) { throw error; } } };
	const classes = { ui: { addNotification: (...args) => notifications.push(args) } };
	return new Function('LuCI', 'classes', 'E', '_', `return ({ ${method} }).error;`)(LuCI, classes, element, text => text);
}

for (const page of ['subscriptions', 'nodes', 'advanced', 'access', 'updates', 'rules']) {
	test(`${page}: initial native Map session.access cannot reach LuCI's danger notification during navigation`,
		{ skip: !fs.existsSync(path.join(SDK, 'form.js')) || !fs.existsSync(path.join(SDK, 'luci.js')) }, async t => {
		const h = setup(t), first = deferred(), notifications = [], maps = [];
		let checks = 0;
		const sdk = nativeForm(() => ++checks === 1 ? first.promise : Promise.resolve(false));
		const originalLoad = sdk.Map.prototype.load, originalRender = sdk.Map.prototype.render;
		const { renderPage } = require('./form-defaults-harness');
		const request = renderPage(page, false, undefined, {
			renderInitial: true, env: { window: h.window, document: h.document },
			common: { render_form: h.ap.render_form },
			onMap(map) {
				maps.push(map);
				map.render = originalRender;
				map.load = originalLoad;
				map.loadChildren = () => Promise.resolve();
			}
		}).catch(nativeErrorReporter(notifications)).then(result => ({ result }), error => ({ error }));
		await flush(); assert.equal(checks, 1);
		const nav = h.navigate();
		first.reject(new Error('No related RPC reply'));
		await flush();
		assert.equal(notifications.length, 0);
		assert.equal(checks, 1);
		nav.abort(); const outcome = await request;
		assert.equal(outcome.error, undefined);
		const result = outcome.result;
		assert.equal(checks, 2, 'the native access check runs again, without a default allow');
		assert.equal(maps[0].readonly, true, 'native access=false makes the recovered map readonly');
		assert.deepEqual(result.calls, [], 'initial rendering never writes configuration');
		assert.equal(notifications.length, 0);
		assert.equal(sdk.Map.prototype.load, originalLoad);
		assert.equal(sdk.Map.prototype.render, originalRender);
	});
}

test('native save is not replayed when its permission reload fails during navigation',
	{ skip: !fs.existsSync(path.join(SDK, 'form.js')) }, async t => {
	const h = setup(t), reload = deferred(), error = new Error('save reload aborted');
	let checks = 0, writes = 0;
	const sdk = nativeForm(() => ++checks === 1 ? Promise.resolve(true) : reload.promise);
	const map = {
		config: 'aetherproxy', data: { load: () => Promise.resolve(), save: () => { writes++; return Promise.resolve(); } },
		loadChildren: () => Promise.resolve(), renderContents: () => Promise.resolve('form'),
		checkDepends() {}, parse: () => Promise.resolve(),
		load: sdk.Map.prototype.load, render: sdk.Map.prototype.render, save: sdk.Map.prototype.save
	};
	await h.ap.render_form(map);
	const saving = assert.rejects(map.save(null, true), value => value === error);
	await flush(); const nav = h.navigate();
	reload.reject(error); await saving;
	assert.equal(writes, 1);
	nav.abort(); await flush();
	assert.equal(writes, 1);
	assert.equal(checks, 2, 'no replay of the save or its reload');
});

test('framework-owned uci.changes rejection still reaches LuCI while plugin form rendering is held',
	{ skip: !fs.existsSync(path.join(SDK, 'luci.js')) }, async t => {
	const h = setup(t), notifications = [], nav = h.navigate();
	const error = new Error('No related RPC reply');
	const frameworkChanges = () => Promise.reject(error);
	await assert.rejects(frameworkChanges().catch(nativeErrorReporter(notifications)), value => value === error);
	assert.equal(notifications.length, 1);
	assert.equal(notifications[0][2], 'danger');
	nav.abort();
});

test('native permission transport error while staying on the page still reaches the unchanged LuCI danger reporter',
	{ skip: !fs.existsSync(path.join(SDK, 'form.js')) || !fs.existsSync(path.join(SDK, 'luci.js')) }, async t => {
	const h = setup(t), notifications = [], error = new Error('No related RPC reply');
	const sdk = nativeForm(() => Promise.reject(error));
	const map = { config: 'aetherproxy', data: { load: () => Promise.resolve() }, loadChildren() {}, renderContents() {},
		load: sdk.Map.prototype.load, render: sdk.Map.prototype.render };
	await assert.rejects(h.ap.render_form(map).catch(nativeErrorReporter(notifications)), value => value === error);
	assert.equal(notifications.length, 1);
	assert.equal(notifications[0][2], 'danger');
	assert.equal(notifications[0][1].tag, 'pre');
	assert.equal(error.reported, true);
	assert.equal(map.readonly, undefined, 'transport errors are not turned into allow/deny replies');
});
