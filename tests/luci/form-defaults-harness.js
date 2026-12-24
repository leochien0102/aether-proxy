'use strict';

/* Render real form declarations against the SDK save-path double (T10.54).
 * Rows/modal-only options are included, not just visible table columns. Schema
 * defaults are exported by the minimum supported ucode, never copied into tests.
 */
const fs = require('node:fs');
const path = require('node:path');
const { spawnSync } = require('node:child_process');
const assert = require('node:assert/strict');
const { loadModule, element: E, contentChildren } = require('./loader');
const types = require('./form-sdk');
const ROOT = path.resolve(__dirname, '../..');
const RES = path.join(ROOT, 'luci-app-aether-proxy/htdocs/luci-static/resources');
const reply = spawnSync(path.join(ROOT, 'tests/host/ucode'), ['-e',
	"import { SCHEMA } from 'aetherproxy.schema'; import * as C from 'aetherproxy.const'; " +
	"printf('%.J', { schema: SCHEMA, version: C.VERSION });"], { cwd: ROOT, encoding: 'utf8' });
assert.equal(reply.status, 0, reply.stderr);
const { schema, version } = JSON.parse(reply.stdout);
const widgetValue = v => Array.isArray(v) ? v.map(String) : typeof v == 'boolean' ? v ? '1' : '0' : String(v);
const editable = options => options.filter(o => !o.option.startsWith('_'));

function configData(explicit) {
	/* No `stats` section by default: installs upgraded from before B25 carry none
	 * (docs/05), and the heatmap flag must still save through it. */
	const data = {
		main: {}, dns: {}, update: {}, probe: {}, sub: {},
		host: { mac: ['aa:bb:cc:dd:ee:ff'] },
		subscription: { url: 'https://example.test/sub' },
		node: { protocol: 'vless', address: '192.168.1.2', port: '443', uuid: 'test' }
	};
	if (explicit)
		for (const [section, fields] of Object.entries(schema)) {
			data[section] ??= {};
			for (const field of fields)
				if (field.default != null)
					data[section][field.name] = widgetValue(field.default);
		}
	return data;
}

function formDouble(uci, options, sections, onMap) {
	const form = { ...types };
	class Section {
		constructor(map, name) { this.map = map; this.name = name; this.children = []; sections.push(this); }
		static extend(methods) {
			return class extends this { constructor(...args) { super(...args); Object.assign(this, methods); } };
		}
		tab() {}
		option(kind, field) {
			const o = new kind(this, field);
			o.kind = kind;
			this.children.push(o);
			options.push(o);
			return o;
		}
		taboption(tab, ...args) { return this.option(...args); }
	}
	form.NamedSection = Section;
	form.GridSection = Section;
	form.Map = class {
		constructor(config) {
			this.config = config; this.data = uci; this.children = [];
			onMap?.(this);
		}
		section(kind, name) { const s = new kind(this, name); this.children.push(s); return s; }
		lookupOption(field) { return this.children.flatMap(s => s.children).filter(o => o.option == field); }
		parse() { return Promise.all(this.children.flatMap(s => s.children
			.filter(o => o.kind !== form.DummyValue).map(o => o.parse(s.name)))); }
		render() { return this.renderContents(); }
		renderContents() {
			for (const section of this.children)
				for (const o of section.children.filter(o => /^data_/.test(o.option)))
					o.inputs[section.name] = o.cfgvalue(section.name) ?? o.default ?? '';
			const rows = this.children.flatMap(s => s.children
				.filter(o => ['data_weekday', 'data_monthday', 'data_hour', 'data_minute'].includes(o.option))
				.map(o => E('div', { id: 'cbi-aetherproxy-update-' + o.option }, [
					E('label', { for: 'widget.' + o.option }, [o.option]),
					E('div', {}, [E('input', { id: 'widget.' + o.option, value: o.inputs[s.name], placeholder: o.placeholder, style: {} })])
				])));
			const node = this.node = E('form', {}, rows);
			for (const row of rows) {
				row.parentNode = node; row.style = {};
				row.classList = { add: name => row.class = [row.class, name].filter(Boolean).join(' ') };
				row.querySelector = key => ({ label: row.children[0], '.cbi-value-field': row.children[1], input: row.children[1].children[0] })[key];
			}
			node.querySelector = selector => rows.find(row => '#' + row.id === selector) ?? null;
			node.insertBefore = (child, before) => {
				node.children.splice(node.children.indexOf(before), 0, child);
				const append = child.appendChild;
				child.appendChild = row => {
					node.removeChild(row);
					row.parentNode = child;
					return append.call(child, row);
				};
			};
			return Promise.resolve(node);
		}
		// SDK Map.reset() redraws directly; it does not invoke load().
		reset() { return this.renderContents(); }
	};
	return form;
}

