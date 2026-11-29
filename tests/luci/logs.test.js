'use strict';

/* T8.10/T10.16 contracts: catalog templates, progressive loading, and the real
 * controller exercised with text-only DOM and request/poll/timer doubles.
 */
process.env.TZ = 'UTC';
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { loadModule, parsePo, element, contentChildren } = require('./loader');
const ROOT = path.resolve(__dirname, '../..');
const APP = path.join(ROOT, 'luci-app-aether-proxy');
const RES = path.join(APP, 'htdocs/luci-static/resources');
const modelFile = path.join(RES, 'aether-proxy/model/logs.js');
const conflictFile = path.join(RES, 'aether-proxy/model/conflicts.js');
const viewFile = path.join(RES, 'view/aether-proxy/logs.js');
const po = parsePo(fs.readFileSync(path.join(APP, 'po/zh_Hans/aether-proxy.po'), 'utf8'));
globalThis._ = s => po[s] ?? s;
function loadLogsModel() {
	const conflicts = loadModule(conflictFile, { baseclass: { extend: o => o } },
		{ window: {}, document: {} });
	return loadModule(modelFile, {
		baseclass: { extend: o => o }, 'aether-proxy.model.conflicts': conflicts
	}, { window: {}, document: {} });
}
const model = loadLogsModel();
const event = (code, level = 'notice', ts = 1760400000, args = {}) => ({ code, level, ts, args });
const payload = events => ({ ok: true, events, skipped: 0 });

test('T8.10 scenario 1: every catalog event has a template using only documented parameters', () => {
	globalThis._ = s => s;
	const english = loadLogsModel();
	globalThis._ = s => po[s] ?? s;
	const doc = fs.readFileSync(path.join(ROOT, 'docs/09-logging.md'), 'utf8');
	const catalog = doc.split('## 事件码目录')[1].split('## logd 容量')[0];
	let count = 0;
	for (const line of catalog.split('\n')) {
		const cells = line.split('|');
		if (!cells[2] || !/notice|warn|error/.test(cells[2]))
			continue;
		const codes = Array.from(cells[1].matchAll(/`([A-Z0-9_]+)`/g), m => m[1]);
		const params = Array.from(cells[3].matchAll(/`(\w+)`/g), m => m[1]);
		for (const code of codes) {
			assert.ok(model.templates[code], code + ' template missing');
			for (const templates of [ model.templates, english.templates ])
				for (const match of templates[code].matchAll(/\{(\w+)\}/g))
					assert.ok(params.includes(match[1]), code + ' undocumented parameter ' + match[1]);
			count++;
		}
	}
	assert.ok(count >= 50, 'catalog parsing must not silently match nothing');
	assert.equal(model.templates.CHILD_STARTED, undefined);
	assert.equal(model.templates.CMD_RUN, undefined);
});

test('resolution outcomes use domains for old and new events, never node ID lookup', () => {
	globalThis._ = s => s;
	const english = loadLogsModel();
	globalThis._ = s => po[s] ?? s;
	const domain = 'gallant-jpe.aetherhub.cc', lkg_ip = '20.243.152.198';
	const names = { nodes: { n_real: '真实节点', [domain]: '错误的查表结果' } };
	for (const legacy of [false, true]) {
		for (const fallback of [false, true]) {
			const args = { ...(legacy ? { node: domain } : {}), domain, lkg_ip: fallback ? lkg_ip : '' };
			const code = fallback ? 'NODE_RESOLVE_FALLBACK' : 'NODE_RESOLVE_FAILED';
			const entry = event(code, fallback ? 'warn' : 'error', 1, args);
			const expected = fallback ? `无法解析 ${domain}，使用最近可用地址 ${lkg_ip}`
				: `无法解析 ${domain}，且无最近可用地址`;
			for (const maps of [undefined, { nodes: {} }, names]) {
				assert.equal(model.message(entry, maps), expected);
				assert.equal(english.message(entry, maps), fallback
					? `Could not resolve ${domain}; using last-known-good address ${lkg_ip}`
					: `Could not resolve ${domain}; no last-known-good address available`);
			}
			const h = load_view(), v = h.page;
			const root = v.render();
			v.names = names;
			v.showEvents(payload([entry]));
			const row = descendants(root).find(n => n.tag === 'tr' && n.attrs.title);
			assert.equal(text(row.children[3]), expected);
			assert.equal(row.attrs.title, JSON.stringify(args));
			assert.equal(row.children[1].children[0].class, fallback ? 'label warning' : 'label danger');
			assert.deepEqual(entry.args, args);
		}
	}
	assert.equal(model.message(event('NODE_STALE', 'warn', 1, { node: 'n_missing' }), names),
		'节点 已删除的节点 已失效');
	assert.equal(model.message(event('NODE_IP_CHANGED', 'notice', 1,
		{ node: 'n_real', old: '1', new: '2', source: 'dns', raw: '' }), names),
		'节点 真实节点 的 IP 已从 1 变为 2（来源：dns，原始输出：）');
});

