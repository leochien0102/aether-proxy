#!/usr/bin/env ucode
'use strict';

// rpcd ucode plugin for the `aetherproxy` ubus object (docs/10 "rpcd 插件").
//
// Thin layer per docs/10 "分层": validate arguments (whitelist + regex), forward
// to the aether-proxy CLI, and return its JSON reply unchanged. All logic lives
// in the CLI; none may grow here.

import * as C from 'aetherproxy.const';
import * as uci from 'uci';
import * as schema from 'aetherproxy.schema';
import * as sys from 'aetherproxy.sys';

// T16.119: run after static imports have opened their source fds, in rpcd itself.
// Old backend + new LuCI can occur during upgrade or downgrade; do not make
// the RPC object disappear in that intermediate state. New backends must work.
if (C.RPCD_GUARD_SEARCH_PATH == null) {
	warn('aether-proxy: legacy backend has no rpcd fd guard; protection inactive\n');
}
else {
	let search_path = REQUIRE_SEARCH_PATH;
	REQUIRE_SEARCH_PATH = [ C.RPCD_GUARD_SEARCH_PATH ];
	try {
		let native = require('aetherproxy_guard');
		native.guard();
	}
	catch (e) {
		REQUIRE_SEARCH_PATH = search_path;
		die(`aether-proxy: rpcd fd guard failed: ${e}`);
	}
	REQUIRE_SEARCH_PATH = search_path;
}

// docs/10 "实现约定": check may need 30s (rendering + nft -c + xray -test); every
// other forwarded command must finish fast, because rpcd handles calls serially
// and long tasks must go through job_start instead.
const CHECK_TIMEOUT_SECS = 30;
const DEFAULT_TIMEOUT_SECS = 10;
// Live discovery can run two bounded version commands (docs/10 T10.4).
const COMPONENTS_TIMEOUT_SECS = 15;
// save_file may trigger a service reload on the CLI side (docs/10 "实现约定").
const SAVE_TIMEOUT_SECS = 30;
const STDERR_FORWARD_BYTES = 512;

// docs/10 "node_import": the value must look like `<scheme>://` so it can never be
// mistaken for a command-line option; it is forwarded as a single argv element regardless.
const URI_SCHEME_RE = /^[A-Za-z][A-Za-z0-9+.-]*:\/\//;
const URI_MAX_BYTES = 4096;
const LOG_LINES_MIN = 1;
// docs/10 "stats history" (T12.5): --days takes 1..USAGE_DAYS_KEEP, absent meaning the
// CLI default. Validated here so out-of-range values never reach the CLI.
const HISTORY_DAYS_MIN = 1;
const HISTORY_DAYS_MAX = C.USAGE_DAYS_KEEP;


const SERVICE_ACTIONS = [ 'start', 'stop', 'restart' ];
const MODES = filter(schema.SCHEMA.main, field => field.name == 'mode')[0].enum;
const PORT_SCOPES = filter(schema.SCHEMA.main, field => field.name == 'port_scope')[0].enum;

function valid_mode(mode) {
	return type(mode) == 'string' && index(MODES, mode) >= 0;
}

function valid_port_scope(scope) {
	return type(scope) == 'string' && index(PORT_SCOPES, scope) >= 0;
}

// docs/10 "service": restarting can outlast any RPC timeout (procd waits for
// children to exit), so the action is backgrounded and the caller polls `status`
// to learn the result.
const SERVICE_SCRIPT = '"$0" "$1" </dev/null >/dev/null 2>&1 &';

// docs/10 "仅供测试": path overrides, like the other AETHER_PROXY_TEST_* variables;
// never set in production.
function cli_path() {
	return getenv('AETHER_PROXY_TEST_RPCD_CLI') ?? C.PROG_EXEC;
}

function init_path() {
	return getenv('AETHER_PROXY_TEST_RPCD_INIT') ?? C.PROG_INIT;
}

function usage(detail) {
	return { ok: false, code: 'USAGE', detail };
}

// json() throws on bad input; that is the expected control flow here (non-JSON
// CLI output becomes a CMD_FAILED reply), so catching it is not swallowing an
// error: the reason reaches the caller in the reply.
function parse_object(text) {
	try {
		let obj = json(text);
		return type(obj) == 'object' ? obj : null;
	}
	catch (e) {
		return null;
	}
}

