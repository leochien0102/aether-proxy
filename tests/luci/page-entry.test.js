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
