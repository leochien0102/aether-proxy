'use strict';

/* T8.11b advanced-page contracts (docs/tasks/m8.md 「T8.11b 高级页」).
 *
 * Scenarios 1-2 exercise the pure model, scenario 3 cross-checks every fixture
 * against the real command line (`check --json --no-precheck`, per field),
 * scenario 4 covers the required wording and scenario 5 inspects the form the
 * view builds. The CLI fixtures run in throwaway directories; nothing touches
 * the host configuration or the network.
 */
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { spawnSync } = require('node:child_process');
const { loadModule, parsePo, element: E } = require('./loader');
const { renderList, parseList } = require('./dynamic-list');

const ROOT = path.resolve(__dirname, '../..');
const APP = path.join(ROOT, 'luci-app-aether-proxy');
const RES = path.join(APP, 'htdocs/luci-static/resources');
const MODEL = path.join(RES, 'aether-proxy/model/advanced.js');
const VIEW = path.join(RES, 'view/aether-proxy/advanced.js');
const PO = parsePo(fs.readFileSync(path.join(APP, 'po/zh_Hans/aether-proxy.po'), 'utf8'));

/* The model is loaded with the real translations so wording assertions cover
   what the user actually sees. */
globalThis._ = (s) => PO[s] ?? s;
String.prototype.format = function(...args) {
	let i = 0;
	return this.replace(/%s/g, () => args[i++]);
};

function load_model() {
	return loadModule(MODEL, { baseclass: { extend: (o) => o } }, { window: {}, document: {} });
}

/* --- fixtures shared by scenarios 1-3 ------------------------------------- */

/* section is the UCI stanza the option belongs to, which is also the prefix of
   the CLI's error field (`main.…`, `probe.…`, `dns.…`). */
function fixture(section, field, value, ok) {
	return { section, field, value, ok };
}

const int_fixtures = [
	fixture('main', 'boot_wait_timeout', '0', true),
	fixture('main', 'boot_wait_timeout', '600', true),
	fixture('main', 'boot_wait_timeout', '601', false),
	fixture('main', 'boot_wait_timeout', '-1', false),
	fixture('probe', 'expect_code', '99', false),
	fixture('probe', 'expect_code', '100', true),
	fixture('probe', 'expect_code', '599', true),
	fixture('probe', 'expect_code', '600', false),
	/* T9.50 bounds timeout to 30; the other four >= 1 fields remain unbounded. */
	fixture('probe', 'timeout', '0', false),
	fixture('probe', 'timeout', '1', true),
	fixture('probe', 'timeout', '5', true),
	fixture('probe', 'timeout', '30', true),
	fixture('probe', 'timeout', '31', false),
	fixture('probe', 'timeout', '-1', false),
	fixture('probe', 'timeout', 'abc', false),
	fixture('probe', 'timeout', '999999999', false),
	fixture('probe', 'fail_threshold', '0', false),
	fixture('probe', 'fail_threshold', '1', true),
	fixture('probe', 'fail_threshold', '999999999', true),
	fixture('probe', 'recover_threshold', '0', false),
	fixture('probe', 'recover_threshold', '1', true),
	fixture('probe', 'recover_threshold', '999999999', true),
	fixture('probe', 'node_timeout', '0', false),
	fixture('probe', 'node_timeout', '1', true),
	fixture('probe', 'node_timeout', '999999999', true),
	fixture('probe', 'node_concurrency', '0', false),
	fixture('probe', 'node_concurrency', '1', true),
	fixture('probe', 'node_concurrency', '999999999', true),
	/* Non-integer spellings must match the command line: no trim, no sign, no
	   decimal point, but leading zeros are accepted. */
	fixture('main', 'boot_wait_timeout', '1.5', false),
	fixture('main', 'boot_wait_timeout', ' 5', false),
	fixture('main', 'boot_wait_timeout', '5 ', false),
	fixture('main', 'boot_wait_timeout', 'abc', false),
	fixture('main', 'boot_wait_timeout', '+5', false),
	fixture('main', 'boot_wait_timeout', '0005', true)
];

const other_fixtures = [
	fixture('main', 'revoke_transparent_tcp', '0', true),
	fixture('main', 'revoke_transparent_tcp', '1', true),
	fixture('main', 'revoke_transparent_tcp', 'yes', false),
	fixture('main', 'boot_check_targets', [ '1.2.3.4:53' ], true),
	fixture('main', 'boot_check_targets', [ '1.2.3.4' ], false),
	fixture('main', 'boot_check_targets', [ '1.2.3.4:0' ], false),
	fixture('main', 'boot_check_targets', [ '1.2.3.4:65536' ], false),
	// net.uc valid_octet: an octet with a leading zero is not an IPv4 address.
	fixture('main', 'boot_check_targets', [ '01.2.3.4:53' ], false),
	fixture('main', 'boot_check_targets', [ 'example.com:53' ], false),
	fixture('main', 'boot_check_targets', [ '1.2.3.4:53', '5.6.7.8:5353' ], true),
	fixture('main', 'xray_bin', '/usr/bin/xray', true),
	fixture('main', 'xray_bin', 'usr/bin/xray', false),
	fixture('main', 'xray_bin', '/usr/bin/x ray', false),
	fixture('main', 'chinadns_bin', '/usr/bin/chinadns-ng', true),
	fixture('main', 'chinadns_bin', 'bin/chinadns-ng', false),
	fixture('main', 'chinadns_bin', '/usr/bin/chinadns ng', false),
	fixture('dns', 'dnsmasq_instance', 'dnsmasq', true),
	fixture('dns', 'dnsmasq_instance', '', true),
	/* T12.2 B25: any value other than '1' is off without a config error (docs/05),
	   so the page precheck accepts exactly what the CLI accepts. */
	fixture('stats', 'heatmap_enabled', '1', true),
	fixture('stats', 'heatmap_enabled', '0', true),
	fixture('stats', 'heatmap_enabled', 'yes', true),
	fixture('stats', 'heatmap_enabled', '', true),
	fixture('probe', 'url', 'http://host', true),
	fixture('probe', 'url', 'https://host', true),
	fixture('probe', 'url', 'https://host:8443/path?q=x', true),
	fixture('probe', 'url', 'ftp://host', false),
	fixture('probe', 'url', 'https:///path', false),
	fixture('probe', 'url', 'http://a b', false),
	fixture('probe', 'url', '', true)
];

