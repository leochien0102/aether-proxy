'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const path = require('node:path');
const { loadModule, createDocument, contentChildren } = require('./loader');
const { modalElement: element } = require('./modal-dom');
const RES = path.resolve(__dirname, '../../luci-app-aether-proxy/htdocs/luci-static/resources');
const flush = async () => { for (let i = 0; i < 40; i++) await Promise.resolve(); };
function deferred() {
	let resolve;
	const promise = new Promise(r => { resolve = r; });
	return { promise, resolve };
}
function harness(t, page, handler = () => ({ ok: true })) {
	t.mock.timers.enable({ apis: ['setTimeout', 'setInterval'] });
	globalThis._ = s => s;
	globalThis.E = element;
	const observers = new Set();
	const previous = globalThis.MutationObserver;
	globalThis.MutationObserver = class {
		constructor(fn) { this.fn = fn; }
		observe() { observers.add(this); }
		disconnect() { observers.delete(this); }
	};
	t.after(() => { globalThis.MutationObserver = previous; });
	const document = createDocument();
	document.documentElement = element('html');
	const window = Object.assign(createDocument(), {
		setTimeout, clearTimeout,
		localStorage: { getItem: () => null, setItem() {} }
	});
	const env = { document, window };
	const baseclass = { extend: o => o };
	const calls = [];
	const uci = {
		load: async () => { calls.push('uci.load'); },
		unload: () => calls.push('uci.unload'), sections() {},
		get: (config, section, option) => option === 'heatmap_enabled' ? '1' : undefined
	};
	const ap = loadModule(path.join(RES, 'aether-proxy/common.js'), {
		baseclass, rpc: { declare: () => () => {} }, ui: {}, uci
	}, env);
	ap.call = (method, params) => { calls.push(method); return Promise.resolve(handler(method, params)); };
	ap.clear_input = () => {};
	const conflicts = loadModule(path.join(RES, 'aether-proxy/model/conflicts.js'), { baseclass }, env);
	const logs = loadModule(path.join(RES, 'aether-proxy/model/logs.js'), {
		baseclass, 'aether-proxy.model.conflicts': conflicts
	}, env);
	const model = page === 'logs' ? logs : loadModule(path.join(RES, 'aether-proxy/model/overview.js'), {
		baseclass, 'aether-proxy.model.logs': logs, 'aether-proxy.model.conflicts': conflicts
	}, env);
	const view = loadModule(path.join(RES, 'view/aether-proxy/' + page + '.js'), {
		view: baseclass, uci, ui: { createHandlerFn: (ctx, fn) => (...args) => fn.apply(ctx, args), addNotification() {} },
		dom: { content: contentChildren }, 'aether-proxy.common': ap,
		['aether-proxy.model.' + page]: model
	}, env);
	const root = page === 'overview' ? view.render({ labels: {}, mode: 'bypass_cn', heatmap: '1' }) : view.render();
	root.isConnected = false;
	function deliver(removedNodes = []) {
		for (const observer of [...observers]) observer.fn([{ removedNodes }]);
	}
	return { view, ap, uci, calls, document, window, root, observers,
		mount() { root.isConnected = true; deliver(); },
		leave() { root.isConnected = false; deliver([root]); },
		tick: async ms => { t.mock.timers.tick(ms); await flush(); }
	};
}

for (const page of ['overview', 'logs']) {
	for (const late of [false, true]) {
		test(`${page}: SPA exit ${late ? 'before' : 'after'} first reply cannot revive reads`, async t => {
			const first = deferred();
			const h = harness(t, page, method => method === (page === 'overview' ? 'status' : 'events')
				? first.promise : { ok: true });
			// Render's detached skeleton must survive until LuCI mounts it.
			await flush();
			h.mount();
			await h.tick(0);
			if (!late) { first.resolve({ ok: true, state: 'stopped', events: [] }); await flush(); }
			h.leave();
			const mark = h.calls.length;
			if (late) { first.resolve({ ok: true, state: 'stopped', events: [] }); await flush(); }
			await h.tick(120000);
			h.document.hidden = true; h.document.emit('visibilitychange');
			h.document.hidden = false; h.document.emit('visibilitychange');
			await flush();
			assert.deepEqual(h.calls.slice(mark), [], 'old read chain must not issue any RPC/UCI read');
			assert.equal(h.view.poller, null, 'release the view poller reference');
			assert.equal(h.observers.size, 0, 'disconnect the lifetime observer');
		});
	}
}

test('overview: leaving while config read is queued must not unload the new view cache', async t => {
	const h = harness(t, 'overview');
	h.mount();
	await flush();
	const mark = h.calls.length;
	const pending = h.view.refreshConfig(h.view.acceptedRead, false);
	h.leave();
	await pending;
	assert.deepEqual(h.calls.slice(mark), []);
});

test('logs: mounted polling, visibility and automatic refresh off keep their behavior', async t => {
	const h = harness(t, 'logs', () => ({ ok: true, events: [] }));
	h.mount(); await h.tick(0);
	const count = () => h.calls.filter(m => m === 'events').length;
	assert.equal(count(), 1);
	await h.tick(5000); assert.equal(count(), 2);
	h.document.hidden = true;
	await h.tick(5000); assert.equal(count(), 2);
	h.document.hidden = false; h.document.emit('visibilitychange');
	await flush(); assert.equal(count(), 3);
	h.view.auto.checked = false; h.view.startPolling();
	await h.tick(10000); assert.equal(count(), 3);
	h.leave();
});

