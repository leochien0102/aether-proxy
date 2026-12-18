'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { renderPage, RES } = require('./form-defaults-harness');
const { parsePo, loadModule, element, contentChildren } = require('./loader');
const po = parsePo(fs.readFileSync(path.join(RES, '../../../po/zh_Hans/aether-proxy.po'), 'utf8'));
const option = (h, key) => h.options.find(o => o.option === key);
const input = (h, key, value) => { option(h, key).inputs.update = value; };
const rows = h => h.sections[0].map.node.children;
const trigger = h => rows(h)[2].children[1].children[1].children[0];
const SDK_FORM = '/workspace/openwrt/openwrt-actions/shared/feeds/luci/modules/luci-base/htdocs/luci-static/resources/form.js';

// Execute the read-only LuCI methods; only their class loader and DOM/widget edges are doubled.
function nativeForm() {
	function Base() {}
	Base.extend = function(methods) {
		function Class() {}
		Class.prototype = Object.assign(Object.create(this.prototype), methods);
		Class.extend = this.extend;
		return Object.assign(Class, methods);
	};
	const dropdowns = [];
	const dom = { bindClassInstance() {}, content: contentChildren, append: contentChildren };
	const sdk = loadModule(SDK_FORM, {
		baseclass: Base, rpc: { declare: () => () => {} }, uci: {}, dom,
		ui: { tabs: { initTabGroup() {} }, Dropdown: class {
			constructor(value, choices, options) { dropdowns.push({ value, choices, options }); }
			render() { return element('div'); }
		} }
	}, { L: { env: {}, bind: (fn, self, ...args) => fn.bind(self, ...args),
		toArray: value => value == null ? [] : Array.isArray(value) ? value : [value],
		isObject: value => value != null && typeof value === 'object' },
		window: { setTimeout() {} }, document: {} });
	return { sdk, dropdowns };
}

async function calendar(data = {}, translate) {
	const h = await renderPage('updates', false, undefined, { data: { update: data }, translate });
	return h;
}

test('calendar: native dropdowns share bounded summaries, ordered choices and required active selection', async () => {
	const h = await calendar();
	assert.deepEqual(option(h, 'data_period').keylist, ['daily', 'weekly', 'monthly']);
	for (const key of ['data_weekday', 'data_monthday']) {
		const o = option(h, key);
		assert.equal(o.kind, h.form.MultiValue);
		assert.equal(o.widget, undefined, 'MultiValue uses its native dropdown renderer');
		assert.equal(o.display_size, 3);
		assert.equal(o.dropdown_size, 5);
		assert.equal(o.rmempty, false);
		assert.equal(o.retain, true);
	}
	assert.deepEqual(option(h, 'data_weekday').keylist, ['0', '1', '2', '3', '4', '5', '6']);
	assert.deepEqual(option(h, 'data_monthday').keylist,
		Array.from({ length: 31 }, (_, i) => String(i + 1)).concat('last'));
	assert.deepEqual(rows(h).map(row => row.id.split('-').pop()), ['data_weekday','data_monthday','data_hour','data_minute']);
	assert.ok(rows(h).every(row => row.parentNode === h.sections[0].map.node), 'keep native rows, not a custom column group');
	assert.ok(rows(h).every(row => row.class.includes('aether-update-schedule')));
	assert.match(rows(h)[3].class, /aether-update-minute/);
	assert.equal(rows(h)[2].children[0].htmlFor, trigger(h).id);
	assert.equal(option(h, '_data_schedule'), undefined);
	await h.parse();
	assert.deepEqual(h.calls, [], 'old daily configurations must not materialize calendar defaults');
});

test('calendar: SDK dependency evaluation hides daily days and all scheduling fields when off', async () => {
	const h = await calendar({ data_weekday: ['0', '3'], data_monthday: ['31', 'last'] });
	const active = key => option(h, key).isActive('update');
	assert.equal(active('data_period'), true);
	assert.equal(active('data_weekday'), false);
	assert.equal(active('data_monthday'), false);
	for (const period of ['weekly', 'monthly']) {
		input(h, 'data_period', period);
		assert.equal(active('data_weekday'), period === 'weekly');
		assert.equal(active('data_monthday'), period === 'monthly');
		assert.equal(active('data_hour'), true);
		assert.equal(active('data_minute'), true);
	}
	input(h, 'data_auto', '0');
	for (const key of ['data_period', 'data_weekday', 'data_monthday', 'data_hour', 'data_minute'])
		assert.equal(active(key), false, key);
	await h.parse();
	assert.ok(!h.calls.some(call => ['data_weekday', 'data_monthday'].includes(call[3])),
		'hidden existing lists are never deleted');
});

