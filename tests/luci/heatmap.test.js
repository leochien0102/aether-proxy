'use strict';

/* B25 quota heatmap, docs/tasks/m16.md T16.7 and quota design §4–8.
 * Real model + view with shared LuCI DOM doubles; assert persistent controls,
 * calendar arithmetic, request mappings and failure isolation. */

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const { loadModule, parsePo, contentChildren, htmlWriteMark, htmlWritesSince } = require('./loader.js');
const { modalElement: element, modalDocument } = require('./modal-dom');

const APP = path.join(__dirname, '..', '..', 'luci-app-aether-proxy');
const RES = path.join(APP, 'htdocs', 'luci-static', 'resources');
const MODEL = path.join(RES, 'aether-proxy', 'model', 'overview.js');
const VIEW = path.join(RES, 'view', 'aether-proxy', 'overview.js');
const PO = path.join(APP, 'po', 'zh_Hans', 'aether-proxy.po');

const po = parsePo(fs.readFileSync(PO, 'utf8'));

/* The model goes through the browser-global _(); resolve it from the real po
   so the assertions check the documented Chinese wording end to end. */
globalThis._ = (s) => po[s] ?? s;

globalThis.E = (...args) => {
	const node = element(...args);
	node.getBoundingClientRect = () => node.attrs.popover
		? { width: Math.min(300, parseFloat(node.style.maxWidth) || 300), height: 230 }
		: { left: 180, right: 196, top: 80, bottom: 96 };
	if (node.attrs.popover) {
		node.hidden = true;
		node.showPopover = () => { node.hidden = false; };
		node.hidePopover = () => { node.hidden = true; };
	}
	return node;
};

function tr(msgid, ...args) {
	let s = po[msgid] ?? msgid;

	for (const a of args)
		s = s.replace('%s', a);

	return s;
}

function conflictsModel() {
	return loadModule(path.join(RES, 'aether-proxy', 'model', 'conflicts.js'),
		{ baseclass: { extend: (o) => o } }, { window: {}, document: {} });
}

function logsModel() {
	return loadModule(path.join(RES, 'aether-proxy', 'model', 'logs.js'), {
		baseclass: { extend: (o) => o }, 'aether-proxy.model.conflicts': conflictsModel()
	}, { window: {}, document: {} });
}

function dashboardModel() {
	return loadModule(MODEL, {
		baseclass: { extend: (o) => o }, 'aether-proxy.model.logs': logsModel(),
		'aether-proxy.model.conflicts': conflictsModel()
	}, { window: {}, document: {} });
}

/* Load view/aether-proxy/overview.js like the other page tests, with an rpc
   double that records every call and answers from `replies` (method → value
   or function of the params). `state.heatmap` is what UCI reports for
   stats.heatmap_enabled and can be flipped between refreshes. */
function loadView({ replies = {}, state = { heatmap: '0' }, preferences = { count: 90, size: 25, palette: 'multi' }, storageError = false, storageReadError = false, rawPreferences, viewportWidth = 390, viewportHeight = 844 } = {}) {
	// Each fixture is a fresh page, not focus moving out of the previous test.
	modalDocument.activeElement = null;
	const calls = [];
	const requests = [];
	const windowListeners = new Map();
	const ap = {
		confirm: async () => true,
		call: (method, params) => {
			calls.push(method);
			requests.push({ method, params });
			const reply = replies[method];
			return Promise.resolve(typeof reply == 'function' ? reply(params) : (reply ?? {}));
		},
		poll: () => ({ stop() {} })
	};
	const uci = {
		load: () => Promise.resolve(),
		unload: () => {},
		sections: (config, type, cb) => {},
		get: (config, sid, option) => sid == 'stats' && option == 'heatmap_enabled' ? state.heatmap : undefined,
		set: () => {},
		save: () => Promise.resolve(),
		changes: async () => ({})
	};
	const model = dashboardModel();
	const view = loadModule(VIEW, {
		view: { extend: (o) => o },
		uci, ui: {
			createHandlerFn: (ctx, fn) => (typeof fn == 'function' ? (...args) => fn.call(ctx, ...args) : null),
			changes: { apply: () => {} },
			addNotification: () => { throw new Error('heatmap must not notify'); }
		},
		dom: { content: (el, node) => contentChildren(el, node) },
		'aether-proxy.common': ap,
		'aether-proxy.model.overview': model
	}, { window: {
		innerWidth: viewportWidth, innerHeight: viewportHeight,
		setTimeout: () => 0, clearTimeout: () => {},
		localStorage: {
			getItem: key => {
				if (key !== 'aether-proxy.heatmap') return null;
				if (storageReadError) throw new Error('storage blocked');
				return rawPreferences === undefined ? JSON.stringify(preferences) : rawPreferences;
			},
			setItem: (key, value) => {
				if (storageError) throw new Error('storage blocked');
				if (key === 'aether-proxy.heatmap') preferences = JSON.parse(value);
			}
		},
		addEventListener(type, fn) {
			if (!windowListeners.has(type)) windowListeners.set(type, new Set());
			windowListeners.get(type).add(fn);
		},
		removeEventListener(type, fn) { windowListeners.get(type)?.delete(fn); }
	}, document: modalDocument });
	return { view, model, calls, requests, state, windowListeners, savedPreferences: () => preferences,
		emitWindow: (type, event) => [...(windowListeners.get(type) ?? [])].forEach(fn => fn(event)) };
}

const tick = () => new Promise((resolve) => setTimeout(resolve, 0));
async function leaveQuota(view, relatedTarget = null) {
	// DOM focusout does not return the asynchronous quota RPC promise. Drain
	// its handlers just as the original tests awaited commitQuotaInput().
	view.quotaCustom.attrs.focusout({ relatedTarget });
	await tick();
}

/* 'YYYY-MM-DD' → unix ms, for date-arithmetic assertions. */
function parse_local(date) {
	const [ y, m, d ] = date.split('-').map(Number);
	return Date.UTC(y, m - 1, d);
}

function findAll(node, tag, out = []) {
	if (!node || typeof node != 'object')
		return out;
	if (node.tag == tag)
		out.push(node);
	for (const child of node.children ?? [])
		findAll(child, tag, out);
	return out;
}

/* One week of sample data around 2026-10-26 (a Monday) .. 2026-11-01. */
function weekReply() {
	return {
		ok: true, enabled: true, updated_at: 1790000000,
		days: [
			{ date: '2026-10-26', tx: 999999, rx: 0, observed: 86400, healthy: 86400 },
			{ date: '2026-10-28', tx: 500, rx: 0, observed: 86400, healthy: 0 },
			{ date: '2026-10-29', tx: 0, rx: 0, observed: 0, healthy: 0 }
		]
	};
}

test('T16.145 model: current local month deduplicates dates, excludes old/future/invalid and distinguishes zero', () => {
	const model = dashboardModel();
	const summary = (days, today = '2027-01-03', quota = 100e9) => model.heatmap_view(history(days, quota), today).monthly;
	const days = [entry('2026-12-31', 99e9), entry('2027-01-01', 1e9),
		{ date: '2027-01-01', tx: 20e9, rx: 40e9 }, entry('2027-01-03', 3.28e9),
		entry('2027-01-04', 100e9), entry('2027-02-30', 100e9)];
	const m = summary(days);
	assert.equal(m.usage, '63.28 GB');
	assert.equal(m.share, tr('(%s)', '63.3%'));
	assert.equal(m.level, 'neutral');
	assert.deepEqual(m.rows, [
		[tr('Statistics period'), '01/01 – 01/03'],
		[tr('Recorded days'), tr('%s / %s days', 2, 3)],
		[tr('Uploaded traffic'), '21.64 GB'],
		[tr('Downloaded traffic'), '41.64 GB']
	]);
	assert.equal(summary([]).rows[1][1], tr('%s / %s days', 0, 3));
	assert.equal(summary([]).rows[2][1], '—');
	assert.equal(summary(days, '2027-02-01').usage, '—');
	assert.equal(summary([entry('2027-01-01', 0)]).usage, '0.00 GB');
	assert.equal(summary([entry('2027-01-01', 0)]).share, tr('(%s)', '0.0%'));
	assert.equal(summary([]).share, '');
	assert.equal(summary(days, '2027-01-03', null).share, '');
	for (const [amount, level] of [[79.99, 'neutral'], [80, 'warn'], [99.99, 'warn'], [100, 'error'], [120, 'error']])
		assert.equal(summary([entry('2027-01-01', amount * 1e9)]).level, level);
	assert.equal(summary([entry('2028-02-29', 1e9)], '2028-02-29').usage, '1.00 GB');
});

