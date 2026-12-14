'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { execFileSync } = require('node:child_process');
const { loadModule, scanRequires } = require('./loader');
const root = path.resolve(__dirname, '../../luci-app-aether-proxy');
const source = path.join(root, 'htdocs/luci-static/resources');
const temporary = fs.mkdtempSync(path.join(os.tmpdir(), 'ap-pages-'));
const resources = path.join(temporary, 'resources');
fs.cpSync(source, resources, { recursive: true });
execFileSync('python3', [path.join(root, 'tools/build-pages.py'), resources]);
process.on('exit', () => fs.rmSync(temporary, { recursive: true, force: true }));
const pages = ['overview', 'nodes', 'access', 'rules', 'advanced', 'updates', 'logs'];
const defaults = {
	handleSave() { return this.edits; },
	handleSaveApply() { return this.edits; },
	handleReset() { return this.edits; }
};
const tick = () => new Promise(resolve => setImmediate(resolve));
function deferred() {
	let resolve, reject;
	const promise = new Promise((yes, no) => { resolve = yes; reject = no; });
	return { promise, resolve, reject };
}
class Target extends EventTarget {
	addEventListener(type, listener, options) {
		(this.registrations ??= []).push(type);
		return super.addEventListener(type, listener, options);
	}
	emit(type, detail = {}) {
		const event = new Event(type, { cancelable: true });
		Object.assign(event, detail);
		this.dispatchEvent(event);
		return event;
	}
}
function harness(name = 'nodes', navigation = true) {
	const window = new Target();
	if (navigation) window.navigation = new Target();
	const requests = [], waiting = [];
	const entry = loadModule(path.join(resources, 'view/aether-proxy', name + '.js'),
		{ view: { extend: object => Object.assign(Object.create(defaults), object) } }, { window, L: { require(module) {
			// Guard must be installed before even the first request.
			if (!requests.length) window.emit('before-request');
			requests.push(module);
			const request = deferred();
			waiting.push(request);
			return request.promise;
		} } });
	return { entry, window, requests, waiting,
		leave() {
			if (!navigation) return window.emit('beforeunload');
			const controller = new AbortController();
			window.navigation.emit('navigate', { destination: { sameDocument: false }, signal: controller.signal });
			return controller;
		},
		finish(page) { waiting.forEach((request, i) => request.resolve(i ? {} : { page })); }
	};
}
test('entry initializes once: all arguments, receiver, return identities and edited methods survive reload', async () => {
	for (const name of pages) {
		const h = harness(name);
		const args = [{ active: () => true }, {}, 'extra'];
		const result = Promise.resolve({});
		let calls = 0;
		const page = {
			load(...received) {
				assert.equal(this, h.entry);
				assert.deepEqual(received, args);
				calls++;
				return result;
			},
			render(...received) {
				assert.equal(this, h.entry);
				assert.deepEqual(received, args);
				return result;
			},
			helper() {}
		};
		// LuCI may bind render before asynchronous load finishes.
		const boundRender = h.entry.render.bind(h.entry);
		const loading = h.entry.load(...args);
		h.finish(page);
		assert.equal(await loading, await result);
		const requests = h.requests.length;
		const listeners = [h.window.registrations.length, h.window.navigation.registrations.length];
		const editedHelper = h.entry.helper = () => 'unsaved';
		const reloaded = h.entry.load(...args);
		assert.equal(h.requests.length, requests, name + ': no second module wave');
		assert.deepEqual([h.window.registrations.length, h.window.navigation.registrations.length], listeners,
			'no second navigation guard');
		assert.equal(reloaded, result, 'subsequent load returns the original promise');
		assert.equal(h.entry.helper, editedHelper);
		assert.equal(boundRender(...args), result);
		assert.equal(h.entry.render(...args), result);
		assert.equal(calls, 2);
		const error = new Error('business failure');
		page.load = function() { assert.equal(this, h.entry); throw error; };
		assert.throws(() => h.entry.load(...args), actual => actual === error);
	}
});
test('concurrent entry loads share initialization but each call reaches the business load', async () => {
	const h = harness();
	const calls = [];
	const first = h.entry.load('first');
	const requests = h.requests.length;
	const second = h.entry.load('second');
	assert.equal(h.requests.length, requests, 'only one initialization wave');
	h.finish({ load(value) { calls.push(value); return value; } });
	assert.deepEqual(await Promise.all([first, second]), ['first', 'second']);
	assert.deepEqual(calls, ['first', 'second']);
});
function realPage(name, modules, window, prepared = true) {
	const file = prepared ? path.join(resources, 'aether-proxy', name + '-page.js')
		: path.join(source, 'view/aether-proxy', name + '.js');
	const text = fs.readFileSync(file, 'utf8');
	const dependencies = scanRequires(text);
	const exported = new Function('window', 'document', 'L', ...dependencies.map(dep => dep.as), text)(
		window, {}, {}, ...dependencies.map(dep => ['baseclass', 'view'].includes(dep.name)
			? { extend: object => object } : modules[dep.name] || {}));
	return prepared ? exported.page : exported;
}
for (const prepared of [false, true]) {
	test(`real overview cold start: luci-loaded Event is not a lifetime (${prepared ? 'generated entry' : 'source view'})`, async () => {
		const h = harness('overview');
		h.window.Event = Event;
		const document = new Target();
		let reads = 0;
		const uci = { load() { reads++; return Promise.resolve(); }, unload() {}, sections() {}, get() {} };
		const ap = loadModule(path.join(source, 'aether-proxy/common.js'), {
			baseclass: { extend: object => object }, rpc: { declare: () => () => {} }, ui: {}, uci
		}, { window: h.window, document });
		const received = [];
		const loadConfig = ap.load_config;
		ap.load_config = function(lifetime) { received.push(lifetime); return loadConfig.call(this, lifetime); };
		const page = realPage('overview', { uci, 'aether-proxy.common': ap }, h.window, prepared);
		const entry = prepared ? h.entry : page;
		// LuCI.view.__init__ when !L.loaded: Promise resolution passes the native Event to load.
		const loading = new Promise(resolve => document.addEventListener('luci-loaded', resolve, { once: true }))
			.then(entry.load.bind(entry));
		loading.catch(() => {}); // Keep the expected old-code rejection observed until the assertion below.
		document.emit('luci-loaded');
		await tick();
		if (prepared) h.finish(page);
		assert.equal((await loading).mode, 'bypass_cn');
		assert.equal(received[0], undefined);
		assert.equal(reads, 1);
		const active = { type: 'luci-loaded', active: () => true };
		await entry.load(active);
		assert.equal(received.at(-1), active, 'a legitimate lifetime is never normalized');
		assert.equal(reads, 2);
		const inactive = { active: () => false };
		await entry.load(inactive);
		assert.equal(received.at(-1), inactive);
		assert.equal(reads, 2, 'inactive lifetime still fences the UCI read');
		await entry.load();
		assert.equal(reads, 3, 'warm start with no argument remains valid');
		for (const other of [new Event('click'), { type: 'luci-loaded' }])
			await assert.rejects(entry.load(other), /active is not a function/,
				'only the native framework event is normalized, not arbitrary invalid arguments');
	});
}
test('real overview entry: switch and periodic config callbacks retain lifetime without reinitializing', async () => {
	const h = harness('overview');
	const lifetimes = [];
	const lifetime = { active: () => true };
	const page = realPage('overview', {
		uci: { unload() {}, sections() {}, get() {} },
		'aether-proxy.common': { load_config(value) { lifetimes.push(value); return Promise.resolve(); } }
	}, h.window);
	const loading = h.entry.load(lifetime);
	h.finish(page);
	await loading;
	const requests = h.requests.length;
	h.entry.lifetime = lifetime;
	const switching = h.entry.readSwitchConfig();
	assert.equal(h.requests.length, requests, 'switch callback uses business load');
	await switching;
	h.entry.acceptedRead = 1;
	const periodic = h.entry.refreshConfig(1, false);
	await tick();
	assert.equal(h.requests.length, requests, 'periodic callback uses business load');
	await periodic;
	assert.deepEqual(lifetimes, [lifetime, lifetime, lifetime]);
});
test('real nodes entry: rebuild preserves callback overrides and performs no module reload', async () => {
	const h = harness('nodes');
	let reads = 0, builds = 0;
	const page = realPage('nodes', {
		uci: { unload() {}, get: () => ({}) }, dom: { content() {} },
		'aether-proxy.common': { load_config() { reads++; return Promise.resolve(); }, call: () => Promise.resolve({ ok: true }) },
		'aether-proxy.subscriptions-block': { refresh_failover() {} }
	}, h.window);
	const loading = h.entry.load();
	h.finish(page);
	await loading;
	const requests = h.requests.length;
	h.entry.buildPage = () => { builds++; return Promise.resolve({}); };
	h.entry.updateProbeColumns = () => {};
	const rebuilding = h.entry.rebuild();
	assert.equal(h.requests.length, requests);
	await rebuilding;
	assert.equal(reads, 2);
	assert.equal(builds, 1, 'rebuild keeps the current view method and state');
});
test('failed entry initialization stays cached across later load calls without retrying modules', async () => {
	const h = harness();
	const error = new Error('HTTP 403');
	const loading = h.entry.load();
	h.waiting[0].reject(error);
	h.finish({});
	await assert.rejects(loading, actual => actual === error);
	const requests = h.requests.length;
	await assert.rejects(h.entry.load('later'), actual => actual === error);
	assert.equal(h.requests.length, requests);
});
test('old-red control: source static module abort escapes before the view can install a guard', async () => {
	const original = fs.readFileSync(path.join(source, 'view/aether-proxy/nodes.js'), 'utf8');
	const requests = scanRequires(original);
	assert.ok(requests.some(request => request.name === 'aether-proxy.common'));
	// LuCI resolves static requires before executing the module factory or load().
	const request = deferred();
	let state = 'pending';
	const error = new Error('XHR request aborted by browser');
	const compiling = Promise.all(requests.map(() => request.promise)).catch(actual => { state = actual; });
	const window = new Target();
	window.emit('beforeunload');
	request.reject(error);
	await compiling;
	assert.equal(state, error, 'old entry immediately exposes the aborted request during departure');
});
for (const name of pages) {
	test(`${name}: packaged lightweight entry delegates state, rendering and every footer handler`, async () => {
		const h = harness(name);
		const marker = {};
		const page = {
			load() { this.edits = marker; return marker; },
			render(data) { assert.equal(this.edits, marker); return data; },
			handleSave(event) { assert.equal(this.edits, marker); return event; },
			handleSaveApply: null,
			handleReset(event) { assert.equal(this.edits, marker); return event; }
		};
		const loading = h.entry.load();
		assert.equal(h.requests[0], `aether-proxy.${name}-page`);
		assert.ok(h.requests.length > 1, 'parallel wave starts before any request resolves');
		assert.equal(new Set(h.requests).size, h.requests.length);
		h.finish(page);
		assert.equal(await loading, marker);
		assert.equal(h.entry.render(marker), marker);
		assert.equal(h.entry.handleSave(marker), marker);
		assert.equal(h.entry.handleSaveApply, null);
		assert.equal(h.entry.handleReset(marker), marker);
		const entryText = fs.readFileSync(path.join(resources, 'view/aether-proxy', name + '.js'), 'utf8');
		assert.deepEqual(scanRequires(entryText).map(r => r.name), ['view']);
		const original = fs.readFileSync(path.join(source, 'view/aether-proxy', name + '.js'), 'utf8');
		const controller = fs.readFileSync(path.join(resources, 'aether-proxy', name + '-page.js'), 'utf8');
		assert.equal(controller, original.replace("'require view';", "'require baseclass';")
			.replace('return view.extend({', 'return baseclass.extend({ page: {').trimEnd().slice(0, -3) + '} });\n');
		// The unchanged controller dependency closure must all start in the same wave.
		const required = new Set();
		function visit(module) {
			if (required.has(module)) return;
			required.add(module);
			for (const dep of scanRequires(fs.readFileSync(path.join(resources, module.replaceAll('.', '/') + '.js'), 'utf8')))
				if (dep.name.startsWith('aether-proxy.')) visit(dep.name);
		}
		visit(h.requests[0]);
		assert.deepEqual([...required].sort(), h.requests.slice().sort());
	});
}
for (const navigation of [true, false]) {
	test(`aborted module request is held only while leaving; restoration rejects original error (${navigation})`, async () => {
		const h = harness('nodes', navigation);
		let state = 'pending';
		const loading = h.entry.load().then(() => { state = 'resolved'; }, error => { state = error; });
		const leaving = h.leave();
		const error = new Error('XHR request aborted by browser');
		h.waiting[0].reject(error);
		h.finish({});
		await tick();
		assert.equal(state, 'pending');
		if (navigation) leaving.abort();
		if (!navigation) {
			// beforeunload without pagehide has the bounded recovery tested below.
			h.window.emit('pagehide');
			h.window.emit('pageshow');
		}
		await loading;
		assert.equal(state, error);
		assert.equal(h.requests.filter(name => name.endsWith('-page')).length, 1, 'never retry cached rejection');
	});
}
test('native footer defaults stay inherited; explicit null disables all three buttons', async () => {
	for (const disabled of [false, true]) {
		const h = harness();
		const page = disabled ? { handleSave: null, handleSaveApply: null, handleReset: null } : {};
		const loading = h.entry.load();
		h.finish(page);
		await loading;
		for (const key of Object.keys(defaults))
			assert.equal(h.entry[key], disabled ? null : defaults[key]);
	}
});
test('stay: genuine abort and non-abort failures remain visible, even during navigation', async () => {
	for (const [message, leave] of [['XHR request aborted by browser', false], ['HTTP 403', true]]) {
		const h = harness();
		const loading = h.entry.load();
		if (leave) h.leave();
		const error = new Error(message);
		h.waiting[0].reject(error);
		h.finish({});
		await assert.rejects(loading, actual => actual === error);
	}
});
test('BFCache freezes successful delivery and restores the same controller without reload', async () => {
	const h = harness();
	let loaded = 0;
	const loading = h.entry.load();
	h.window.emit('pagehide');
	h.finish({ load() { loaded++; } });
	await tick();
	assert.equal(loaded, 0);
	h.window.emit('pageshow');
	await loading;
	assert.equal(loaded, 1);
});
test('navigation guard is installed before requests and prevented navigation releases it', async () => {
	const h = harness();
	h.window.addEventListener('before-request', () => h.leave());
	let loaded = false;
	const loading = h.entry.load().then(() => { loaded = true; });
	h.finish({});
	await tick();
	assert.equal(loaded, false);
	const controller = new AbortController();
	h.window.navigation.addEventListener('navigate', event => event.preventDefault());
	h.window.navigation.emit('navigate', { destination: { sameDocument: false }, signal: controller.signal });
	await loading;
	assert.equal(loaded, true);
});
test('unconfirmed departure releases after ten seconds; pagehide stays frozen until pageshow', async t => {
	t.mock.timers.enable({ apis: ['setTimeout'] });
	for (const hidden of [false, true]) {
		const h = harness();
		let state = 'pending';
		const loading = h.entry.load().catch(error => { state = error; });
		h.leave();
		if (hidden) h.window.emit('pagehide');
		const error = new Error('XHR request aborted by browser');
		h.waiting[0].reject(error);
		h.finish({});
		await tick();
		t.mock.timers.tick(10000);
		await tick();
		assert.equal(state, hidden ? 'pending' : error);
		if (hidden) h.window.emit('pageshow');
		await loading;
		assert.equal(state, error);
	}
});
test('hash, same-document and downloads do not hold loading', async () => {
	for (const detail of [{ hashChange: true }, { destination: { sameDocument: true } }, { downloadRequest: 'file' }]) {
		const h = harness();
		const loading = h.entry.load();
		h.window.navigation.emit('navigate', { destination: { sameDocument: false }, ...detail });
		h.finish({});
		await loading;
	}
});
