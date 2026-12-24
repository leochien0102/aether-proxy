'use strict';
// Explicit integration suite only: node --test tests/luci/product-name-sdk.cjs
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { loadModule, element, createDocument } = require('./loader');
const { resources: SDK, themes } = require('./sdk-paths');
const { renderPage, RES } = require('./form-defaults-harness');
const baseclass = { extend: object => object };

function sliceClass(source, start, end) {
	const a = source.indexOf(start), b = source.indexOf(end, a);
	assert.ok(a >= 0 && b > a, start);
	return source.slice(a, b);
}

function nativeFlag(option) {
	const uiSource = fs.readFileSync(path.join(SDK, 'ui.js'), 'utf8');
	const validationSource = fs.readFileSync(path.join(SDK, 'validation.js'), 'utf8');
	const props = { extend: value => value };
	const nativeCheckbox = new Function('UIElement', sliceClass(uiSource, 'const UICheckbox =', 'const UISelect =') +
		'\nreturn UICheckbox;')(props);
	const nativeValidator = new Function('baseclass', 'findParent', '_', 'CustomEvent',
		sliceClass(validationSource, 'const Validator =', 'const ValidatorFactory =') + '\nreturn Validator;')(
		props, () => true, text => text, class { constructor(type, options) { this.type = type; Object.assign(this, options); } });
	let widget;
	const E = (...args) => {
		const node = element(...args);
		node.querySelector = selector => {
			assert.equal(selector, 'input[type="checkbox"]');
			return node.children.find(child => child.tag === 'input' && child.type === 'checkbox');
		};
		node.classList = { add() {}, remove() {} };
		return node;
	};
	function Checkbox(value, options) {
		Object.assign(this, nativeCheckbox);
		this.__init__(value, options);
		this.bind = node => { this.node = node; return node; };
		widget = this;
	}
	function Base() {}
	Base.extend = function(methods) {
		function Class() {}
		Class.prototype = Object.assign(Object.create(this.prototype), methods);
		Class.extend = this.extend;
		return Object.assign(Class, methods);
	};
	const form = loadModule(path.join(SDK, 'form.js'), {
		baseclass: Base, rpc: { declare: () => () => {} }, uci: {}, ui: { Checkbox }, dom: {}
	}, { L: { env: {}, bind: (fn, self, ...args) => fn.bind(self, ...args) } });
	option.cbid = () => 'revoke';
	option.getValidator = form.Flag.prototype.getValidator;
	option.formvalue = form.Flag.prototype.formvalue;
	option.getUIElement = () => widget;
	const originalE = global.E, originalFormat = String.prototype.format;
	try {
		global.E = E;
		String.prototype.format = function(...args) { return this.replace(/%[sx]/g, () => String(args.shift())); };
		form.Flag.prototype.renderWidget.call(option, 'main', 0, option.cfgvalue('main'));
	}
	finally { global.E = originalE; String.prototype.format = originalFormat; }
	const input = widget.node.querySelector('input[type="checkbox"]');
	const validator = Object.assign(Object.create(nativeValidator), {
		field: input, optional: true, vstack: [() => true, []], vfunc: widget.options.validate
	});
	input.dispatchEvent = event => { widget.valid = event.type === 'validation-success'; };
	widget.isValid = () => validator.validate();
	widget.getValidationError = () => validator.error || '';
	option.isValid = form.Flag.prototype.isValid;
	option.getValidationError = form.Flag.prototype.getValidationError;
	return { input, widget, validator };
}

for (const saved of [undefined, '0', '1']) {
	test(`product name: SDK unchecked input.value=1 does not block a name-only save (saved=${saved})`, async () => {
		const h = await renderPage('advanced', false, undefined, {
			data: { main: saved == null ? {} : { revoke_transparent_tcp: saved } }, status: { ok: true }
		});
		const option = h.options.find(o => o.option === 'revoke_transparent_tcp');
		const { input, widget, validator } = nativeFlag(option);
		assert.equal(input.value, '1');
		assert.equal(input.checked, saved === '1');
		assert.equal(input.disabled, saved !== '1');
		assert.equal(widget.getValue(), saved === '1' ? '1' : '0');
		const fixed = option.validate;
		const model = loadModule(path.join(RES, 'aether-proxy/model/advanced.js'), { baseclass }, {});
		option.validate = (_, value) => model.revoke_validate(value, saved, null);
		validator.vfunc = option.getValidator('main');
		assert.equal(validator.validate(), saved === '1', 'old-red: raw DOM value rejects closed switches');
		option.validate = fixed;
		validator.vfunc = option.getValidator('main');
		assert.equal(validator.validate(), true);
		h.options.find(o => o.option === 'display_name').inputs.main = 'System';
		await h.parse();
		assert.deepEqual(h.calls, [['set', 'aetherproxy_ui', 'main', 'display_name', 'System']]);
		input.checked = false;
		assert.equal(validator.validate(), true);
		input.checked = true;
		assert.equal(validator.validate(), saved === '1', 'unknown capability still blocks new enables');
	});
}

