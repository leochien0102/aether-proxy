'use strict';

// UCI -> normalized snapshot (docs/05, docs/12 "配置快照").
//
// read_raw(cursor, package_name) copies raw sections from a UCI cursor into plain objects;
// load(cursor) normalizes them. Everything else (normalize and the validators) is pure
// (docs/12 rule 1) and takes those plain objects, so it can be tested without UCI.

import * as C from 'aetherproxy.const';
import * as node_failover from 'aetherproxy.node_failover';
import { ipv4, ip_or_cidr, ip_or_range, domain, ip_key, private_ipv4, trust_dns_parts } from 'aetherproxy.net';
import { SCHEMA, SS_METHODS, FINGERPRINTS, XHTTP_MODES,
	SUBSCRIPTION_NAME_RE, NODE_NAME_RE } from 'aetherproxy.schema';

// ------------------------------------------------------------------ syntax validators
// Each takes a string and returns the normalized value, or null when the syntax is invalid.

function mac(s) {
	if (match(s, /^[0-9a-fA-F]{2}([:-][0-9a-fA-F]{2}){5}$/) == null)
		return null;

	return lc(replace(s, '-', ':'));
}

function address(s) {
	// All digits and dots can only be meant as an IPv4 address.
	if (match(s, /^[0-9.]+$/) != null)
		return ipv4(s);

	return domain(s);
}

function port_ok(s) {
	return match(s, /^[0-9]{1,5}$/) != null && +s >= 1 && +s <= 65535;
}

function hostport(s) {
	let p = split(s, ':');

	return (length(p) == 2 && ipv4(p[0]) != null && port_ok(p[1])) ? s : null;
}

// chinadns-ng upstream: [udp|tcp|tls://][host@]ipv4[#port] (docs/03).
function upstream(s) {
	let rest = s;
	let i = index(rest, '://');

	if (i >= 0) {
		if (!(substr(rest, 0, i) in [ 'udp', 'tcp', 'tls' ]))
			return null;

		rest = substr(rest, i + 3);
	}

	i = index(rest, '#');

	if (i >= 0) {
		if (!port_ok(substr(rest, i + 1)))
			return null;

		rest = substr(rest, 0, i);
	}

	i = index(rest, '@');

	if (i >= 0) {
		if (domain(substr(rest, 0, i)) == null)
			return null;

		rest = substr(rest, i + 1);
	}

	return ipv4(rest) != null ? s : null;
}

// Only china_dns accepts the WAN placeholder; direct/trust DNS retain their grammar.
function china_dns(s) {
	return s == 'wan' ? s : upstream(s);
}

// Shared by pipeline.read and fixture rendering: expand once, then deduplicate the whole list.
export function expand_china_dns(entries, wan_dns) {
	let out = [];
	let wan = length(wan_dns ?? []) ? wan_dns : [ C.WAN_DNS_FALLBACK ];
	for (let entry in entries ?? [])
		for (let value in entry == 'wan' ? wan : [ entry ])
			if (index(out, value) < 0)
				push(out, value);
	return out;
};

// Keep legacy snapshots byte-compatible; only consumers need the parsed protocol.
function trust_dns(s) {
	return trust_dns_parts(s) != null ? s : null;
}

