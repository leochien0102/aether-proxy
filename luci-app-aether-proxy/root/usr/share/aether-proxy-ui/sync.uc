import { open, readfile, rename, unlink, readlink } from 'fs';
import { cursor } from 'uci';
import { normalize } from '/usr/share/aether-proxy-ui/name.uc';

const target = '/usr/share/luci/menu.d/luci-app-aether-proxy.json';
const template = '/usr/share/aether-proxy-ui/menu.json';
const temporary = target + '.' + readlink('/proc/self') + '.tmp';
try {
	const uci = cursor();
	// Only committed UCI is visible here, never rpcd's per-session staged edits.
	const raw = uci.get('aetherproxy_ui', 'main', 'display_name');
	const name = raw == null ? '' : normalize(raw);
	if (name == null) warn('aether-proxy-ui: invalid product name; using default\n');
	const menu = json(readfile(template));
	menu['admin/services/aether-proxy'].title = name ? '\u2060' + name : 'Aether Proxy';
	const content = sprintf('%J\n', menu);
	if (readfile(target) != content) {
		const fd = open(temporary, 'w', 0644);
		if (!fd) die('cannot open menu temporary file');
		const written = fd.write(content);
		const closed = fd.close();
		if (written != length(content) || !closed || !rename(temporary, target)) die('cannot replace menu');
	}
}
catch (error) {
	unlink(temporary);
	warn('aether-proxy-ui: menu synchronization failed: ' + error + '\n');
	exit(1);
}