test('T16.12: unreachable candidate shows warning, node name and all original fields', () => {
	const args = {
		node: 'n_guard', address: 'node.example.com', ip: '127.0.0.1', port: 443, source: 'dns', raw: '127.0.0.1\n'
	};
	const result = model.events(payload([event('NODE_IP_UNREACHABLE', 'warn', 1, args)]), null, '', '',
		{ nodes: { n_guard: '测试节点' } });
	assert.deepEqual(result.codes, ['NODE_IP_UNREACHABLE']);
	assert.equal(result.rows[0].level, '警告');
	assert.equal(result.rows[0].text,
		'节点 测试节点：node.example.com 的候选地址 127.0.0.1:443 不可达，保留当前 IP（来源：dns，原始输出：127.0.0.1\n）');
	assert.deepEqual(JSON.parse(result.rows[0].title), args);
});

test('T10.70: recovery catalog, WARN, template and translation agree', () => {
	const doc = fs.readFileSync(path.join(ROOT, 'docs/09-logging.md'), 'utf8');
	assert.match(doc, /\| `CONFIG_RECOVERED` \| warn \| `path`/);
	const backend = fs.readFileSync(path.join(ROOT, 'aether-proxy/src/lib/log.uc'), 'utf8');
	assert.match(backend, /CONFIG_RECOVERED: 'warn'/);
	assert.equal(model.templates.CONFIG_RECOVERED, '已从备份恢复配置：{path}');
	assert.equal(model.message(event('CONFIG_RECOVERED', 'warn', 1, { path: '/etc/config/aetherproxy' })),
		'已从备份恢复配置：/etc/config/aetherproxy');
});

test('T9.8 scenario 7: RELOAD_APPLIED uses only docs/04 fields and shows Chinese nodes and duration', () => {
	globalThis._ = s => s;
	const english = loadLogsModel();
	globalThis._ = s => po[s] ?? s;
	const doc = fs.readFileSync(path.join(ROOT, 'docs/04-lifecycle.md'), 'utf8');
	const contract = doc.split('**完成后记 `RELOAD_APPLIED`**')[1].split('原来重载成功')[0];
	const fields = Array.from(contract.matchAll(/`([a-z_]+)`/g), m => m[1]);
	assert.deepEqual(fields, [ 'from_node', 'to_node', 'actions', 'elapsed_ms', 'steps' ]);
	for (const templates of [ english.templates, model.templates ]) {
		assert.ok(templates.RELOAD_APPLIED);
		for (const match of templates.RELOAD_APPLIED.matchAll(/\{(\w+)\}/g))
			assert.ok(fields.includes(match[1]), 'undocumented field ' + match[1]);
	}
	assert.ok(po[english.templates.RELOAD_APPLIED], 'translation must exist');
	assert.equal(model.message(event('RELOAD_APPLIED', 'notice', 1, {
		from_node: 'n_old', to_node: 'n_new', elapsed_ms: 123,
		actions: [ 'restart_xray' ], steps: { validate: 50 }
	})), '已从节点 n_old 重载到 n_new，耗时 123 毫秒');
});

test('T9.48: quarantine event catalog, WARN default, template and Chinese detail agree', () => {
	globalThis.E = element;
	const code = 'SETS_RESTORE_FAILED';
	const detail = 'invalid dynamic sets in sets.save <diagnostic>';
	const expected = '已隔离损坏的动态集合存档，使用空集合继续：' + detail;
	const doc = fs.readFileSync(path.join(ROOT, 'docs/09-logging.md'), 'utf8');
	assert.match(doc, /\| `SETS_RESTORE_FAILED` \| warn \| `detail`/);
	const backend = fs.readFileSync(path.join(ROOT, 'aether-proxy/src/lib/log.uc'), 'utf8');
	assert.match(backend, /SETS_RESTORE_FAILED: 'warn'/);
	assert.equal(model.templates[code], '已隔离损坏的动态集合存档，使用空集合继续：{detail}');
	const warning = event(code, 'warn', 1, { detail });
	assert.equal(model.message(warning), expected);
	const row = model.events(payload([ warning ])).rows[0];
	assert.equal(row.text, expected);
	assert.equal(row.title, JSON.stringify({ detail }));
	const page = loadModule(viewFile, {
		view: { extend: value => value }, uci: { sections: () => [] },
		'aether-proxy.model.logs': model, 'aether-proxy.common': {},
		dom: { content: (node, children) => contentChildren(node, children) }
	}, { window: { setTimeout() {} }, document: {} });
	const root = page.render();
	page.showEvents(payload([ warning ]));
	function descendants(node) {
		return [ node ].concat((node.childNodes ?? []).flatMap(descendants));
	}
	const rendered = descendants(root).find(node => node.tag === 'tr' && node.attrs.title);
	assert.equal(rendered.children[3].textContent, expected);
});

test('T8.10 scenario 2: parameter values, unknown codes and compact SERVICE_STARTED', () => {
	assert.equal(model.value_text(undefined), '?');
	assert.equal(model.value_text([ 'a', 'b' ]), 'a、b');
	assert.equal(model.value_text({ invalid: 2, unsupported: 3 }), 'invalid 2、unsupported 3');
	assert.equal(model.value_text(42), '42');
	assert.equal(model.value_text('proxy_unhealthy'), 'proxy_unhealthy');
	assert.equal(model.message(event('NEW_CODE', 'warn', 1, { x: '<script>' })), 'NEW_CODE {"x":"<script>"}');
	assert.equal(model.message(event('BUSY')), '操作被 ? 锁定');
	const started = event('SERVICE_STARTED', 'notice', 1, { elapsed_ms: 123, steps: { SECRET_STEP: 99 } });
	assert.equal(model.message(started), '服务已启动，耗时 123 毫秒');
	assert.match(model.events(payload([ started ])).rows[0].title, /SECRET_STEP/);
	assert.equal(model.message(event('DNS_TIER_CHANGED', 'warn', 1,
		{ from: 'T1', to: 'T2', reason: 'proxy_unhealthy' })),
		'DNS 已从 T1 切换到 T2（原因：proxy_unhealthy）');
});

