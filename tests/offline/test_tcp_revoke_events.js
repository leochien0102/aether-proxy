'use strict';
// Exercise the shared LuCI boundary used by summaries and history; no browser/device.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const root = path.resolve(__dirname, '../..');
const resources = path.join(root, 'luci-app-aether-proxy/htdocs/luci-static/resources');
const baseclass = { extend: members => members };
const translate = text => text;
const conflicts = new Function('baseclass', '_', fs.readFileSync(
    path.join(resources, 'aether-proxy/model/conflicts.js'), 'utf8'))(baseclass, translate);
const logs = new Function('baseclass', '_', 'conflicts', fs.readFileSync(
    path.join(resources, 'aether-proxy/model/logs.js'), 'utf8'))(baseclass, translate, conflicts);
let payload;
const ap = new Function('baseclass', 'rpc', 'ui', 'uci', fs.readFileSync(
    path.join(resources, 'aether-proxy/common.js'), 'utf8'))(
    baseclass, { declare: () => () => Promise.resolve(payload) }, {}, {});
const event = (code, ts = 1, level = 'notice') => ({ code, ts, level, args: {} });

(async () => {
    // Old and new records, every severity and a long hidden tail: filter before limits.
    const visible = [event('SERVICE_STARTED'), event('TCP_REVOKE_EXTRA', 2),
        event('tcp_revoke', 3), event('CMD_FAILED', 4, 'error')];
    payload = { ok: true, events: [event('TCP_REVOKE', 0, 'error'), ...visible,
        ...Array.from({ length: 30 }, (_, i) => event('TCP_REVOKE', 5 + i, 'warn'))], skipped: 2 };
    const original = JSON.stringify(payload);
    const reply = await ap.call('events', {});
    assert.deepEqual(reply.events, visible);
    assert.equal(JSON.stringify(payload), original, 'do not mutate RPC diagnostic payload');
    assert.equal(reply.skipped, 2, 'hidden lines are not damaged lines');
    assert.equal(reply.events.slice(-3).length, 3, 'summary limit counts visible events');
    const history = logs.events(reply, null, '', '');
    assert.deepEqual(history.codes, visible.map(e => e.code).sort());
    assert.equal(history.rows.length, 4);
    assert.deepEqual(logs.events(reply, null, 'warn', '').rows.map(row => row.code), ['CMD_FAILED']);
    assert.equal(logs.events(reply, null, '', 'TCP_REVOKE').rows.length, 0);
    assert.equal(logs.events({ ok: false, code: 'READ_FAILED' }, history.data, '', '').rows.length, 4);
    for (const events of [[], [event('TCP_REVOKE')]]) {
        payload = { ok: true, events, skipped: 0 };
        const empty = await ap.call('events');
        assert.equal(empty.events.length, 0);
        const vm = logs.events(empty, null, '', '');
        assert.equal(vm.rows.length, 0);
        assert.equal(vm.codes.length, 0);
        assert.equal(vm.loading, null);
        assert.equal(vm.error, null);
        assert.equal(vm.skipped, null);
    }
    payload = { ok: false, code: 'READ_FAILED', detail: 'diagnostic' };
    assert.equal(await ap.call('events'), payload, 'preserve read errors');
    payload = { ok: true, events: [event('TCP_REVOKE')] };
    assert.equal(await ap.call('log'), payload, 'raw diagnostics remain untouched');
    console.log('TCP_REVOKE user event visibility: PASS');
})().catch(error => { console.error(error); process.exitCode = 1; });
