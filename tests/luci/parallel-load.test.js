'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { scanRequires } = require('./loader');
const root = path.resolve(__dirname, '../../luci-app-aether-proxy/htdocs/luci-static/resources');

function dependencies(name) {
	const file = path.join(root, name.replaceAll('.', '/') + '.js');
	return scanRequires(fs.readFileSync(file, 'utf8')).filter(r => r.name.startsWith('aether-proxy.'));
}

for (const page of ['nodes', 'overview', 'logs']) {
	test(`${page}: request required plugin modules in one wave, without extra preloads`, () => {
		const direct = dependencies('view.aether-proxy.' + page);
		const required = new Set();
		function visit({ name }) {
			if (required.has(name)) return;
			required.add(name);
			dependencies(name).forEach(visit);
		}
		direct.filter(r => !r.as.startsWith('preload_')).forEach(visit);
		assert.deepEqual(direct.map(r => r.name).sort(), [...required].sort());
	});
}