test('T8.10 scenario 3: reverse chronological stable ties, cumulative levels and code intersection', () => {
	const data = payload([
		event('Z', 'error', 1), event('B', 'notice', 2), event('A', 'warn', 2), event('B', 'error', 3)
	]);
	const rows = (level, code) => model.events(data, null, level, code).rows.map(r => r.code);
	assert.deepEqual(rows(), [ 'B', 'A', 'B', 'Z' ]);
	assert.deepEqual(rows('error'), [ 'B', 'Z' ]);
	assert.deepEqual(rows('warn'), [ 'B', 'A', 'Z' ]);
	assert.deepEqual(rows('notice'), rows());
	assert.deepEqual(rows('', 'B'), [ 'B', 'B' ]);
	assert.deepEqual(rows('warn', 'B'), [ 'B' ]);
	assert.deepEqual(model.events(data, null, 'error', 'B').codes, [ 'A', 'B', 'Z' ]);
	assert.deepEqual(model.events(payload([])).codes, []);
});

test('T8.10 scenario 4: local timestamps, damaged-line hint and last successful list on failure', () => {
	const data = payload([ event('DNS_RECOVERED') ]);
	const first = model.events(data);
	assert.equal(first.rows[0].time, '2025-10-14 00:00:00');
	assert.equal(first.skipped, null);
	assert.equal(model.events({ ...data, skipped: 3 }).skipped, '有 3 行记录损坏，已跳过');
	const failed = model.events({ ok: false, code: 'RPC_FAILED', detail: 'network broken' }, first.data);
	assert.deepEqual(failed.rows, first.rows);
	assert.equal(failed.error, 'RPC_FAILED: network broken');
	assert.equal(model.events({ ok: false, code: 'TIMEOUT' }).rows.length, 0);
	assert.deepEqual(first.rows.map(r => r.class_name), [ 'label notice' ]);
	const colored = model.events(payload([ event('A', 'warn'), event('B', 'error') ])).rows;
	assert.deepEqual(colored.map(r => r.class_name), [ 'label danger', 'label warning' ]);
});

test('T8.10 scenario 5: raw source/line parameters, debug-only hint and error details', () => {
	assert.deepEqual(model.sources().map(s => s[0]), [ 'all', 'aether-proxy', 'xray', 'dns' ]);
	assert.deepEqual(model.line_counts(), [ 100, 200, 500, 1000, 2000 ]);
	for (const [ source ] of model.sources())
		for (const lines of model.line_counts())
			assert.deepEqual(model.log_params(source, String(lines)), { source, lines });
	const res = { ok: true, lines: [ { text: 'first <x>' }, { text: 'second' } ] };
	assert.equal(model.raw(res, 'debug').text, 'second\nfirst <x>');
	assert.equal(model.raw(res, 'debug').hint, '建议在 系统 → 日志 中调大缓冲区，排查完成后调回 notice');
	for (const level of [ 'info', 'notice', 'warn', 'error', undefined ])
		assert.equal(model.raw(res, level).hint, null);
	assert.equal(model.raw({ ok: false, code: 'CMD_FAILED', detail: 'logread failed' }).error,
		'CMD_FAILED: logread failed');
});

/* Strings become text nodes, never interpreted markup. The test traverses
 * rendered descendants rather than accepting the model's safe string alone.
 */
/* luci-base dom.content(): arrays append text/element nodes, a scalar is an
 * innerHTML write (see loader.contentChildren). */
function setContent(node, children) {
	contentChildren(node, children);
	if (node.tag == 'select')
		node.value = node.childNodes[0]?.value ?? '';
}
function descendants(node) {
	return [ node ].concat((node.childNodes || []).flatMap(descendants));
}

