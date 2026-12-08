'use strict';
'require baseclass';

/*
 * Pure view model for the advanced page (docs/10 「高级页」, docs/tasks/m8.md
 * T8.11b).
 *
 * validate() mirrors the authoritative command-line rules one to one so the
 * page precheck reaches the same conclusion as `aether-proxy check` (docs/10
 * 访问控制页「保存前校验」: the command line stays authoritative). The
 * reference implementations are aether-proxy/src/lib/schema.uc (types and
 * inclusive bounds) and aether-proxy/src/lib/config.uc (int, hostport, url,
 * path, non-empty string). Each helper below names the function it mirrors.
 *
 * description() and the *_choices() functions carry the wording required by
 * docs/10 「高级页」; keeping it here instead of the view makes it testable
 * without a browser. Nothing here issues requests or touches the DOM, and
 * every msgid must have an entry in po/zh_Hans/aether-proxy.po.
 */

/* schema.uc: integer fields and their inclusive bounds. A missing max means
   "no upper bound"; the CLI still caps the digit count at 9 (see int_error). */
const INT_BOUNDS = {
	boot_wait_timeout: { min: 0, max: 600 },
	expect_code: { min: 100, max: 599 },
	timeout: { min: 1, max: 30 },
	fail_threshold: { min: 1 },
	recover_threshold: { min: 1 },
	node_timeout: { min: 1 },
	node_concurrency: { min: 1 }
};

/* schema.uc: bool fields. LuCI Flag values are always the strings '0'/'1'.
   heatmap_enabled stays out: the backend treats any value other than '1' as
   off without an error (docs/05), so the precheck accepts it the same way. */
const BOOL_FIELDS = [ 'quic_block', 'dns_hijack', 'ipv6_filter', 'filter_https_rr',
	'fail_open', 'degrade_gfw', 'sniffing', 'revoke_transparent_tcp' ];

const LOG_LEVELS = [ 'error', 'warn', 'notice', 'info', 'debug' ];
const XRAY_LOG_LEVELS = [ 'error', 'warning', 'info', 'debug' ];

/* schema.uc defaults for the fields that have one. xray_bin, chinadns_bin and
   dnsmasq_instance default to "unset", so they are absent here. Values are the
   strings (or string arrays) LuCI widgets expect. */
const DEFAULTS = {
	lan_ifaces: [ 'br-lan' ],
	quic_block: '1', dns_hijack: '1', ipv6_filter: '1', filter_https_rr: '1',
	fail_open: '1', degrade_gfw: '1', sniffing: '1', revoke_transparent_tcp: '0',
	log_level: 'notice', xray_log_level: 'warning',
	boot_wait_timeout: '120', boot_check_targets: [ '223.5.5.5:53', '114.114.114.114:53' ],
	url: 'https://www.gstatic.com/generate_204',
	expect_code: '204', timeout: '5', fail_threshold: '3', recover_threshold: '2',
	node_timeout: '3', node_concurrency: '8',
	/* B25 usage heatmap: off unless the option is present (docs/05 stats.heatmap_enabled). */
	heatmap_enabled: '0'
};

const LOG_LABELS = {
	error: _('Error', 'aether-proxy'), warn: _('Warning', 'aether-proxy'), notice: _('Notice', 'aether-proxy'), info: _('Info', 'aether-proxy'),
	warning: _('Warning', 'aether-proxy'), debug: _('Debug', 'aether-proxy')
};

/* docs/10 「高级页」: one sentence per switch, taken from docs/05. The three
   switches that need an extra "when disabled" clause carry it in the same
   string (fail_open, dns_hijack, ipv6_filter). */
