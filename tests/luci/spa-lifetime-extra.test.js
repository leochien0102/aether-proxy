'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const path = require('node:path');
const { loadModule, createRpc } = require('./loader');
const COMMON = path.resolve(__dirname, '../../luci-app-aether-proxy/htdocs/luci-static/resources/aether-proxy/common.js');
const flush = async () => { for (let i = 0; i < 20; i++) await Promise.resolve(); };
function setup(t, handler) {
	t.mock.timers.enable({ apis: ['setTimeout', 'setInterval'] });
	const documentListeners = new Map(), windowListeners = new Map(), observers = new Set();
	const target = listeners => ({
		addEventListener: (name, fn) => {
			if (!listeners.has(name)) listeners.set(name, new Set());
			listeners.get(name).add(fn);
		},
		removeEventListener: (name, fn) => listeners.get(name)?.delete(fn),
		emit: name => { for (const fn of [...(listeners.get(name) ?? [])]) fn(); }
	});
	const document = { ...target(documentListeners), documentElement: {}, hidden: false };
	const window = { ...target(windowListeners), setTimeout, clearTimeout };
	const previous = globalThis.MutationObserver;
	globalThis.MutationObserver = class {
		constructor(fn) { this.fn = fn; }
		observe() { observers.add(this); }
		disconnect() { observers.delete(this); }
	};
	t.after(() => { globalThis.MutationObserver = previous; });
	const rpc = createRpc();
	if (handler)
		rpc.setHandler(handler);
	const ap = loadModule(COMMON, { baseclass: { extend: o => o },
		rpc, ui: {}, uci: {} }, { window, document });
	return { ap, rpc, document, window, observers, documentListeners, windowListeners };
}

test('lifetime: detached render survives, same-batch mount/removal cleans every resource once', async t => {
	const h = setup(t), root = { isConnected: false };
	let cleaned = 0, runs = 0, delayed = 0;
	const life = h.ap.view_lifetime(root, () => cleaned++);
	assert.equal(life.active(), true);
	h.ap.poll(() => { runs++; }, 2000, life);
	life.delay(() => delayed++, 10000);
	// Simulate append/remove before the MutationObserver microtask checkpoint.
	for (const observer of [...h.observers]) observer.fn([{ removedNodes: [{ contains: n => n === root }] }]);
	life.stop(); h.window.emit('pagehide');
	t.mock.timers.tick(120000); h.document.emit('visibilitychange'); await flush();
	assert.equal(cleaned, 1);
	assert.equal(runs, 0);
	assert.equal(delayed, 0);
	assert.equal(h.observers.size, 0);
	assert.equal(h.documentListeners.get('visibilitychange').size, 0);
	assert.equal(h.windowListeners.get('pagehide').size, 1, 'only the shared document lifecycle listener remains');
});

test('poll: stop also fences an already queued microtask; non-reentry and rejection recovery survive', async t => {
	const h = setup(t), root = { isConnected: true };
	const life = h.ap.view_lifetime(root);
	let runs = 0, finish;
	const poll = h.ap.poll(() => { runs++; return new Promise(resolve => { finish = resolve; }); }, 1, life);
	t.mock.timers.tick(1999); await flush(); assert.equal(runs, 0);
	t.mock.timers.tick(1); await flush(); assert.equal(runs, 1);
	t.mock.timers.tick(8000); await flush(); assert.equal(runs, 1);
	finish(); await flush();
	t.mock.timers.tick(2000);
	poll.stop(); await flush(); assert.equal(runs, 1);
	let attempts = 0;
	h.ap.poll(() => { attempts++; throw new Error('expected failure'); }, 2000, life);
	t.mock.timers.tick(2000); await flush();
	t.mock.timers.tick(2000); await flush(); assert.equal(attempts, 2);
	h.window.emit('pagehide');
	assert.equal(life.active(), false);
	assert.equal(h.documentListeners.get('visibilitychange').size, 0);
});

test('real FIFO: disposal preserves other owners, writes, in-flight RPCs and the two-slot limit', async t => {
	const replies = new Map();
	const h = setup(t, method => new Promise(resolve => replies.set(method, resolve)));
	const owner = h.ap.view_lifetime({ isConnected: true });
	let retained = 0;
	const add = owner.add;
	owner.add = cancel => {
		retained++;
		const release = add(cancel);
		return () => { retained--; release(); };
	};
	const other = h.ap.view_lifetime({ isConnected: true });
	const sent = () => h.rpc.calls.map(call => call.method);
	const first = h.ap.call('probe_sites', null, owner);
	const second = h.ap.call('status');
	const cancelled = [h.ap.call('version', null, owner)];
	const stats = h.ap.call('stats', null, other);
	const write = h.ap.call('service', { action: 'stop' });
	cancelled.push(h.ap.call('components', null, owner));
	const events = h.ap.call('events', {}, other);
	await flush();
	assert.deepEqual(sent(), ['probe_sites', 'status']);
	assert.equal(retained, 2, 'dispatched entries release their owner registration');
	let settled = 0;
	cancelled.forEach(promise => promise.then(reply => {
		assert.deepEqual(reply, { ok: false, code: 'CANCELLED' });
		settled++;
	}));
	owner.stop(); await flush();
	assert.equal(settled, 2, 'cancellation does not wait for a transport slot');
	assert.equal(retained, 0, 'removed entries release their owner registration');
	assert.deepEqual(await h.ap.call('version', null, owner), { ok: false, code: 'CANCELLED' });
	assert.deepEqual(sent(), ['probe_sites', 'status']);
	replies.get('probe_sites')({ ok: true, sites: [] }); await flush();
	assert.deepEqual(await first, { ok: true, sites: [] }, 'dispatched owner RPC is not cancelled');
	assert.deepEqual(sent(), ['probe_sites', 'status', 'stats']);
	replies.get('status')({ ok: true }); await flush(); await second;
	assert.deepEqual(sent(), ['probe_sites', 'status', 'stats', 'service']);
	replies.get('stats')({ ok: true }); await flush(); await stats;
	assert.deepEqual(sent(), ['probe_sites', 'status', 'stats', 'service', 'events']);
	other.stop();
	replies.get('service')({ ok: true, committed: true });
	replies.get('events')({ ok: true, events: [] });
	assert.deepEqual(await write, { ok: true, committed: true });
	assert.deepEqual(await events, { ok: true, events: [] });
	t.mock.timers.tick(120000); await flush();
	assert.equal(settled, 2);
	assert.equal(sent().length, 5);
});

test('real FIFO: dispatch checks root detachment even before the observer delivers it', async t => {
	let resolve;
	const blocked = new Promise(r => { resolve = r; });
	const h = setup(t, () => blocked);
	const root = { isConnected: true };
	const owner = h.ap.view_lifetime(root);
	const inflight = [h.ap.call('probe_sites'), h.ap.call('status')];
	const read = h.ap.call('version', undefined, owner);
	const write = h.ap.call('service', { action: 'stop' });
	root.isConnected = false;
	resolve({ ok: true });
	await Promise.all(inflight); await flush();
	assert.equal((await read).code, 'CANCELLED');
	assert.deepEqual(await write, { ok: true });
	assert.deepEqual(h.rpc.calls.map(call => call.method), ['probe_sites', 'status', 'service']);
	assert.equal(h.observers.size, 0);
});