function pageModules(form, uci, env, adapter, status) {
	const modules = {
		baseclass: { extend: o => o }, view: { extend: o => o }, form, uci,
		ui: { createHandlerFn: () => () => {} },
		dom: { content: (node, children) => contentChildren(node, children) },
		network: {}, 'tools.widgets': { DeviceSelect: form.DynamicList },
		'aether-proxy.common': { call: async method => method === 'status' ?
			(typeof status === 'function' ? status() : status) : { ok: true, version } },
		'aether-proxy.subscriptions-block': {}
	};
	if (adapter)
		modules['aether-proxy.form-defaults'] = adapter;
	for (const name of fs.readdirSync(path.join(RES, 'aether-proxy/model')))
		if (name.endsWith('.js'))
			modules['aether-proxy.model.' + name.slice(0, -3)] = loadModule(
				path.join(RES, 'aether-proxy/model', name), modules, env);
	return modules;
}

async function declarePage(view, page) {
	if (page == 'access') {
		view.candidates = [];
		view.buildMap();
	}
	else if (page == 'nodes') {
		view.rowMap = {};
		view.buildMap();
	}
	else if (page == 'subscriptions') {
		view.root = E('div');
		await view.redraw();
		await view.read_version();
	}
	else {
		await view.render();
	}
}

function initialInputs(options, data) {
	for (const o of editable(options)) {
		const id = o.section.name;
		if (o.option == 'trust_dns') {
			/* Composite rows expose one list to parse, as the real controls do. */
			const values = data.dns.trust_dns ?? o.default;
			o.widgets[id] = values.map(value => ({
				address: { getValue: () => value.replace(/^(tcp|udp):\/\//, '') },
				protocol: { getValue: () => value.startsWith('udp://') ? 'udp' : 'tcp' }
			}));
		}
		// load() caches cfgvalue; rendered inputs remain independent of later UCI writes.
		o.loaded = { [id]: o.cfgvalue(id) };
		o.inputs[id] = o.formvalue(id);
	}
}

function cloneModal(form, source, type) {
	const map = new form.Map('aetherproxy');
	const section = map.section(form.NamedSection, type);
	for (const original of editable(source.children).filter(o => o.modalonly !== false)) {
		const clone = section.option(original.kind, original.option);
		/* SDK cloneOptions copies own properties except structural ownership;
		 * saving must use the child map, not the source table's live widgets. */
		for (const key of Object.keys(original))
			if (!['map', 'section', 'option', 'title', 'description'].includes(key))
				clone[key] = original[key];
		clone.inputs = { ...original.inputs };
	}
	map.section = type;
	map.checkDepends = () => {};
	return { map, options: section.children, parse: async () => {
		for (const o of section.children)
			await o.parse(type);
	} };
}

async function renderPage(page, explicit = false, adapter, fixture = {}) {
	globalThis._ = fixture.translate ?? (text => text);
	globalThis.E = E;
	String.prototype.format = function(...args) {
		let i = 0;
		return this.replace(/%s/g, () => String(args[i++]));
	};
	const calls = [], options = [], sections = [];
	const data = configData(explicit);
	const uiData = fixture.uiData ?? { main: {} };
	const config = name => name === 'aetherproxy_ui' ? uiData : data;
	for (const [section, fields] of Object.entries(fixture.data || {}))
		Object.assign(data[section] ??= {}, fields);
	const uci = {
		load: async () => {},
		get: (name, id, field) => field == null ? config(name)[id] : config(name)[id]?.[field],
		sections: (config, type) => type === 'host' || type === 'subscription' || type === 'node'
			? [{ '.name': type, '.type': type, ...data[type] }] : [],
		/* uci.add(conf, type, name) records a pending named-section create; uci.get
		 * sees it, so a second parse in the same session must not create it again. */
		add: (...args) => { calls.push(['add', ...args]); data[args[1]] ??= {}; },
		set: (...args) => calls.push(['set', ...args]),
		unset: (...args) => calls.push(['unset', ...args])
	};
	const form = formDouble(uci, options, sections, fixture.onMap);
	const env = { window: { setTimeout() {} }, document: {}, ...fixture.env };
	const modules = pageModules(form, uci, env, adapter, fixture.status ??
		{ explicit_lan: { interface: 'lan', addresses: ['192.0.2.1'] } });
	Object.assign(modules['aether-proxy.common'], fixture.common);
	const view = loadModule(path.join(RES, page == 'subscriptions' ? 'aether-proxy/subscriptions-block.js'
		: 'view/aether-proxy/' + page + '.js'), modules, env);
	if (page === 'advanced')
		await view.load();
	if (fixture.renderInitial && page === 'access')
		await view.render([null, {}]);
	else if (fixture.renderInitial && page === 'nodes') {
		view.selectedNodes = new Set();
		await view.buildPage();
	}
	else
		await declarePage(view, page);
	initialInputs(options, data);
	const parse = async () => {
		if (page === 'advanced')
			return sections[0].map.parse();
		for (const o of editable(options))
			await o.parse(o.section.name);
	};
	const setSaved = (section, field, value) => {
		data[section] ??= {};
		data[section][field] = value;
		for (const o of options.filter(o =>
			(o.ucioption ?? o.option) == field && (o.ucisection ?? o.section.name) == section))
			o.loaded[o.section.name] = value;
	};
	const modal = type => cloneModal(form, sections.find(s => s.name == type), type);
	return { options, calls, data, uiData, parse, form, view, sections, setSaved, modal };
}
module.exports = { renderPage, schema, version, RES };
