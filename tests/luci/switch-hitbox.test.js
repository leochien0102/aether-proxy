'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const path = require('node:path');
const fs = require('node:fs');
const { loadModule, element } = require('./loader');
const resources = path.resolve(__dirname, '../../luci-app-aether-proxy/htdocs/luci-static/resources');
const COMMON = path.join(resources, 'aether-proxy/common.js');
globalThis.E = element;
const ap = loadModule(COMMON, {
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

function load(document) {
	globalThis.E = element;
	return loadModule(COMMON, {
		baseclass: {extend: o => o}, rpc: {declare: () => () => {}}, ui: {}
	}, {window: {}, document});
}
test('T16.164 switch hitbox style belongs to the document across views, modals and remounts', () => {
	const head = element('head');
	const document = {head, getElementById: id => head.children.find(node => node.id === id)};
	const ap = load(document);
	const first = element('div');
	ap.switch_hitbox(first);
	assert.equal(head.children.length, 1);
	const style = head.children[0];
	assert.equal(style.tag, 'style');
	assert.match(style.children.map(node => node.text).join(''), /pointer-events:none !important/);
	assert.equal(first.children.length, 0, 'view removal cannot remove shared CSS');
	for (const helper of [ap, load(document)]) {
		const modal = element('label');
		helper.switch_hitbox(modal);
		helper.switch_hitbox(modal);
		assert.equal(head.children.length, 1, 'one style even across module instances');
		assert.equal(head.children[0], style);
		assert.equal(modal.attrs['data-ap-switch-hitbox'], '');
	}
	head.replaceChildren();
	ap.switch_hitbox(element('div'));
	assert.equal(head.children.length, 1, 'removed style is installed again');
	const otherHead = element('head');
	load({head: otherHead, getElementById: () => null}).switch_hitbox(element('label'));
	assert.equal(otherHead.children.length, 1, 'another document has its own style');
});
test('T16.164 switch hitbox keeps the no-DOM node fallback', () => {
	const root = element('label');
	assert.equal(load({}).switch_hitbox(root), root);
	assert.equal(root.children[0].tag, 'style');
});