for (const language of ['en', 'zh']) {
	test('T16.145 view: ' + language + ' usage, independent accessible hint, quota success/failure and refresh', async (t) => {
		t.mock.method(Date, 'now', () => new Date(2026, 10, 16, 12).getTime());
		const previous = globalThis._;
		globalThis._ = language === 'zh' ? s => tr(s) : s => s;
		try {
			let total = 63.28e9, failed = false;
			const { view, calls } = await mounted({
				stats_history: () => history([entry('2026-11-16', total)], 100e9),
				stats_quota: p => failed ? { ok: false, code: 'FS_FAILED' }
					: { ok: true, quota: { bytes: p.action === 'clear' ? null : p.bytes } }
			});
			const hint = view.monthlyInfo, usage = view.monthlyUsage;
			assert.equal(usage.tag, 'strong');
			assert.equal(usage.textContent, '63.28 GB');
			assert.equal(view.monthlyShare.textContent, language === 'zh' ? '（63.3%）' : '(63.3%)');
			assert.equal(view.heatmapInfo, undefined);
			assert.equal(hint.attrs.title, undefined, 'no competing native tooltip');
			assert.ok(hint.lastChild.textContent.includes(language === 'zh' ? '服务商计费数据' : 'billing data'));
			for (const key of ['Enter', 'Escape', ' ']) hint.emit({ type: 'keydown', key });
			assert.equal(hint.attrs['aria-expanded'], 'true');
			hint.emit({ type: 'blur' });
			hint.emit({ type: 'pointerdown' });
			hint.emit({ type: 'click' });
			assert.equal(hint.attrs['aria-expanded'], 'true');
			await view.saveQuota(50e9);
			assert.ok(view.monthlyShare.textContent.includes('126.6%'));
			assert.equal(view.monthlyShare.attrs.style, view.colorStyle('error'));
			failed = true;
			await view.saveQuota(null);
			assert.ok(view.monthlyShare.textContent.includes('126.6%'), 'failure does not clear share');
			failed = false;
			await view.saveQuota(null);
			assert.equal(view.monthlyShare.textContent, '');
			assert.equal(usage.textContent, '63.28 GB');
			total = 80e9;
			t.mock.method(Date, 'now', () => new Date(2026, 10, 16, 12, 1).getTime());
			await view.fetchRefresh();
			assert.equal(view.monthlyUsage, usage);
			assert.equal(view.monthlyInfo, hint);
			assert.equal(usage.textContent, '80.00 GB');
			assert.equal(view.monthlyShare.attrs.style, view.colorStyle('warn'));
			assert.equal(calls.filter(m => m === 'stats_history').length, 2);
			assert.match(view.heatmapStyle.textContent, /\.ap-heat-monthly \{ order:3; flex-basis:100%/);
		}
		finally { globalThis._ = previous; }
	});
}

test('T16.145 rework: native children excludes the text glyph; cold render, quota and refresh update the bubble', async (t) => {
	t.mock.method(Date, 'now', () => new Date(2026, 10, 16, 12).getTime());
	const originalE = globalThis.E;
	globalThis.E = (...args) => {
		const node = originalE(...args);
		if (node.attrs.role === 'button' && node.attrs['aria-label'] === tr('Monthly traffic statistics')) {
			// Isolate native childNodes/children semantics without changing the shared offline DOM.
			const nodes = node.childNodes;
			Object.defineProperties(node, {
				childNodes: { get: () => nodes },
				children: { get: () => nodes.filter(child => child.tag !== '#text') }
			});
		}
		return node;
	};
	try {
		let total = 63.28e9;
		const { view } = await mounted({
			stats_history: () => history([entry('2026-11-16', total)], 100e9),
			stats_quota: p => ({ ok: true, quota: { bytes: p.bytes } })
		});
		const hint = view.monthlyInfo, bubble = hint.lastChild;
		assert.equal(hint.childNodes.length, 2);
		assert.equal(hint.childNodes[0].tag, '#text');
		assert.equal(hint.children.length, 1);
		assert.equal(hint.children[1], undefined, 'the original indexing would throw in Chromium');
		assert.equal(hint.children[0], bubble);
		assert.equal(view.monthlyUsage.textContent, '63.28 GB');
		assert.equal(bubble.attrs.popover, 'manual', 'native top layer escapes clipped ancestors');
		assert.equal(findAll(bubble, 'dt').length, 4);
		assert.equal(findAll(bubble, 'dd').length, 4);
		assert.match(view.heatmapStyle.textContent, /grid-template-columns:auto minmax\(0, 1fr\)/);
		assert.doesNotMatch(view.heatmapStyle.textContent, /156px|40vh/);
		hint.emit({ type: 'keydown', key: 'Enter' });
		assert.equal(bubble.hidden, false);
		await view.saveQuota(50e9);
		assert.ok(view.monthlyShare.textContent.includes('126.6%'));
		total = 80e9;
		t.mock.method(Date, 'now', () => new Date(2026, 10, 16, 12, 1).getTime());
		await view.fetchRefresh();
		assert.equal(hint.lastChild, bubble);
		assert.ok(bubble.textContent.includes('40.00 GB'));
		assert.equal(view.monthlyUsage.textContent, '80.00 GB');
		hint.emit({ type: 'keydown', key: 'Escape' });
		assert.equal(bubble.hidden, true);
	}
	finally { globalThis.E = originalE; }
});

test('T16.145 rework: reuse the model cache until history, quota or local date changes, including failed rollover', async (t) => {
	let now = new Date(2026, 10, 30, 23, 59, 0).getTime(), fail = false;
	t.mock.method(Date, 'now', () => now);
	t.mock.method(console, 'warn', () => {});
	const h = loadView({ state: { heatmap: '1' }, replies: {
		stats_history: () => fail ? { ok: false, code: 'TIMEOUT' }
			: history([entry('2026-11-30', 10e9)], 100e9),
		stats_quota: p => ({ ok: true, quota: { bytes: p.bytes } })
	} });
	const compute = t.mock.method(h.model, 'heatmap_view');
	h.view.render(await h.view.load());
	await h.view.initialRequest;
	await tick();
	let count = compute.mock.callCount();
	const cached = h.view.heatmapGood;
	for (let i = 0; i < 3; i++) {
		h.view.updateHeatmap();
		await h.view.fetchRefresh();
	}
	assert.equal(compute.mock.callCount(), count, 'same-day render and TTL cache hits never recompute 183 days');
	assert.equal(h.view.heatmapGood, cached);
	await h.view.saveQuota(50e9);
	assert.equal(compute.mock.callCount(), ++count, 'quota save computes once, update consumes that result');
	fail = true;
	now = new Date(2026, 11, 1).getTime();
	await h.view.fetchRefresh();
	assert.equal(compute.mock.callCount(), count + 2, 'failed reply is checked, then cached history re-anchors once');
	count = compute.mock.callCount();
	assert.equal(h.view.monthlyUsage.textContent, '—');
	assert.equal(h.view.heatmapGoodDay, '2026-12-01');
	for (let i = 0; i < 3; i++) h.view.updateHeatmap();
	assert.equal(compute.mock.callCount(), count, 'the failed-rollover result is cached too');
	fail = false;
	now += 60000;
	await h.view.fetchRefresh();
	assert.equal(compute.mock.callCount(), count + 1, 'fresh history computes once, not again during rendering');
});

test('T16.145 view: failed month-rollover read does not label last month as this month', async (t) => {
	t.mock.method(console, 'warn', () => {});
	t.mock.method(Date, 'now', () => new Date(2026, 10, 30, 23, 59, 50).getTime());
	let fail = false;
	const { view } = await mounted({ stats_history: () => fail ? { ok: false, code: 'TIMEOUT' }
		: history([entry('2026-11-30', 10e9)], 100e9) });
	assert.equal(view.monthlyUsage.textContent, '10.00 GB');
	fail = true;
	t.mock.method(Date, 'now', () => new Date(2026, 11, 1).getTime());
	await view.fetchRefresh();
	assert.equal(view.monthlyUsage.textContent, '—');
	assert.equal(view.monthlyShare.textContent, '');
	assert.equal(findAll(view.monthlyDetails, 'dd')[0].textContent, '12/01 – 12/01');
	assert.equal(view.historyErrorNode.hidden, false);
});

test('monthly popover: 320/390/820/1440 clamp, right alignment, downward default and upward avoidance', async () => {
	for (const viewportWidth of [320, 390, 820, 1440]) {
		const { view, windowListeners, emitWindow, state } = loadView({ viewportWidth,
			state: { heatmap: '1' }, replies: { stats_history: history() } });
		view.render(await view.load());
		await view.initialRequest;
		const popup = view.monthlyPopup, icon = view.monthlyInfo;
		for (const right of [24, viewportWidth / 2, viewportWidth - 8]) {
			for (const bottom of [96, 800]) {
				icon.getBoundingClientRect = () => ({ right, bottom, top: bottom - 16 });
				icon.emit({ type: 'focus' });
				view.positionMonthlyInfo();
				const { width, height } = popup.getBoundingClientRect();
				const x = parseFloat(popup.style.left), y = parseFloat(popup.style.top);
				assert.ok(x >= 8 && x + width <= viewportWidth - 8);
				assert.ok(y >= 8 && y + height <= 836);
				if (right - width >= 8) assert.equal(x + width, right);
				assert.equal(y, bottom === 96 ? bottom + 6 : bottom - 16 - 6 - height);
				icon.emit({ type: 'keydown', key: 'Escape' });
				assert.equal(popup.hidden, true);
			}
		}
		icon.emit({ type: 'pointerdown' });
		icon.emit({ type: 'focus' });
		icon.emit({ type: 'click' });
		assert.equal(popup.hidden, false, 'touch focus does not immediately close');
		emitWindow('scroll');
		emitWindow('resize');
		emitWindow('pointerdown', { target: view.quotaSelect });
		assert.equal(popup.hidden, true, 'outside touch closes');
		icon.emit({ type: 'focus' });
		state.heatmap = '0';
		await view.fetchRefresh();
		assert.equal(popup.hidden, true);
		for (const type of ['pointerdown', 'scroll', 'resize'])
			assert.equal(windowListeners.get(type)?.size ?? 0, 0, 'listeners removed: ' + type);
	}
});

test('heatmap: switch is only the exact UCI value 1', () => {
	const model = dashboardModel();
	assert.equal(model.heatmap_enabled('1'), true);
	assert.equal(model.heatmap_enabled('0'), false);
	assert.equal(model.heatmap_enabled(''), false);
	assert.equal(model.heatmap_enabled('2'), false);
	assert.equal(model.heatmap_enabled('true'), false);
	assert.equal(model.heatmap_enabled(null), false);
	assert.equal(model.heatmap_enabled(undefined), false);
	assert.equal(model.heatmap_enabled(1), false);
});

test('heatmap: today is the local calendar date of the timestamp', () => {
	const model = dashboardModel();
	/* Built with local constructors and read back with local getters, so the
	   expectation holds in every test-host timezone. */
	const d = new Date(2026, 9, 26, 23, 59, 59);
	assert.equal(model.heatmap_today(d.getTime()), '2026-10-26');
	const e = new Date(2026, 0, 1, 0, 0, 0);
	assert.equal(model.heatmap_today(e.getTime()), '2026-01-01');
});

test('heatmap: reply mapping — error and off', () => {
	const model = dashboardModel();

	assert.equal(model.heatmap_view(null, '2026-11-01').state, 'error');
	assert.equal(model.heatmap_view(null, '2026-11-01').text, tr('Reading the usage history failed (%s)', 'RPC_FAILED'));

	let vm = model.heatmap_view({ ok: false, code: 'TIMEOUT' }, '2026-11-01');
	assert.equal(vm.state, 'error');
	assert.equal(vm.text, tr('Reading the usage history failed (%s)', 'TIMEOUT'));

	vm = model.heatmap_view({ ok: true, enabled: false, days: [
		{ date: '2026-11-01', tx: 1, rx: 1, observed: 60, healthy: 60 }
	] }, '2026-11-01');
	assert.deepEqual(vm, { state: 'off' }, 'the disabled reply hides the card');
});

test('T16.135 model: 183 dates ending today, newest top right without padding dates', () => {
	const model = dashboardModel();
	const first = new Date(parse_local('2026-11-01') - 182 * 86400000).toISOString().slice(0, 10);
	const vm = model.heatmap_view(history([entry(first, 1), ...weekReply().days, entry('2026-11-01', 100)]), '2026-11-01');
	assert.equal(vm.state, 'ok');
	assert.equal(vm.cells.length, 183);
	assert.equal(vm.cells[0].date, first, 'the window opens 182 days before today');
	assert.equal(vm.cells[181], null, '2026-10-31 has no entry and stays blank');
	assert.equal(vm.cells[182].date, '2026-11-01');
	assert.deepEqual(model.heatmap_position(182), { row: 1, column: 27 });
	assert.deepEqual(model.heatmap_position(181), { row: 7, column: 26 });
});

test('heatmap: no history still yields the full grid of blank cells', () => {
	const model = dashboardModel();
	const vm = model.heatmap_view({ ok: true, enabled: true, days: [] }, '2026-11-01');

	assert.equal(vm.state, 'ok');
	assert.equal(vm.cells.length, 183);
	assert.ok(vm.cells.every((cell) => cell === null), 'every cell is blank');
});

test('heatmap: days without entries stay blank, wherever they fall in the grid', () => {
	const model = dashboardModel();
	const vm = model.heatmap_view(weekReply(), '2026-11-01');

	assert.equal(vm.cells[176].date, '2026-10-26');
	assert.equal(vm.cells[177], null, '2026-10-27 has no entry and stays blank');
	assert.equal(vm.cells[178].date, '2026-10-28');
	assert.equal(vm.cells[179].date, '2026-10-29');
	assert.equal(vm.cells[180], null);
	assert.equal(vm.cells[181], null, 'past days without data are blank, not zero-filled');
	assert.equal(vm.cells[182], null, 'today itself has no entry and stays blank');
});

test('heatmap: short, legacy 90, full 183 and oversized 184 histories keep a fixed calendar window', () => {
	const model = dashboardModel();
	const day = i => new Date(Date.UTC(2026, 0, 1) + i * 86400000).toISOString().slice(0, 10);
	for (const count of [3, 90, 183, 184]) {
		const days = Array.from({ length: count }, (_, i) => entry(day(i), i));
		const vm = model.heatmap_view(history(days), day(count - 1));
		assert.equal(vm.cells.length, 183);
		assert.equal(vm.cells.filter(Boolean).length, Math.min(count, 183));
		assert.equal(vm.cells[182].date, day(count - 1));
		if (count < 183) assert.ok(vm.cells.slice(0, 183 - count).every(c => c === null));
		else {
			assert.equal(vm.cells[0].date, day(count - 183));
			for (let i = 1; i < 183; i++)
				assert.equal(parse_local(vm.cells[i].date) - parse_local(vm.cells[i - 1].date), 86400000);
		}
	}
	const sparse = model.heatmap_view(history([entry(day(0), 1), entry(day(1), 1), entry(day(199), 1)]), day(199));
	assert.deepEqual(sparse.cells.filter(Boolean).map(c => c.date), [day(199)], 'old dates drop off, gaps are not zeros');
});

test('heatmap: future dates never render, invalid entries are skipped', () => {
	const model = dashboardModel();
	const vm = model.heatmap_view({ ok: true, enabled: true, days: [
		{ date: '2026-11-01', tx: 5, rx: 0, observed: 60, healthy: 60 },
		{ date: '2026-11-02', tx: 5, rx: 0, observed: 60, healthy: 60 },
		{ date: '2026-02-30', tx: 5, rx: 0, observed: 60, healthy: 60 },
		{ date: '2026-13-01', tx: 5, rx: 0, observed: 60, healthy: 60 },
		{ date: 'not-a-date', tx: 5, rx: 0, observed: 60, healthy: 60 },
		{ tx: 5, rx: 0, observed: 60, healthy: 60 },
		null
	] }, '2026-11-01');

	assert.equal(vm.state, 'ok');
	const cells = vm.cells.filter(Boolean);
	assert.deepEqual(cells.map((cell) => cell.date), [ '2026-11-01' ],
		'only the past valid date is drawn');
});


function entry(date, total, observed = 86400, healthy = 70800) {
	return { date, tx: total / 2, rx: total / 2, observed, healthy };
}

function history(days = [], bytes = null) {
	return { ok: true, enabled: true, days, quota: { bytes, set_at: null } };
}

function cell(date, total, bytes) {
	return dashboardModel().heatmap_view(history([ entry(date, total) ], bytes), date).cells[182];
}

test('T16.5 model: six quota levels use left-closed boundaries', () => {
	const ratios = [ 0, 0.249, 0.25, 0.499, 0.5, 0.749, 0.75, 0.999, 1, 2.4 ];
	assert.deepEqual(ratios.map((r) => cell('2026-11-16', r * 1e9, 30e9).level),
		[ 0, 1, 2, 2, 3, 3, 4, 4, 5, 5 ]);
	assert.equal(cell('2026-11-16', 2.4e9, 30e9).ratio, 2.4, 'over quota is not clipped');
});

test('T16.5 model: daily quota uses February 28, November 30, December 31 days', () => {
	for (const [date, days] of [ [ '2026-02-16', 28 ], [ '2026-11-16', 30 ], [ '2026-12-16', 31 ],
		[ '2028-02-16', 29 ] ]) {
		const c = cell(date, 1e9, 100e9);
		assert.equal(c.ratio, 1e9 / (100e9 / days));
	}
	const cross = dashboardModel().heatmap_view(history([
		entry('2026-11-30', 1e9), entry('2026-12-01', 1e9)
	], 100e9), '2026-12-01').cells.slice(-2);
	assert.equal(cross[0].ratio, 1e9 / (100e9 / 30));
	assert.equal(cross[1].ratio, 1e9 / (100e9 / 31));
});

test('T16.7 model: eight equally spaced positive days split into four equal quantile levels', () => {
	const days = Array.from({ length: 8 }, (_, i) => entry('2026-11-' + (i + 10), (i + 1) * 1e6));
	for (const quota of [ undefined, null, { bytes: null } ]) {
		const vm = dashboardModel().heatmap_view({ ...history(days), quota }, '2026-11-17');
		assert.deepEqual(vm.cells.slice(-8).map((c) => c.level), [ 1, 1, 2, 2, 3, 3, 4, 4 ]);
		assert.equal(vm.cells[182].tip.split('\n').length, 4, 'relative tooltip still omits quota share');
	}
});

test('T16.7 model: n=0 keeps recorded zero at level zero and missing dates blank', () => {
	const vm = dashboardModel().heatmap_view(history([
		entry('2026-11-14', 0), entry('2026-11-16', 0)
	]), '2026-11-16');
	assert.deepEqual(vm.cells.filter(Boolean).map((c) => c.level), [ 0, 0 ]);
	assert.ok(vm.cells[182].tip, 'recorded zero has a tooltip');
	assert.equal(vm.cells[181], null, 'absent record stays blank');
});

test('T16.7 model: n=1 is level one; n=2 unequal days are levels one and three', () => {
	assert.equal(cell('2026-11-16', 1e9, null).level, 1);
	const vm = dashboardModel().heatmap_view(history([
		entry('2026-11-13', 0), entry('2026-11-14', 1e6), entry('2026-11-16', 1e9)
	]), '2026-11-16');
	assert.deepEqual(vm.cells.slice(-4).map((c) => c && c.level), [ 0, 1, null, 3 ],
		'zero and missing days do not count toward n or the strictly-lower rank');
});

test('T16.7 model: equal totals share the strictly-lower rank, all equal days stay level one', () => {
	const totals = [ 7, 7, 7, 7, 7, 7, 7, 7 ];
	const levels = (values) => dashboardModel().heatmap_view(history(values.map((total, i) =>
		entry('2026-11-' + (i + 10), total))), '2026-11-17').cells.filter(Boolean).map((c) => c.level);
	assert.deepEqual(levels(totals), [ 1, 1, 1, 1, 1, 1, 1, 1 ]);
	assert.deepEqual(levels([ 1, 1, 2, 2, 2, 3, 3, 4 ]), [ 1, 1, 2, 2, 2, 3, 3, 4 ],
		'ties use the first rank, not their index or the number of distinct lower totals');
});

test('T16.7 model: out-of-window entries affect neither n nor the strictly-lower rank', () => {
	const first = new Date(parse_local('2026-11-16') - 182 * 86400000).toISOString().slice(0, 10);
	const before = new Date(parse_local(first) - 86400000).toISOString().slice(0, 10);
	const days = [ entry(first, 10), entry('2026-11-16', 20) ];
	const model = dashboardModel();
	const baseline = model.heatmap_view(history(days), '2026-11-16');
	const vm = model.heatmap_view(history([
		entry(before, 1), entry('2025-01-01', 1e12), ...days,
		entry('2026-11-17', 1)
	]), '2026-11-16');
	assert.deepEqual(vm, baseline, 'older and future entries must not change cells, levels or tooltips');
	assert.equal(vm.cells[0].date, first, 'first window date still participates');
	assert.deepEqual(vm.cells.filter(Boolean).map((c) => c.level), [ 1, 3 ]);
});

test('T16.5 model: tooltip five lines and observed zero never changes traffic colour', () => {
	const vm = dashboardModel().heatmap_view(history([
		entry('2026-11-16', 2e9, 86400, 70800)
	], 30e9), '2026-11-16');
	assert.deepEqual(vm.cells[182].tip.split('\n'), [ '2026-11-16',
		tr('Proxy traffic %s', '1.9 GB'), tr('Healthy share %s', '82% (70800/86400 ' + tr('seconds') + ')'),
		tr('Observed %s', tr('%s days', 1)), tr('Daily quota share %s', '200%') ]);
	const unobserved = dashboardModel().heatmap_view(history([
		entry('2026-11-16', 2e9, 0, 0)
	], 30e9), '2026-11-16').cells[182];
	assert.equal(unobserved.level, 5);
	assert.equal(unobserved.tip.split('\n')[2], tr('Healthy share %s', '—'));
	assert.equal('health' in unobserved, false, 'health has no visual encoding');
});

async function mounted(replies = {}, heatmap = '1') {
	const h = loadView({ replies: { stats_history: history(), ...replies }, state: { heatmap } });
	h.root = h.view.render(await h.view.load());
	await h.view.initialRequest;
	await tick();
	return h;
}

test('T16.5 view: disabled has original traffic structure, no heatmap and no history RPC', async () => {
	const { view, calls, root } = await mounted({}, '0');
	assert.deepEqual(view.content.children,
		[ view.noticeContent, view.runtimeContent, view.trafficContainer, view.componentSection ]);
	assert.equal(calls.includes('stats_history'), false);
	assert.equal(calls.includes('stats_quota'), false);
	assert.equal(findAll(root, 'div').some((n) => n.attrs.class === 'ap-heat-wrap'), false);
	assert.equal(view.heatmapContainer.children.length, 0);
	assert.deepEqual(view.trafficBody.children.map((n) => n.tag), [ 'h3', 'table', 'div' ]);
});

test('T16.135 view: fitted columns, persistent caption and responsive theme-aware CSS', async () => {
	const { view } = await mounted();
	const [heading, columns] = view.trafficBody.children;
	assert.equal(heading.textContent, tr('Traffic and connections'));
	assert.equal(columns.attrs.class, 'ap-traffic-columns');
	assert.deepEqual(columns.children, [ view.heatmapContainer, view.trafficLive ]);
	assert.deepEqual(view.trafficLive.children.map((n) => n.tag), [ 'table', 'div' ]);
	assert.equal(view.heatmapContainer.children[0].attrs.class, 'ap-heat-caption');
	assert.equal(view.heatmapContainer.children[2], view.heatmapGridNode);
	assert.equal(view.heatmapContainer.children.length, 5);
	const caption = view.heatmapContainer.children[0];
	assert.deepEqual(caption.children.map((n) => n.tag), [ 'span', 'span', 'select' ]);
	assert.equal(caption.children[0].children[0].children.at(-1), view.quotaControl);
	assert.equal(caption.children[0].textContent.startsWith(tr('Monthly quota')), true);
	assert.equal(caption.children[0].children.length, 1, 'quota has only its label and control');
	assert.equal(view.heatmapInfo, undefined, 'colour information icon was removed');
	assert.equal(caption.children[1], view.monthlyNode);
	assert.equal(caption.children[2], view.heatmapPalette);
	assert.equal(view.heatmapCaption, undefined, 'no separate title line');
	const clearActions = findAll(view.heatmapContainer, 'button');
	assert.equal(clearActions.length, 1, 'only draft-clear, no display or quota submit button');
	assert.equal(clearActions[0].getAttribute('aria-label'), tr('Clear input'));
	assert.equal(clearActions[0].hidden, true);
	assert.equal(clearActions[0].disabled, true);
	assert.equal(clearActions[0].tabIndex, -1);
	assert.equal(view.heatmapGridNode.children.length, 183);
	assert.ok(view.heatmapCells.every((n) => n.className === 'ap-heat-cell ap-heat-void'));
	assert.ok(view.heatmapCells.every((n) => n.attrs.title === undefined));
	assert.equal(view.quotaSelect.children.length, 7);
	const css = view.heatmapStyle.textContent;
	for (const pattern of [ /grid-template-columns:repeat\(27, 18px\); grid-template-rows:repeat\(7, 18px\); gap:5px; width:616px/,
		/width:18px; height:18px; border-radius:3px/,
		/\.ap-heat-wrap \{ flex:0 0 auto; width:616px; max-width:100%; min-width:0; overflow-x:auto/,
		/\.ap-heat-caption \{[^}]*width:616px; box-sizing:border-box/,
		/\.ap-heat-palette \{ width:auto; margin:0 0 0 auto; flex-shrink:0/,
		/\.ap-quota-control \{[^}]*min-width:0; max-width:100%/,
		/\.ap-traffic-live \{ flex:1 1 auto; min-width:0/,
		/gap:1.5em; align-items:flex-start; flex-wrap:wrap/,
		/\.ap-heat-caption \{ position:sticky; left:0; display:flex; align-items:center/,
		/@media \(max-width:719px\)/, /prefers-color-scheme: dark/,
		/color-mix\(in srgb, currentColor/, /\.ap-heat-mono/ ])
		assert.match(css, pattern);
	const palettes = {
		dusk: {
			light: 'd0d2e3 b0b5cf 9099b9 717da0 545f83',
			dark: '414961 555e82 7079a1 9197bd bab7d6'
		},
		seafoam: {
			light: 'c3d6df 99bcc9 70a0ac 47818a 285f66',
			dark: '354e60 43697a 538797 71a8ac 9ecbc0'
		}
	};
	const [light, dark] = css.split('@media (prefers-color-scheme: dark)');
	for (const [palette, themes] of Object.entries(palettes)) {
		for (const [theme, colors] of Object.entries(themes)) {
			const selector = palette === 'dusk' ? '.ap-heat-wrap' : '.ap-heat-seafoam';
			const block = (theme === 'light' ? light : dark).split(selector + ' {')[1].split('}')[0];
			colors.split(' ').forEach((color, i) =>
				assert.ok(block.includes('--ap-heat-' + (i + 1) + ':#' + color), palette + ' ' + theme + ' L' + (i + 1)));
		}
	}
	const shared = light.split('.ap-heat-wrap {')[1].split('}')[0];
	for (const [level, percent] of [['void', 4], [0, 10]]) {
		const declaration = '--ap-heat-' + level + ':';
		assert.equal(css.split(declaration).length - 1, 1, level + ' is defined only once across all palettes and themes');
		assert.ok(shared.includes(declaration + 'color-mix(in srgb, currentColor ' + percent + '%, transparent)'));
		assert.ok(!dark.includes(declaration), level + ' must not be overridden in dark mode');
	}
	const mono = css.split('.ap-heat-mono {')[1].split('}')[0];
	for (const [i, percent] of [22, 38, 54, 72].entries())
		assert.ok(mono.includes('--ap-heat-' + (i + 1) + ':color-mix(in srgb, currentColor ' + percent + '%, transparent)'));
	assert.doesNotMatch(css.split('.ap-heat-grid {')[1].split('}')[0], /border\s*:/);
	assert.ok(css.includes('--ap-heat-5:currentColor'));
	assert.doesNotMatch(css, /legend|swatch|ap-rel-|box-shadow|::after|repeat\((15|30)/);
	assert.doesNotMatch(css, /max-width:400px|inline-size|379\.5px|35%|65%/);
	assert.doesNotMatch(css, /\.ap-traffic-columns \{[^}]*align-items:center/);
});

test('T16.5 view: initial quota selects unlimited, every preset or filled custom GB', async () => {
	for (const [bytes, selection, input] of [ [null, 'none', ''], [50e9, '50', '50'],
		[100e9, '100', '100'], [200e9, '200', '200'], [500e9, '500', '500'],
		[1e12, '1000', '1000'], [123e9, 'custom', '123'] ]) {
		const { view } = await mounted({ stats_history: history([], bytes) });
		assert.equal(view.quotaSelect.value, selection);
		assert.equal(view.quotaInput.value, input);
		assert.equal(view.quotaCustom.hidden, selection !== 'custom');
	}
});

test('T16.5 view: polling preserves caption, dropdown, custom input, grid and table identities', async (t) => {
	t.mock.method(Date, 'now', () => new Date(2026, 10, 16, 12).getTime());
	let bytes = 30e9;
	let total = 1e8;
	const { view, calls } = await mounted({ stats_history: () => history([ entry('2026-11-16', total) ], bytes) });
	const nodes = [ view.heatmapContainer.children[0], view.quotaSelect, view.quotaInput, view.quotaControl,
		view.heatmapGridNode, view.heatmapCells[182], view.trafficTable, view.trafficValues.proxy.tx ];
	view.quotaSelect.value = 'custom';
	view.quotaSelect.attrs.change();
	view.quotaInput.value = '321';
	const oldTip = view.heatmapCells[182].attrs.title;
	total = 2e9;
	t.mock.method(Date, 'now', () => new Date(2026, 10, 16, 12, 1).getTime());
	const mark = htmlWriteMark();
	await view.fetchRefresh();
	const after = [ view.heatmapContainer.children[0], view.quotaSelect, view.quotaInput, view.quotaControl,
		view.heatmapGridNode, view.heatmapCells[182], view.trafficTable, view.trafficValues.proxy.tx ];
	nodes.forEach((node, i) => assert.equal(after[i], node, 'strict node identity at index ' + i));
	assert.equal(view.quotaSelect.value, 'custom');
	assert.equal(view.quotaInput.value, '321', 'editing text is not overwritten');
	assert.equal(view.heatmapCells[182].className, 'ap-heat-cell ap-heat-l5');
	assert.notEqual(view.heatmapCells[182].attrs.title, oldTip);
	assert.equal(calls.filter((m) => m === 'stats_history').length, 2, 'TTL expiry reads fresh history');
	assert.ok(htmlWritesSince(mark).every((s) => !s.includes('2026-11-16') && !s.includes('200%')),
		'dynamic tooltip never takes the HTML path');
});

test('T16.5 view: presets, custom endpoints and clear only write quota and recolour', async (t) => {
	t.mock.method(Date, 'now', () => new Date(2026, 10, 16, 12).getTime());
	const { view, requests, calls } = await mounted({
		stats_history: history([ entry('2026-11-16', 2e9) ]),
		stats_quota: (p) => ({ ok: true, quota: { bytes: p.action === 'clear' ? null : p.bytes } })
	});
	const select = view.quotaSelect, control = view.quotaControl;
	const caption = view.heatmapContainer.children[0], input = view.quotaInput;
	const grid = view.heatmapGridNode, cells = [...view.heatmapCells];
	calls.length = 0;
	for (const gb of [ 50, 100, 200, 500, 1000 ]) {
		select.value = String(gb);
		await select.attrs.change();
		assert.deepEqual(requests.at(-1), { method: 'stats_quota', params: { action: 'set', bytes: gb * 1e9 } });
	}
	select.value = 'custom';
	const count = calls.length;
	select.attrs.change();
	assert.equal(calls.length, count, 'opening custom does not save');
	assert.equal(view.quotaCustom.hidden, false);
	for (const gb of [ 1, 123, 100000 ]) {
		select.value = 'custom';
		select.attrs.change();
		view.quotaInput.value = String(gb);
		await view.quotaInput.attrs.keydown({ key: 'Enter', preventDefault() {} });
		assert.deepEqual(requests.at(-1).params, { action: 'set', bytes: gb * 1e9 });
	}
	assert.equal(view.heatmapCells[182].className, 'ap-heat-cell ap-heat-l1');
	select.value = 'none';
	await select.attrs.change();
	assert.deepEqual(requests.at(-1).params, { action: 'clear' });
	assert.equal(view.heatmapCells[182].className, 'ap-heat-cell ap-heat-l1');
	assert.ok(calls.every((m) => m === 'stats_quota'), 'no page refresh, service or UCI RPC');
	assert.equal(view.quotaSelect, select);
	assert.equal(view.quotaControl, control);
	assert.equal(view.heatmapContainer.children[0], caption);
	assert.equal(view.quotaInput, input);
	assert.equal(view.heatmapGridNode, grid);
	cells.forEach((node, i) => assert.equal(view.heatmapCells[i], node));
});

test('T16.5 view: invalid custom and failed write keep selection, input and previous colours', async (t) => {
	t.mock.method(Date, 'now', () => new Date(2026, 10, 16, 12).getTime());
	const { view, calls } = await mounted({ stats_history: history([entry('2026-11-16', 4e9)], 100e9),
		stats_quota: { ok: false, code: 'FS_FAILED', detail: '<img src=x onerror=bad>' } });
	view.quotaSelect.value = 'custom';
	view.quotaSelect.attrs.change();
	const before = view.heatmapCells.map((n) => n.className);
	calls.length = 0;
	for (const bad of [ '', '0', '1.5', '1e2', '-1', '100001', 'oops' ]) {
		view.quotaSelect.value = 'custom';
		view.quotaSelect.attrs.change();
		view.quotaInput.value = bad;
		await view.quotaInput.attrs.keydown({ key: 'Enter', preventDefault() {} });
		assert.equal(view.quotaErrorNode.textContent, tr('Saving quota failed (%s)', 'USAGE'));
		assert.equal(view.quotaSelect.value, '100');
		assert.equal(view.quotaCustom.hidden, true);
		assert.deepEqual(view.heatmapCells.map((n) => n.className), before);
	}
	assert.deepEqual(calls, [], 'validation failure never writes');
	assert.equal(view.quotaSelect.value, '100');
	view.quotaSelect.value = 'custom';
	view.quotaSelect.attrs.change();
	view.quotaInput.value = '123';
	await view.quotaInput.attrs.keydown({ key: 'Enter', preventDefault() {} });
	assert.equal(view.quotaErrorNode.textContent, tr('Saving quota failed (%s)', 'FS_FAILED'));
	assert.equal(view.quotaErrorNode.hidden, false);
	assert.equal(view.quotaSelect.value, 'custom');
	assert.equal(view.quotaInput.value, '123');
	assert.equal(view.heatmapCells[182].className, 'ap-heat-cell ap-heat-l5', 'recorded over-quota colour survives');
	assert.deepEqual(view.heatmapCells.map((n) => n.className), before);
	assert.equal(view.heatmapGood.quota, 100e9);
	assert.equal(view.quotaInput.disabled, false);
});

test('T16.5 view: history failure keeps last grid, shows error below grid and warns once', async (t) => {
	t.mock.method(Date, 'now', () => new Date(2026, 10, 1, 12).getTime());
	let fail = false;
	const warns = [];
	t.mock.method(console, 'warn', (...args) => warns.push(args));
	const { view } = await mounted({ stats_history: () => fail ? { ok: false, code: 'TIMEOUT' } : weekReply() });
	const grid = view.heatmapGridNode;
	const tips = view.heatmapCells.map((n) => n.attrs.title);
	fail = true;
	t.mock.method(Date, 'now', () => new Date(2026, 10, 1, 12, 1).getTime());
	await view.fetchRefresh();
	t.mock.method(Date, 'now', () => new Date(2026, 10, 1, 12, 2).getTime());
	await view.fetchRefresh();
	assert.equal(view.heatmapGridNode, grid);
	assert.deepEqual(view.heatmapCells.map((n) => n.attrs.title), tips);
	assert.equal(view.heatmapContainer.children[3], view.historyErrorNode);
	assert.equal(view.heatmapContainer.children[2], view.heatmapGridNode);
	assert.equal(view.historyErrorNode.textContent, tr('Reading the usage history failed (%s)', 'TIMEOUT'));
	assert.equal(warns.length, 1);
	const fresh = await mounted({ stats_history: { ok: false, code: 'RPC_FAILED' } });
	assert.equal(fresh.view.heatmapCells.length, 183);
	assert.equal(fresh.view.historyErrorNode.hidden, false);
});

test('T16.5 view: switch changes and backend disabled hide heatmap without replacing live values', async () => {
	const h = await mounted({}, '0');
	const table = h.view.trafficTable;
	h.state.heatmap = '1';
	await h.view.fetchRefresh();
	assert.equal(h.view.heatmapCells.length, 183);
	assert.equal(h.view.trafficTable, table);
	h.state.heatmap = '0';
	h.calls.length = 0;
	await h.view.fetchRefresh();
	assert.equal(h.calls.includes('stats_history'), false);
	assert.equal(h.view.heatmapContainer.children.length, 0);
	assert.equal(h.view.trafficBody.children[1], table);
	const off = await mounted({ stats_history: { ok: true, enabled: false, days: [] } });
	assert.equal(off.view.heatmapContainer.children.length, 0);
	assert.deepEqual(off.view.trafficBody.children.map((n) => n.tag), ['h3', 'table', 'div']);
});


test('T16.5 view: older in-flight history cannot overwrite a successful quota write', async () => {
	let resolve;
	let pending = false;
	const h = await mounted({
		stats_history: () => pending ? new Promise((done) => { resolve = done; }) : history([], 100e9),
		stats_quota: (p) => ({ ok: true, quota: { bytes: p.bytes } })
	});
	pending = true;
	h.view.heatmapReadAt = null; // Start a read after the cache has expired.
	const reading = h.view.loadHeatmap();
	h.view.quotaSelect.value = '50';
	await h.view.quotaSelect.attrs.change();
	assert.equal(h.view.heatmapGood.quota, 50e9);
	resolve(history([], 100e9));
	await reading;
	assert.equal(h.view.heatmapGood.quota, 50e9);
	assert.equal(h.view.quotaSelect.value, '50');
});


test('T16.5 view: first slow history reply preserves an already edited custom input', async () => {
	let resolve;
	const h = loadView({ replies: { stats_history: () => new Promise((done) => { resolve = done; }) },
		state: { heatmap: '1' } });
	h.view.render(await h.view.load());
	await tick();
	assert.equal(typeof resolve, 'function');
	h.view.quotaSelect.value = 'custom';
	h.view.quotaSelect.attrs.change();
	h.view.quotaInput.value = '17';
	resolve(history([], 100e9));
	await h.view.initialRequest;
	assert.equal(h.view.quotaSelect.value, 'custom');
	assert.equal(h.view.quotaInput.value, '17');
	assert.equal(h.calls.includes('stats_quota'), false);
});


test('T16.5 view: Escape restores preset or custom without RPC and blur commits once', async () => {
	for (const bytes of [100e9, 123e9]) {
		const { view, requests } = await mounted({ stats_history: history([], bytes),
			stats_quota: (p) => ({ ok: true, quota: { bytes: p.bytes } }) });
		const control = view.quotaControl;
		view.quotaSelect.value = 'custom';
		view.quotaSelect.attrs.change();
		view.quotaInput.value = '999';
		const count = requests.length;
		view.quotaInput.attrs.keydown({ key: 'Escape', preventDefault() {} });
		await leaveQuota(view);
		assert.equal(requests.length, count, 'Escape and subsequently leaving the editor send no RPC');
		assert.equal(view.quotaSelect.value, bytes === 100e9 ? '100' : 'custom');
		assert.equal(view.quotaInput.value, String(bytes / 1e9));
		assert.equal(view.quotaErrorNode.textContent, tr('Saving quota failed (%s)', 'CANCELLED'));
		view.quotaSelect.value = 'custom';
		view.quotaSelect.attrs.change();
		view.quotaInput.value = '456';
		await leaveQuota(view, view.quotaInput.apClearAction);
		assert.equal(requests.length, count, 'focus onto the field action must not submit');
		await leaveQuota(view);
		await leaveQuota(view);
		assert.equal(requests.length, count + 1, 'leaving submits once, repeated focusout is a no-op');
		assert.deepEqual(requests.at(-1).params, { action: 'set', bytes: 456e9 });
		assert.equal(view.quotaControl, control);
	}
});

test('T16.7 model: relative levels stay in zero through four for every window population, never red', () => {
	const start = parse_local('2026-11-16') - 182 * 86400000;
	for (let n = 0; n <= 183; n++) {
		const days = Array.from({ length: 183 }, (_, i) => entry(
			new Date(start + i * 86400000).toISOString().slice(0, 10), i < n ? 2 ** (i % 40) : 0));
		const vm = dashboardModel().heatmap_view(history(days), '2026-11-16');
		assert.ok(vm.cells.every((c) => [ 0, 1, 2, 3, 4 ].includes(c.level)), 'n=' + n);
	}
});

test('T16.5 view: rejected quota RPC preserves input, colours and enabled controls', async () => {
	const { view } = await mounted({ stats_history: history([], 100e9),
		stats_quota: () => Promise.reject(new Error('offline')) });
	view.quotaSelect.value = 'custom';
	view.quotaSelect.attrs.change();
	view.quotaInput.value = '456';
	await leaveQuota(view);
	assert.equal(view.quotaInput.value, '456');
	assert.equal(view.heatmapGood.quota, 100e9);
	assert.equal(view.quotaInput.disabled, false);
	assert.equal(view.quotaErrorNode.textContent, tr('Saving quota failed (%s)', 'offline'));
});


test('T16.8 view: 60000ms TTL skips five-second polls and refreshes today colour and tooltip', async (t) => {
	let now = new Date(2026, 10, 16, 12).getTime();
	t.mock.method(Date, 'now', () => now);
	let total = 1e8;
	const { view, calls } = await mounted({
		stats_history: () => history([entry('2026-11-16', total)], 30e9)
	});
	const cell = view.heatmapCells[182], oldTip = cell.attrs.title;
	assert.equal(cell.className, 'ap-heat-cell ap-heat-l1');
	total = 2e9;
	for (let elapsed = 5000; elapsed < 60000; elapsed += 5000) {
		now += 5000;
		await view.fetchRefresh();
		assert.equal(calls.filter((m) => m === 'stats_history').length, 1);
	}
	now += 4999;
	await view.fetchRefresh();
	assert.equal(calls.filter((m) => m === 'stats_history').length, 1, '59999ms is cached');
	now += 1;
	await view.fetchRefresh();
	assert.equal(calls.filter((m) => m === 'stats_history').length, 2, '60000ms expires');
	assert.equal(view.heatmapCells[182], cell);
	assert.equal(cell.className, 'ap-heat-cell ap-heat-l5');
	assert.notEqual(cell.attrs.title, oldTip);
});

test('T16.8 view: local midnight bypasses TTL and only one history request stays in flight', async (t) => {
	let now = new Date(2026, 10, 16, 23, 59, 50).getTime();
	t.mock.method(Date, 'now', () => now);
	let resolve, pending = false;
	const { view, calls } = await mounted({ stats_history: () => pending
		? new Promise((done) => { resolve = done; }) : history() });
	now += 10000;
	pending = true;
	const reading = view.loadHeatmap();
	assert.equal(calls.filter((m) => m === 'stats_history').length, 2);
	assert.equal(view.loadHeatmap(), reading);
	now += 120000;
	assert.equal(view.loadHeatmap(), reading, 'even an expired cache cannot overlap a slow read');
	assert.equal(calls.filter((m) => m === 'stats_history').length, 2);
	resolve(history([entry('2026-11-17', 123)]));
	await reading;
	assert.equal(view.heatmapGood.cells[182].date, '2026-11-17');
	assert.equal(view.heatmapRequest, null);
});

test('T16.135: display defaults and invalid or legacy preferences are safe', () => {
	const model = dashboardModel();
	for (const value of [null, undefined, {}, 'legacy', { count: 0, size: -1, palette: 'dark' },
		{ count: 1000000, size: Infinity }, { count: '189', size: '25' },
		{ count: 7, size: 13 }, { count: 188, size: 24 }, { count: 189.5, size: 25.5 }])
		assert.deepEqual(model.heatmap_options(value), { palette: 'dusk' });
	for (const palette of ['mono', 'dusk', 'seafoam'])
		assert.deepEqual(model.heatmap_options({ palette }), { palette });
	for (const count of [7, 90, 183, 365, null])
		for (const size of [12, 18, 25, 40, '40', null])
			assert.deepEqual(model.heatmap_options({ count, size, palette: 'multi' }),
				{ palette: 'seafoam' }, 'explicit old multi maps to seafoam; old count and size are ignored');
});

test('heatmap palettes: fresh, legacy, invalid and unreadable storage render safe selections', async (t) => {
	t.mock.method(console, 'warn', () => {});
	for (const [options, palette] of [
		[{ preferences: null }, 'dusk'],
		[{ preferences: { palette: 'mono' } }, 'mono'],
		[{ preferences: { palette: 'multi' } }, 'seafoam'],
		[{ preferences: { palette: 'bogus' } }, 'dusk'],
		[{ rawPreferences: '{broken' }, 'dusk'],
		[{ storageReadError: true }, 'dusk']
	]) {
		const h = loadView({ ...options, state: { heatmap: '1' }, replies: { stats_history: history() } });
		h.view.render(await h.view.load());
		await h.view.initialRequest;
		assert.deepEqual(h.view.heatmapOptions, { palette });
		assert.equal(h.view.heatmapPalette.value, palette);
		assert.equal(h.view.heatmapContainer.className, 'ap-heat-wrap ap-heat-' + palette);
	}
});

test('T16.135: 183 dates cross columns and months without six padding dates', () => {
	const model = dashboardModel();
	const count = model.heatmap_days;
	for (const today of ['2026-11-16', '2027-01-01', '2028-03-01']) {
		const days = Array.from({ length: 90 }, (_, i) => entry(
			new Date(parse_local(today) - (89 - i) * 86400000).toISOString().slice(0, 10), i * 1e6));
		const future = new Date(parse_local(today) + 86400000).toISOString().slice(0, 10);
		const vm = model.heatmap_view(history([...days, entry(future, 1e12)], 30e9), today);
		const legacy = model.heatmap_view(history(days, 30e9), today);
		assert.equal(vm.cells.length, count);
		const positions = new Set();
		vm.cells.forEach((cell, i) => {
			const p = model.heatmap_position(i);
			assert.ok(p.row >= 1 && p.row <= 7 && p.column >= 1 && p.column <= Math.ceil(count / 7));
			positions.add(p.row + ':' + p.column);
			if (cell) {
				const expected = new Date(parse_local(today) - (count - 1 - i) * 86400000).toISOString().slice(0, 10);
				assert.equal(cell.date, expected);
				assert.equal(cell.tip.split('\n')[0], expected);
				assert.deepEqual(cell, legacy.cells[i], 'date, tooltip and quota level match the collected window');
			}
		});
		assert.equal(positions.size, count);
		assert.deepEqual(model.heatmap_position(182), { row: 1, column: 27 });
		assert.deepEqual(model.heatmap_position(181), { row: 7, column: 26 });
		assert.deepEqual(model.heatmap_position(175), { row: 1, column: 26 });
		assert.deepEqual(model.heatmap_position(174), { row: 7, column: 25 });
		for (let row = 2; row <= 7; row++) assert.equal(positions.has(row + ':27'), false);
		assert.ok(vm.cells.slice(0, 93).every(c => c === null));
	}
});

test('T16.135: default 27×7 grid, saved settings, three palettes and poll identities', async (t) => {
	t.mock.method(Date, 'now', () => new Date(2026, 10, 16, 12).getTime());
	const { view, calls, savedPreferences } = loadView({ preferences: null, state: { heatmap: '1' },
		replies: { stats_history: history([entry('2026-11-16', 123)]) } });
	view.render(await view.load());
	await view.initialRequest;
	assert.equal(view.heatmapCells.length, 183);
	assert.equal(view.heatmapCount, undefined);
	assert.equal(view.heatmapSize, undefined);
	assert.equal(view.heatmapSettingsButton, undefined);
	assert.equal(view.heatmapSettingsPanel, undefined);
	assert.match(view.heatmapStyle.textContent, /grid-template-columns:repeat\(27, 18px\)/);
	assert.equal(view.heatmapContainer.className, 'ap-heat-wrap ap-heat-dusk');
	assert.equal(view.heatmapPalette.value, 'dusk');
	assert.equal(view.heatmapCells[182].attrs.style, 'grid-row:1; grid-column:27');
	assert.equal(view.heatmapCells[181].attrs.style, 'grid-row:7; grid-column:26');
	assert.match(view.heatmapCells[182].attrs.title, /^2026-11-16\n/);
	assert.ok(view.heatmapCells.slice(0, 182).every(n => n.attrs.title === undefined));
	assert.equal(view.heatmapCells.filter(n => /grid-column:27$/.test(n.attrs.style)).length, 1);
	const controls = [view.quotaInput, view.quotaSelect, view.heatmapPalette];
	const before = calls.length;
	const originalCells = [...view.heatmapCells];
	for (const palette of ['mono', 'seafoam', 'dusk']) {
		view.heatmapPalette.value = palette;
		view.heatmapPalette.attrs.change();
		assert.equal(view.heatmapCells.length, 183);
		originalCells.forEach((node, i) => assert.equal(view.heatmapCells[i], node));
		assert.equal(view.heatmapContainer.className, 'ap-heat-wrap ap-heat-' + palette);
		assert.deepEqual(view.readHeatmapOptions(), { palette });
		assert.deepEqual(savedPreferences(), { palette });
		const reloaded = loadView({ preferences: savedPreferences(), state: { heatmap: '1' },
			replies: { stats_history: history() } }).view;
		reloaded.render(await reloaded.load());
		await reloaded.initialRequest;
		assert.equal(reloaded.heatmapPalette.value, palette);
		assert.equal(reloaded.heatmapContainer.className, 'ap-heat-wrap ap-heat-' + palette);
	}
	assert.equal(calls.length, before, 'display settings never write UCI, quota or service');
	const tip = view.heatmapCells[182].attrs.title;
	const cells = [...view.heatmapCells];
	view.heatmapPalette.value = 'mono';
	view.heatmapPalette.attrs.change();
	await view.fetchRefresh();
	assert.deepEqual([view.quotaInput, view.quotaSelect, view.heatmapPalette], controls);
	cells.forEach((node, i) => assert.equal(view.heatmapCells[i], node));
	assert.equal(view.heatmapCells[182].attrs.title, tip, 'palette never changes traffic or tooltip');
	assert.equal(view.heatmapSettingsStatus.textContent, tr('Saved in this browser.'));
	assert.equal(view.heatmapSettingsStatus.className, 'ap-heat-status', 'success is screen-reader-only, not a persistent line');
});

test('T16.135: storage write failure keeps last rendered settings and reports failure', async () => {
	const { view } = loadView({ preferences: null, storageError: true, state: { heatmap: '1' },
		replies: { stats_history: history() } });
	view.render(await view.load());
	await view.initialRequest;
	view.heatmapPalette.value = 'seafoam';
	view.heatmapPalette.attrs.change();
	assert.equal(view.heatmapCells.length, 183);
	assert.equal(view.heatmapContainer.className, 'ap-heat-wrap ap-heat-dusk');
	assert.equal(view.heatmapPalette.value, 'dusk');
	assert.deepEqual(view.heatmapOptions, { palette: 'dusk' });
	assert.equal(view.heatmapSettingsStatus.textContent, tr('Saving display settings failed.'));
	assert.equal(view.heatmapSettingsStatus.className, 'ap-heat-status ap-heat-error', 'failure stays visible below the grid');
});

for (const language of ['en', 'zh']) {
	test('T16.135 toolbar: ' + language + ' direct palette, fixed squares, exact hint and stable flow contract', async () => {
		const previousTranslate = globalThis._;
		const translate = language === 'zh' ? tr : s => s;
		globalThis._ = translate;
		try {
			const { view, windowListeners, emitWindow, state } = loadView({ preferences: null,
				state: { heatmap: '1' }, replies: { stats_history: history() } });
			view.render(await view.load());
			await view.initialRequest;
			const select = view.heatmapPalette;
			const toolbar = view.heatmapContainer.children[0];
			const grid = view.heatmapGridNode, table = view.trafficTable;
			const cells = [...view.heatmapCells];
			const flowNodes = [...view.heatmapContainer.children];
			const gridStyle = grid.attrs.style;
			assert.equal(select.tag, 'select');
			assert.equal(toolbar.children.at(-1), select);
			assert.equal(select.attrs['aria-label'], translate('Colour scale'));
			assert.deepEqual(select.children.map(n => n.textContent),
				[translate('Monochrome'), translate('Dusk blue-purple'), translate('Sea-mist teal')]);
			assert.deepEqual(select.children.map(n => n.attrs.value), ['mono', 'dusk', 'seafoam']);
			if (language === 'zh') assert.deepEqual(select.children.map(n => n.textContent), ['单色', '暮蓝紫', '海雾青']);
			assert.equal(view.heatmapSettingsButton, undefined);
			assert.equal(view.heatmapSettingsPanel, undefined);
			assert.equal(view.heatmapSize, undefined);
			assert.equal(findAll(view.heatmapContainer, 'details').length, 0);
			assert.equal(view.heatmapSettingsStatus.attrs.role, 'status');
			assert.equal(view.heatmapSettingsStatus.attrs['aria-live'], 'polite');

			assert.equal(view.heatmapInfo, undefined);
			assert.equal(findAll(toolbar, 'span').filter(n => n.attrs.role === 'button').length, 1);
			const info = view.monthlyInfo;
			assert.equal(info.attrs['aria-label'], translate('Monthly traffic statistics'));
			assert.equal(info.attrs.title, undefined);
			assert.equal(info.children[0].textContent, 'i', 'ASCII fallback, no circled Unicode font dependency');
			assert.equal(info.attrs.class, 'ap-monthly-info');
			info.emit({ type: 'focus' });
			assert.equal(info.attrs['aria-expanded'], 'true');
			info.emit({ type: 'keydown', key: 'Escape' });
			assert.equal(info.attrs['aria-expanded'], 'false');
			info.emit({ type: 'pointerdown', pointerType: 'touch' });
			info.emit({ type: 'click' });
			assert.equal(info.attrs['aria-expanded'], 'true');
			info.emit({ type: 'blur' });
			assert.equal(info.attrs['aria-expanded'], 'false');

			if (language === 'zh') assert.equal(findAll(view.monthlyPopup, 'strong')[0].textContent, '本月流量统计');
			select.focus();
			select.value = 'seafoam';
			select.emit('change');
			assert.equal(modalDocument.activeElement, select, 'native selector retains keyboard focus');
			assert.deepEqual(view.readHeatmapOptions(), { palette: 'seafoam' });
			assert.equal(windowListeners.get('pointerdown')?.size ?? 0, 0, 'no obsolete outside listener');
			// The DOM double has no layout engine: check fixed geometry/scroll contracts, not fabricated pixel coordinates.
			const css = view.heatmapStyle.textContent;
			assert.match(css, /\.ap-heat-caption \{[^}]*width:616px/);
			assert.match(css, /\.ap-heat-grid \{[^}]*width:616px/);
			assert.match(css, /\.ap-heat-palette \{[^}]*margin:0 0 0 auto/);
			assert.match(css, /\.ap-heat-wrap \{[^}]*overflow-x:auto/);
			assert.match(css, /\.ap-heat-caption \{ position:sticky; left:0;/);
			assert.match(css, /\.ap-monthly-info \{[^}]*width:28px; height:28px/);
			assert.match(css, /\.ap-monthly-info::before \{ content:"i";[^}]*border-radius:50%/);
			assert.match(css, /\.ap-monthly-popup \{[^}]*font:normal 0\.9rem\/1\.5 sans-serif/);
			assert.doesNotMatch(css, /\.ap-monthly-popup \{[^}]*display:(?:inline-)?flex/);
			assert.doesNotMatch(fs.readFileSync(VIEW, 'utf8'), /ⓘ/);
			assert.match(css, /\.ap-heat-cell \{ width:18px; height:18px/);
			assert.doesNotMatch(css, /ap-heat-panel|ap-heat-display|ap-heat-settings/);
			assert.doesNotMatch(css, /ap-heat-info/);
			assert.match(css, /\.ap-heat-status:not\(\.ap-heat-error\) \{ position:absolute;/);
			assert.doesNotMatch(css, /\.ap-traffic-live \{[^}]*height:/);
			assert.equal(view.heatmapContainer.children[0], toolbar);
			assert.deepEqual(view.heatmapContainer.children, flowNodes);
			assert.equal(view.heatmapGridNode, grid);
			assert.equal(grid.attrs.style, gridStyle);
			assert.equal(view.trafficTable, table);
			cells.forEach((node, i) => assert.equal(view.heatmapCells[i], node));
			state.heatmap = '0';
			await view.fetchRefresh();
			assert.equal(view.heatmapContainer.children.length, 0);
			assert.equal(windowListeners.get('pointerdown')?.size ?? 0, 0);
		}
		finally {
			globalThis._ = previousTranslate;
		}
	});
}