test('T8.10 scenario 6: default events poll, tab/checkbox stop, raw refresh and text-node safety', async () => {
	const calls = [], polls = [], timers = [];
	const malicious = '<img src=x onerror=alert(1)>';
	const data = payload([ event('NEW', 'warn', 1, { text: malicious }) ]);
	const ap = {
		call: async (method, params) => {
			calls.push({ method, params });
			return method == 'events' ? data : { ok: true, lines: [ { text: malicious } ] };
		},
		poll: (fn, interval) => {
			const poll = { fn, interval, stopped: false, stop() { this.stopped = true; } };
			polls.push(poll);
			return poll;
		}
	};
	globalThis.E = element;
	const view = loadModule(viewFile, {
		view: { extend: o => o }, uci: { load: async () => {}, get: () => 'debug', sections: () => [] },
		dom: { content: setContent }, 'aether-proxy.common': ap, 'aether-proxy.model.logs': model
	}, { window: { setTimeout: (fn, delay) => timers.push({ fn, delay }) }, document: {} });
	const root = view.render(await view.load());
	assert.deepEqual(calls, [], 'render returns before the initial events request');
	assert.equal(timers.length, 1);
	assert.equal(timers[0].delay, 0);
	timers[0].fn();
	await Promise.resolve();
	assert.equal(view.tab, 'events');
	assert.equal(view.eventPanel.hidden, false);
	assert.equal(view.rawPanel.hidden, true);
	assert.equal(view.auto.checked, true);
	assert.deepEqual(calls, [ { method: 'events', params: {} } ]);
	assert.equal(polls[0].interval, 5000);
	await polls[0].fn();
	assert.equal(calls[1].method, 'events');
	await view.switchTab('raw');
	assert.equal(polls[0].stopped, true);
	assert.equal(view.eventPanel.hidden, true);
	assert.deepEqual(calls[2], { method: 'log', params: { source: 'all', lines: 200 } });
	assert.equal(polls.length, 1, 'raw logs never poll');
	view.source.value = 'xray';
	view.lines.value = '1000';
	const refresh = descendants(view.rawPanel).find(c => c.tag == 'button');
	await refresh.attrs.click();
	assert.deepEqual(calls[3], { method: 'log', params: { source: 'xray', lines: 1000 } });
	await view.switchTab('events');
	assert.equal(polls.length, 2);
	view.auto.checked = false;
	view.auto.attrs.change();
	assert.equal(polls[1].stopped, true);
	assert.equal(view.poller, null);
	view.auto.checked = true;
	view.auto.attrs.change();
	assert.equal(polls.length, 3);
	const nodes = descendants(root);
	assert.ok(nodes.some(n => n.tag == '#text' && n.text.includes('NEW') && n.text.includes(malicious)));
	const pre = nodes.find(n => n.tag == 'pre');
	assert.equal(pre.childNodes[0].tag, '#text');
	assert.equal(pre.childNodes[0].text, malicious);
	assert.ok(!nodes.some(n => n.tag == 'img'));
	view.stopPolling();
});

function text(node) {
	return descendants(node).filter(n => n.tag == '#text').map(n => n.text).join('');
}
function load_view(confirm = async () => true) {
	const calls = [], polls = [], timers = [], loads = [], writes = [];
	globalThis.E = element;
	const page = loadModule(viewFile, {
		view: { extend: o => o },
		uci: {
			load: name => { loads.push(name); return Promise.resolve('uci-loaded'); },
			get: () => 'debug', sections: () => []
		},
		dom: { content: (node, children) => { writes.push(node); setContent(node, children); } },
		'aether-proxy.model.logs': model,
		'aether-proxy.common': {
			confirm,
			call: (method, params) => {
				let resolve;
				const promise = new Promise(done => { resolve = done; });
				calls.push({ method, params, resolve });
				return promise;
			},
			poll: (fn, interval) => {
				const poll = { fn, interval, stopped: false, stop() { this.stopped = true; } };
				polls.push(poll);
				return poll;
			}
		}
	}, { window: { setTimeout: (fn, delay) => timers.push({ fn, delay }) }, document: {} });
	return { page, calls, polls, timers, loads, writes,
		start: () => {
			assert.equal(timers.length, 1);
			assert.equal(timers[0].delay, 0);
			timers.shift().fn();
		}
	};
}
const settle = () => new Promise(resolve => setImmediate(resolve));

test('T10.16 logs scenario 1: load only loads UCI and never calls ap.call', async () => {
	const h = load_view();
	assert.equal(await h.page.load(), 'uci-loaded');
	assert.deepEqual(h.loads, [ 'aetherproxy' ]);
	assert.deepEqual(h.calls, []);
	assert.deepEqual(h.timers, []);
	assert.deepEqual(h.polls, []);
});

test('T10.16 logs scenario 2: model owns pending text and enables filters after success or failure', () => {
	const pending = model.events();
	assert.equal(pending.loading, '读取中…');
	assert.equal(pending.filters_disabled, true);
	assert.equal(pending.error, null);
	assert.deepEqual(pending.rows, []);
	for (const reply of [ payload([]), { ok: false, code: 'TIMEOUT' } ]) {
		const vm = model.events(reply);
		assert.equal(vm.loading, null);
		assert.equal(vm.filters_disabled, false);
		assert.equal(vm.error, reply.ok ? null : 'TIMEOUT');
	}
});

test('T10.16 logs scenario 3: pending RPC leaves the complete page usable with only filters disabled', async () => {
	const h = load_view(), v = h.page;
	const root = v.render(await v.load());
	assert.equal(root.tag, 'div');
	assert.equal(root.attrs.class, 'cbi-map');
	assert.equal(text(root.children[0]), '日志');
	assert.deepEqual(v.toolbar.children[0].children.map(text), [ '事件', '原始日志' ]);
	assert.equal(root.children[1].children[2], v.eventPanel);
	assert.equal(root.children[1].children[3], v.rawPanel);
	assert.equal(v.eventPanel.hidden, false);
	assert.equal(v.rawPanel.hidden, true);
	assert.equal(text(v.eventContent), '读取中…');
	assert.equal(v.level.disabled, true);
	assert.equal(v.code.disabled, true);
	assert.deepEqual(v.level.children.map(n => n.value), [ '', 'error', 'warn', 'notice' ]);
	assert.equal(text(v.code), '全部');
	assert.equal(v.auto.checked, true);
	assert.equal(v.auto.disabled, false);
	assert.equal(v.source.disabled, false);
	assert.equal(v.lines.disabled, false);
	assert.deepEqual(v.source.children.map(n => n.value), model.sources().map(s => s[0]));
	assert.deepEqual(v.lines.children.map(n => Number(n.value)), model.line_counts());
	assert.equal(v.lines.value, '200');
	assert.equal(text(descendants(v.rawPanel).find(n => n.tag == 'button')), '刷新');
	assert.ok(descendants(root).filter(n => n.tag == 'button').every(n => !n.disabled));
	assert.deepEqual(h.calls, []);
	assert.deepEqual(h.polls, []);
	h.start();
	await settle(); // The events promise intentionally never settles.
	assert.deepEqual(h.calls.map(c => [ c.method, c.params ]), [ [ 'events', {} ] ]);
	assert.equal(h.polls[0].interval, 5000);
	assert.equal(text(v.eventContent), '读取中…');
	assert.equal(v.level.disabled, true);
	assert.equal(v.code.disabled, true);
	v.stopPolling();
});

