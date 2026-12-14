'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const path = require('node:path');
const { createDocument, createRpc, loadModule } = require('./loader');
const COMMON = path.resolve(__dirname, '../../luci-app-aether-proxy/htdocs/luci-static/resources/aether-proxy/common.js');
const flush = () => new Promise(resolve => setImmediate(resolve));
function deferred() {
	let resolve, reject;
	const promise = new Promise((a, b) => { resolve = a; reject = b; });
	return { promise, resolve, reject };
}
function eventTarget() {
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
function setup(t, native = true) {
	t.mock.timers.enable({ apis: ['setTimeout', 'setInterval', 'Date'] });
	const window = eventTarget(), document = createDocument(), rpc = createRpc();
	if (native) window.navigation = eventTarget();
	const uci = { load: () => Promise.resolve(), unload: () => {} };
	const ap = loadModule(COMMON, { rpc, uci, ui: {}, baseclass: { extend: value => value } }, { window, document });
	const navigate = (extra = {}) => {
		const controller = new AbortController();
		(window.navigation || window).emit(native ? 'navigate' : 'beforeunload', {
			destination: { sameDocument: false }, downloadRequest: null, signal: controller.signal, ...extra
		});
		return controller;
	};
	return { ap, rpc, window, document, navigate, uci };
}

test('navigation holds status-0/empty failures and successes, including ownerless node initialization', async t => {
	const { ap, rpc, navigate, window } = setup(t);
	for (const outcome of ['abort', 'empty', 'success']) {
		const pending = deferred();
		rpc.setHandler(() => pending.promise);
		let delivered;
		const request = ap.call('probe_results').then(value => { delivered = value; });
		await flush();
		const mark = rpc.calls.length;
		const nav = navigate();
		if (outcome === 'success') pending.resolve({ old: true });
		else pending.reject(outcome === 'empty' ? new SyntaxError('Unexpected end of JSON input') : new Error('XHR status 0'));
		await flush();
		assert.equal(delivered, undefined, 'visible old document must not render any sample');
		assert.equal(rpc.calls.length, mark, 'no retry while leaving');
		rpc.setHandler(() => ({ fresh: true }));
		nav.abort();
		await request;
		assert.deepEqual(delivered, { fresh: true });
	}
	window.emit('pageshow', { persisted: true });
	assert.equal((await ap.call('version')).fresh, true);
});

test('held FIFO reads do not block, replay, or drop writes and job tracking', async t => {
	const { ap, rpc, navigate } = setup(t);
	const nav = navigate();
	rpc.setHandler(method => ({ method }));
	const reads = [ap.call('version'), ap.call('probe_results'), ap.call('stats')];
	for (const method of ['service', 'node_use', 'job_start', 'job_status', 'stats_quota', 'save_file'])
		assert.equal((await ap.call(method)).method, method);
	assert.deepEqual(rpc.calls.map(call => call.method), ['service', 'node_use', 'job_start', 'job_status', 'stats_quota', 'save_file']);
	nav.abort();
	await Promise.all(reads);
	assert.deepEqual(rpc.calls.slice(-3).map(call => call.method), ['version', 'probe_results', 'stats']);
});

test('same-document, hash, downloads and prevented navigations leave real failures visible', async t => {
	const { ap, rpc, navigate } = setup(t);
	rpc.setHandler(() => { throw new Error('Permission denied'); });
	for (const event of [{ destination: { sameDocument: true } }, { hashChange: true }, { downloadRequest: 'file' }, { defaultPrevented: true }]) {
		navigate(event);
		assert.equal((await ap.call('status')).detail, 'Permission denied');
	}
});

test('cancelled navigation fences late old results and resumes with one fresh read', async t => {
	const { ap, rpc, navigate } = setup(t);
	const old = deferred();
	rpc.setHandler(() => old.promise);
	const request = ap.call('status');
	await flush();
	const nav = navigate(); nav.abort();
	rpc.setHandler(() => ({ fresh: true }));
	old.resolve({ stale: true });
	assert.deepEqual(await request, { fresh: true });
	assert.equal(rpc.calls.length, 2);
});

test('pagehide/BFCache holds past timers; pageshow reads fresh instead of delivering an obsolete timeout', async t => {
	const { ap, rpc, navigate, window } = setup(t);
	const pending = deferred();
	rpc.setHandler(() => pending.promise);
	let delivered;
	const request = ap.call('status').then(value => { delivered = value; });
	await flush(); navigate();
	window.emit('pagehide', { persisted: true });
	t.mock.timers.tick(60000); await flush();
	assert.equal(delivered, undefined);
	rpc.setHandler(() => ({ ok: true }));
	window.emit('pageshow', { persisted: true });
	await request;
	assert.deepEqual(delivered, { ok: true });
	pending.resolve({ stale: true }); await flush();
	assert.deepEqual(delivered, { ok: true }, 'late pre-freeze reply cannot overwrite the fresh sample');
	assert.equal((await ap.call('status')).ok, true);
});

test('failed, silently blocked and fallback navigations recover without an infinite hold', async t => {
	for (const native of [true, false]) {
		const { ap, rpc, navigate, window } = setup(t, native);
		rpc.setHandler(() => ({ ok: true }));
		navigate();
		const request = ap.call('version');
		t.mock.timers.tick(10000);
		assert.equal((await request).ok, true);
		if (native) {
			navigate(); const next = ap.call('version');
			window.navigation.emit('navigateerror');
			assert.equal((await next).ok, true);
		}
		t.mock.timers.reset();
	}
});

test('queued view reads are disposed during navigation, and polling does not run in a visible departing document', async t => {
	const { ap, rpc, navigate } = setup(t);
	const lifetime = ap.view_lifetime({ isConnected: true });
	let ticks = 0;
	const poll = ap.poll(() => { ticks++; }, 2000, lifetime);
	const nav = navigate();
	const request = ap.call('probe_results', null, lifetime);
	t.mock.timers.tick(4000); await flush();
	assert.equal(ticks, 0);
	lifetime.stop();
	assert.equal((await request).code, 'CANCELLED');
	nav.abort(); await flush();
	assert.equal(rpc.calls.length, 0);
	poll.stop();
});

test('all observational RPCs share the navigation gate, while real business and transport failures stay visible', async t => {
	const { ap, rpc, navigate } = setup(t);
	const methods = ['version', 'status', 'components', 'events', 'probe_results', 'probe_sites',
		'sub_status', 'data_status', 'stats', 'stats_history', 'log', 'list_file', 'node_parse'];
	const nav = navigate();
	rpc.setHandler(() => ({ ok: false, code: 'CONFIG_INVALID' }));
	const requests = methods.map(method => ap.call(method));
	await flush(); assert.equal(rpc.calls.length, 0);
	nav.abort();
	assert.ok((await Promise.all(requests)).every(reply => reply.code === 'CONFIG_INVALID'));
	assert.deepEqual(rpc.calls.map(call => call.method), methods);
	for (const error of ['offline', 'HTTP error 403', 'No related RPC reply']) {
		rpc.setHandler(() => { throw new Error(error); });
		assert.equal((await ap.call('probe_results')).detail, error);
	}
});

test('an already-issued write settles once during navigation, and writes ignore disposed read owners', async t => {
	const { ap, rpc, navigate } = setup(t);
	const pending = deferred();
	rpc.setHandler(() => pending.promise);
	let delivered;
	const write = ap.call('node_use', { id: 'node' }).then(reply => { delivered = reply; });
	await flush();
	const nav = navigate();
	pending.resolve({ ok: true }); await write;
	assert.equal(delivered.ok, true);
	nav.abort(); await flush();
	assert.equal(rpc.calls.length, 1, 'never replay the write');
	const lifetime = ap.view_lifetime({ isConnected: true }); lifetime.stop();
	assert.equal((await ap.call('service', { action: 'stop' }, lifetime)).ok, true);
});

test('a later preventDefault and superseded abort cannot leave config stuck or restart reads during a new navigation', async t => {
	const { ap, rpc, window, navigate, uci } = setup(t);
	let loads = 0;
	uci.load = () => { loads++; return Promise.resolve(); };
	const first = navigate();
	const config = ap.load_config();
	first.abort();
	const second = navigate();
	await flush(); assert.equal(loads, 0, 'a new navigation fences the ready microtask');
	second.abort(); await config;
	assert.equal(loads, 1);
	const event = { destination: { sameDocument: false }, downloadRequest: null,
		get defaultPrevented() { return prevented; } };
	let prevented = false;
	// A listener registered after the plugin can still prevent the event.
	window.navigation.addEventListener('navigate', () => { prevented = true; });
	window.navigation.emit('navigate', event);
	rpc.setHandler(() => ({ ok: true }));
	assert.equal((await ap.call('version')).ok, true);
});

test('plugin config holds and invalidates a navigation-aborted cached load, without touching framework calls', async t => {
	const { ap, uci, navigate } = setup(t);
	const pending = deferred(); let loads = 0, unloads = 0;
	uci.load = () => ++loads === 1 ? pending.promise : Promise.resolve('fresh');
	uci.unload = () => { unloads++; };
	let delivered;
	const request = ap.load_config().then(value => { delivered = value; });
	await flush(); const nav = navigate();
	pending.reject(new Error('No related RPC reply'));
	await flush();
	assert.equal(delivered, undefined);
	assert.equal(loads, 1, 'no cache retry while departing');
	nav.abort(); await request;
	assert.equal(delivered, 'fresh');
	assert.equal(unloads, 1);
});
