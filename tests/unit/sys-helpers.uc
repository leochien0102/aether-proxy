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
	{ name: 'real permission error consumed once', permission_test: true, expect: true }
];

export function run(c) {
	if (c.error_test) {
		fs.error();
		fs.readfile(ROOT + '/tests/unit/.missing-sys-helper-test');
		let detail = sys.fs_err();
		return detail == 'No such file or directory' && sys.fs_err() == 'unknown error';
	}
	if (c.permission_test) {
		fs.error();
		// Query only a protected symlink: no file contents or process memory are read.
		let target = fs.readlink('/proc/1/exe');
		let detail = sys.fs_err();
		assert(target == null && detail == 'Permission denied',
			`expected protected proc symlink permission failure, got ${detail}`);
		return sys.fs_err() == 'unknown error';
	}
	let path = sys.system_path(c.root, c.path);
	assert(sub.system_path(c.root, c.path) == path, 'subscription compatibility export changed');
	return path;
};