test('T10.16 logs scenario 4: success replaces only event data and preserves controls and edits', async () => {
	const h = load_view(), v = h.page;
	const root = v.render(await v.load());
	const nodes = descendants(root).filter(n => n.tag != '#text' && n.tag != 'option');
	h.start();
	v.auto.checked = false;
	v.auto.attrs.change();
	v.source.value = 'dns';
	v.lines.value = '1000';
	h.writes.length = 0;
	const data = { ...payload([ event('DNS_RECOVERED'), event('XRAY_DOWN', 'error') ]), skipped: 2 };
	h.calls[0].resolve(data);
	await settle();
	assert.deepEqual(h.writes, [ v.code, v.eventContent ]);
	assert.ok(nodes.every(n => descendants(root).includes(n)), 'existing panels and controls must stay mounted');
	assert.equal(v.level.disabled, false);
	assert.equal(v.code.disabled, false);
	assert.equal(v.auto.checked, false);
	assert.equal(v.poller, null);
	assert.equal(v.source.value, 'dns');
	assert.equal(v.lines.value, '1000');
	assert.equal(text(v.rawContent), '');
	assert.equal(text(v.eventContent).includes('读取中…'), false);
	assert.ok(text(v.eventContent).includes('有 2 行记录损坏，已跳过'));
	assert.deepEqual(v.code.children.map(n => n.value), [ '', 'DNS_RECOVERED', 'XRAY_DOWN' ]);
	assert.deepEqual(descendants(v.eventContent).filter(n => n.tag == 'tr').slice(1)
		.map(row => text(row.children[2])), [ 'XRAY_DOWN', 'DNS_RECOVERED' ]);
	v.level.value = 'error';
	v.code.value = 'XRAY_DOWN';
	v.code.attrs.change();
	assert.equal(h.calls.length, 1, 'filter changes must not fetch again');
	assert.equal(v.level.value, 'error');
	assert.equal(v.code.value, 'XRAY_DOWN');
	assert.equal(text(v.eventContent).includes('DNS_RECOVERED'), false);
});

test('T10.16 logs scenario 5: failures clear placeholders, restore filters and allow poll recovery', async () => {
	for (const code of [ 'TIMEOUT', 'RPC_FAILED' ]) {
		const h = load_view(), v = h.page;
		const root = v.render(await v.load());
		h.start();
		h.calls[0].resolve({ ok: false, code, detail: 'offline' });
		await settle();
		assert.ok(text(v.eventContent).includes(code + ': offline'));
		assert.equal(text(root).includes('读取中…'), false);
		assert.equal(v.level.disabled, false);
		assert.equal(v.code.disabled, false);
		assert.equal(h.polls[0].stopped, false);
		const refresh = h.polls[0].fn();
		h.calls[1].resolve(payload([ event('DNS_RECOVERED') ]));
		await refresh;
		assert.ok(text(v.eventContent).includes('DNS_RECOVERED'));
		assert.equal(text(v.eventContent).includes('offline'), false);
		v.code.value = 'DNS_RECOVERED';
		const failed_refresh = h.polls[0].fn();
		h.calls[2].resolve({ ok: false, code, detail: 'again' });
		await failed_refresh;
		assert.ok(text(v.eventContent).includes(code + ': again'));
		assert.ok(text(v.eventContent).includes('DNS_RECOVERED'), 'failed refresh keeps the last successful list');
		assert.equal(v.code.value, 'DNS_RECOVERED');
		assert.equal(v.level.disabled, false);
		assert.equal(v.code.disabled, false);
		v.stopPolling();
	}
});

test('T10.16 logs scenario 6: tab switches during the initial read preserve raw data and polling', async () => {
	const h = load_view(), v = h.page;
	v.render(await v.load());
	h.start();
	const raw = v.switchTab('raw');
	assert.equal(h.polls[0].stopped, true);
	h.calls[1].resolve({ ok: true, lines: [ { text: 'raw content' } ] });
	await raw;
	const raw_nodes = [ ...v.rawContent.children ];
	h.calls[0].resolve(payload([ event('DNS_RECOVERED') ]));
	await settle();
	assert.equal(v.tab, 'raw');
	assert.equal(v.eventPanel.hidden, true);
	assert.equal(v.rawPanel.hidden, false);
	assert.deepEqual(v.rawContent.children, raw_nodes);
	assert.ok(text(v.rawContent).includes('raw content'));
	assert.equal(h.polls.length, 1, 'an events reply must not restart polling on the raw tab');
	const back = v.switchTab('events');
	assert.equal(h.polls.length, 2);
	assert.equal(h.polls[1].interval, 5000);
	h.calls[2].resolve(payload([]));
	await back;
	assert.equal(v.eventPanel.hidden, false);
	assert.equal(v.rawPanel.hidden, true);
	assert.equal(text(v.eventContent).includes('读取中…'), false);
	v.stopPolling();
});