const FIELD_TEXT = {
	lan_ifaces: _('Which inbound interfaces to intercept; usually br-lan.', 'aether-proxy'),
	quic_block: _('Reject UDP 443 to proxied destinations (except game-mode hosts).', 'aether-proxy'),
	dns_hijack: _('Hijack LAN port 53 to the router (direct hosts are excepted). When disabled, devices with their own DNS servers bypass the routing rules.', 'aether-proxy'),
	ipv6_filter: _('All AAAA queries return an empty answer so devices use IPv4 only. IPv6 address assignment on the LAN is not affected.', 'aether-proxy'),
	filter_https_rr: _('Filter HTTPS RR records (qtype 65).', 'aether-proxy'),
	fail_open: _('Remove the interception rules while Xray is down so traffic goes direct. When disabled, proxied traffic is interrupted while Xray is unavailable instead of falling back to direct.', 'aether-proxy'),
	degrade_gfw: _('When the node is unavailable, Bypass China temporarily proxies only blocked sites; '
		+ 'other traffic goes direct. Routing is restored automatically when the node recovers. '
		+ 'Global mode is unaffected.', 'aether-proxy'),
	revoke_transparent_tcp: _('Disabled by default. After a device rule is disabled and successfully applied, disconnect its existing transparent proxy TCP connections, even if the new policy still proxies them. Direct connections, explicit proxies and UDP are unaffected. Normal service shutdown also disconnects eligible transparent proxy TCP connections. Requires CONFIG_INET_DIAG_DESTROY=y and TCP inet_diag in the running kernel, confirmed via /proc/config.gz (CONFIG_IKCONFIG_PROC). Unknown support or RPC errors block enabling, but never disabling.', 'aether-proxy'),
	sniffing: _('Xray inbound sniffing for http/tls/quic with routeOnly=false (the node connects by domain).', 'aether-proxy'),
	url: _('URL polled by the health check; must start with http:// or https:// and contain no whitespace.', 'aether-proxy'),
	boot_wait_timeout: _('Seconds to wait for the network at boot; 0 disables the wait.', 'aether-proxy'),
	boot_check_targets: _('IPv4 address and port probed while waiting for the network, written as address:port.', 'aether-proxy'),
	expect_code: _('HTTP status code the health check expects.', 'aether-proxy'),
	timeout: _('Health check timeout in seconds.', 'aether-proxy'),
	fail_threshold: _('Consecutive failures before the node is marked unhealthy.', 'aether-proxy'),
	recover_threshold: _('Consecutive successes before the node is marked healthy again.', 'aether-proxy'),
	node_timeout: _('TCP reachability probe timeout per node, in seconds.', 'aether-proxy'),
	node_concurrency: _('How many nodes to probe at the same time.', 'aether-proxy'),
	xray_bin: _('Absolute path to the Xray binary without whitespace; leave empty to search the standard locations.', 'aether-proxy'),
	chinadns_bin: _('Absolute path to the chinadns-ng binary without whitespace; leave empty to search the standard locations.', 'aether-proxy'),
	dnsmasq_instance: _('Name of the dnsmasq instance to use; leave empty to detect it automatically.', 'aether-proxy'),
	heatmap_enabled: _('Show daily proxy traffic and health for the last 183 days in “Traffic and connections” on Overview, '
		+ 'colored by monthly quota. When disabled, nothing is sampled or written and Overview matches the stable version.',
		'aether-proxy')
};

/* docs/09 「logd 容量」: only the debug choice carries this hint. */
const DEBUG_HINT = _('Debug logs fill the 64 KB logd buffer quickly; increase the buffer under System → Logs and switch back to notice when done.', 'aether-proxy');

/* config.uc int_error: the exact integer syntax plus the schema bounds. */
function int_error(bounds, value) {
	if (typeof value != 'string' || !/^-?[0-9]{1,9}$/.test(value))
		return _('Enter an integer.', 'aether-proxy');

	const n = Number(value);

	if ((bounds.min != null && n < bounds.min) || (bounds.max != null && n > bounds.max))
		return bounds.max != null ?
			_('Enter a value between %s and %s.', 'aether-proxy').replace('%s', bounds.min).replace('%s', bounds.max) :
			_('Enter a value of at least %s.', 'aether-proxy').replace('%s', bounds.min);

	return true;
}

/* net.uc valid_octet + ipv4. */
function ipv4(s) {
	const p = String(s ?? '').split('.');

	if (p.length != 4)
		return false;

	return p.every((o) => /^(0|[1-9][0-9]{0,2})$/.test(o) && Number(o) <= 255);
}

/* config.uc port_ok. */
function port_ok(s) {
	return /^[0-9]{1,5}$/.test(s) && Number(s) >= 1 && Number(s) <= 65535;
}

