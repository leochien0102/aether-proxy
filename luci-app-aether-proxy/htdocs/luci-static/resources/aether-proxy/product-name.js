'use strict';
'require baseclass';

let custom = '', pending;
const marker = '\u2060';

function normalize(value) {
	if (typeof value !== 'string') return null;
	// Reject controls before trimming: a pasted newline is not a product name.
	if (/[\u0000-\u001f\u007f-\u009f\u200b\u200e\u200f\u2028-\u202e\u2060-\u206f<>&]/u.test(value)) return null;
	value = value.trim();
	if (Array.from(value).length > 24 || /[\ud800-\udfff]/u.test(value)) return null;
	return value;
}

function name() {
	return custom || _('Aether Proxy', 'aether-proxy');
}

function title() {
	if (typeof document?.title !== 'string') return;
	const route = L.env.dispatchpath;
	if (route?.length && route[2] !== 'aether-proxy') return;
	const parts = document.title.split(' | ');
	// Never replace the hostname (first segment), page names or LuCI branding.
	for (let i = 1; i < parts.length; i++)
		if (parts[i] === 'Aether Proxy' || parts[i] === _('Aether Proxy', 'aether-proxy')) parts[i] = name();
	if (!parts.slice(1).includes(name())) parts.push(name());
	document.title = parts.join(' | ');
}

window?.addEventListener?.('proton-spa-navigated', title);

return baseclass.extend({
	normalize: normalize,
	name: name,
	// Substitute only the template; inserted parameters are never reparsed.
	format: (template, ...args) => template.replace(/%s/g, () => String(args.shift())),
	load: function() {
		if (pending) return pending;
		if (!window?.fetch) return;
		const controller = new AbortController();
		const timer = setTimeout(() => controller.abort(), 5000);
		pending = window.fetch(L.url('admin/menu'), { cache: 'no-store', signal: controller.signal })
			.then(response => {
				if (!response.ok) throw new Error('menu HTTP ' + response.status);
				return response.json();
			}).then(tree => {
				const value = tree?.children?.admin?.children?.services?.children?.['aether-proxy']?.title;
				custom = typeof value === 'string' && value.startsWith(marker)
					? normalize(value.slice(1)) || '' : '';
				title();
			}).catch(error => { console.warn('aether-proxy: product name unavailable', error); })
			.finally(() => clearTimeout(timer));
		return pending;
	}
});