test('T10.16 logs: late initial replies cannot overwrite newer tab or poll results and filters', async () => {
	for (const trigger of ['tab', 'poll']) {
		for (const stale of [payload([event('DNS_RECOVERED')]), { ok: false, code: 'TIMEOUT' }]) {
			const h = load_view(), v = h.page;
			v.render(await v.load());
			h.start();
			const pending = trigger == 'tab' ? v.switchTab('events') : h.polls[0].fn();
			assert.equal(h.calls.length, 2);
			h.calls[1].resolve(payload([event('XRAY_DOWN', 'error')]));
			await pending;
			v.level.value = 'error';
			v.code.value = 'XRAY_DOWN';
			v.code.attrs.change();
			h.calls[0].resolve(stale);
			await settle();
			assert.ok(text(v.eventContent).includes('XRAY_DOWN'));
			assert.equal(text(v.eventContent).includes('DNS_RECOVERED'), false);
			assert.equal(text(v.eventContent).includes('TIMEOUT'), false);
			assert.equal(v.level.value, 'error');
			assert.equal(v.code.value, 'XRAY_DOWN');
			assert.equal(v.level.disabled, false);
			assert.equal(v.code.disabled, false);
			v.stopPolling();
		}
	}
});

test('T13.3: raw DOM is newest first without mutating RPC lines, including repeated reads and refresh', async () => {
	const h = load_view(), v = h.page;
	v.render();
	const lines = Object.freeze([
		Object.freeze({ text: 'oldest <img src=x onerror=alert(1)>' }),
		Object.freeze({ text: 'middle\ncontinued' }),
		Object.freeze({ text: 'newest' })
	]);
	const reply = Object.freeze({ ok: true, lines });
	const expected = 'newest\nmiddle\ncontinued\noldest <img src=x onerror=alert(1)>';
	for (let i = 0; i < 2; i++) {
		const pending = i === 0 ? v.switchTab('raw')
			: descendants(v.rawPanel).find(n => n.tag === 'button').attrs.click();
		h.calls[i].resolve(reply);
		await pending;
		const pre = descendants(v.rawContent).find(n => n.tag === 'pre');
		assert.equal(pre.textContent, expected);
		assert.equal(pre.children.length, 1);
		assert.equal(pre.children[0].tag, '#text');
		assert.ok(!descendants(v.rawContent).some(n => n.tag === 'img'));
		assert.deepEqual(lines.map(line => line.text), [
			'oldest <img src=x onerror=alert(1)>', 'middle\ncontinued', 'newest'
		]);
	}
	for (const reply of [{ ok: true, lines: [] }, { ok: true }, { ok: false, code: 'TIMEOUT' }]) {
		const pending = v.fetchLog();
		h.calls.at(-1).resolve(reply);
		await pending;
		assert.equal(descendants(v.rawContent).find(n => n.tag === 'pre').textContent, '');
	}
});

function styles(node) {
	return Object.fromEntries((node.attrs.style || '').split(';').filter(rule => rule.trim())
		.map(rule => rule.split(':').map(part => part.trim())));
}

test('T13.3: tabs, raw filters and actions share spaced wrapping flex rows with bounded select groups', () => {
	const h = load_view(), v = h.page;
	const root = v.render();
	const tabRow = root.children[1].children[0];
	const tabs = tabRow.children[0];
	const [toolbar, content] = v.rawPanel.children;
	const [filters, actions] = toolbar.children;
	assert.deepEqual(tabs.children.map(text), ['事件', '原始日志']);
	assert.equal(content, v.rawContent);
	assert.deepEqual(actions.children.map(text), ['刷新']);
	assert.equal(styles(toolbar)['justify-content'], 'space-between');
	assert.equal(styles(actions)['justify-content'], 'flex-end');
	for (const row of [tabRow, toolbar, filters, actions]) {
		assert.equal(styles(row).display, 'flex');
		assert.equal(styles(row)['align-items'], 'center');
		assert.equal(styles(row).gap, '0.5em');
		assert.equal(styles(row)['flex-wrap'], 'wrap');
	}
	for (const row of [tabRow, toolbar])
		assert.equal(styles(row).margin, '0.5em 0 1em');
	for (const group of [filters, actions])
		assert.equal(styles(group)['max-width'], '100%');
	assert.equal(filters.children.length, 2);
	for (const [index, label, select] of [[0, '来源', v.source], [1, '行数', v.lines]]) {
		const group = filters.children[index];
		assert.equal(group.tag, 'label');
		assert.deepEqual(group.children, [group.children[0], select]);
		assert.equal(text(group.children[0]), label);
		assert.equal(styles(group).display, 'flex');
		assert.equal(styles(group)['align-items'], 'center');
		assert.equal(styles(group).gap, '0.5em');
		assert.equal(styles(group)['flex-wrap'], 'wrap');
		assert.equal(styles(group)['max-width'], '100%');
		assert.equal(styles(select).width, 'auto');
		assert.equal(styles(select)['max-width'], '100%');
	}
});