for (const method of ['stats', 'events', 'stats_history']) {
	test(`overview: late ${method} reply cannot continue the refresh chain`, async t => {
		const slow = deferred();
		const h = harness(t, 'overview', name => name === method ? slow.promise
			: name === 'status' ? { ok: true, state: 'error' } : { ok: true });
		h.mount(); await flush();
		assert.ok(h.calls.includes(method), 'the real refresh must reach the held request');
		h.leave();
		const mark = h.calls.length;
		const traffic = h.view.traffic, history = h.view.heatmapReply, events = h.view.latestEvents;
		slow.resolve({ ok: true, events: [], enabled: true, days: [] });
		await flush(); await h.tick(120000);
		assert.deepEqual(h.calls.slice(mark), []);
		assert.equal(h.view.traffic, traffic);
		assert.equal(h.view.heatmapReply, history);
		assert.equal(h.view.latestEvents, events);
	});
}

test('overview: startup and switch status watchers stop without pagehide', async t => {
	const slow = deferred();
	const h = harness(t, 'overview', name => name === 'status' ? slow.promise : { ok: true });
	h.mount(); await flush();
	const startup = h.view.beginStartup(true);
	await h.tick(2000);
	assert.equal(startup.reading, true);
	h.view.endStartup(null);
	const session = h.view.beginSwitch('n1', 'gfw', 'node', 'all');
	const read = h.view.pollSwitch(session);
	h.leave();
	const mark = h.calls.length;
	slow.resolve({ ok: true, state: 'running' });
	await read; await flush(); await h.tick(120000);
	assert.deepEqual(h.calls.slice(mark), []);
	assert.equal(h.view.startup, null);
	assert.equal(h.view.switchSession, null);
});

test('overview: an issued service write completes after exit without delayed refresh', async t => {
	const write = deferred();
	const h = harness(t, 'overview', name => name === 'service' ? write.promise : { ok: true });
	h.ap.confirm = async () => true;
	h.mount(); await flush();
	const action = h.view.handleService('stop');
	await flush();
	assert.ok(h.calls.includes('service'));
	h.leave();
	const mark = h.calls.length;
	write.resolve({ ok: true });
	await action; await h.tick(120000);
	assert.deepEqual(h.calls.slice(mark), []);
});

test('overview: failed in-flight UCI read must not retry after leaving', async t => {
	const h = harness(t, 'overview');
	h.mount(); await flush();
	let reject;
	h.uci.load = () => { h.calls.push('uci.load'); return new Promise((_, r) => { reject = r; }); };
	const read = h.view.refreshConfig(h.view.acceptedRead, false);
	await flush();
	h.leave();
	const mark = h.calls.length;
	reject(new Error('late cache failure'));
	await read;
	assert.deepEqual(h.calls.slice(mark), []);
});

test('logs: leaving before the deferred first read cancels the timer', async t => {
	const h = harness(t, 'logs');
	h.mount(); h.leave();
	await h.tick(0);
	assert.deepEqual(h.calls, []);
});

test('logs: a late raw read cannot paint after SPA exit', async t => {
	const raw = deferred();
	const h = harness(t, 'logs', name => name === 'log' ? raw.promise : { ok: true, events: [] });
	h.mount(); await h.tick(0);
	const read = h.view.switchTab('raw');
	h.leave();
	const before = h.view.rawContent.textContent;
	raw.resolve({ ok: true, text: 'late stale log' });
	await read;
	assert.equal(h.view.rawContent.textContent, before);
});

test('overview: an issued node write cannot revive switch reads after exit', async t => {
	const write = deferred();
	const h = harness(t, 'overview', name => name === 'node_use' ? write.promise : { ok: true });
	h.mount(); await flush();
	const action = h.view.handleNode('n_new', 'gfw');
	await flush();
	assert.ok(h.calls.includes('node_use'));
	h.leave();
	const mark = h.calls.length;
	write.resolve({ ok: true, committed: true, reload: true });
	await action; await h.tick(120000);
	assert.deepEqual(h.calls.slice(mark), []);
	assert.equal(h.view.switchSession, null);
});

test('overview: leaving during delayed switch close UCI read must not send status next', async t => {
	const h = harness(t, 'overview');
	h.mount(); await flush();
	const session = h.view.beginSwitch('n_new', 'gfw', 'node', 'all');
	await h.view.finishSwitch(session, 'success');
	const config = deferred();
	h.uci.load = () => { h.calls.push('uci.load'); return config.promise; };
	await h.tick(2000);
	assert.equal(h.calls.at(-1), 'uci.load');
	h.leave();
	const mark = h.calls.length;
	config.resolve(); await flush(); await h.tick(120000);
	assert.deepEqual(h.calls.slice(mark), []);
	assert.equal(h.view.switchSession, null);
});

for (const page of ['overview', 'logs']) {
	test(`${page}: old first response cannot paint or restart reads in a new render`, async t => {
		const old = deferred();
		let first = true;
		const method = page === 'overview' ? 'status' : 'events';
		const h = harness(t, page, name => {
			if (name === method && first) { first = false; return old.promise; }
			return { ok: true, state: 'stopped', events: [] };
		});
		h.mount(); await h.tick(0); await flush();
		h.leave();
		const root = page === 'overview' ? h.view.render({ labels: {}, heatmap: '1' }) : h.view.render();
		root.isConnected = true;
		await h.tick(0); await flush();
		const mark = h.calls.length, before = root.textContent;
		old.resolve({ ok: true, state: 'error', events: [{ code: 'STALE_OLD_VIEW', ts: 1, args: {} }] });
		await flush();
		assert.deepEqual(h.calls.slice(mark), []);
		assert.equal(root.textContent, before);
		h.view.lifetime.stop();
	});
}