const fixtures = [ ...int_fixtures, ...other_fixtures ];

/* Options that must be accepted by both sides when the user removes them. */
const empty_fixtures = [
	[ 'main', 'boot_wait_timeout' ], [ 'main', 'boot_check_targets' ],
	[ 'main', 'xray_bin' ], [ 'main', 'chinadns_bin' ], [ 'main', 'log_level' ],
	[ 'probe', 'expect_code' ], [ 'probe', 'url' ], [ 'dns', 'dnsmasq_instance' ]
];

/* --- CLI sandbox ---------------------------------------------------------- */

const DATA_NAMES = [ 'gfwlist', 'chnlist', 'apple', 'chnroute4', 'gfw_static4' ];

function sandbox(fn) {
	const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'ap-advanced-'));
	try {
		for (const name of [ 'conf', 'data', 'custom', 'run', 'base' ])
			fs.mkdirSync(path.join(dir, name));

		for (const name of DATA_NAMES)
			fs.writeFileSync(path.join(dir, 'base', name + '.txt'), '');

		return fn(dir);
	}
	finally {
		fs.rmSync(dir, { recursive: true, force: true });
	}
}

/* The main stanza is always present; a `dns`/`probe` option gets its own
   stanza. `value` is undefined for the "leave empty" fixtures. */
function config_text(section, field, value) {
	let text = "config global 'main'\n option enabled '0'\n";

	if (section != 'main')
		text += `config ${section} '${section}'\n`;

	if (value === undefined)
		return text;

	if (Array.isArray(value))
		text += value.map((v) => ` list ${field} '${v}'\n`).join('');
	else
		text += ` option ${field} '${value}'\n`;

	return text;
}

function check_dir(dir, text) {
	fs.writeFileSync(path.join(dir, 'conf/aetherproxy'), text);

	const args = [ '-S', path.join(ROOT, 'aether-proxy/src/aether-proxy'), '--',
		'check', '--json', '--no-precheck' ];

	for (const [ opt, name ] of [ [ 'confdir', 'conf' ], [ 'data-dir', 'data' ],
		[ 'baseline-dir', 'base' ], [ 'custom-dir', 'custom' ], [ 'run-dir', 'run' ] ])
		args.push('--' + opt, path.join(dir, name));

	const r = spawnSync(path.join(ROOT, 'tests/host/ucode'), args, { encoding: 'utf8' });

	assert.equal(r.error, undefined);
	assert.equal(r.stderr, '');
	assert.ok([ 0, 2 ].includes(r.status), 'unexpected exit code ' + r.status);

	return JSON.parse(r.stdout).errors ?? [];
}

/* Exactly this field, not merely "some error in this section" (docs/tasks/m8.md
   T8.11b scenario 3 requires the conclusion per field name). */
function field_has_error(errors, section, field) {
	return errors.some((e) => e.field === section + '.' + field);
}

/* --- scenarios ------------------------------------------------------------ */

test('T8.11b scenario 1: integer fields follow the command-line syntax and bounds', () => {
	const model = load_model();

	for (const f of int_fixtures)
		assert.equal(model.validate(f.field, f.value) === true, f.ok,
			`${f.field}=${JSON.stringify(f.value)}`);
});

test('T8.11b scenario 2: list, path, string and URL fields follow the command line', () => {
	const model = load_model();

	for (const f of other_fixtures)
		assert.equal(model.validate(f.field, f.value) === true, f.ok,
			`${f.field}=${JSON.stringify(f.value)}`);

	/* An empty DeviceSelect list still fails: docs/10 requires at least one
	   interface. Absence is handled by the "leave empty" fixtures below. */
	assert.equal(model.validate('lan_ifaces', []), '请至少选择一个接口。');
	assert.equal(model.validate('lan_ifaces', [ 'br-lan' ]), true);
	assert.equal(model.validate('lan_ifaces', [ '' ]), '请至少选择一个接口。');
});

test('T8.11b scenario 3: every fixture agrees with the real CLI, field by field', () => sandbox((dir) => {
	const model = load_model();

	for (const f of fixtures) {
		const errors = check_dir(dir, config_text(f.section, f.field, f.value));
		const cli_bad = field_has_error(errors, f.section, f.field === 'revoke_transparent_tcp' ? 'tcp_revoke' : f.field);
		const model_ok = model.validate(f.field, f.value) === true;

		if (f.field === 'timeout' && !f.ok) {
			const error = errors.find(e => e.field === 'probe.timeout');
			assert.equal(error?.code, f.value === 'abc' ? 'invalid_int' : 'invalid_range');
		}

		assert.equal(model_ok, f.ok, `model: ${f.field}=${JSON.stringify(f.value)}`);
		assert.equal(cli_bad, !f.ok, `cli: ${f.field}=${JSON.stringify(f.value)}`);
		assert.equal(cli_bad, !model_ok,
			`CLI and model disagree on ${f.section}.${f.field}=${JSON.stringify(f.value)}`);
	}

	/* Removing an option means "use the default": neither side reports it. */
	for (const [ section, field ] of empty_fixtures) {
		const errors = check_dir(dir, config_text(section, field, undefined));

		assert.equal(model.validate(field, undefined), true, `model empty: ${field}`);
		assert.equal(field_has_error(errors, section, field), false, `cli empty: ${field}`);
	}
}));