// T16.10 replaces T13.4's raw-only action contract, keeping the real controller harness.
for (const truncate of [false, true]) {
	const method = truncate ? 'log_truncate' : 'log_clear';
	test('T16.10 ' + method + ': destructive confirmation, cancellation and mutual exclusion', async () => {
		let answer, options;
		const h = load_view(o => { options = o; return new Promise(resolve => { answer = resolve; }); });
		const v = h.page;
		v.render();
		const button = truncate ? v.truncateButton : v.clearButton;
		const pending = button.attrs.click();
		assert.equal(options.destructive, true);
		assert.equal(options.title, text(button));
		assert.match(options.text, truncate ? /最近一次服务启动之后/ : /系统日志不受影响/);
		assert.match(options.text, truncate ? /不可撤销/ : /不能撤销/);
		assert.equal(v.clearButton.disabled, true);
		assert.equal(v.truncateButton.disabled, true);
		await v.clearButton.attrs.click();
		await v.truncateButton.attrs.click();
		assert.equal(h.calls.length, 0);
		answer(false);
		await pending;
		assert.equal(h.calls.length, 0, 'cancel must not call RPC');
		assert.equal(v.clearButton.disabled, false);
		assert.equal(v.truncateButton.disabled, false);
	});

	for (const tab of ['events', 'raw']) {
		test('T16.10 ' + method + ': success refreshes current ' + tab + ' and rejects stale reads', async () => {
			const h = load_view(), v = h.page;
			v.render();
			v.tab = tab;
			v.source.value = 'dns';
			v.lines.value = '1000';
			const staleEvents = v.fetchEvents(), staleRaw = v.fetchLog();
			const pending = (truncate ? v.truncateButton : v.clearButton).attrs.click();
			await settle();
			assert.deepEqual(h.calls.slice(2).map(c => [c.method, c.params]), [[method, {}]]);
			await v.changeLogs(!truncate);
			assert.equal(h.calls.length, 3, 'duplicate cannot issue another action');
			h.calls[2].resolve({ ok: true, since: 123, kept: {}, dropped: {} });
			await settle();
			assert.deepEqual([h.calls[3].method, h.calls[3].params],
				tab == 'events' ? ['events', {}] : ['log', { source: 'dns', lines: 1000 }]);
			assert.equal(v.clearButton.disabled, true, 'locked through refresh');
			assert.equal(v.truncateButton.disabled, true);
			h.calls[3].resolve(tab == 'events' ? payload([]) : { ok: true, lines: [] });
			await pending;
			h.calls[0].resolve(payload([event('STALE')]));
			h.calls[1].resolve({ ok: true, lines: [{ text: 'STALE' }] });
			await Promise.all([staleEvents, staleRaw]);
			assert.ok(!text(v.eventContent).includes('STALE'));
			assert.ok(!text(v.rawContent).includes('STALE'));
			assert.equal(v.clearButton.disabled, false);
			assert.equal(v.truncateButton.disabled, false);
		});
	}

	for (const code of ['FS_FAILED', 'NOT_RUNNING', 'TIMEOUT']) {
		test('T16.10 ' + method + ': ' + code + ' is one safe shared error and permits retry', async () => {
			const h = load_view(), v = h.page;
			v.render();
			setContent(v.rawContent, ['keep me']);
			const pending = v.changeLogs(truncate);
			await settle();
			h.calls[0].resolve({ ok: false, code, detail: '<img src=x>' });
			await pending;
			assert.equal(text(v.rawContent), 'keep me');
			assert.equal(v.toolbarError.children.length, 1);
			assert.equal(text(v.toolbarError), (truncate ? '无法截断日志： ' : '无法清空日志： ') + code + ': <img src=x>');
			assert.ok(!descendants(v.toolbarError).some(n => n.tag === 'img'));
			assert.equal(v.clearButton.disabled, false);
			assert.equal(v.truncateButton.disabled, false);
			assert.equal(h.calls.length, 1, 'failure does not refresh');
			const retry = v.changeLogs(truncate);
			await settle();
			assert.equal(text(v.toolbarError), '');
			h.calls[1].resolve({ ok: false, code });
			await retry;
		});
	}
}

test('T16.10: tab switch during action refreshes the tab selected at completion', async () => {
	const h = load_view(), v = h.page;
	v.render();
	const toolbar = v.toolbar;
	const pending = v.truncateButton.attrs.click();
	await settle();
	const switched = v.switchTab('raw');
	h.calls[1].resolve({ ok: true, lines: [] });
	await switched;
	v.source.value = 'xray';
	v.lines.value = '500';
	assert.equal(v.toolbar, toolbar);
	assert.equal(v.truncateButton.disabled, true);
	h.calls[0].resolve({ ok: true });
	await settle();
	assert.deepEqual(h.calls.map(c => [c.method, c.params]), [
		['log_truncate', {}], ['log', { source: 'all', lines: 200 }],
		['log', { source: 'xray', lines: 500 }]
	]);
	h.calls[2].resolve({ ok: true, lines: [] });
	await pending;
	assert.equal(v.toolbar, toolbar);
	assert.equal(v.clearButton.disabled, false);
	assert.equal(v.truncateButton.disabled, false);
});