function url(s) {
	return match(s, /^https?:\/\/[^\/?#[:space:]]+[^[:space:]]*$/) != null ? s : null;
}

function abs_path(s) {
	return (substr(s, 0, 1) == '/' && match(s, /[[:space:]]/) == null) ? s : null;
}

function nonempty(s) {
	return length(s) ? s : null;
}

// Shared with the nft boundary so even an unvalidated snapshot cannot emit broken tokens.
export function ifname_error(s) {
	// ucode length() counts bytes, matching IFNAMSIZ rather than Unicode characters.
	if (type(s) != 'string' || length(s) < 1 || length(s) >= C.IFNAMSIZ)
		return 'interface name must be 1-15 bytes';

	// nft 1.1.6 scanner.l copies quoted contents literally: neither quotes nor control
	// bytes can be encoded with C-style escapes. Backslashes must remain unchanged.
	if (index(s, '"') >= 0)
		return 'nft quoted strings cannot represent double quotes';
	for (let i = 0; i < length(s); i++) {
		let byte = ord(s, i);
		if (byte < 32 || byte == 127)
			return 'nft interface strings cannot contain control bytes';
	}
	return null;
};

function ifname(s) {
	return ifname_error(s) == null ? s : null;
}

// Tunnel CIDRs identify a host, unlike routing CIDRs: host bits must survive unchanged.
function tunnel_address(value) {
	if (type(value) != 'string')
		return null;
	let parts = split(value, '/');
	if (length(parts) > 2 || ipv4(parts[0]) == null)
		return null;
	if (length(parts) == 2 && (!match(parts[1], /^(0|[1-9][0-9]?)$/) || +parts[1] > 32))
		return null;
	return value;
}

function wireguard_key(value) {
	if (type(value) != 'string' || !match(value, /^[A-Za-z0-9+\/]{43}=$/))
		return false;
	// The decoder alone is permissive; round-trip also rejects noncanonical padding bits.
	let decoded = b64dec(value);
	return length(decoded) == 32 && b64enc(decoded) == value;
}

function weekday(s) {
	return type(s) == 'string' && match(s, /^[0-6]$/) ? s : null;
}

function monthday(s) {
	return type(s) == 'string' && (s == 'last' || match(s, /^([1-9]|[12][0-9]|3[01])$/)) ? s : null;
}

const ITEM_CHECK = {
	ipv4, ip_or_cidr, ip_or_range, mac, upstream, china_dns, trust_dns, hostport, url, ifname,
	tunnel_address, weekday, monthday, string: nonempty
};

const SCALAR_CHECK = {
	string: nonempty, domain, url, address, path: abs_path
};

const INVALID_CODE = {
	// Preserve the existing trust_dns error subcode; the enclosing event remains CONFIG_INVALID.
	trust_dns: 'invalid_ipv4', china_dns: 'invalid_upstream', tunnel_address: 'invalid_cidr',
	weekday: 'invalid_value', monthday: 'invalid_value',
	ipv4: 'invalid_ipv4', ip_or_cidr: 'invalid_cidr', ip_or_range: 'invalid_cidr', mac: 'invalid_mac', upstream: 'invalid_upstream',
	hostport: 'invalid_hostport', url: 'invalid_url', string: 'invalid_value', ifname: 'invalid_value',
	domain: 'invalid_domain', address: 'invalid_address', path: 'invalid_path'
};

// Pure shared predicate: malformed JSON becomes a validation error, never an exception.
export function is_json_object(value) {
	try {
		return type(json(value)) == 'object';
	}
	catch (e) {
		// The caller reports invalid_value (config errors or URI skip reason).
		return false;
	}
};

// ------------------------------------------------------------------ field normalization

function applies(f, proto) {
	return f.protocols == null || (proto != null && index(f.protocols, proto) >= 0);
}

function is_required(f, proto) {
	if (f.required == true)
		return applies(f, proto);

	return type(f.required) == 'array' && proto != null && index(f.required, proto) >= 0;
}

function default_of(f, proto) {
	if (!applies(f, proto))
		return f.type == 'list' ? [] : null;

	if (proto != null && f.proto_default?.[proto] != null)
		return f.proto_default[proto];

	// Copy lists so a snapshot never aliases the schema.
	return f.type == 'list' && f.default != null ? slice(f.default) : f.default;
}

function inbound_credential_ok(value) {
	if (type(value) != 'string' || length(value) < 1 || length(value) > 255)
		return false;
	for (let i = 0; i < length(value); i++)
		if (ord(value, i) < 32 || ord(value, i) == 127)
			return false;
	return true;
}

// Returns the normalized value for one field; appends to `errors` on failure (the returned
// value is then only a placeholder). `proto` is the node protocol, or null.
function normalize_field(f, raw, field, proto, errors) {
	let v = raw[f.name];
	if (field == 'main.failover_nodes') {
		let ids = node_failover.normalize(v);
		return length(ids) ? ids : null;
	}

	// Retained inactive text must not block unrelated settings or old configurations.
	if (field == 'main.extra_ports' && raw.port_scope != 'common_extra')
		return v ?? '';

	if (f.inactive_unchecked && !applies(f, proto))
		return v ?? null;

	if (f.type == 'list') {
		let items = (v == null) ? [] : (type(v) == 'array' ? v : [ v ]);

		// lan_ifaces distinguishes unset/null (default) from [] (min_items).
		// Preserve the existing empty-list default behavior of unrelated item types.
		if (v == null || (!length(items) && f.item != 'ifname')) {
			if (is_required(f, proto))
				push(errors, { field, code: 'required', detail: `${f.name} is required` });

			return default_of(f, proto);
		}

		let out = [];

		for (let i, item in items) {
			let n = ITEM_CHECK[f.item](item);

			if (n == null) {
				let reason = f.item == 'ifname' ? ifname_error(item)
					: f.item == 'tunnel_address' ? 'must be an IPv4 tunnel address or CIDR' : `"${item}" is not valid`;
				push(errors, { field, code: INVALID_CODE[f.item], detail: `item ${i}: ${reason}` });
				continue;
			}

			push(out, n);
		}

		if (f.max_items != null && length(items) > f.max_items)
			push(errors, { field, code: 'too_many', detail: `at most ${f.max_items} entries allowed, got ${length(items)}` });
		else if (f.min_items != null && length(items) < f.min_items)
			push(errors, { field, code: 'too_few', detail: `at least ${f.min_items} entries required` });

		return out;
	}

	if (type(v) == 'array') {
		push(errors, { field, code: 'invalid_value', detail: 'a single value is expected, got a list' });
		return default_of(f, proto);
	}

	if (v == '')
		v = null;

	if (v == null) {
		if (is_required(f, proto))
			push(errors, { field, code: 'required', detail: `${f.name} is required` });

		return default_of(f, proto);
	}

	// Never interpolate explicit inbound credentials into validation diagnostics.
	if (match(field, /^main\.proxy_(username|password)$/)) {
		if (!inbound_credential_ok(v)
			|| (f.name == 'proxy_username' && index(v, ':') >= 0)) {
			push(errors, { field, code: 'invalid_value', detail: 'must be 1–255 bytes without controls (username also excludes colon)' });
			return null;
		}
		return v;
	}

	// Authentication is an opaque string; never echo malformed values into diagnostics.
	if (f.name == 'hysteria_auth' && type(v) != 'string') {
		push(errors, { field, code: 'invalid_value', detail: 'must be a string' });
		return null;
	}

	switch (f.type) {
	case 'wireguard_key':
		if (wireguard_key(v))
			return v;
		push(errors, { field, code: 'invalid_value', detail: 'must be a Base64-encoded 32-byte key' });
		return null;

	case 'bool':
		if (v == '1' || v == '0')
			return v == '1';

		// stats.heatmap_enabled is off unless exactly '1'; any other value stays off
		// without an error (docs/05), so an experimental switch cannot fail the service.
		if (f.off_unless_one)
			return default_of(f, proto);

		push(errors, { field, code: 'invalid_bool', detail: `"${v}" is not 0 or 1` });
		return default_of(f, proto);

	case 'int':
		if (match(v, /^-?[0-9]{1,9}$/) == null) {
			push(errors, { field, code: 'invalid_int', detail: `"${v}" is not an integer` });
			return default_of(f, proto);
		}

		if ((f.min != null && +v < f.min) || (f.max != null && +v > f.max)) {
			// T9.50 requires invalid_range for probe.timeout; preserve other fields' legacy subcode.
			let code = field == 'probe.timeout' ? 'invalid_range' : 'out_of_range';
			push(errors, { field, code,
				detail: `${v} is outside ${f.min ?? '-inf'}..${f.max ?? 'inf'}` });
		}

		return +v;

	case 'json_object':
		// Keep the UCI string intact; only the outbound renderer decodes the object.
		if (is_json_object(v))
			return v;

		push(errors, { field, code: 'invalid_value', detail: 'must be a JSON object' });
		return null;

	case 'enum':
		if (index(f.enum, v) >= 0)
			return v;

		push(errors, { field, code: 'invalid_enum', detail: `"${v}" is not one of ${join('|', f.enum)}` });
		return default_of(f, proto);

	default:
		let n = SCALAR_CHECK[f.type](v);

		if (n == null) {
			push(errors, { field, code: INVALID_CODE[f.type], detail: `"${v}" is not valid` });
			return default_of(f, proto);
		}

		return n;
	}
}

// M4-09: validate bounded input before expanding ranges in the renderer.
// Deduplicate canonical entries before counting; overlapping ranges are unioned on render.
export function extra_port_entries(value) {
	if (type(value) != 'string')
		return null;
	if (trim(value) == '')
		return [];
	let seen = {}, out = [];
	for (let part in split(value, ',')) {
		let m = match(trim(part), /^([0-9]{1,5})(-([0-9]{1,5}))?$/);
		if (m == null)
			return null;
		let a = +m[1], b = m[3] == null ? a : +m[3];
		if (a < 1 || b > 65535 || a > b)
			return null;
		let key = a == b ? '' + a : `${a}-${b}`;
		if (!seen[key]) {
			seen[key] = true;
			push(out, key);
		}
		if (length(out) > 64)
			return null;
	}
	return out;
};

// Normalizes one section. `fields` is a schema table, `raw` the section's options.
function normalize_section(fields, raw, prefix, errors) {
	let out = {};
	let proto = null;

	// The node protocol decides which fields apply, so resolve it first.
	for (let f in fields)
		if (f.name == 'protocol') {
			let probe_errors = [];
			let p = normalize_field(f, raw, prefix + '.protocol', null, probe_errors);
			proto = (length(probe_errors) == 0) ? p : null;
		}

	for (let f in fields) {
		let value = normalize_field(f, raw, `${prefix}.${f.name}`, proto, errors);
		if (value != null || !f.omit_unset)
			out[f.name] = value;
	}

	if (prefix == 'update' && out.data_auto) {
		let field = out.data_period == 'weekly' ? 'data_weekday'
			: out.data_period == 'monthly' ? 'data_monthday' : null;
		if (field != null && !length(out[field] ?? []))
			push(errors, { field: 'update.' + field, code: 'required',
				detail: 'select at least one update day for the active period' });
	}

	if (prefix == 'main' && out.port_scope == 'common_extra') {
		let entries = extra_port_entries(out.extra_ports);
		if (entries == null)
			push(errors, { field: 'main.extra_ports', code: 'invalid_value',
				detail: 'expected at most 64 unique ports or ascending ranges within 1..65535' });
		else
			out.extra_ports = join(', ', entries);
	}

	// Fields required because another field has a given value (reality needs pbk and sni).
	for (let f in fields) {
		let rw = f.requires_when;

		if (out.protocol != 'wireguard' && rw != null && out[rw.field] == rw.value && out[f.name] == null)
			push(errors, { field: `${prefix}.${f.name}`, code: 'required',
				detail: `${f.name} is required when ${rw.field}=${rw.value}` });
	}

	return out;
}

// ------------------------------------------------------------------ cross-field rules

// Records the first host that uses `key`; reports once per value when another host repeats it.
function note_value(seen, reported, key, value, i, field, errors) {
	let j = seen[key];

	if (j != null && j != i && !reported[field + key]) {
		push(errors, { field, code: 'duplicate', detail: `${value} also in host[${j}]` });
		reported[field + key] = true;
	}

	seen[key] ??= i;
}

// 02 "冲突校验": the same IP, CIDR or MAC in two different host sections is an error.
// TODO(design): applies to disabled hosts too (02 says "两个 host 段中" without exempting them);
// nested CIDRs are allowed (02), only identical entries conflict.
function unset(v) {
	return v == null || v == '' || (type(v) == 'array' && !length(v));
}

// `raw_hosts` is consulted for "is ip/mac set" so that an invalid entry (dropped from the
// snapshot) does not also produce a spurious "required" error.
function check_hosts(hosts, raw_hosts, errors) {
	let seen_ip = {}, seen_mac = {};

	for (let i, h in hosts) {
		let at = `host[${i}]`;

		if (unset(raw_hosts[i].ip) && unset(raw_hosts[i].mac))
			push(errors, { field: at + '.ip', code: 'required', detail: 'at least one of ip and mac must be set' });

		if (h.policy == 'direct' && h.udp)
			push(errors, { field: at + '.udp', code: 'conflict', detail: 'udp (game mode) cannot be set when policy is direct' });

		let reported = {};

		for (let v in h.ip)
			note_value(seen_ip, reported, ip_key(v), v, i, at + '.ip', errors);

		for (let v in h.mac)
			note_value(seen_mac, reported, v, v, i, at + '.mac', errors);
	}
}

// Standard padded base64, including Go's ignored CR/LF. ucode's decoder alone
// is permissive, so validate the alphabet and padding before trusting its length.
function ss2022_key_size(value) {
	let clean = replace(value, /[\r\n]/g, '');
	let valid = match(clean, /^([A-Za-z0-9+\/]{4})*([A-Za-z0-9+\/]{2}==|[A-Za-z0-9+\/]{3}=)?$/);
	// Xray 26.9.30 ParseKey falls back to raw bytes ONLY on a decode error.
	return valid ? length(b64dec(clean)) : length(value);
}

function ss2022_password_ok(n) {
	let parts = split(n.password, ':');
	let chacha = n.method == '2022-blake3-chacha20-poly1305';
	if (chacha && length(parts) != 1)
		return false;
	let size = n.method == '2022-blake3-aes-128-gcm' ? 16 : 32;
	for (let part in parts)
		if (ss2022_key_size(part) != size)
			return false;
	return true;
}

function vless_encryption_ok(value) {
	if (value == 'none')
		return true;
	let parts = split(value, '.');
	if (length(parts) < 4 || parts[0] != 'mlkem768x25519plus')
		return false;
	if (index([ 'native', 'xorpub', 'random' ], parts[1]) < 0)
		return false;
	if (index([ '0rtt', '1rtt' ], parts[2]) < 0)
		return false;
	let keys = 0;
	for (let part in slice(parts, 3)) {
		// Short components are Xray's padding settings, not public keys.
		if (length(part) < 20)
			continue;
		let clean = replace(part, /[\r\n]/g, '');
		if (!match(clean, /^[A-Za-z0-9_-]+$/) || length(clean) % 4 == 1)
			return false;
		let padded = clean;
		while (length(padded) % 4)
			padded += '=';
		let decoded = b64dec(replace(replace(padded, /-/g, '+'), /_/g, '/'));
		if (index([ 32, 1184 ], length(decoded)) < 0)
			return false;
		keys++;
	}
	// TODO(design): Xray can panic for padding-only encryption; fail closed rather
	// than persisting a value with no public key. No local PQV/ECH format policy.
	return keys > 0;
}

function check_xray_values(n, at, errors) {
	function invalid(field, detail) {
		push(errors, { field: at + '.' + field, code: 'invalid_value', detail });
	}
	if (n.fingerprint != null && index([ 'tls', 'reality' ], n.security) >= 0) {
		let fp = lc(n.fingerprint);
		let allowed = index(FINGERPRINTS, fp) >= 0;
		if (n.security == 'tls')
			allowed = allowed || fp == 'unsafe';
		else if (fp == 'hellogolang')
			allowed = false;
		if (!allowed)
			invalid('fingerprint', `unsupported ${n.security} fingerprint`);
	}
	if (n.protocol == 'vless' && !vless_encryption_ok(n.encryption))
		invalid('encryption', 'unsupported VLESS encryption');
	if (n.transport == 'xhttp' && n.xhttp_mode != null && index(XHTTP_MODES, n.xhttp_mode) < 0)
		invalid('xhttp_mode', 'unsupported XHTTP mode');
	if (n.protocol == 'shadowsocks' && substr(n.method ?? '', 0, 12) == '2022-blake3-' && n.password != null)
		if (!ss2022_password_ok(n))
			invalid('password', 'invalid SS2022 key length or multi-key combination');
}

// 05 校验规则 6 beyond the schema's own required/requires_when checks.
function check_node(n, at, errors) {
	// WireGuard uses its own encrypted UDP peer, not the retained stream/security fields.
	if (n.protocol == 'wireguard')
		return;
	if (n.protocol == 'hysteria') {
		if (n.transport != 'hysteria')
			push(errors, { field: at + '.transport', code: 'conflict', detail: 'Hysteria requires hysteria transport' });
		if (n.security != 'tls')
			push(errors, { field: at + '.security', code: 'conflict', detail: 'Hysteria requires TLS' });
	}
	// SOCKS/HTTP credentials are optional as a pair; never include either value in diagnostics.
	if (index([ 'socks', 'http' ], n.protocol) >= 0 && (unset(n.username) != unset(n.password))) {
		let missing = unset(n.username) ? 'username' : 'password';
		push(errors, { field: at + '.' + missing, code: 'required',
			detail: `${missing} is required for ${uc(n.protocol)} authentication` });
	}
	check_xray_values(n, at, errors);
	if (index([ 'vless', 'vmess' ], n.protocol) >= 0 && n.uuid != null) {
		// Xray hashes short IDs; longer IDs must be UUID hex, without fixed hyphen positions (docs/05 rule 7).
		let size = length(n.uuid);
		let short_id = size >= 1 && size <= 30;
		let hex_id = size >= 32 && size <= 36 && match(replace(n.uuid, /-/g, ''), /^[0-9a-fA-F]{32}$/) != null;
		if (!short_id && !hex_id)
			push(errors, { field: at + '.uuid', code: 'invalid_uuid' });
	}

	// Only VLESS renders flow; leftover Vision fields on other protocols are inert (docs/05).
	// UDP/443 Vision falls through to the same outbound path in Xray.
	if (n.protocol == 'vless' && n.mux
		&& index([ 'xtls-rprx-vision', 'xtls-rprx-vision-udp443' ], n.flow) >= 0)
		push(errors, { field: at + '.mux', code: 'conflict', detail: `Mux is incompatible with ${n.flow}` });

	if (n.protocol == 'shadowsocks' && n.method != null && index(SS_METHODS, n.method) < 0)
		push(errors, { field: at + '.method', code: 'unsupported_method',
			detail: `"${n.method}" is not a supported shadowsocks method` });

	// The format rules below mirror what Xray v26.9.30 rejects at startup (docs/05 rule 6).
	if (n.reality_pbk != null && !match(n.reality_pbk, /^[A-Za-z0-9_-]{43}$/))
		push(errors, { field: at + '.reality_pbk', code: 'invalid_reality_key',
			detail: 'must be a 32-byte key in unpadded base64url (43 characters)' });

	if (n.reality_sid != null && !match(n.reality_sid, /^([0-9a-fA-F][0-9a-fA-F]){0,8}$/))
		push(errors, { field: at + '.reality_sid', code: 'invalid_short_id',
			detail: 'must be hex with an even length of at most 16 characters' });

	if (n.pinned_cert_sha256 != null) {
		for (let v in split(n.pinned_cert_sha256, ',')) {
			v = trim(v);

			if (v != '' && !match(replace(v, /:/g, ''), /^[0-9a-fA-F]{64}$/)) {
				push(errors, { field: at + '.pinned_cert_sha256', code: 'invalid_cert_hash',
					detail: `"${v}" is not a SHA-256 hex digest` });
				break;
			}
		}
	}

	let plaintext = (n.protocol == 'vless' && (n.encryption == null || n.encryption == 'none'))
		|| n.protocol == 'trojan';

	if (plaintext && n.security == 'none' && !private_ipv4(n.address))
		push(errors, { field: at + '.security', code: 'insecure_transport',
			detail: `${n.protocol} without TLS/REALITY is only allowed to a private IPv4 address` });
}

// Validates one already-decoded node without reading UCI or mutating the input.
export function validate_node(node) {
	let errors = [];

	if (type(node) != 'object')
		return [ { field: 'node', code: 'invalid_value', detail: 'node must be an object' } ];

	let normalized = normalize_section(SCHEMA.node, node, 'node', errors);
	check_node(normalized, 'node', errors);

	return errors;
};

// Resolve only identical legacy pairs or one nonempty pair; never merge partial groups.
// The copy is normalized below, so reading and validation cannot migrate persisted UCI.
function explicit_proxy_main(raw, errors) {
	let main = { ...(raw ?? {}) };
	// Only an absent field is legacy. Empty/invalid values must not disable authentication.
	if (main.proxy_auth_enabled == null) {
		let retained = false;
		for (let prefix in [ 'proxy', 'socks', 'http' ])
			for (let key in [ 'username', 'password' ])
				if (!unset(main[prefix + '_' + key])) retained = true;
		if (retained) main.proxy_auth_enabled = '1';
	}
	else if (type(main.proxy_auth_enabled) != 'string' || (main.proxy_auth_enabled != '0' && main.proxy_auth_enabled != '1'))
		push(errors, { field: 'main.proxy_auth_enabled', code: 'invalid_bool', detail: 'must be explicitly 0 or 1' });
	if (!unset(main.proxy_username) && !unset(main.proxy_password))
		return main;
	let socks = [ unset(main.socks_username) ? null : main.socks_username, unset(main.socks_password) ? null : main.socks_password ];
	let http = [ unset(main.http_username) ? null : main.http_username, unset(main.http_password) ? null : main.http_password ];
	let socks_set = !unset(socks[0]) || !unset(socks[1]);
	let http_set = !unset(http[0]) || !unset(http[1]);
	if (socks_set && http_set && (socks[0] != http[0] || socks[1] != http[1])) {
		if (main.proxy_auth_enabled != '0')
			push(errors, { field: 'main.proxy_credentials', code: 'migration_conflict',
				detail: 'legacy credential pairs differ; configure a complete shared username and password' });
		return main;
	}
	if (!unset(main.proxy_username) || !unset(main.proxy_password))
		return main;
	let pair = socks_set ? socks : http;
	main.proxy_username = pair[0];
	main.proxy_password = pair[1];
	return main;
}

function check_explicit_proxy(main, errors) {
	if ((main.proxy_auth_enabled == true || main.proxy_username != null || main.proxy_password != null)
		&& !length(filter(errors, e => e.field == 'main.proxy_credentials')))
		for (let name in [ 'proxy_username', 'proxy_password' ])
			if (main[name] == null)
				push(errors, { field: 'main.' + name, code: 'required', detail: 'both credentials are required when authentication is enabled; otherwise both must be set or both absent' });
	let used = {};
	let reserved = [ C.DNS_PORT, C.CHINADNS_PORT, C.TPROXY_PORT, C.HTTP_PORT, ...C.DNS_TUNNEL_PORTS ];
	for (let protocol in [ 'socks', 'http' ]) {
		if (main[protocol + '_enabled'] != true)
			continue;

		let port = main[protocol + '_port'];
		if (port != null && (index(reserved, port) >= 0 || used['' + port]))
			push(errors, { field: 'main.' + protocol + '_port', code: 'port_conflict', detail: 'conflicts with an internal or enabled explicit listener' });
		used['' + port] = true;
	}
}

function check_main(snap, errors, warnings) {
	let m = snap.main;

	if (!m.enabled)
		return;

	if (m.node == null) {
		push(errors, { field: 'main.node', code: 'required', detail: 'node must be set when enabled=1' });
		return;
	}

	let n = snap.nodes[m.node];

	if (n == null) {
		push(errors, { field: 'main.node', code: 'unknown_node', detail: `node ${m.node} does not exist` });
		return;
	}

	// 05 rule 1 says both "must be a non-stale node" and "a stale node may be used, with a
	// warning"; the second reading is implemented. TODO(design): resolve the contradiction.
	if (n.stale)
		push(warnings, { field: 'main.node', code: 'NODE_STALE_IN_USE', detail: `node ${m.node} is stale` });
}

// ------------------------------------------------------------------ public API

// Keep singleton names in one place for normalization and both raw readers (docs/05, docs/06).
const SINGLETON_SECTIONS = [ 'main', 'dns', 'update', 'probe', 'sub', 'stats' ];
// sub.failover is a global switch and must never be inherited by subscriptions.
const SUBSCRIPTION_INHERITED = [ 'interval_hours', 'fetch_via', 'user_agent' ];

// raw: { main, dns, update, probe, sub, stats: option objects (or null when the section is absent),
//        hosts: [option objects in file order],
//        subscriptions: { name: options }, nodes: { name: options } }
// Pure. Result: { ok, snapshot | errors, warnings }.
// TODO(design): 12 shows only { ok, snapshot } / { ok, errors }; `warnings` (event code
// NODE_STALE_IN_USE etc.) is added so a caller can log them, since config.uc must not.
export function normalize(raw) {
	let errors = [], warnings = [];
	let snap = {};
	let main = { ...(raw.main ?? {}) };
	// Public LuCI option wins, especially explicit 0 over a legacy internal 1.
	if (main.revoke_transparent_tcp != null)
		main.tcp_revoke = main.revoke_transparent_tcp;

	for (let s in SINGLETON_SECTIONS)
		snap[s] = normalize_section(SCHEMA[s], s == 'main' ? explicit_proxy_main(main, errors) : (raw[s] ?? {}), s, errors);

	snap.hosts = [];

	for (let i, h in raw.hosts ?? [])
		push(snap.hosts, normalize_section(SCHEMA.host, h, `host[${i}]`, errors));

	for (let kind in [ 'subscription', 'node' ]) {
		let coll = kind + 's';
		let re = (kind == 'node') ? NODE_NAME_RE : SUBSCRIPTION_NAME_RE;
		let src = raw[coll] ?? {};

		snap[coll] = {};

		// Nodes follow UCI file order; the same file remains deterministic.
		// Subscription ordering is unchanged.
		let names = kind == 'node' ? keys(src) : sort(keys(src));
		for (let name in names) {
			if (match(name, re) == null)
				push(errors, { field: `${kind}.${name}`, code: 'invalid_name',
					detail: `section name must match ${kind == 'node' ? 'n_<32 hex>' : 's_<8 hex>'}` });

			let section = normalize_section(SCHEMA[kind], src[name], `${kind}.${name}`, errors);
			if (kind == 'subscription')
				// Resolve inheritance once, after validation. Nullish coalescing preserves explicit 0.
				for (let field in SUBSCRIPTION_INHERITED)
					section[field] ??= snap.sub[field];
			snap[coll][name] = section;
		}
	}

	check_hosts(snap.hosts, raw.hosts ?? [], errors);

	for (let name, n in snap.nodes)
		check_node(n, `node.${name}`, errors);

	check_explicit_proxy(snap.main, errors);
	check_main(snap, errors, warnings);

	if (length(errors))
		return { ok: false, errors: errors, warnings: warnings };

	return { ok: true, snapshot: snap, warnings: warnings };
};

function strip(section) {
	let o = {};

	for (let k in keys(section))
		if (substr(k, 0, 1) != '.')
			o[k] = section[k];

	return o;
}

// The subscription writer uses an isolated package name to avoid pending LuCI deltas (docs/06).
// Share the section inventory so newly supported sections cannot disappear on that path.
export function read_raw(cursor, package_name) {
	let raw = { hosts: [], subscriptions: {}, nodes: {} };

	for (let s in SINGLETON_SECTIONS) {
		let sec = cursor.get_all(package_name, s);

		raw[s] = sec ? strip(sec) : null;
	}

	cursor.foreach(package_name, 'host', s => { push(raw.hosts, strip(s)); });
	cursor.foreach(package_name, 'subscription', s => { raw.subscriptions[s['.name']] = strip(s); });
	cursor.foreach(package_name, 'node', s => { raw.nodes[s['.name']] = strip(s); });

	return raw;
};

// Reads /etc/config/aetherproxy (or the cursor's confdir) and returns normalize()'s result.
// TODO(design): `lan_ifaces` existence (05 rule 5) is a precheck that needs the live system
// and is not done here.
export function load(cursor) {
	return normalize(read_raw(cursor, C.UCI_PACKAGE));
};
