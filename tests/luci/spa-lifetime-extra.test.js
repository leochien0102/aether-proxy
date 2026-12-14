'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const path = require('node:path');
const { loadModule } = require('./loader');
const COMMON = path.resolve(__dirname, '../../luci-app-aether-proxy/htdocs/luci-static/resources/aether-proxy/common.js');
const flush = async () => { for (let i = 0; i < 20; i++) await Promise.resolve(); };
function setup(t) {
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
	const ap = loadModule(COMMON, { baseclass: { extend: o => o },
		rpc: { declare: () => () => {} }, ui: {}, uci: {} }, { window, document });
	return { ap, document, window, observers, documentListeners, windowListeners };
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
	assert.equal(h.windowListeners.get('pagehide').size, 0);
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
