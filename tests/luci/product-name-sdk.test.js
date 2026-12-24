'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { loadModule, element } = require('./loader');
const { resources: SDK } = require('./sdk-paths');
const { renderPage, RES } = require('./form-defaults-harness');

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
		// E is a LuCI global; use it only during native renderWidget below.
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
			data: { main: saved == null ? {} : { revoke_transparent_tcp: saved } },
			status: { ok: true }
		});
		const option = h.options.find(o => o.option === 'revoke_transparent_tcp');
		const { input, widget, validator } = nativeFlag(option);
		assert.equal(input.value, '1', 'SDK checkbox DOM value is always the enabled string');
		assert.equal(input.checked, saved === '1');
		assert.equal(input.disabled, saved !== '1');
		assert.equal(widget.getValue(), saved === '1' ? '1' : '0');
		const fixed = option.validate;
		const model = loadModule(path.join(RES, 'aether-proxy/model/advanced.js'), { baseclass: { extend: value => value } }, {});
		option.validate = (_, value) => model.revoke_validate(value, saved, null);
		validator.vfunc = option.getValidator('main');
		assert.equal(validator.validate(), saved === '1', 'old-red: raw DOM value incorrectly rejects closed switches');
		option.validate = fixed;
		validator.vfunc = option.getValidator('main');
		assert.equal(validator.validate(), true);
		h.options.find(o => o.option === 'display_name').inputs.main = 'System';
		await h.parse();
		assert.deepEqual(h.calls, [['set', 'aetherproxy_ui', 'main', 'display_name', 'System']]);
		input.checked = false;
		assert.equal(validator.validate(), true, 'disabling remains permitted without capability evidence');
		input.checked = true;
		assert.equal(validator.validate(), saved === '1', 'new enables remain blocked without kernel evidence');
	});
}
