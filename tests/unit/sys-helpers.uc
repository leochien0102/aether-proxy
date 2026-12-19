'use strict';

import * as fs from 'fs';
import * as sys from 'aetherproxy.sys';
import * as sub from 'aetherproxy.sub';

const ROOT = fs.realpath(sourcepath(0, true) + '/../..');

export const cases = [
	{ name: 'empty root', root: '', path: '/etc/config', expect: '/etc/config' },
	{ name: 'ordinary root', root: '/fixture', path: '/proc/net/tcp', expect: '/fixture/proc/net/tcp' },
	{ name: 'trailing slash', root: '/fixture/', path: '/etc/config', expect: '/fixture/etc/config' },
	{ name: 'filesystem root', root: '/', path: '/etc/config', expect: '/etc/config' },
	{ name: 'only one slash removed', root: '/fixture//', path: '/etc/config', expect: '/fixture//etc/config' },
	{ name: 'empty path', root: '/fixture/', path: '', expect: '/fixture' },
	{ name: 'no implicit separator', root: '/fixture', path: 'relative', expect: '/fixturerelative' },
	{ name: 'missing error consumed once', error_test: true, expect: true },
	{ name: 'permission and null fallback', mock_test: true, expect: true }
];

export function run(c) {
	if (c.error_test) {
		fs.error();
		fs.readfile(ROOT + '/tests/unit/.missing-sys-helper-test');
		let detail = sys.fs_err();
		return detail == 'No such file or directory' && sys.fs_err() == 'unknown error';
	}
	if (c.mock_test) {
		// Isolate only the production error helper to model faults without host permissions.
		let source = fs.readfile(ROOT + '/aether-proxy/src/lib/sys.uc');
		let start = index(source, 'function fs_err(');
		assert(start >= 0, 'missing production fs_err helper');
		let body = substr(source, start);
		let end = index(body, '\n}');
		assert(end >= 0, 'unterminated production fs_err helper');
		let factory = loadstring('(function(fs) { ' + substr(body, 0, end + 2)
			+ '; return fs_err; })')();
		let errors = [ 'Permission denied', null, '' ], reads = 0;
		let read_error = factory({ error: () => errors[reads++] });
		return read_error() == 'Permission denied' && reads == 1 &&
			read_error() == 'unknown error' && reads == 2 && read_error() == '' && reads == 3;
	}
	let path = sys.system_path(c.root, c.path);
	assert(sub.system_path(c.root, c.path) == path, 'subscription compatibility export changed');
	return path;
};
