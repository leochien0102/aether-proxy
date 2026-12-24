'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const os = require('node:os');
const { spawnSync } = require('node:child_process');

// Run only the rpcd driver's isolated package-hook tests, not host init scripts.
test('package hooks: independent UI/rpcd mocks, offline guard, failures and unowned-path rejection', t => {
	const root = path.resolve(__dirname, '../..');
	const source = fs.readFileSync(path.join(root, 'tests/rpcd/run.sh'), 'utf8');
	const start = source.indexOf('prepare_isolated_hook()');
	const end = source.lastIndexOf('\necho\n');
	assert.ok(start >= 0 && end > start);
	const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'ap-hook-isolation-'));
	t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
	const quote = value => "'" + value.replaceAll("'", "'\\''") + "'";
	const driver = `set -u\nROOT=${quote(root)}\nT=${quote(dir)}\npass=0\nfail=0\n` +
		'ok() { pass=$((pass + 1)); printf "PASS  %s\\n" "$1"; }\n' +
		'bad() { fail=$((fail + 1)); printf "FAIL  %s\\n" "$1"; }\n' +
		source.slice(start, end) + '\n[ "$fail" -eq 0 ]\n';
	const result = spawnSync('bash', ['-c', driver], {
		encoding: 'utf8', env: { ...process.env, RPCD_TEST_UI_START_RC: '0',
			AETHER_PROXY_TEST_LUCI_MAKEFILE: path.join(root, 'luci-app-aether-proxy/Makefile') }
	});
	assert.equal(result.status, 0, result.stdout + result.stderr);
	assert.doesNotMatch(result.stdout, /^FAIL/m);
	assert.match(result.stdout, /UI hook postinst: postinst enables then starts once/);
	assert.match(result.stdout, /UI hook postrm: postinst enables then starts once; postrm never calls it/);
	assert.match(result.stdout, /UI hook postinst reports start failure/);
	assert.match(result.stdout, /T16.61 isolation guard aborts before executing hook with unrewritten host path/);
	assert.match(result.stdout, /UI hook isolation rejects similarly named unowned init paths/);
});
