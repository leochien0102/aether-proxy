'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { renderPage, RES } = require('./form-defaults-harness');
const { parsePo } = require('./loader');
const po = parsePo(fs.readFileSync(path.join(RES, '../../../po/zh_Hans/aether-proxy.po'), 'utf8'));
const option = (h, key) => h.options.find(o => o.option === key);
const input = (h, key, value) => { option(h, key).inputs.update = value; };
const summary = h => option(h, '_data_schedule').renderWidget().textContent;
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
		assert.equal(o.widget, 'dropdown');
		assert.equal(o.display_size, 3);
		assert.equal(o.dropdown_size, 8);
		assert.equal(o.rmempty, false);
		assert.equal(o.retain, true);
	}
	assert.deepEqual(option(h, 'data_weekday').keylist, ['0', '1', '2', '3', '4', '5', '6']);
	assert.deepEqual(option(h, 'data_monthday').keylist,
		Array.from({ length: 31 }, (_, i) => String(i + 1)).concat('last'));
	const time = h.sections[0].map.node.children[0];
	assert.equal(time.class, 'aether-update-time');
	assert.match(time.style, /display:flex; flex-wrap:wrap/);
	assert.equal(time.children.length, 2);
	for (const row of time.children) {
		assert.equal(row.style.flex, '1 1 14em');
		assert.equal(row.children[0].for, row.children[1].id, 'native labels still target native inputs');
	}
	assert.equal(option(h, '_data_schedule').renderWidget().role, 'status');
	assert.equal(option(h, '_data_schedule').renderWidget()['aria-live'], 'polite');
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
	h.sections[0].map.node.input();
	assert.equal(summary(h), 'Automatically update daily at 00:00');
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

test('calendar: summaries use current drafts, fallback time, translations and no browser next-date inference', async () => {
	const h = await calendar({}, text => po[text] ?? text);
	option(h, 'data_auto').onchange();
	assert.equal(summary(h), '每天 04:30 自动更新');
	input(h, 'data_period', 'weekly');
	input(h, 'data_weekday', ['0', '3']);
	input(h, 'data_minute', '18');
	option(h, 'data_weekday').onchange();
	assert.equal(summary(h), '每周日, 周三 04:18 自动更新');
	input(h, 'data_period', 'monthly');
	input(h, 'data_monthday', ['31', 'last']);
	option(h, 'data_period').onchange();
	assert.equal(summary(h), '每月31日, 月末 04:18 自动更新');
	input(h, 'data_auto', '0');
	option(h, 'data_auto').onchange();
	assert.equal(summary(h), '已关闭规则数据自动更新。');
	globalThis._ = text => text;
});
