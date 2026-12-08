'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { loadModule, createRpc, createDocument, element, parsePo } = require('./loader.js');
const APP = path.resolve(__dirname, '../../luci-app-aether-proxy');
const RES = path.join(APP, 'htdocs/luci-static/resources');

function setup(t) {
	const oldE = globalThis.E, oldTranslate = globalThis._;
	globalThis.E = element;
	t.after(() => { globalThis.E = oldE; globalThis._ = oldTranslate; });
	const env = { window: {}, document: createDocument() };
	const ap = loadModule(path.join(RES, 'aether-proxy/common.js'), {
		baseclass: { extend: o => o }, rpc: createRpc(), ui: {}, uci: {}
	}, env);
	const view = loadModule(path.join(RES, 'view/aether-proxy/access.js'), {
		view: { extend: o => o }, form: {}, dom: {}, uci: {}, ui: {}, network: {},
		'aether-proxy.common': ap, 'aether-proxy.model.access': {}
	}, env);
	return view;
}

function render(view, inTable) {
	let toggles = 0;
	const checkbox = element('div', { style: {}, class: 'cbi-checkbox' }, [
		element('label', {}, [element('input', { type: 'checkbox', click: () => toggles++ })])
	]);
	const field = element('div', { style: {}, classList: { contains: () => false } }, [checkbox]);
	checkbox.parentNode = field;
	field.parentNode = { matches: selector => inTable && selector === 'td' };
	const frame = { querySelector: selector => selector === '.cbi-checkbox' ? checkbox : field };
	const option = {
		option: 'udp', renderFrame: function(_id, inTable, _index, widget) {
			assert.equal(widget, checkbox, 'delegate original SDK nodes, never a pre-render wrapper');
			field.replaceChildren(widget);
			// SDK descriptions use the same DOM for Policy and Game mode in modals.
			if (!inTable && this.description)
				field.appendChild(element('div', { class: 'cbi-value-description' }, [this.description]));
			return frame;
		}, setActive: () => true,
		map: { findElement: () => field }, cbid: id => id
	};
	view.inlineFlag(option);
	view.gameModeWarning(option);
	assert.equal(option.renderFrame('host1', inTable, 0, checkbox), frame);
	const layout = inTable ? field.lastChild : field;
	assert.equal(layout.children[0], checkbox, 'SDK widget identity and position retained');
	assert.equal(checkbox.children.length, 1, 'warning is outside the checkbox label');
	return { field, layout, checkbox, note: layout.children[1], option, toggles: () => toggles };
}

test('T16.134 table warning sits next to switch, with translated tooltip and safe touch/keyboard interaction', t => {
	const view = setup(t);
	const po = parsePo(fs.readFileSync(path.join(APP, 'po/zh_Hans/aether-proxy.po'), 'utf8'));
	for (const chinese of [false, true]) {
		globalThis._ = text => chinese ? po[text] ?? text : text;
		const row = render(view, true);
		const hint = row.note, bubble = hint.children[1];
		assert.equal(hint.children[0].textContent, '!');
		assert.equal(hint.children[0].getAttribute('aria-hidden'), 'true');
		assert.match(hint.children[0].style, /width:14px; height:14px; border:1px solid currentColor; border-radius:50%/);
		assert.match(hint.getAttribute('style'), /display:inline-flex; align-items:center.*margin-left:6px; color:var\(--text-color, #ccc\)/);
		assert.match(row.layout.style, /display:inline-flex; align-items:center; vertical-align:middle/);
		assert.equal(hint.getAttribute('tabindex'), '0');
		assert.match(hint.getAttribute('title'), chinese ? /UDP.*BT\/DHT.*资源.*按需/ : /UDP.*BT\/DHT.*resources.*needed/);
		assert.deepEqual(row.field.style, { display: 'inline' });
		assert.equal(bubble.hidden, true);
		let stopped = 0, prevented = 0;
		const event = key => ({ key, preventDefault() { prevented++; }, stopPropagation() { stopped++; } });
		hint.focus();
		assert.equal(bubble.hidden, false);
		for (const key of ['Escape', 'Enter', ' ']) {
			hint.keydown(event(key));
			assert.equal(bubble.hidden, key !== 'Enter');
		}
		hint.blur();
		hint.pointerdown();
		hint.focus();
		hint.click(event());
		assert.equal(bubble.hidden, false, 'touch focus followed by click leaves warning open');
		hint.click(event());
		assert.equal(bubble.hidden, true);
		assert.equal(stopped, 5);
		assert.equal(prevented, 5, 'hint cancels label activation as well as bubbling');
		assert.equal(row.toggles(), 0, 'reading tooltip never clicks checkbox');
		row.option.setActive('host1', false);
		assert.equal(row.field.style.display, 'none');
		row.option.setActive('host1', true);
		assert.equal(row.field.style.display, 'inline', 'dependency reactivation keeps adjacent layout');
	}
});

test('T16.134 add/edit modal shows the same warning permanently, wraps and cannot activate switch', t => {
	const view = setup(t);
	const po = parsePo(fs.readFileSync(path.join(APP, 'po/zh_Hans/aether-proxy.po'), 'utf8'));
	for (const chinese of [false, true]) {
		globalThis._ = text => chinese ? po[text] ?? text : text;
		const row = render(view, true), modal = render(view, false);
		assert.equal(modal.note.textContent, row.note.getAttribute('title'), 'table and modal share exact translated text');
		assert.equal(modal.note.tag, 'div');
		assert.equal(modal.note.getAttribute('class'), 'cbi-value-description');
		assert.equal(modal.option.description, modal.note.textContent);
		if (chinese)
			assert.equal(modal.note.textContent, '同时代理该设备命中规则的 UDP 流量。BT/DHT 等多对端应用可能占用较多资源，建议按需启用。');
		assert.equal(modal.note.hidden, false, 'visible without hover or focus');
		assert.equal(modal.note.getAttribute('title'), null);
		assert.deepEqual(modal.field.style, {});
		assert.equal(modal.layout, modal.field, 'SDK widget and description stay stacked, without a custom flex wrapper');
		assert.equal(modal.note.getAttribute('style'), null, 'same theme CSS and narrow-screen wrapping as Policy help');
		modal.option.setActive('host1', false);
		assert.deepEqual(modal.field.style, {}, 'modal dependency display remains SDK-owned');
		assert.equal(modal.toggles(), 0, 'sibling explanation is not part of the checkbox label');
	}
	const source = fs.readFileSync(path.join(RES, 'view/aether-proxy/access.js'), 'utf8');
	assert.match(source, /s\.option\(form\.Flag, 'udp',[\s\S]*?this\.inlineFlag\(o\);\s*this\.gameModeWarning\(o\);/,
		'production Game mode option installs both frame adapters');
});