test('T8.11b scenario 4: switch descriptions and the debug hint carry the required meaning', () => {
	const model = load_model();

	assert.match(model.description('fail_open'), /中断/);
	assert.match(model.description('fail_open'), /直连/);
	assert.match(model.description('dns_hijack'), /绕过分流/);
	assert.match(model.description('dns_hijack'), /DNS/);
	assert.match(model.description('ipv6_filter'), /AAAA/);
	assert.match(model.description('ipv6_filter'), /IPv4/);
	assert.match(model.description('quic_block'), /UDP 443/);
	assert.match(model.description('filter_https_rr'), /HTTPS RR/);
	assert.match(model.description('sniffing'), /嗅探/);
	assert.match(model.description('lan_ifaces'), /br-lan/);
	assert.match(model.description('xray_bin'), /留空/);
	assert.match(model.description('dnsmasq_instance'), /留空/);
	/* T12.2 B25: the heatmap switch carries the docs/05 closed-path clause. */
	assert.match(model.experimental_features()[0].title, /热力图/);
	assert.match(model.description('heatmap_enabled'), /不采样/);
	assert.equal(model.description('heatmap_enabled'), '在概览页『流量与连接』里显示最近 183 天的每日代理流量与健康度（按月度额度着色）。关闭时不采样、不写历史，概览页与正式版一致。');

	const levels = model.log_level_choices();
	assert.deepEqual(levels.map((c) => c.value), [ 'error', 'warn', 'notice', 'info', 'debug' ]);

	for (const c of levels) {
		if (c.value == 'debug') {
			assert.match(c.description, /logd/);
			assert.match(c.description, /缓冲区/);
			assert.match(c.description, /notice/);
		}
		else
			assert.ok(c.description == null, 'only debug carries the logd hint');
	}

	assert.deepEqual(model.xray_log_level_choices().map((c) => c.value),
		[ 'error', 'warning', 'info', 'debug' ]);
});

/* The view is loaded with doubles so the exact form tree can be inspected
   without a browser (docs/10 「页面卡的写法」). */
function build_form() {
	const created = [];
	const state = { map: null, writes: [] };

	class Option {
		constructor(tab, type, field, title, description) {
			this.tab = tab;
			this.type = type;
			this.field = field;
			this.option = field;
			this.title = title;
			this.description = description;
			this.ucisection = null;
			this.validate = null;
			this.depends = () => this;
			this.formvalue = () => this.cfgvalue?.('main') ?? this.default ?? '';
			this.isActive = () => true;
			this.value = () => this;
			created.push(this);
		}
	}

	class Section {
		render() { return E('div', { class: 'cbi-section-node-tabbed' }); }
		constructor(kind, section, type, title) {
			this.kind = kind;
			this.section = section;
			this.type = type;
			this.title = title;
			this.tabs = [];
			this.tabDetails = {};
			this.children = [];
		}

		tab(name, title, description) {
			this.tabDetails[name] = { title, description };
			this.tabs.push(name);
			return this;
		}

		taboption(tab, type, field, title, description) {
			const option = new Option(tab, type, field, title, description);
			this.children.push(option);
			return option;
		}
	}

	class Map {
		constructor(config, title, description) {
			this.config = config;
			this.title = title;
			this.description = description;
			this.sections = [];
			state.map = this;
		}

		section(kind, section, type, title) {
			const s = new Section(kind, section, type, title);
			this.sections.push(s);
			return s;
		}

		async render() {
			globalThis.E = E;
			for (const option of created.filter(o => ['DynamicList', 'DeviceSelect'].includes(o.type)))
				option.input = renderList(option, 'main', option.default);
			return E('div', { class: 'cbi-map' }, [E('h2', {}, this.title), ...await Promise.all(this.sections.map(s => s.render()))]);
		}
		parse() {
			for (const option of created.filter(o => o.input))
				parseList(option, 'main', option.input, option.default,
					value => state.writes.push([option.field, value]), () => state.writes.push(['remove', option.field]));
		}
	}

	const form = {
		Map, NamedSection: 'NamedSection', Flag: 'Flag', Value: 'Value', ListValue: 'ListValue',
		RichListValue: 'RichListValue', DynamicList: 'DynamicList', DummyValue: 'DummyValue'
	};

	return { form, state, created };
}

test('T10.47 scenario 3: advanced DynamicList and DeviceSelect validate items plus empty add box on render', async () => {
	const { form, state, created } = build_form();
	const view = loadModule(VIEW, {
		view: { extend: object => object }, form, uci: { get: (_, section, key) => key === 'port_scope' ? 'all' : undefined },
		'tools.widgets': { DeviceSelect: 'DeviceSelect' },
		'aether-proxy.model.advanced': load_model()
	}, { window: {}, document: {} });
	await view.render();
	for (const option of created.filter(o => o.input)) {
		assert.deepEqual(option.input.validationCalls, [...option.default, '']);
		assert.equal(option.input.isValid(), true);
	}
	await state.map.parse();
	assert.deepEqual(state.writes, []);
});

