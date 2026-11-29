'use strict';

// T16.127: exercise the shared state logic; browser geometry lives in the SDK gate.
const test = require('node:test');
const assert = require('node:assert/strict');
const path = require('node:path');
const { loadModule } = require('./loader');

function setup(t, value = '', type = 'password', sdkPassword = type === 'password') {
	const document = { activeElement: null };
	const observers = [];
	const original = Object.getOwnPropertyDescriptor(globalThis, 'MutationObserver');
	t.after(() => {
		if (original)
			Object.defineProperty(globalThis, 'MutationObserver', original);
		else
			delete globalThis.MutationObserver;
	});
	globalThis.MutationObserver = class {
		constructor(callback) { observers.push(callback); }
		observe() {}
	};
	const ap = loadModule(path.resolve(__dirname,
		'../../luci-app-aether-proxy/htdocs/luci-static/resources/aether-proxy/common.js'), {
		baseclass: { extend: props => props }, rpc: { declare: () => () => {} }, ui: {}, uci: {}
	}, { document, window: {} });
	function target() {
		const events = {};
		return {
			addEventListener(name, callback) { (events[name] ||= []).push(callback); },
			dispatchEvent(event) { for (const fn of events[event.type] || []) fn(event); }
		};
	}
	const host = Object.assign(target(), { contains: el => el === input || buttons.includes(el) });
	const buttons = [];
	const input = Object.assign(target(), {
		value, type, placeholder: 'fictional saved credential hint', parentElement: host,
		classList: { contains: name => name === 'cbi-input-password' && sdkPassword },
		closest: () => null,
		focus() { document.activeElement = input; host.dispatchEvent({ type: 'focusin' }); }
	});
	ap.input_action = (source, icon, label, click, inset = 0) => {
		assert.equal(source, input);
		const button = {
			icon, label, click, inset, style: { setProperty(name, value, priority) {
				this[name] = value;
				this.priority = priority;
			} },
			setIcon(name, text) { this.icon = name; this.label = text; }
		};
		buttons.push(button);
		return button;
	};
	let validations = 0;
	const labels = { clear: 'clear', show: 'show', hide: 'hide' };
	const clear = ap.clear_input(input, labels, () => validations++);
	const eye = buttons.find(button => button.icon === 'hidden');
	return {
		ap, input, host, clear, eye, buttons, labels,
		validations: () => validations,
		focused: () => document.activeElement === input,
		emit: (name = 'input') => input.dispatchEvent(new Event(name)),
		attributes: () => observers.forEach(callback => callback()),
		blur() { document.activeElement = null; host.dispatchEvent({ type: 'focusout', relatedTarget: null }); }
	};
}

function visibility(button, visible) {
	assert.equal(button.hidden, !visible);
	assert.equal(button.disabled, !visible);
	assert.equal(button.tabIndex, visible ? 0 : -1);
	assert.equal(button.style.display, visible ? 'inline-flex' : 'none');
	assert.equal(button.style.priority, 'important');
}

test('T16.127: empty, placeholder and focused empty mask have no operable eye', t => {
	const h = setup(t);
	visibility(h.eye, false);
	h.input.focus();
	visibility(h.eye, false);
	h.eye.click(); // Defensive even if a stale/scripted activation reaches the callback.
	assert.equal(h.input.type, 'password');
	assert.equal(h.input.value, '');
});

test('T16.127: SDK initially text password class is decorated and masked', t => {
	const h = setup(t, 'fictional-sdk-value', 'text', true);
	assert.equal(h.input.type, 'password');
	visibility(h.eye, true);
	assert.equal(h.buttons.length, 2);
});

test('T16.127: initial value and input/change autofill simulation show eye independently of focus', t => {
	const h = setup(t, 'fictional-initial');
	visibility(h.eye, true);
	visibility(h.clear, false);
	h.input.focus();
	visibility(h.clear, true);
	h.eye.click();
	assert.equal(h.input.type, 'text');
	assert.equal(h.eye.label, 'hide');
	assert.equal(h.input.value, 'fictional-initial');
	h.blur();
	visibility(h.eye, true);
	visibility(h.clear, false);
	h.eye.click();
	assert.equal(h.input.type, 'password');
	for (const event of ['input', 'change']) {
		h.input.value = '';
		h.emit(event);
		visibility(h.eye, false);
		h.input.value = 'fictional-autofill-simulation';
		h.emit(event);
		visibility(h.eye, true);
	}
});

test('T16.127: deleting revealed value to zero remasks before the next input', t => {
	const h = setup(t, 'abc');
	h.eye.click();
	for (const value of ['ab', 'a', '']) {
		h.input.value = value;
		h.emit();
		visibility(h.eye, !!value);
	}
	assert.equal(h.input.type, 'password');
	assert.equal(h.eye.label, 'show');
	assert.equal(h.eye.icon, 'hidden');
	h.input.value = 'fictional-next';
	h.emit();
	assert.equal(h.input.type, 'password');
	visibility(h.eye, true);
});

test('T16.127: clear revealed value hides eye, validates once and returns input focus', t => {
	const h = setup(t, 'fictional-initial');
	h.input.focus();
	h.eye.click();
	assert.equal(h.input.type, 'text');
	h.clear.click();
	assert.equal(h.input.value, '');
	assert.equal(h.input.type, 'password');
	visibility(h.eye, false);
	visibility(h.clear, false);
	assert.equal(h.validations(), 1);
	assert.equal(h.focused(), true);
	// A second decoration must not duplicate either action or alter its slot.
	assert.equal(h.ap.clear_input(h.input, h.labels), h.clear);
	assert.equal(h.buttons.length, 2);
	assert.equal(h.eye.inset, 0);
	assert.equal(h.clear.inset, 1.75);
});

test('T16.127: readonly/disabled values remain viewable but cannot be cleared', t => {
	const h = setup(t, 'fictional-initial');
	h.input.focus();
	for (const attribute of ['readOnly', 'disabled']) {
		h.input[attribute] = true;
		h.attributes();
		visibility(h.eye, true);
		visibility(h.clear, false);
		h.eye.click();
		assert.equal(h.input.type, 'text');
		assert.equal(h.eye.label, 'hide');
		h.clear.click();
		assert.equal(h.input.value, 'fictional-initial');
		assert.equal(h.validations(), 0, 'blocked clear does not validate or edit');
		h.blur();
		visibility(h.eye, true);
		h.eye.click();
		assert.equal(h.input.type, 'password');
		assert.equal(h.eye.label, 'show');
		h.input.value = '';
		h.emit();
		visibility(h.eye, false);
		h.eye.click();
		assert.equal(h.input.type, 'password');
		h.input.value = 'fictional-initial';
		h.emit();
		visibility(h.eye, true);
		h.input[attribute] = false;
		h.attributes();
		h.input.focus();
		visibility(h.clear, true);
	}
});

test('T16.127: ordinary text keeps its type and focus-based clear without an eye', t => {
	const plain = setup(t, 'ordinary', 'text');
	assert.equal(plain.eye, undefined);
	assert.equal(plain.buttons.length, 1);
	visibility(plain.clear, false);
	plain.input.focus();
	visibility(plain.clear, true);
	plain.clear.click();
	assert.equal(plain.input.type, 'text');
	assert.equal(plain.input.value, '');
});