test('calendar: active empty week/month blocks save, but inactive emptiness does not', async () => {
	for (const period of ['weekly', 'monthly']) {
		const h = await calendar({ data_period: period });
		await assert.rejects(h.parse(), /invalid input|must not be empty/);
		const key = period === 'weekly' ? 'data_weekday' : 'data_monthday';
		input(h, key, period === 'weekly' ? ['0', '3'] : ['1', '31', 'last']);
		await option(h, key).parse('update');
		assert.deepEqual(h.calls.at(-1), ['set', 'aetherproxy', 'update', key, option(h, key).inputs.update]);
		input(h, key, []);
		input(h, 'data_auto', '0');
		await h.parse();
	}
});

test('calendar: edits survive switching period and disabling before Save, with UCI list writes', async () => {
	const h = await calendar({ data_weekday: ['0'], data_monthday: ['last'], data_hour: '4', data_minute: '18' });
	input(h, 'data_period', 'weekly');
	input(h, 'data_weekday', ['0', '3']);
	input(h, 'data_period', 'monthly');
	input(h, 'data_monthday', ['1', '31', 'last']);
	input(h, 'data_hour', '5');
	input(h, 'data_minute', '19');
	input(h, 'data_auto', '0');
	await h.parse();
	for (const [key, value] of [['data_period', 'monthly'], ['data_weekday', ['0', '3']],
		['data_monthday', ['1', '31', 'last']], ['data_hour', '5'], ['data_minute', '19']])
		assert.ok(h.calls.some(call => JSON.stringify(call) === JSON.stringify(['set', 'aetherproxy', 'update', key, value])), key);
	assert.ok(!h.calls.some(call => call[3] === 'xray_auto' || call[3] === 'channel_urls'));
	const saved = { ...h.data.update };
	for (const [action, , , key, value] of h.calls) {
		if (action === 'set') saved[key] = value;
		if (action === 'unset') delete saved[key];
	}
	const reopened = await calendar(saved);
	assert.deepEqual(option(reopened, 'data_weekday').formvalue('update'), ['0', '3']);
	assert.deepEqual(option(reopened, 'data_monthday').formvalue('update'), ['1', '31', 'last']);
	await reopened.parse();
	assert.deepEqual(reopened.calls, [], 'reopening and saving the disabled schedule changes nothing');
});

test('calendar: time clearing still deletes overrides, zero is not fallback, invalid edits cannot persist', async () => {
	const h = await calendar({ data_hour: '5', data_minute: '18' });
	input(h, 'data_hour', '0');
	input(h, 'data_minute', '0');
	for (const key of ['data_hour', 'data_minute']) {
		input(h, key, '');
		await option(h, key).parse('update');
		assert.ok(h.calls.some(call => call[0] === 'unset' && call[3] === key));
		input(h, key, '1.5');
		await assert.rejects(option(h, key).parse('update'));
		input(h, 'data_auto', '0');
		await assert.rejects(option(h, key).parse('update'));
		input(h, key, '');
	}
});

test('calendar: picker uses fallback time, handles midnight and translates its controls', async () => {
	const h = await calendar({}, text => po[text] ?? text);
	assert.match(trigger(h).textContent, /^04:30/);
	assert.equal(po['Update time'], '更新时间');
	assert.equal(po['Update days'], '更新日期');
	globalThis._ = text => text;
	const midnight = await calendar({ data_hour: '0', data_minute: '0' });
	assert.match(trigger(midnight).textContent, /^00:00/);
});

