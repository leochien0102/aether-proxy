'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const path = require('node:path');
const {loadModule, createRpc, createDocument} = require('./loader');
const file = path.resolve(__dirname, '../../luci-app-aether-proxy/htdocs/luci-static/resources/aether-proxy/common.js');
const flush = () => new Promise(resolve => setImmediate(resolve));
function lifetime() {
	let active = true;
	const stops = new Set();
	return {active: () => active, add(fn) { stops.add(fn); return () => stops.delete(fn); },
		stop() { active = false; for (const stop of stops) stop(); }};
}
function setup(t) {
	t.mock.timers.enable({apis: ['Date', 'setTimeout', 'setInterval'], now: 100000});
	const rpc = createRpc();
	const ap = loadModule(file, {rpc, baseclass: {extend: o => o}, ui: {}},
		{window: {}, document: createDocument()});
	return {ap, rpc};
}
test('update tracking: resume is job_status only, starts against the original deadline and stops on disposal', async t => {
	const {ap, rpc} = setup(t);
	const life = lifetime(), updates = [];
	rpc.setHandler(() => ({id: 'j_10_20', kind: 'update_package', state: 'running', started: 10}));
	const request = ap.run_job('update_package', ['aether-proxy'], job => updates.push(job),
		{id: 'j_10_20', started: 10000, lifetime: life});
	await flush();
	assert.deepEqual(rpc.calls.map(c => c.method), ['job_status']);
	assert.equal(updates.length, 1);
	life.stop();
	assert.deepEqual(await request, {cancelled: true});
	t.mock.timers.tick(1000000);
	await flush();
	assert.equal(rpc.calls.length, 1, 'no residual SPA polling');
});
test('update tracking: in-flight reply after disposal is not delivered; expired recovery never polls', async t => {
	const {ap, rpc} = setup(t);
	let reply;
	rpc.setHandler(() => new Promise(resolve => { reply = resolve; }));
	const life = lifetime(), updates = [];
	const request = ap.run_job('update_check', [], job => updates.push(job),
		{id: 'j_10_20', started: 10000, lifetime: life});
	await flush();
	life.stop();
	reply({state: 'ok', result: {ok: true}});
	assert.deepEqual(await request, {cancelled: true});
	await flush();
	assert.deepEqual(updates, []);
	const calls = rpc.calls.length;
	assert.deepEqual(await ap.run_job('update_check', [], null, {id: 'j_10_20', started: -600000}),
		{ok: false, code: 'TIMEOUT'});
	assert.equal(rpc.calls.length, calls);
});
test('update tracking: accepted ID is saved before polling, BUSY status carries real type and failures stay intact', async t => {
	const {ap, rpc} = setup(t);
	const seen = [];
	rpc.setHandler(method => method === 'job_start' ? {ok: false, code: 'BUSY', job: 'j_10_20'} :
		{id: 'j_10_20', kind: 'update_package', argv: ['update', 'package', 'aether-proxy'], state: 'failed',
			error: 'UPDATE_VERIFY_FAILED', result: {ok: false, code: 'UPDATE_VERIFY_FAILED', detail: 'INSTANCE_UNCHANGED: test'}});
	const result = await ap.run_job('update_check', [], job => seen.push(job.kind),
		{on_start: (id, attached) => seen.push([id, attached])});
	assert.deepEqual(seen, [['j_10_20', true], 'update_package']);
	assert.equal(result.attached, true);
	assert.equal(result.result.detail, 'INSTANCE_UNCHANGED: test');
	assert.deepEqual(rpc.calls.map(c => c.method), ['job_start', 'job_status']);
});