function product(menu) {
	return loadModule(path.join(RES, 'aether-proxy/product-name.js'), { baseclass, ui: { menu } },
		{ window: {}, document: createDocument() });
}
function tree(title) {
	return { children: { admin: { children: { services: { children: {
		'aether-proxy': { title, satisfied: true }
	} } } } } };
}

test('product name: actual SDK menu promise, scrubMenu and persisted cross-page cache', async () => {
	const source = fs.readFileSync(path.join(SDK, 'ui.js'), 'utf8');
	const code = sliceClass(source, 'function scrubMenu(node)', 'const UITable =');
	let persisted = null, backend = tree('Aether Proxy'), requests = 0, releaseFirst;
	const title = menu => menu.children.admin.children.services.children['aether-proxy'].title;
	const session = { getLocalData: () => persisted, setLocalData: (key, value) => {
		assert.equal(key, 'menu'); persisted = value && JSON.parse(JSON.stringify(value));
	} };
	const make = () => new Function('baseclass', 'session', 'request', 'L', code + '\nreturn UIMenu;')(
		{ singleton: props => props }, session, { get: () => {
			requests++;
			return requests === 1 ? new Promise(resolve => { releaseFirst = () => resolve({ json: () => backend }); })
				: Promise.resolve({ json: () => backend });
		} }, { isObject: value => value != null && typeof value === 'object', bind: (fn, ctx) => fn.bind(ctx), url: () => '/admin/menu' });
	const first = make(), themeLoading = first.load(), p = product(first), productLoading = p.load();
	await new Promise(resolve => setImmediate(resolve));
	assert.equal(requests, 1);
	releaseFirst();
	await productLoading;
	assert.equal(p.name(), global._('Aether Proxy'));
	assert.equal(title(await themeLoading), 'Aether Proxy');
	backend = tree('\u2060System');
	assert.equal(title(await make().load()), 'Aether Proxy', 'old-red: SDK cache survives an ordinary refresh');
	const document = createDocument();
	loadModule(path.join(RES, 'aether-proxy/common.js'), {
		baseclass, rpc: { declare: () => () => {} }, uci: {}, ui: { menu: first }
	}, { window: {}, document });
	document.emit('uci-applied');
	const fresh = make();
	assert.equal(title(await fresh.load()), '\u2060System');
	const applied = product(fresh);
	await applied.load();
	assert.equal(applied.name(), 'System');
	assert.equal(requests, 2);
});

for (const theme of ['bootstrap', 'design', 'proton2025', 'argon-plus']) {
	test('product name: actual ' + theme + ' menu preserves colliding names as literal text', t => {
		const oldE = global.E, oldTranslate = global._, oldFormat = String.prototype.format;
		t.after(() => { global.E = oldE; global._ = oldTranslate; String.prototype.format = oldFormat; });
		const renderElement = (...args) => { const node = element(...args); node.style ??= {}; return node; };
		global.E = renderElement;
		String.prototype.format = function(...args) { return this.replace(/%[sd]/g, () => String(args.shift())); };
		const translate = value => ({ System: '系统', Network: '网络', 'Aether Proxy': '以太跃迁' })[value] || value;
		global._ = translate;
		const menu = loadModule(path.join(themes, 'menu-' + theme + '.js'), {
			baseclass, ui: { menu: { getChildren: node => Object.entries(node.children || {})
				.map(([name, child]) => ({ ...child, name })) } }, fs: {}, request: {}, dom: { create: renderElement }
		}, { window: { _: translate }, document: {}, L: { env: { dispatchpath: ['admin', 'status', 'overview'] } } });
		menu.dynamicMenuTargets = {};
		for (const name of ['System', 'Network', 'Aether Proxy', '中文 123 🚀']) {
			const root = menu.renderMainMenu({ name: 'services', children: {
				'aether-proxy': { title: '\u2060' + name, children: {} }
			} }, 'admin/services', 1);
			assert.ok(root.textContent.includes('\u2060' + name), root.textContent);
		}
	});
}
