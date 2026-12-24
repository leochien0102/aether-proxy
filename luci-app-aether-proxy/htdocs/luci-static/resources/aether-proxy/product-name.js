'use strict';
'require baseclass';
'require ui';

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
	// Theme ordering differs; no existing segment can safely be identified as a product name.
	const suffix = ' | ' + name();
	if (!document.title.endsWith(suffix)) document.title += suffix;
}

window?.addEventListener?.('proton-spa-navigated', title);

return baseclass.extend({
	normalize: normalize,
	name: name,
	// Substitute only the template; inserted parameters are never reparsed.
	format: (template, ...args) => template.replace(/%s/g, () => String(args.shift())),
	load: function() {
		if (pending) return pending;
		if (!ui.menu?.load) return;
		// Reuse the theme's in-flight/cached menu, including SDK scrubMenu processing.
		pending = Promise.resolve().then(() => ui.menu.load()).then(tree => {
			const value = tree?.children?.admin?.children?.services?.children?.['aether-proxy']?.title;
			custom = typeof value === 'string' && value.startsWith(marker)
				? normalize(value.slice(1)) || '' : '';
			title();
		}).catch(error => { console.warn('aether-proxy: product name unavailable', error); });
		return pending;
	}
});