test('calendar: time button copies the actual native select style after mount and enabling, and after reset', async () => {
	const frames = [];
	let enabled = false, changed;
	const styles = { height: '37px', border: '2px solid rgb(20, 30, 40)', borderRadius: '7px',
		padding: '3px 9px', background: 'rgb(40, 50, 60)', backgroundColor: 'rgb(40, 50, 60)',
		color: 'rgb(220, 230, 240)', boxShadow: 'none', font: '14px sans-serif' };
	const select = { getBoundingClientRect: () => ({ height: enabled ? 37 : 0 }) };
	const period = { classList: { add() {} }, querySelector: () => select };
	const h = await renderPage('updates', false, undefined, {
		env: { window: { setTimeout() {}, requestAnimationFrame: fn => frames.push(fn),
			getComputedStyle: node => { assert.equal(node, select); return styles; } } },
		onMap(map) {
			const render = map.renderContents;
			map.renderContents = async function() {
				const node = await render.call(this);
				const query = node.querySelector;
				node.querySelector = key => key.endsWith('-data_period') ? period : key.endsWith('-data_auto') ?
					{ addEventListener: (event, fn) => { assert.equal(event, 'widget-change'); changed = fn; } } : query(key);
				return node;
			};
		}
	});
	const prepare = () => {
		trigger(h).style = {};
		trigger(h).classList = { toggle: key => assert.equal(key, 'ap-clock-arrow') };
		rows(h)[2].children[1].children[1].children[1].style = {};
	};
	prepare();
	frames.shift()();
	assert.deepEqual(trigger(h).style, {}, 'hidden select is not measured into a zero-height button');
	enabled = true;
	changed();
	frames.shift()();
	for (const key of ['height', 'border', 'borderRadius', 'padding', 'background', 'color', 'boxShadow', 'font'])
		assert.equal(trigger(h).style[key], styles[key], key);
	await h.sections[0].map.reset();
	prepare();
	frames.shift()();
	assert.equal(trigger(h).style.height, '37px');
	assert.equal(trigger(h).style.borderRadius, '7px');
	assert.deepEqual(h.calls, []);
});

test('calendar: border-box wheel aligns both endpoints and keyboard, click and scroll still save native values', async () => {
	const h = await calendar({ data_hour: '0', data_minute: '59' });
	const button = trigger(h);
	const box = rows(h)[2].children[1].children[1];
	const panel = box.children[1];
	button.focus = () => {};
	button.style = {};
	button.getBoundingClientRect = () => ({ top: 0, bottom: 40 });
	panel.style = { display: 'none' };
	panel.offsetHeight = 220;
	const inputs = rows(h).slice(2).map(row => row.querySelector('input'));
	inputs.forEach((field, i) => {
		field.dispatchEvent = () => input(h, i ? 'data_minute' : 'data_hour', field.value);
	});
	for (const column of panel.children) {
		assert.match(column.style, /box-sizing:border-box;margin:0;border:0;padding:5rem 0/);
		column.firstElementChild = column.children[0];
		for (const item of column.children) {
			assert.match(item.style, /box-sizing:border-box;height:2.5rem;min-height:2.5rem;line-height:2.5rem/);
			assert.match(item.style, /margin:0;padding:0;border:0;scroll-margin:0;scroll-snap-align:center/);
			item.style = {};
			item.getBoundingClientRect = () => ({ height: 40 });
		}
	}
	button.click();
	assert.equal(panel.children[0].scrollTop, 0);
	assert.equal(panel.children[1].scrollTop, 59 * 40);
	assert.equal(panel.children[1]['aria-valuenow'], '59');
	const key = (column, value) => column.keydown({ key: value, preventDefault() {} });
	key(panel.children[1], 'Home');
	assert.match(button.textContent, /^00:00/);
	assert.equal(panel.children[1].scrollTop, 0);
	key(panel.children[0], 'End');
	assert.equal(panel.children[0].scrollTop, 23 * 40);
	panel.children[1].children[59].click();
	assert.match(button.textContent, /^23:59/);
	panel.children[0].scrollTop = 7 * 40;
	panel.children[0].scroll();
	assert.match(button.textContent, /^07:59/);
	await h.parse();
	assert.ok(h.calls.some(call => call[3] === 'data_hour' && call[4] === '7'));
	assert.ok(!h.calls.some(call => call[3] === 'data_minute'), 'unchanged endpoint stays a no-op');
	box.keydown({ key: 'Escape', preventDefault() {} });
	assert.equal(panel.style.display, 'none');
});