function cli_failure(res, timeout) {
	if (res.timed_out)
		return { ok: false, code: 'CMD_FAILED', detail: `timeout after ${timeout}s` };

	return { ok: false, code: 'CMD_FAILED', detail: `exit ${res.code}: ${substr(res.stderr ?? '', 0, STDERR_FORWARD_BYTES)}` };
}

// docs/10 "转发": execute `/usr/bin/aether-proxy <subcommand> --json` (sys.run
// argv array, no shell) and return a stdout that parses as a JSON object as-is,
// no matter the exit code — the CLI JSON already carries ok/code (e.g. `job
// start` busy reports BUSY with exit 3). Anything else becomes CMD_FAILED.
// quiet: failures are reported in the reply instead of via syslog, because
// opening the syslog with our tag would change the ident of the rpcd process.
function call_cli(argv, timeout) {
	let res = sys.run([ cli_path(), ...argv, '--json' ], { timeout, quiet: true });

	let obj = parse_object(res.stdout);
	if (obj != null)
		return obj;

	return cli_failure(res, timeout);
}

// docs/10 "job_start 的参数": args is a string array, absent meaning empty.
// Returns null when the value is not an array of strings.
function string_args(value) {
	if (value == null)
		return [];

	if (type(value) != 'array')
		return null;

	for (let i = 0; i < length(value); i++)
		if (type(value[i]) != 'string')
			return null;

	return value;
}

// Returns the `job start` argv for a (kind, args) pair from the parameter table
// in docs/10, or null when the pair violates it.
function job_argv(kind, args) {
	if (kind == 'probe_nodes') {
		if (length(args) > 256)
			return null;

		let seen = {};
		for (let i = 0; i < length(args); i++) {
			let id = args[i];
			if (match(id, schema.NODE_NAME_RE) == null || seen[id])
				return null;
			seen[id] = true;
		}

		return [ 'job', 'start', 'probe', 'nodes', ...args ];
	}

	if (kind == 'sub_update') {
		if (length(args) > 1)
			return null;
		if (length(args) == 1 && match(args[0], schema.SUBSCRIPTION_NAME_RE) == null)
			return null;

		return [ 'job', 'start', 'sub', 'update', ...args ];
	}

	if (kind == 'dns_test')
		return length(args) == 0 ? [ 'job', 'start', 'dns', 'test-direct' ] : null;

	if (kind == 'update_check')
		return length(args) == 0 ? [ 'job', 'start', 'update', 'check' ] : null;

	if (kind == 'update_data')
		return length(args) == 0 ? [ 'job', 'start', 'update', 'data' ] : null;

	if (kind == 'update_activate') {
		if (length(args) != 3 || length(args[0]) > 128 ||
			match(args[0], /^[0-9]+\.[0-9]+\.[0-9]+(_beta[0-9]+)?-r?[0-9]+$/) == null ||
			match(args[1], /^[1-9][0-9]*$/) == null || match(args[2], /^[0-9]+$/) == null)
			return null;
		return [ 'job', 'start', 'update', 'activate', ...args ];
	}

	if (kind == 'update_package') {
		// [<package>] or ["aether-xray", "--previous"] (docs/08: older UI/backend configs are unsafe).
		if (length(args) < 1 || length(args) > 2)
			return null;
		if (index(C.UPDATE_PACKAGES, args[0]) < 0)
			return null;
		if (length(args) == 2 && (args[0] != 'aether-xray' || args[1] != '--previous'))
			return null;

		return [ 'job', 'start', 'update', 'package', ...args ];
	}

	return null;
}

