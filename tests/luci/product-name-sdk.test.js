'use strict';
// Portable contract doubles only. Real SDK code is tested explicitly in product-name-sdk.cjs.
const test = require('node:test');
const assert = require('node:assert/strict');
const path = require('node:path');
const { spawnSync } = require('node:child_process');
const { loadModule } = require('./loader');
const { renderPage, RES } = require('./form-defaults-harness');

for (const saved of [undefined, '0', '1']) {
	test(`product name: simulated checkbox raw value does not block name-only save (saved=${saved})`, async () => {
		const h = await renderPage('advanced', false, undefined, {
			data: { main: saved == null ? {} : { revoke_transparent_tcp: saved } }, status: { ok: true }
		});
		const option = h.options.find(o => o.option === 'revoke_transparent_tcp');
		// A checkbox's DOM value stays '1'; only checked determines its form value.
		const input = { value: '1', checked: saved === '1' };
		option.formvalue = () => input.checked ? '1' : '0';
		assert.equal(option.readonly, saved !== '1');
		const model = loadModule(path.join(RES, 'aether-proxy/model/advanced.js'),
			{ baseclass: { extend: value => value } }, {});
		assert.equal(model.revoke_validate(input.value, saved, null) === true, saved === '1',
			'old-red: interpreting raw input.value would reject unchanged closed switches');
		assert.equal(option.validate('main', input.value), true);
		h.options.find(o => o.option === 'display_name').inputs.main = 'System';
		await h.parse();
		assert.deepEqual(h.calls, [['set', 'aetherproxy_ui', 'main', 'display_name', 'System']]);
		input.checked = false;
		assert.equal(option.validate('main', input.value), true, 'unknown support never blocks disabling');
		input.checked = true;
		assert.equal(option.validate('main', input.value) === true, saved === '1',
			'unknown support still blocks a new enable');
	});
}

test('SDK integration suite requires explicit environment instead of probing external paths or skipping', () => {
	const child = spawnSync(process.execPath, ['-e', 'require(process.argv[1])', path.join(__dirname, 'sdk-paths.js')], {
		encoding: 'utf8', env: { ...process.env, AP_LUCI_SDK_RESOURCES: '', AP_LUCI_THEME_RESOURCES: '' }
	});
	assert.notEqual(child.status, 0);
	assert.match(child.stderr, /AP_LUCI_SDK_RESOURCES is required/);
	assert.doesNotMatch(child.stdout, /# SKIP/);
});
