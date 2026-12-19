'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { loadModule, element } = require('./loader');
const resources = path.resolve(__dirname, '../../luci-app-aether-proxy/htdocs/luci-static/resources');
globalThis.E = element;
const ap = loadModule(path.join(resources, 'aether-proxy/common.js'), {
	baseclass: { extend: value => value }, rpc: { declare: () => () => {} }, ui: {}, uci: {}
}, {});

test('switch hitbox: native DOM, labels and keyboard are retained; only pointer hit testing changes', () => {
	const input = E('input', { type: 'checkbox', id: 'native', tabindex: '0' });
	const label = E('label', { for: 'native' }, ['Name', input]);
	const root = E('div', {}, [label]);
	assert.equal(ap.switch_hitbox(root), root);
	assert.equal(root.children[0], label);
	assert.equal(label.children[1], input);
	assert.equal(label.getAttribute('for'), 'native');
	assert.equal(input.getAttribute('tabindex'), '0');
	assert.equal(root.getAttribute('data-ap-switch-hitbox'), '');
	const css = root.lastChild.textContent;
	assert.match(css, /pointer-events:\s*none\s*!important/);
	assert.match(css, /label::before/);
	assert.match(css, /label::after/);
	assert.match(css, /input\[type="checkbox"\]/);
	assert.match(css, /\[role="button"\]/, 'risk hints remain independent pointer targets');
	assert.equal(input.click, undefined, 'no synthetic click or keyboard replacement');
});

test('switch hitbox: every Flag frame is covered on redraw and cloned modal options, not selection widgets', () => {
	class Flag { renderFrame() { return E('div'); } }
	class Value {}
	class DynamicList {}
	class MultiValue { renderFrame() { return E('div'); } }
	const flag = new Flag();
	const selection = new MultiValue();
	const renderSelection = selection.renderFrame;
	ap.text_actions({ children: [flag, selection] }, { Flag, Value, DynamicList });
	for (const instance of [flag, Object.assign(Object.create(Flag.prototype), flag)]) {
		for (let redraw = 0; redraw < 2; redraw++)
			assert.equal(instance.renderFrame().getAttribute('data-ap-switch-hitbox'), '');
	}
	assert.equal(selection.renderFrame, renderSelection);
});

test('switch hitbox: overview and log toggles opt in without changing their selection labels', () => {
	for (const [page, marker] of [['overview', 'enableSwitch:'], ['logs', 'this.auto =']]) {
		const source = fs.readFileSync(path.join(resources, 'view/aether-proxy', page + '.js'), 'utf8');
		const control = source.slice(source.indexOf(marker));
		assert.match(control, /ap\.switch_hitbox\(/, page);
	}
});

test('switch hitbox: seven-page boolean inventory distinguishes node selection from switches', () => {
	const pages = ['overview', 'nodes', 'access', 'rules', 'advanced', 'updates', 'logs'];
	for (const page of pages) {
		const source = fs.readFileSync(path.join(resources, 'view/aether-proxy', page + '.js'), 'utf8');
		const rawCheckboxes = source.match(/(?:['"]type['"]|\btype)\s*:\s*['"]checkbox['"]/g) ?? [];
		assert.equal(rawCheckboxes.length, ({ overview: 1, nodes: 2, logs: 1 })[page] ?? 0, page);
		if (source.includes("'require form';"))
			assert.match(source, /ap\.text_actions\(/, page + ' assembles Flag frame handling');
	}
	const block = fs.readFileSync(path.join(resources, 'aether-proxy/subscriptions-block.js'), 'utf8');
	assert.match(block, /ap\.text_actions\(s, form\)/, 'subscription general settings and modal grid opt in');
	assert.match(block, /form\.Flag, 'failover'/, 'subscription automatic failover is a native Flag');
});

test('switch hitbox: automatic failover cell padding and mixed count are not toggle targets', () => {
	const source = fs.readFileSync(path.join(resources, 'aether-proxy/subscriptions-block.js'), 'utf8');
	const column = source.slice(source.indexOf('failover_column:'), source.indexOf('failover_modal:'));
	assert.doesNotMatch(column, /cell\.addEventListener\('click'/);
	assert.match(column, /ev\?\.target.*aether-tri-count/s);
	assert.match(source, /\.aether-tri\s*\{[^}]*width:\s*17px;[^}]*height:\s*17px;/s);
});