test('T16.13 / T16.28: native tabs, right actions, shared error and panels stay in place', async () => {
	const h = load_view(), v = h.page;
	const root = v.render();
	const toolbar = v.toolbar, error = v.toolbarError;
	const section = root.children[1];
	assert.equal(root.children[0].tag, 'h2');
	assert.equal(section.class, 'cbi-section');
	assert.equal(toolbar.class, 'aether-section-actions');
	assert.ok(!root.children.some(node => node.class === 'cbi-map-descr'));
	assert.equal(section.children[0], toolbar);
	const [tabs, actions] = toolbar.children;
	const [,, style] = root.children;
	assert.equal(root.children.length, 3, 'only the heading, block and scoped stylesheet');
	assert.equal(style.tag, 'style');
	assert.match(text(style), /\.aether-log-toolbar \.cbi-tabmenu > li > a \{ overflow:visible; text-overflow:clip \}/);
	assert.deepEqual(section.children, [toolbar, error, v.eventPanel, v.rawPanel]);
	assert.equal(toolbar.children.length, 2);
	assert.equal(tabs.tag, 'ul');
	assert.equal(tabs.class, 'cbi-tabmenu');
	assert.equal(tabs.attrs.role, 'tablist');
	const items = tabs.children.slice();
	assert.deepEqual(items.map(text), ['事件', '原始日志']);
	const links = items.map(item => {
		assert.equal(item.tag, 'li');
		assert.equal(item.attrs.role, 'tab');
		assert.equal(item.children.length, 1);
		const link = item.children[0];
		assert.equal(link.tag, 'a');
		assert.equal(link.attrs.href, '#');
		return link;
	});
	assert.ok(descendants(root).every(node =>
		!['事件', '原始日志'].includes(text(node)) || !/\bcbi-button\b/.test(node.class ?? '')));
	function checkSelection(active) {
		assert.deepEqual(tabs.children, items);
		items.forEach((item, index) => {
			assert.equal(item.children[0], links[index]);
			assert.equal(item.class, index === active ? 'cbi-tab' : 'cbi-tab-disabled');
			assert.equal(item.attrs['aria-selected'], String(index === active));
		});
		assert.equal(v.eventPanel.hidden, active !== 0);
		assert.equal(v.rawPanel.hidden, active !== 1);
	}
	checkSelection(0);
	assert.deepEqual(actions.children, [v.clearButton, v.truncateButton]);
	assert.equal(styles(toolbar)['justify-content'], 'space-between');
	for (const group of [toolbar, actions]) {
		assert.equal(styles(group).display, 'flex');
		assert.equal(styles(group)['align-items'], 'center');
		assert.equal(styles(group).gap, '0.5em');
		assert.equal(styles(group)['flex-wrap'], 'wrap');
	}
	setContent(error, ['persistent action error']);
	for (const tab of ['raw', 'events', 'raw']) {
		const active = tab === 'events' ? 0 : 1;
		let prevented = false;
		const pending = links[active].attrs.click({ preventDefault: () => { prevented = true; } });
		assert.equal(prevented, true);
		checkSelection(active);
		h.calls.at(-1).resolve(tab == 'events' ? payload([]) : { ok: true, lines: [] });
		await pending;
		assert.equal(section.children[0], toolbar);
		assert.equal(section.children[1], error);
		assert.deepEqual(toolbar.children, [tabs, actions]);
		assert.equal(text(error), 'persistent action error');
		assert.equal(error.hidden, false);
		assert.equal(tabs.hidden, false);
		assert.equal(actions.hidden, false);
		assert.equal(toolbar.hidden, false);
		for (const button of [v.clearButton, v.truncateButton]) {
			assert.equal(descendants(root).filter(n => n === button).length, 1);
			assert.equal(descendants(root).filter(n => n.tag == 'button' && text(n) == text(button)).length, 1);
			assert.ok(!descendants(v.rawPanel).includes(button));
			assert.equal(button.attrs.class, 'cbi-button cbi-button-remove');
			assert.equal(button.hidden, false);
			assert.ok(!descendants(v.eventPanel).includes(button));
		}
		assert.ok(!descendants(v.rawPanel).includes(error));
		assert.deepEqual(descendants(v.rawPanel).filter(n => n.tag == 'button').map(text), ['刷新']);
		if (tab == 'events') {
			const poll = h.polls.at(-1).fn();
			h.calls.at(-1).resolve(payload([]));
			await poll;
			assert.equal(section.children[0], toolbar);
			assert.deepEqual(toolbar.children, [tabs, actions]);
			assert.deepEqual(actions.children, [v.clearButton, v.truncateButton]);
			assert.equal(section.children[1], error);
			assert.equal(text(error), 'persistent action error');
		}
	}
	v.stopPolling();
});

test('T8.10 scenario 7: common RPC/poll wiring, no unsafe APIs, and complete translations', () => {
	const source = fs.readFileSync(viewFile, 'utf8');
	assert.match(source, /ap\.call\('events',/);
	assert.match(source, /ap\.call\('log',/);
	assert.match(source, /ap\.poll\(/);
	assert.doesNotMatch(source, /rpc\.declare|innerHTML|cbi-button-reset|setInterval/);
	for (const file of [ viewFile, modelFile ]) {
		const text = fs.readFileSync(file, 'utf8');
		for (const match of text.matchAll(/_\('([^']*)', 'aether-proxy'\)/g))
			assert.ok(po[match[1]], 'missing translation: ' + match[1]);
	}
});