test('calendar: native LuCI MultiValue writes arrays, retains hidden UCI and invents no day defaults', async t => {
	if (!fs.existsSync(SDK_FORM)) return t.skip('read-only shared LuCI form.js not available');
	const h = await calendar();
	const { sdk, dropdowns } = nativeForm();
	assert.equal(sdk.MultiValue.prototype.write, sdk.AbstractValue.prototype.write);
	for (const key of ['data_weekday', 'data_monthday']) {
		const declared = option(h, key);
		const saved = key === 'data_weekday' ? ['0'] : ['last'];
		const selected = key === 'data_weekday' ? ['0', '3'] : ['1', '31', 'last'];
		const calls = [];
		const o = Object.assign(Object.create(sdk.MultiValue.prototype), {
			option: key, section: { children: [] }, map: { config: 'aetherproxy', data: {
				set: (...args) => calls.push(['set', ...args]), unset: (...args) => calls.push(['unset', ...args])
			} }, retain: declared.retain, rmempty: declared.rmempty,
			display_size: declared.display_size, dropdown_size: declared.dropdown_size,
			cbid: () => key, getValidator: () => declared.validate.bind(declared, 'update'),
			transformChoices: () => Object.fromEntries(declared.keylist.map((key, i) => [key, declared.vallist[i]])),
			isActive: () => false, cfgvalue: () => saved, formvalue: () => selected, isValid: () => true
		});
		o.renderWidget('update', 0, null);
		const widget = dropdowns.at(-1);
		assert.deepEqual(widget.value, [], 'unset is empty, not a fabricated default day');
		assert.deepEqual(Object.keys(widget.choices).sort(), [...declared.keylist].sort());
		assert.equal(widget.options.multiple, true);
		assert.equal(widget.options.display_items, 3);
		assert.equal(widget.options.dropdown_items, 5);
		await o.parse('update');
		assert.deepEqual(calls, [], 'native retain preserves the hidden saved list');
		o.isActive = () => true;
		await o.parse('update');
		assert.deepEqual(calls, [['set', 'aetherproxy', 'update', key, selected]]);
	}
});

test('calendar: real LuCI save/reset entry points rebuild rows and refresh the picker without view.render', async t => {
	if (!fs.existsSync(SDK_FORM)) return t.skip('read-only shared LuCI form.js not available');
	const h = await calendar({ data_hour: '4', data_minute: '18' });
	const { sdk } = nativeForm();
	const map = h.sections[0].map;
	map.checkDepends = () => {};
	map.load = async () => {};
	map.data.save = async () => {
		for (const [action, , id, key, value] of h.calls)
			h.setSaved(id, key, action === 'set' ? value : undefined);
		h.calls.length = 0;
	};
	const before = map.node.children[0];
	input(h, 'data_period', 'weekly');
	input(h, 'data_weekday', ['0', '3']);
	input(h, 'data_minute', '19');
	await sdk.Map.prototype.save.call(map, undefined, true);
	assert.notEqual(map.node.children[0], before);
	assert.equal(map.node.children[0].class, 'aether-update-schedule');
	assert.equal(map.node.children.length, 4);
	assert.match(trigger(h).textContent, /^04:19/);
	const savedRows = map.node.children[0];
	input(h, 'data_period', 'monthly');
	input(h, 'data_monthday', ['31', 'last']);
	await sdk.Map.prototype.reset.call(map);
	assert.notEqual(map.node.children[0], savedRows);
	assert.equal(map.node.children[0].class, 'aether-update-schedule');
	assert.equal(map.node.children.length, 4);
	assert.match(trigger(h).textContent, /^04:19/);
	assert.deepEqual(h.calls, [], 'reset and repaint never write UCI');
	h.setSaved('update', 'data_auto', '0');
	await sdk.Map.prototype.reset.call(map);
	assert.equal(map.node.children[0].class, 'aether-update-schedule');
	for (const key of ['data_period', 'data_weekday', 'data_monthday', 'data_hour', 'data_minute'])
		assert.equal(option(h, key).isActive('update'), false);
});

test('calendar: real LuCI renderContents preserves the root but replaces its internal nodes', async t => {
	if (!fs.existsSync(SDK_FORM)) return t.skip('read-only shared LuCI form.js not available');
	await calendar();
	const { sdk } = nativeForm();
	const root = element('div');
	root.classList = { remove() {}, add() {} };
	root.querySelectorAll = () => [];
	const map = { root, checkDepends() {}, renderChildren: async () => [element('div')] };
	assert.equal(await sdk.Map.prototype.renderContents.call(map), root);
	const child = root.children[0];
	assert.equal(await sdk.Map.prototype.renderContents.call(map), root);
	assert.notEqual(root.children[0], child);
});