/* config.uc hostport: exactly "IPv4:port". */
function hostport(s) {
	const p = String(s ?? '').split(':');

	return p.length == 2 && ipv4(p[0]) && port_ok(p[1]);
}

/* config.uc abs_path: leading slash and no whitespace anywhere. */
function abs_path(s) {
	return typeof s == 'string' && s.charAt(0) == '/' && !/\s/.test(s);
}

/* config.uc url, same rule as the update page (docs/10 更新页). */
function url_ok(s) {
	return typeof s == 'string' && /^https?:\/\/[^\/?#\s]+[^\s]*$/.test(s);
}

/* config.uc normalize_field: a list option may arrive as an array (DynamicList,
   DeviceSelect multiple) or as a single scalar. */
function list_ok(value, check) {
	const items = Array.isArray(value) ? value : [ value ];

	return items.every(check);
}

/* Legacy pairs are never spliced together or silently preferred. */
function credentials(main) {
	const pair = prefix => [main?.[prefix + '_username'] || '', main?.[prefix + '_password'] || ''];
	const shared = pair('proxy'), socks = pair('socks'), http = pair('http');
	if (shared.every(Boolean))
		return { pair: shared, conflict: false };
	if (socks.some(Boolean) && http.some(Boolean) && JSON.stringify(socks) != JSON.stringify(http))
		return { pair: shared, conflict: true };
	return { pair: shared.some(Boolean) ? shared : socks.some(Boolean) ? socks : http, conflict: false };
}

function authentication(main) {
	if (main?.proxy_auth_enabled != null)
		return main.proxy_auth_enabled;
	return ['proxy', 'socks', 'http'].some(prefix =>
		['username', 'password'].some(key => !!main?.[prefix + '_' + key])) ? '1' : '0';
}

/* Explicit listeners use the existing main.* fields; messages never include input. */
function explicit_error(field, value, values) {
	const [protocol, suffix] = field.split('_');
	if (suffix == 'enabled')
		return value === '0' || value === '1' || value == null || value === '' ? true : _('Enter 0 or 1.', 'aether-proxy');
	if (value == null || value === '')
		return values?.[protocol + '_enabled'] === '1' ? _('Required when this proxy is enabled.', 'aether-proxy') : true;
	if (suffix == 'listen') {
		const first = Number(String(value).split('.')[0]);
		return ipv4(value) && first > 0 && first != 127 && first < 224 ? true :
			_('Enter a concrete non-loopback unicast LAN IPv4 address.', 'aether-proxy');
	}
	if (suffix == 'port') {
		const result = int_error({ min: 1, max: 65535 }, value);
		if (result !== true)
			return result;
		const other = protocol == 'socks' ? 'http' : 'socks';
		return values?.[protocol + '_enabled'] !== '1' ||
			(![53, 31053, 31080, 31081, 31082, 31083].includes(Number(value)) &&
			(values?.[other + '_enabled'] !== '1' || Number(value) != Number(values?.[other + '_port']))) ? true :
			_('Port conflicts with an internal or enabled explicit listener.', 'aether-proxy');
	}
	// encodeURIComponent counts UTF-8 bytes without exposing credentials in errors.
	let bytes;
	try { bytes = encodeURIComponent(value).replace(/%[0-9A-F]{2}|[^%]/g, 'x').length; }
	catch (e) { return _('Use 1–255 bytes without control characters; HTTP usernames cannot contain a colon.', 'aether-proxy'); }
	return bytes >= 1 && bytes <= 255 && !/[\x00-\x1f\x7f]/.test(value) &&
		!(field == 'http_username' && value.includes(':')) ? true :
		_('Use 1–255 bytes without control characters; HTTP usernames cannot contain a colon.', 'aether-proxy');
}

function validate(field, value, values) {
	if (field === 'proxy_auth_enabled')
		return value === '0' || value === '1' ? true : _('Enter 0 or 1.', 'aether-proxy');
	if (/^proxy_(username|password)$/.test(field)) {
		const other = field === 'proxy_username' ? 'proxy_password' : 'proxy_username';
		if (!value && (values?.proxy_auth_enabled === '1' || values?.[other]))
			return _('Authentication requires both shared credentials. Disable authentication before saving an empty pair.', 'aether-proxy');
		return explicit_error(field.replace('proxy_', 'http_'), value, { http_enabled: '0' });
	}
	if (/^(socks|http)_(enabled|listen|port|username|password)$/.test(field))
		return explicit_error(field, value, values);

	/* Absent options fall back to the schema default, so they are never an
	   error (docs/10 「高级页」: 留空的可选字段不报错). */
	if (value == null || value === '')
		return true;

	if (Object.prototype.hasOwnProperty.call(INT_BOUNDS, field))
		return int_error(INT_BOUNDS[field], value);

	if (BOOL_FIELDS.includes(field))
		return value === '0' || value === '1' ? true : _('Enter 0 or 1.', 'aether-proxy');

	if (field == 'lan_ifaces') {
		const items = Array.isArray(value) ? value : [ value ];

		return (items.length > 0 && items.every((s) => typeof s == 'string' && s.length > 0)) ?
			true : _('Select at least one interface.', 'aether-proxy');
	}

	switch (field) {
	case 'boot_check_targets':
		return list_ok(value, hostport) ?
			true : _('Every entry must be an IPv4 address and a port (1-65535), like 223.5.5.5:53.', 'aether-proxy');
	case 'xray_bin':
	case 'chinadns_bin':
		return abs_path(value) ? true : _('Enter an absolute path without whitespace.', 'aether-proxy');
	case 'dnsmasq_instance':
		return typeof value == 'string' && value.length > 0 ?
			true : _('Enter a non-empty instance name.', 'aether-proxy');
	case 'url':
		return url_ok(value) ? true : _('Enter an HTTP or HTTPS URL without whitespace.', 'aether-proxy');
	case 'log_level':
		return LOG_LEVELS.includes(value) ? true : _('Select a log level.', 'aether-proxy');
	case 'xray_log_level':
		return XRAY_LOG_LEVELS.includes(value) ? true : _('Select a log level.', 'aether-proxy');
	default:
		return true;
	}
}

function revoke_supported(evidence) {
	return evidence?.supported === true && evidence.status === 'supported' &&
		evidence.source === '/proc/config.gz' && evidence.disconnect_attempted === false &&
		evidence.symbols?.CONFIG_INET_DIAG_DESTROY === 'y' &&
		['y', 'm'].includes(evidence.symbols?.CONFIG_INET_DIAG) &&
		['y', 'm'].includes(evidence.symbols?.CONFIG_INET_TCP_DIAG);
}

function revoke_validate(value, saved, evidence) {
	const valid = validate('revoke_transparent_tcp', value);
	if (valid !== true) return valid;
	// Unchanged legacy 1 must not prevent editing unrelated settings.
	return value !== '1' || saved === '1' || revoke_supported(evidence) ? true :
		_('Running-kernel support is not confirmed. Cannot enable transparent TCP revocation; disabling is always allowed.', 'aether-proxy');
}

return baseclass.extend({
	revoke_supported: revoke_supported,
	revoke_validate: revoke_validate,
	/* Return fresh entries so callers cannot mutate the stable feature order (T16.4). */
	experimental_features: function() {
		return [{
			option: 'heatmap_enabled', section: 'stats', default: '0',
			title: _('Usage heatmap', 'aether-proxy'),
			description: FIELD_TEXT.heatmap_enabled
		}];
	},

	validate: validate,
	credentials: credentials,
	authentication: authentication,

	default: function(field) {
		return DEFAULTS[field] ?? null;
	},

	description: function(field) {
		return FIELD_TEXT[field] ?? null;
	},

	/* RichListValue choices; only the debug entry carries the logd hint, so
	   the hint appears exactly when debug is selected. */
	log_level_choices: function() {
		return LOG_LEVELS.map((value) => ({
			value: value,
			label: LOG_LABELS[value],
			description: value == 'debug' ? DEBUG_HINT : null
		}));
	},

	xray_log_level_choices: function() {
		return XRAY_LOG_LEVELS.map((value) => ({ value: value, label: LOG_LABELS[value] }));
	}
});