// `args` values are examples: rpcd derives each argument's ubus type from the value's type
// ('' string, 0 int32, [] array) and rejects calls with another type or an unknown name.
const methods = {
	version: {
		call: function(req) {
			return call_cli([ 'version' ], DEFAULT_TIMEOUT_SECS);
		},
		args: {}
	},

	status: {
		call: function(req) {
			return call_cli([ 'status' ], DEFAULT_TIMEOUT_SECS);
		},
		args: {}
	},

	update_diagnostic: {
		call: function(req) {
			if (length(filter(keys(req?.args ?? {}), key => key != 'ubus_rpc_session')))
				return usage('update_diagnostic takes no arguments');
			return call_cli([ 'update', 'diagnostic' ], COMPONENTS_TIMEOUT_SECS);
		},
		args: {}
	},

	components: {
		call: function(req) {
			if (length(filter(keys(req?.args ?? {}), key => key != 'ubus_rpc_session')))
				return usage('components takes no arguments');
			return call_cli([ 'components' ], COMPONENTS_TIMEOUT_SECS);
		},
		args: {}
	},

	// T9.10 / T16.70: thin forwards; site membership and extra_ports are checked by the CLI.
	node_use: {
		call: function(req) {
			let id = req?.args?.id;
			if (type(id) != 'string' || match(id, schema.NODE_NAME_RE) == null)
				return usage('id must match n_<32 lowercase hex>');
			let mode = req?.args?.mode;
			if (mode != null && !valid_mode(mode))
				return usage(`mode must be one of ${join('|', MODES)}`);
			let port_scope = req?.args?.port_scope;
			if (port_scope != null && !valid_port_scope(port_scope))
				return usage(`port_scope must be one of ${join('|', PORT_SCOPES)}`);
			let argv = [ 'node', 'use', id ];
			if (mode != null)
				push(argv, '--mode', mode);
			if (port_scope != null)
				push(argv, '--port-scope', port_scope);
			return call_cli(argv, C.NODE_USE_TIMEOUT_SECS);
		},
		args: { id: '', mode: '', port_scope: '' }
	},

	// T9.20 / T16.70: session metadata is ignored, just as for node_use.
	mode_use: {
		call: function(req) {
			let mode = req?.args?.mode;
			let port_scope = req?.args?.port_scope;
			if (mode == null && port_scope == null)
				return usage(`mode must be one of ${join('|', MODES)}`);
			if (mode != null && !valid_mode(mode))
				return usage(`mode must be one of ${join('|', MODES)}`);
			if (port_scope != null && !valid_port_scope(port_scope))
				return usage(`port_scope must be one of ${join('|', PORT_SCOPES)}`);
			let argv = [ 'mode', 'use' ];
			if (mode != null)
				push(argv, mode);
			if (port_scope != null)
				push(argv, '--port-scope', port_scope);
			return call_cli(argv, DEFAULT_TIMEOUT_SECS);
		},
		args: { mode: '', port_scope: '' }
	},

	probe_url: {
		call: function(req) {
			let site = req?.args?.site;
			if (type(site) != 'string' || match(site, C.PROBE_SITE_RE) == null)
				return usage('site must match [a-z0-9]{1,16}');
			// Only the forwarding deadline is read here, not probe business logic.
			let cursor = uci.cursor();
			let raw = cursor.get(C.UCI_PACKAGE, 'probe', 'timeout');
			let defaults = filter(schema.SCHEMA.probe, field => field.name == 'timeout')[0];
			let timeout = type(raw) == 'string' && match(raw, /^[0-9]+$/) != null && +raw >= 1
				? +raw : defaults.default;
			return call_cli([ 'probe', 'url', site ], timeout + C.PROBE_URL_GRACE_SECS);
		},
		args: { site: '' }
	},

	probe_sites: {
		call: function(req) {
			if (length(filter(keys(req?.args ?? {}), key => key != 'ubus_rpc_session')))
				return usage('probe_sites takes no arguments');
			return call_cli([ 'probe', 'sites' ], DEFAULT_TIMEOUT_SECS);
		},
		args: {}
	},

	service: {
		call: function(req) {
			let action = req?.args?.action;

			if (type(action) != 'string' || index(SERVICE_ACTIONS, action) < 0)
				return usage(`action must be one of ${join('|', SERVICE_ACTIONS)}`);

			// Fire and forget: the sh wrapper exits at once. A launch failure (rc
			// != 0) means nothing was started; sys.run logs it as CMD_FAILED and
			// the reply reports it instead of claiming success.
			let res = sys.run([ 'sh', '-c', SERVICE_SCRIPT, init_path(), action ], { timeout: DEFAULT_TIMEOUT_SECS });

			if (res.code != 0)
				return cli_failure(res, DEFAULT_TIMEOUT_SECS);

			return { ok: true, action: action };
		},
		args: { action: '' }
	},

	check: {
		call: function(req) {
			return call_cli([ 'check' ], CHECK_TIMEOUT_SECS);
		},
		args: {}
	},

	job_start: {
		call: function(req) {
			let a = req?.args ?? {};
			let kind = a.kind;
			let args = string_args(a.args);

			if (type(kind) != 'string')
				return usage('kind is required');

			if (args == null)
				return usage('args must be an array of strings');

			let argv = job_argv(kind, args);
			if (argv == null)
				return usage(`invalid args for kind ${kind}`);

			return call_cli(argv, DEFAULT_TIMEOUT_SECS);
		},
		args: { kind: '', args: [] }
	},

	job_status: {
		call: function(req) {
			let id = req?.args?.id;

			if (type(id) != 'string' || match(id, C.JOB_ID_RE) == null)
				return usage('id must match j_<seconds>_<pid>');

			return call_cli([ 'job', 'status', id ], DEFAULT_TIMEOUT_SECS);
		},
		args: { id: '' }
	},

	events: {
		call: function(req) {
			let a = req?.args ?? {};
			let since = a.since;
			let level = a.level;
			let argv = [ 'events' ];

			// Absent equals not sent; 0 is a valid timestamp and must survive.
			if (since != null) {
				if (type(since) != 'int' || since < 0)
					return usage('since must be a non-negative integer timestamp');
				push(argv, '--since', `${since}`);
			}

			if (level != null) {
				if (type(level) != 'string' || index(C.EVENT_LEVELS, level) < 0)
					return usage(`level must be one of ${join('|', C.EVENT_LEVELS)}`);
				push(argv, '--level', level);
			}

			return call_cli(argv, DEFAULT_TIMEOUT_SECS);
		},
		args: { since: 0, level: '' }
	},

	// T8.5 (docs/10 「rpcd 插件」): read-only forwarding of the latest node probe
	// results; the LuCI nodes page polls this while a probe job is running.
	// T8.8: read-only inventory, with the ordinary 10-second forwarding timeout.
	stats: {
		call: function(req) {
			return call_cli([ 'stats' ], DEFAULT_TIMEOUT_SECS);
		},
		args: {}
	},

	// T12.5 (docs/10 "stats history"): read-only daily usage history for the overview
	// heatmap; not part of the 5-second stats poll. The reply is the CLI JSON unchanged,
	// including `enabled: false` with the switch off.
	stats_history: {
		call: function(req) {
			let days = req?.args?.days;
			let argv = [ 'stats', 'history' ];

			if (days != null) {
				if (type(days) != 'int' || days < HISTORY_DAYS_MIN || days > HISTORY_DAYS_MAX)
					return usage(`days must be an integer between ${HISTORY_DAYS_MIN} and ${HISTORY_DAYS_MAX}`);
				push(argv, '--days', `${days}`);
			}

			return call_cli(argv, DEFAULT_TIMEOUT_SECS);
		},
		args: { days: 0 }
	},

	// T16.3: monthly quota is display-only; forward to CLI, never UCI/reload.
	stats_quota: {
		call: function(req) {
			let a = req?.args ?? {};
			if (type(a.action) != 'string' || index([ 'show', 'set', 'clear' ], a.action) < 0)
				return usage('action must be one of show|set|clear');
			let argv = [ 'stats', 'quota' ];
			if (a.action == 'set') {
				if (type(a.bytes) != 'int' || a.bytes < C.QUOTA_MIN_BYTES || a.bytes > C.QUOTA_MAX_BYTES)
					return usage('bytes must be an integer between 1 GB and 100000 GB');
				push(argv, 'set', `${a.bytes}`);
			}
			else if (a.action == 'clear')
				push(argv, 'clear');
			// show maps to the bare command: CLI has no "show" subcommand.
			return call_cli(argv, DEFAULT_TIMEOUT_SECS);
		},
		// rpcd's integer example 64 explicitly selects int64, not default int32.
		args: { action: '', bytes: 64 }
	},

	data_status: {
		call: function(req) {
			return call_cli([ 'data', 'status' ], DEFAULT_TIMEOUT_SECS);
		},
		args: {}
	},

	sub_status: {
		call: function(req) {
			return call_cli([ 'sub', 'status' ], DEFAULT_TIMEOUT_SECS);
		},
		args: {}
	},

	// T8.12b (docs/10 Dashboard part 2): request a monitor round, not a node probe job.
	probe_now: {
		call: function(req) {
			return call_cli([ 'probe', 'now' ], DEFAULT_TIMEOUT_SECS);
		},
		args: {}
	},

	probe_results: {
		call: function(req) {
			return call_cli([ 'probe', 'results' ], DEFAULT_TIMEOUT_SECS);
		},
		args: {}
	},

	// T8.2 (docs/10 "rpcd 插件"): log / node_import / list_file / save_file. All
	// validation beyond the whitelist (line counts, sizes) happens in the CLI.
	log: {
		call: function(req) {
			let a = req?.args ?? {};
			let source = a.source;
			let lines = a.lines;
			let argv = [ 'log' ];

			if (source != null) {
				if (type(source) != 'string' || index(C.LOG_SOURCES, source) < 0)
					return usage(`source must be one of ${join('|', C.LOG_SOURCES)}`);
				push(argv, '--source', source);
			}

			if (lines != null) {
				if (type(lines) != 'int' || lines < LOG_LINES_MIN || lines > C.LOG_LINES_MAX)
					return usage(`lines must be an integer between ${LOG_LINES_MIN} and ${C.LOG_LINES_MAX}`);
				push(argv, '--lines', `${lines}`);
			}

			return call_cli(argv, DEFAULT_TIMEOUT_SECS);
		},
		args: { source: '', lines: 0 }
	},

	// T13.4: application files only; the ACL grants this method to writers.
	log_clear: {
		call: function(req) {
			return call_cli([ 'log', 'clear' ], DEFAULT_TIMEOUT_SECS);
		},
		args: {}
	},

	// T16.9: truncation uses the CLI startup marker; no runtime paths cross RPC.
	log_truncate: {
		call: function(req) {
			for (let key in keys(req?.args ?? {}))
				if (key != 'ubus_rpc_session')
					return usage('log_truncate takes no parameters');
			return call_cli([ 'log', 'truncate' ], DEFAULT_TIMEOUT_SECS);
		},
		args: {}
	},

	// T9.13 (docs/10 "node parse"): read-only, with the same URI gate as import.
	node_parse: {
		call: function(req) {
			let uri = req?.args?.uri;
			if (type(uri) != 'string' || length(uri) > URI_MAX_BYTES || match(uri, URI_SCHEME_RE) == null)
				return usage(`uri must be a node share URI (at most ${URI_MAX_BYTES} bytes)`);
			return call_cli([ 'node', 'parse', uri ], DEFAULT_TIMEOUT_SECS);
		},
		args: { uri: '' }
	},

	node_import: {
		call: function(req) {
			let uri = req?.args?.uri;

			if (type(uri) != 'string' || length(uri) > URI_MAX_BYTES || match(uri, URI_SCHEME_RE) == null)
				return usage(`uri must be a node share URI (at most ${URI_MAX_BYTES} bytes)`);

			return call_cli([ 'node', 'import', uri ], DEFAULT_TIMEOUT_SECS);
		},
		args: { uri: '' }
	},

	list_file: {
		call: function(req) {
			let name = req?.args?.name;

			if (type(name) != 'string' || index(C.CUSTOM_LIST_NAMES, name) < 0)
				return usage(`name must be one of ${join('|', C.CUSTOM_LIST_NAMES)}`);

			return call_cli([ 'custom', 'get', name ], DEFAULT_TIMEOUT_SECS);
		},
		args: { name: '' }
	},

	save_file: {
		call: function(req) {
			let a = req?.args ?? {};
			let name = a.name;
			let content = a.content;

			if (type(name) != 'string' || index(C.CUSTOM_LIST_NAMES, name) < 0)
				return usage(`name must be one of ${join('|', C.CUSTOM_LIST_NAMES)}`);

			if (type(content) != 'string' || length(content) > C.CUSTOM_MAX_BYTES)
				return usage(`content must be a string of at most ${C.CUSTOM_MAX_BYTES} bytes`);

			// The CLI validates and saves; it may reload the service, hence the longer budget.
			return call_cli([ 'custom', 'set', name, '--content', content ], SAVE_TIMEOUT_SECS);
		},
		args: { name: '', content: '' }
	}
};

return { aetherproxy: methods };