test('T8.11b scenario 5: form shape, field set, DeviceSelect, validators and wiring', async () => {
	const real = load_model();
	const calls = [];
	const spy = {
		revoke_supported: real.revoke_supported,
		revoke_validate: (value) => { calls.push(['revoke_transparent_tcp', value]); return true; },
		validate: (field, value) => { calls.push([ field, value ]); return true; },
		credentials: main => real.credentials(main),
		authentication: main => real.authentication(main),
		description: (field) => real.description(field),
		default: (field) => real.default(field),
		log_level_choices: () => real.log_level_choices(),
		xray_log_level_choices: () => real.xray_log_level_choices(),
		experimental_features: () => real.experimental_features()
	};

	const { form, state, created } = build_form();
	const view = loadModule(VIEW, {
		view: { extend: (o) => o }, form, uci: { get: (_, section, key) => key === 'port_scope' ? 'all' : undefined },
		'tools.widgets': { DeviceSelect: 'DeviceSelect' },
		'aether-proxy.model.advanced': spy, 'aether-proxy.common': {}
	}, { window: {}, document: {} });

	const root = await view.render();
	assert.equal(root.children[0].tag, 'h2');
	assert.ok(!root.children.some(node => node.class === 'cbi-map-descr'));
	const [, block] = root.children;
	assert.equal(block.class, 'cbi-section');
	assert.deepEqual(block.children.map(node => node.class), ['cbi-map-descr', 'cbi-section-node-tabbed']);

	assert.equal(state.map.config, 'aetherproxy');
	assert.equal(state.map.sections.length, 1);

	const section = state.map.sections[0];
	assert.equal(section.kind, 'NamedSection');
	assert.equal(section.section, 'main');
	assert.deepEqual(section.tabs, [ 'intercept', 'explicit', 'interface', 'log', 'boot', 'components', 'experimental' ]);

	const expected = {
		intercept: [ 'lan_ifaces', 'extra_ports', 'quic_block', 'dns_hijack', 'ipv6_filter', 'filter_https_rr',
			'fail_open', 'degrade_gfw', 'sniffing' ],
		explicit: [ '_proxy_lan', 'socks_enabled', 'socks_port', 'http_enabled', 'http_port',
			'proxy_auth_enabled', 'proxy_username', 'proxy_password', '_proxy_clear_credentials' ],
		interface: [ 'display_name' ],
		log: [ 'log_level', 'xray_log_level' ],
		boot: [ 'boot_wait_timeout', 'boot_check_targets', 'url', 'expect_code', 'timeout',
			'fail_threshold', 'recover_threshold', 'node_timeout', 'node_concurrency' ],
		components: [ 'xray_bin', 'chinadns_bin', 'dnsmasq_instance' ],
		experimental: [ 'revoke_transparent_tcp', 'heatmap_enabled' ]
	};

	assert.deepEqual(created.map((o) => o.field).sort(),
		Object.values(expected).flat().sort(), 'exactly the docs/10 fields, no more, no less');

	for (const [ tab, fields ] of Object.entries(expected))
		assert.deepEqual(created.filter((o) => o.tab == tab).map((o) => o.field), fields, tab);

	/* probe and dns fields render in this page's main section but must load
	   and save their own UCI section. */
	const target = (field) => created.find((o) => o.field == field).ucisection;
	for (const field of expected.boot.slice(2))
		assert.equal(target(field), 'probe', field);
	assert.equal(target('dnsmasq_instance'), 'dns');
	assert.equal(target('heatmap_enabled'), 'stats');
	for (const field of [ ...expected.intercept, ...expected.log, 'boot_wait_timeout',
		'boot_check_targets', 'xray_bin', 'chinadns_bin', 'revoke_transparent_tcp' ])
		assert.equal(target(field), null, field);

	const lan = created.find((o) => o.field == 'lan_ifaces');
	assert.equal(lan.type, 'DeviceSelect');
	assert.equal(lan.multiple, true);
	assert.equal(lan.rmempty, false);

	/* docs/05 defaults: the form must show what the CLI uses when the option is
	   absent, otherwise a checked-by-default switch would look disabled. */
	assert.deepEqual(lan.default, [ 'br-lan' ]);
	for (const o of created) {
		if (o.field === 'display_name') {
			assert.equal(o.uciconfig, 'aetherproxy_ui');
			assert.equal(o.default, undefined);
			continue;
		}
		if (/^(socks|http)_port$/.test(o.field)) {
			assert.equal(o.default, o.field === 'socks_port' ? '1080' : '8080');
			continue;
		}
		if (/^(socks|http)_enabled$/.test(o.field)) {
			assert.equal(o.default, '0');
			continue;
		}
		if (o.field === 'extra_ports') {
			assert.equal(o.placeholder, '');
			assert.equal(o.default, undefined);
			continue;
		}
		assert.deepEqual(o.default ?? o.placeholder ?? null, real.default(o.field) ?? null, o.field + ': fallback');
		if (o.type == form.Value)
			assert.equal(o.default, undefined, o.field + ': hint must not become saved input');
	}

	for (const field of [ 'quic_block', 'dns_hijack', 'ipv6_filter', 'filter_https_rr',
		'fail_open', 'degrade_gfw', 'sniffing' ])
		assert.equal(created.find((o) => o.field == field).default, '1', field + ': defaults on');
	assert.equal(created.find((o) => o.field == 'heatmap_enabled').default, '0',
		'heatmap_enabled: defaults off');

	assert.equal(created.find((o) => o.field == 'log_level').default, 'notice');
	assert.equal(created.find((o) => o.field == 'xray_log_level').default, 'warning');
	assert.equal(created.find((o) => o.field == 'boot_wait_timeout').placeholder, '120');

	/* Every model-backed option routes its validator through the model with its own field
	   name — a wrong field name here would silently validate the wrong rule. */
	for (const o of created) {
		if (o.field.startsWith('_')) continue; // Read-only presentation has no model validator.
		assert.equal(typeof o.validate, 'function', o.field + ': has a validator');
		if (o.field === 'display_name' || o.field === 'extra_ports' || o.field.startsWith('proxy_'))
			continue; // Composite credentials are tested against their effective pair in explicit-ui.test.js.
		calls.length = 0;
		assert.equal(o.validate('main', 'SAMPLE'), true);
		assert.deepEqual(calls.map(args => args.slice(0, 2)),
			[ [ o.field, o.field === 'revoke_transparent_tcp' ? o.formvalue('main') : 'SAMPLE' ] ],
			o.field + ': validator calls the model (Flag uses checked state, not raw input.value)');
	}

	const source = fs.readFileSync(VIEW, 'utf8');
	assert.match(source, /new form\.Map\('aetherproxy'/);
	assert.equal((source.match(/s\.tab\(/g) ?? []).length, 7, 'seven tabs');
	assert.doesNotMatch(source, /rpc\.declare|cbi-button-reset|innerHTML/);
	assert.doesNotMatch(source, /\.depends\s*=/);

	/* po: every literal of the view and the model has a Chinese translation. */
	for (const file of [ VIEW, MODEL ]) {
		const text = fs.readFileSync(file, 'utf8');
		for (const match of text.matchAll(/_\('([^']*)', 'aether-proxy'\)/g))
			assert.ok(PO[match[1]], 'missing translation: ' + match[1]);
	}
});

/* T10.68 / docs/10 B19: declare the switch in the interception tab and use
 * the existing X15 save adapter, including reverting an explicit override. */
test('T10.68 scenario 3: degrade_gfw is an enabled Flag immediately after fail_open with the required wording',
async () => {
	const model = load_model();
	const { form, created } = build_form();
	const view = loadModule(VIEW, {
		view: { extend: o => o }, form, uci: { get: (_, section, key) => key === 'port_scope' ? 'all' : undefined },
		'tools.widgets': { DeviceSelect: 'DeviceSelect' }, 'aether-proxy.model.advanced': model
	}, { window: {}, document: {} });
	await view.render();
	const index = created.findIndex(o => o.field === 'fail_open');
	const flag = created[index + 1];
	assert.equal(flag.field, 'degrade_gfw');
	assert.equal(flag.tab, 'intercept');
	assert.equal(flag.type, form.Flag);
	assert.equal(flag.default, '1');
	assert.equal(flag.title, '节点不可用时只代理被墙网站');
	assert.equal(flag.description, '节点不可用时，绕过大陆临时只代理被墙网站，其余直连；恢复后自动还原。全局模式不受影响。');
	assert.equal(model.validate('degrade_gfw', '0'), true);
	assert.equal(model.validate('degrade_gfw', '1'), true);
	assert.equal(model.validate('degrade_gfw', 'invalid'), '请输入 0 或 1。');
});

test('T10.68 scenario 3: absent degrade_gfw saves nothing, off writes 0, on removes the override', async () => {
	const { renderPage } = require('./form-defaults-harness');
	try {
		const h = await renderPage('advanced');
		const flag = h.options.find(o => o.option === 'degrade_gfw');
		assert.ok(flag);
		assert.equal(flag.formvalue('main'), '1');
		await h.parse();
		assert.deepEqual(h.calls, []);
		flag.inputs.main = '0';
		await h.parse();
		assert.deepEqual(h.calls, [['set', 'aetherproxy', 'main', 'degrade_gfw', '0']]);
		h.setSaved('main', 'degrade_gfw', '0');
		h.calls.length = 0;
		flag.inputs.main = '1';
		await h.parse();
		assert.deepEqual(h.calls, [['unset', 'aetherproxy', 'main', 'degrade_gfw']]);
	}
	finally {
		globalThis._ = s => PO[s] ?? s;
	}
});

test('T16.128: experimental TCP wording describes device disable, exclusions and kernel gate in both languages', () => {
	try {
		for (const translate of [s => s, s => PO[s] ?? s]) {
			globalThis._ = translate;
			const text = load_model().description('revoke_transparent_tcp');
			assert.match(text, /Disabled by default|默认关闭/);
			assert.match(text, /device rule is disabled and successfully applied|停用设备规则并成功应用后/);
			assert.match(text, /existing transparent proxy TCP connections|已有的透明代理 TCP 连接/);
			assert.match(text, /even if the new policy still proxies|即使新策略仍代理/);
			assert.match(text, /Direct connections, explicit proxies and UDP are unaffected|不影响直连、显式代理和 UDP/);
			assert.match(text, /Normal service shutdown also disconnects eligible transparent proxy TCP|正常停止服务也会断开符合条件的透明代理 TCP/);
			assert.match(text, /running kernel|当前运行内核/);
			for (const requirement of ['CONFIG_INET_DIAG_DESTROY=y', 'TCP inet_diag', '/proc/config.gz', 'CONFIG_IKCONFIG_PROC'])
				assert.ok(text.includes(requirement), requirement);
			assert.match(text, /Unknown support or RPC errors block enabling, but never disabling|能力未知或 RPC 出错时不可开启，但可关闭/);
			assert.doesNotMatch(text, /lose proxy permission|不再允许代理/);
		}
	}
	finally { globalThis._ = s => PO[s] ?? s; }
});

test('T16.128: old configs stay off; enable, reopen, and disable using main', async () => {
	const { renderPage } = require('./form-defaults-harness');
	const key = 'revoke_transparent_tcp';
	try {
		const supported = { status: 'supported', supported: true, source: '/proc/config.gz', disconnect_attempted: false,
			symbols: { CONFIG_INET_DIAG_DESTROY: 'y', CONFIG_INET_DIAG: 'm', CONFIG_INET_TCP_DIAG: 'y' } };
		const ok = { ok: true, tcp_revoke_capability: supported };
		const rpcError = () => { throw Error('RPC unavailable'); };
		for (const denied of [{ tcp_revoke_capability: { ...supported, status: 'unsupported' } },
			{ tcp_revoke_capability: { status: 'unknown' } }, { ...ok, ok: false }, {}, rpcError]) {
			for (const [main, initial, next, allowed] of [[{}, denied, denied, false], [{}, ok, denied, false],
				[{}, ok, ok, true], [{ [key]: '1' }, denied, denied, true], [{ tcp_revoke: '1' }, denied, denied, true]]) {
				let reply = initial;
				const status = () => typeof reply === 'function' ? reply() : reply;
				const h = await renderPage('advanced', false, undefined, { data: { main }, status });
				const flag = h.options.find(o => o.option === key);
				const saved = main[key] ?? main.tcp_revoke ?? '0';
				assert.equal(flag.formvalue('main'), saved);
				assert.equal(flag.readonly, saved === '0' && initial !== ok);
				await h.parse();
				assert.deepEqual(h.calls, []);
				reply = next;
				const value = saved === '1' ? '0' : '1';
				flag.inputs.main = value;
				if (allowed) await h.parse(); else await assert.rejects(h.parse());
				assert.deepEqual(h.calls, allowed ? [['set', 'aetherproxy', 'main', key, value]] : []);
			}
		}
	}
	finally { globalThis._ = s => PO[s] ?? s; }
});

test('T16.128: saving another experimental feature never resets saved TCP or legacy values', async () => {
	const { renderPage } = require('./form-defaults-harness');
	try {
		for (const main of [{ revoke_transparent_tcp: '1' }, { tcp_revoke: '1' },
			{ revoke_transparent_tcp: '0', tcp_revoke: '1' }]) {
			const h = await renderPage('advanced', false, undefined, { data: { main }, status: {} });
			const flag = h.options.find(o => o.option === 'revoke_transparent_tcp');
			const saved = main.revoke_transparent_tcp ?? main.tcp_revoke;
			assert.equal(flag.formvalue('main'), saved);
			h.options.find(o => o.option === 'heatmap_enabled').inputs.main = '1';
			await h.parse();
			assert.deepEqual(h.calls, [
				['add', 'aetherproxy', 'stats', 'stats'],
				['set', 'aetherproxy', 'stats', 'heatmap_enabled', '1']
			]);
			assert.equal(flag.formvalue('main'), saved);
			assert.deepEqual(h.data.main, main);
		}
	}
	finally { globalThis._ = s => PO[s] ?? s; }
});

/* T12.2 / docs/tasks/m12.md B25: the heatmap flag saves into the `stats` section.
 * uci.set ignores options in a section that does not exist, so enabling first
 * creates `config stats 'stats'`; the off state stays absent, which the backend
 * reads as the default (docs/05: 缺省/空/非 1 均视为关闭). */
test('T12.2 heatmap flag: untouched page displays off and saves nothing', async () => {
	const { renderPage } = require('./form-defaults-harness');
	try {
		const h = await renderPage('advanced');
		const flag = h.options.find(o => o.option === 'heatmap_enabled');
		assert.ok(flag);
		assert.equal(flag.ucisection, 'stats');
		assert.equal(flag.formvalue('main'), '0');
		await h.parse();
		assert.deepEqual(h.calls, []);
	}
	finally {
		globalThis._ = s => PO[s] ?? s;
	}
});

test('T12.2 heatmap flag on an upgraded config: enabling creates the section before writing', async () => {
	const { renderPage } = require('./form-defaults-harness');
	try {
		const h = await renderPage('advanced');
		assert.equal(h.data.stats, undefined, 'pre-B25 configs carry no stats section');
		const flag = h.options.find(o => o.option === 'heatmap_enabled');
		flag.inputs.main = '1';
		await h.parse();
		assert.deepEqual(h.calls, [
			['add', 'aetherproxy', 'stats', 'stats'],
			['set', 'aetherproxy', 'stats', 'heatmap_enabled', '1']
		]);
	}
	finally {
		globalThis._ = s => PO[s] ?? s;
	}
});

test('T12.2 heatmap flag with the section present: enabling writes only the option', async () => {
	const { renderPage } = require('./form-defaults-harness');
	try {
		const h = await renderPage('advanced');
		h.data.stats = {};
		const flag = h.options.find(o => o.option === 'heatmap_enabled');
		flag.inputs.main = '1';
		await h.parse();
		assert.deepEqual(h.calls, [['set', 'aetherproxy', 'stats', 'heatmap_enabled', '1']]);
	}
	finally {
		globalThis._ = s => PO[s] ?? s;
	}
});

test('T16.4 heatmap flag: existing enabled value is preserved without migration', async () => {
	const { renderPage } = require('./form-defaults-harness');
	try {
		const h = await renderPage('advanced');
		h.setSaved('stats', 'heatmap_enabled', '1');
		const flag = h.options.find(o => o.option === 'heatmap_enabled');
		flag.inputs.main = '1';
		assert.equal(flag.formvalue('main'), '1');
		await h.parse();
		assert.deepEqual(h.calls, []);
	}
	finally {
		globalThis._ = s => PO[s] ?? s;
	}
});

test('T16.4 heatmap flag: disabling writes only an explicit 0', async () => {
	const { renderPage } = require('./form-defaults-harness');
	try {
		const h = await renderPage('advanced');
		const flag = h.options.find(o => o.option === 'heatmap_enabled');
		flag.inputs.main = '1';
		h.setSaved('stats', 'heatmap_enabled', '1');
		assert.equal(flag.formvalue('main'), '1');
		h.calls.length = 0;
		flag.inputs.main = '0';
		await h.parse();
		assert.deepEqual(h.calls, [['set', 'aetherproxy', 'stats', 'heatmap_enabled', '0']]);
	}
	finally {
		globalThis._ = s => PO[s] ?? s;
	}
});

/* T9.50 uses the real view and X15 save adapter with the SDK parse double. */
for (const value of ['0', '1', '30', '31']) {
	test(`T9.50 timeout ${value}: field message and save path without clamping`, async () => {
		const { renderPage } = require('./form-defaults-harness');
		try {
			const h = await renderPage('advanced');
			const option = h.options.find(o => o.option === 'timeout');
			assert.equal(option.placeholder, '5');
			option.inputs.main = value;
			if (value === '0' || value === '31') {
				assert.equal(option.validate('main', value), 'Enter a value between 1 and 30.');
				await assert.rejects(h.parse(), /invalid input value/);
				assert.deepEqual(h.calls, []);
			}
			else {
				assert.equal(option.validate('main', value), true);
				await h.parse();
				assert.deepEqual(h.calls, [['set', 'aetherproxy', 'probe', 'timeout', value]]);
			}
			assert.equal(option.inputs.main, value, 'never silently clamp the input');
		}
		finally {
			globalThis._ = s => PO[s] ?? s;
		}
	});
}

test('T9.50 timeout 31 already saved: field error and no UCI rewrite', async () => {
	const { renderPage } = require('./form-defaults-harness');
	try {
		const h = await renderPage('advanced');
		h.setSaved('probe', 'timeout', '31');
		h.options.find(o => o.option === 'timeout').inputs.main = '31';
		await assert.rejects(h.parse(), /invalid input value/);
		assert.deepEqual(h.calls, []);
		assert.equal(h.data.probe.timeout, '31');
	}
	finally {
		globalThis._ = s => PO[s] ?? s;
	}
});

// M4-09: exercise the actual option validator, not a separate model copy.
test('M4-09 P6 extra ports visibility and field validation in all three scopes', async () => {
	for (const scope of ['all', 'common', 'common_extra']) {
		const { form, created } = build_form();
		const view = loadModule(VIEW, {
			view: { extend: o => o }, form, uci: { get: () => scope },
			'tools.widgets': { DeviceSelect: 'DeviceSelect' },
			'aether-proxy.model.advanced': load_model()
		}, { window: {}, document: {} });
		await view.render();
		const extra = created.find(o => o.field === 'extra_ports');
		assert.ok(extra, scope + ': extra_ports always exists');
		assert.equal(extra.readonly, scope !== 'common_extra', scope + ': widget readonly');
		if (extra.readonly) {
			const current = scope === 'all' ? '所有端口' : '常用端口';
			assert.equal(extra.description, '逗号分隔端口或区间，范围 1–65535，去重后最多 64 项。 '
				+ `当前端口范围为『${current}』，切换到『常用 + 补充端口』后生效。`);
			assert.equal((extra.description.match(/生效/g) ?? []).length, 1);
			assert.equal(extra.validate('main', 'bad'), true, 'ignored saved values do not block saving');
			continue;
		}
		assert.equal(extra.description, '逗号分隔端口或区间，范围 1–65535，去重后最多 64 项。');
		assert.doesNotMatch(extra.description, /生效|仅在|仅当/);
		assert.equal(extra.title, '补充端口');
		assert.equal(extra.placeholder, '8080, 5000-5002');
		for (const value of ['', '1,65535', '8080, 5000-5002', Array(100).fill('0080').join(',')])
			assert.equal(extra.validate('main', value), true, value);
		for (const value of ['0', '65536', '5000-4999', 'bad', '80,',
			Array.from({ length: 65 }, (_, i) => i + 1).join(',')]) {
			assert.match(extra.validate('main', value), /1–65535/);
			assert.notEqual(extra.validate('main', value), true, value);
		}
	}
});

// Use the installed SDK's actual Value renderer, not a second implementation
// of readonly -> disabled. Other hosts without this optional SDK still run
// the form-tree and validator assertions above.
const SDK_FORM = '/workspace/openwrt/sdk/openwrt-sdk-24.10.8-rockchip-armv8_gcc-13.3.0_musl.Linux-x86_64/'
	+ 'feeds/luci/modules/luci-base/htdocs/luci-static/resources/form.js';
for (const scope of ['all', 'common', 'common_extra']) {
	test(`M4-12 DOM ${scope}: extra ports visible, disabled=${scope !== 'common_extra'}`, {
		skip: !fs.existsSync(SDK_FORM) && 'optional local LuCI SDK not installed'
	}, async () => {
		const source = fs.readFileSync(SDK_FORM, 'utf8');
		const start = source.indexOf('renderWidget(section_id, option_index, cfgvalue) {');
		const end = source.indexOf('\n});', start);
		assert.ok(start >= 0 && end > start, 'SDK Value renderer found');
		const renderer = new Function('ui', 'E', '_', 'return ({' + source.slice(start, end) + '});')({
			Textfield: class {
				constructor(value, options) { this.value = value; this.options = options; }
				render() { return E('input', { ...this.options, value: this.value }); }
			}
		}, E, globalThis._).renderWidget;
		const { form, created } = build_form();
		const view = loadModule(VIEW, {
			view: { extend: o => o }, form, uci: { get: () => scope },
			'tools.widgets': { DeviceSelect: 'DeviceSelect' },
			'aether-proxy.model.advanced': load_model()
		}, { window: {}, document: {} });
		await view.render();
		const extra = created.find(o => o.field === 'extra_ports');
		assert.ok(extra);
		const input = renderer.call(Object.assign(extra, {
			map: { readonly: false }, transformChoices: () => null,
			cbid: () => 'cbid.aetherproxy.main.extra_ports', getValidator: () => extra.validate
		}), 'main', 0, '8080,5000-5002');
		assert.equal(input.tag, 'input');
		assert.equal(input.attrs.disabled, scope !== 'common_extra');
		assert.equal(input.attrs.value, '8080,5000-5002', 'saved value remains displayed unchanged');
		if (scope !== 'common_extra')
			assert.match(extra.description, /当前端口范围为『.+』，切换到『常用 \+ 补充端口』后生效。/);
	});
}

/* T16.4: list-driven declarations and translations, independent of runtime state. */
test('T16.4 model: one stable pure feature entry with default off', () => {
	const model = load_model();
	const expected = [{
		option: 'heatmap_enabled', section: 'stats', default: '0', title: '使用热力图',
		description: '在概览页『流量与连接』里显示最近 183 天的每日代理流量与健康度（按月度额度着色）。关闭时不采样、不写历史，概览页与正式版一致。'
	}];
	assert.deepEqual(model.experimental_features(), expected);
	const first = model.experimental_features();
	first[0].default = '1';
	first.push({ option: 'unexpected' });
	assert.deepEqual(model.experimental_features(), expected, 'fresh list and entries on every call');
	assert.doesNotMatch(fs.readFileSync(MODEL, 'utf8'), /uci\.|ap\.|document\.|window\./);
});

test('T16.4 view: experimental tab keeps its notice and has one TCP Flag and one heatmap Flag', async () => {
	const { form, state, created } = build_form();
	const model = load_model();
	const view = loadModule(VIEW, {
		view: { extend: o => o }, form, uci: { get: (_, section, key) => key === 'port_scope' ? 'all' : undefined },
		'tools.widgets': { DeviceSelect: 'DeviceSelect' }, 'aether-proxy.model.advanced': model
	}, { window: {}, document: {} });
	await view.render();
	const section = state.map.sections[0];
	assert.deepEqual(section.tabs, ['intercept', 'explicit', 'interface', 'log', 'boot', 'components', 'experimental']);
	assert.deepEqual(section.tabDetails.experimental, {
		title: '实验性功能',
		description: '以下功能仍在验证中，可能随版本变化或移除；默认全部关闭，关闭时界面与正式版一致。'
	});
	assert.deepEqual(created.filter(o => o.tab === 'experimental').map(o => o.field),
		['revoke_transparent_tcp', 'heatmap_enabled']);
	const revoke = created.find(o => o.field === 'revoke_transparent_tcp');
	assert.equal(revoke.title, '主动断开已有代理 TCP 连接');
	assert.equal(revoke.type, form.Flag);
	assert.equal(revoke.default, '0');
	assert.equal(revoke.rmempty, false);
	assert.equal(revoke.description, model.description('revoke_transparent_tcp'));
	assert.equal(revoke.ucisection, null, 'still saved in main, not stats');
	const flags = created.filter(o => o.field === 'heatmap_enabled');
	assert.equal(flags.length, 1, 'no duplicate in boot or elsewhere');
	const flag = flags[0];
	assert.equal(flag.tab, 'experimental');
	assert.equal(flag.type, form.Flag);
	assert.equal(flag.default, '0');
	assert.equal(flag.title, model.experimental_features()[0].title);
	assert.equal(flag.description, model.experimental_features()[0].description);
	assert.equal(flag.ucisection, 'stats');
});

test('T16.4 view: feature metadata drives the Flag declaration', async () => {
	const { form, created } = build_form();
	const model = load_model();
	const feature = { option: 'test_feature', section: 'test_section', default: '0',
		title: 'Test title', description: 'Test description' };
	model.experimental_features = () => [feature];
	const view = loadModule(VIEW, {
		view: { extend: o => o }, form, uci: { get: (_, section, key) => key === 'port_scope' ? 'all' : undefined },
		'tools.widgets': { DeviceSelect: 'DeviceSelect' }, 'aether-proxy.model.advanced': model
	}, { window: {}, document: {} });
	await view.render();
	const flags = created.filter(o => o.tab === 'experimental' && o.field !== 'revoke_transparent_tcp');
	assert.equal(flags.length, 1);
	assert.equal(flags[0].field, feature.option);
	assert.equal(flags[0].ucisection, feature.section);
	assert.equal(flags[0].title, feature.title);
	assert.equal(flags[0].description, feature.description);
	assert.equal(flags[0].default, feature.default);
});


test('T16.111: shared proxy tab warns about pending credentials before either protocol is enabled', async () => {
	const { form, state } = build_form();
	const view = loadModule(VIEW, {
		view: { extend: o => o }, form, uci: { get: (_, section, key) => key === 'port_scope' ? 'all' : undefined },
		'tools.widgets': { DeviceSelect: 'DeviceSelect' }, 'aether-proxy.model.advanced': load_model()
	}, { window: {}, document: {} });
	await view.render();
	assert.ok(state.map.sections[0].tabDetails.explicit.description.includes(
		'点击『保存』后、应用或撤销前，有权查看 LuCI『待应用更改』的人可能看到已修改的代理用户名和密码。'));
});
