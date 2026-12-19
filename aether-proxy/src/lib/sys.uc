'use strict';

// The only module allowed to spawn processes (docs/12 rule 2) or write files (rule 3).

import * as fs from 'fs';
import * as C from 'aetherproxy.const';
import * as log from 'aetherproxy.log';

// Fixed input and argv; exec leaves pclose waiting for gzip itself, not a wrapper.
const CONFIG_COMMAND = 'exec gzip -dc /proc/config.gz';
const MAX_CONFIG_BYTES = 2097152;
const READ_BYTES = 8192;

// A file-style boolean close result proves neither wait nor successful exit.
function close_config_process(pipe) {
	try {
		let status;
		if (type(pipe.pclose) == 'function') status = pipe.pclose();
		else status = pipe.close();
		return type(status) == 'int' ? status : null;
	}
	catch (e) { return null; } // Caller reports unconfirmed cleanup/exit as failure.
}

// No caller-controlled command or path; preserve complete-stream evidence.
export function read_kernel_config() {
	let pipe = fs.popen(CONFIG_COMMAND, 'r');
	if (pipe == null) return { status: 'error', detail: 'Cannot open the running kernel config decoder' };
	let chunks = [], bytes = 0, eof = false, overflow = false, failure = null;
	try {
		for (;;) {
			// A null/empty read with a fresh error (including EINTR) is not EOF.
			fs.error();
			let chunk = pipe.read(min(READ_BYTES, MAX_CONFIG_BYTES - bytes + 1));
			let error = fs.error();
			if (error != null) { failure = 'Cannot read the running kernel config'; break; }
			if (chunk == null || chunk == '') { eof = true; break; }
			if (type(chunk) != 'string') { failure = 'Invalid running kernel config stream'; break; }
			bytes += length(chunk);
			if (bytes > MAX_CONFIG_BYTES) { overflow = true; break; }
			push(chunks, chunk);
		}
	}
	catch (e) { failure = 'Cannot read the running kernel config'; }
	// Close/reap even on overflow or read failure; closing the read end prevents
	// gzip from remaining blocked writing an over-limit pipe.
	let status = close_config_process(pipe);
	if (overflow)
		return { status: 'unknown', detail: status == null
			? 'Running kernel config exceeds size limit; process exit unconfirmed'
			: 'Running kernel config exceeds size limit' };
	if (failure != null || !eof || type(status) != 'int' || status != 0)
		return { status: 'error', detail: failure ?? (status == null
			? 'Running kernel config process exit is unconfirmed'
			: 'Cannot decode the running kernel config') };
	return { text: join('', chunks) };
};

let last_error = null;
let last_lock_retryable = false;

// fs.open() and fs.popen() failures do not always set fs.error() in ucode 2025.07.18
// (verified on the pinned build), so never print it bare.
function fs_err() {
	return fs.error() ?? 'unknown error';
}

// Only redirection and exec: no timer children, result frames or handshake files.
// GNU timeout always sees the fixed /bin/sh command, never caller-controlled argv
// in its verbose diagnostics. The target shell restores the original LC_ALL.
const WRAPPER = join(' ', [
	'd=$1; timeout=$2; gnu=$3; shift 3;',
	'exec 2>"$d/wrapper" || exit 125;',
	'exec >"$d/stdout" || exit 125;',
	': >"$d/stderr" || exit 125; : >"$d/supervisor" || exit 125;',
	'if [ "$timeout" = "-" ]; then exec "$@" </dev/null 2>"$d/stderr"; fi;',
	'locale_set=${LC_ALL+set}; locale_value=${LC_ALL-};',
	'LC_ALL=C; export LC_ALL;',
	'exec "$gnu" --foreground --verbose -k 1 -- "$timeout" /bin/sh -c \'',
	'  d=$1; locale_set=$2; locale_value=$3; shift 3;',
	'  exec 2>"$d/stderr" || exit 125;',
	'  if [ "$locale_set" = set ]; then LC_ALL=$locale_value; export LC_ALL; else unset LC_ALL; fi;',
	'  exec "$@" </dev/null;',
	'\' sh "$d" "$locale_set" "$locale_value" "$@" 2>"$d/supervisor";'
]);
const RUN_FILES = [ 'stdout', 'stderr', 'wrapper', 'supervisor' ];
// C-locale GNU diagnostics for our fixed intermediary, not the target program.
const TIMEOUT_TERM = "timeout-coreutils: sending signal TERM to command '/bin/sh'\n";
const TIMEOUT_KILL = "timeout-coreutils: sending signal KILL to command '/bin/sh'\n";

function random_hex(n) {
	let fp = fs.open(C.RANDOM_DEVICE, 'r');
	if (fp == null)
		return { ok: false, error: `open ${C.RANDOM_DEVICE}: ${fs_err()}` };
	let bytes = fp.read(n);
	let rerr = fs.error();
	let closed = fp.close();
	if (!closed || bytes == null || length(bytes) != n)
		return { ok: false, error: `read ${C.RANDOM_DEVICE}: ${rerr ?? fs_err()}` };
	let out = '';
	for (let i = 0; i < n; i++)
		out += sprintf('%02x', ord(bytes, i));
	return { ok: true, hex: out };
}

function create_run_dir() {
	for (let attempt = 0; attempt < 8; attempt++) {
		let rnd = random_hex(12);
		if (!rnd.ok)
			return rnd;
		let path = `${C.TMP_DIR}/aether-proxy-run.${rnd.hex}`;
		// Exclusive 0700 mkdir keeps capture files inaccessible to other users even under
		// a loose caller umask, without mutating the umask inherited by the target command.
		if (fs.mkdir(path, 0700))
			return { ok: true, path };
		let err = fs_err();
		if (err != 'File exists')
			return { ok: false, error: `cannot create ${path}: ${err}` };
	}
	return { ok: false, error: `cannot create private temp dir in ${C.TMP_DIR}: too many collisions` };
}

function cleanup_run_dir(dir) {
	let errors = [];
	for (let name in RUN_FILES) {
		let path = `${dir}/${name}`;
		if (fs.lstat(path) != null && !fs.unlink(path))
			push(errors, `cannot remove ${path}: ${fs_err()}`);
	}
	if (!fs.rmdir(dir))
		push(errors, `cannot remove ${dir}: ${fs_err()}`);
	return errors;
}

// Keep logged stderr bounded without losing the original command's captured stderr.
function first_line(s, max) {
	let line = split(trim(s ?? ''), '\n')[0];

	return length(line) > max ? substr(line, 0, max) : line;
}

// Redact URL credentials before formatting either command diagnostics or stderr.
// Match embedded URLs too (e.g. --url=https://...), and remove fragments as they may
// carry the same secrets as queries. Execution arguments and captured output stay intact.
function redact_urls(text) {
	return replace(text, /[a-zA-Z][a-zA-Z0-9+.-]*:\/\/[^[:space:]"'<>]+/g, url => {
		let clean = split(url, /[?#]/)[0];
		return replace(clean, /(:\/\/)[^/]*@/, '$1');
	});
}

function monotonic_ms() {
	let now = clock(true);
	return now == null ? null : now[0] * 1000 + now[1] / 1000000;
}

// run(argv, opts) -> { code, stdout, stderr, timed_out, wrapper_failed, ... }
// Only exact supervisor signal evidence plus status 124/137 proves a timeout.
// Self-exits 124/125/137 remain command results. No uncertain execution is replayed.
function run(argv, opts) {
	if (type(argv) != 'array' || !length(argv))
		die('sys.run: argv must be a non-empty array');

	opts ??= {};

	let args = map(argv, a => `${a}`);
	let started = monotonic_ms();
	let timeout = opts.timeout == null ? '-' : `${opts.timeout}`;
	// Zero means immediate expiry here, but disables the timer in GNU timeout.
	if (timeout == '0') timeout = '0.000001';
	let res = { code: 125, stdout: '', stderr: '', timed_out: false,
		wrapper_failed: true, not_started: false, supervisor_code: null,
		supervisor_stderr: '', wrapper_stderr: '' };
	let created = create_run_dir();
	if (!created.ok) {
		res.wrapper_stderr = created.error;
		res.not_started = true;
	}
	else {
		let dir = created.path;
		// system() retries waitpid() on EINTR; popen reads can be cut short by
		// uloop's non-SA_RESTART SIGCHLD handler. Capture files avoid that race.
		let wrc = system([ 'sh', '-c', WRAPPER, 'sh', dir, timeout, C.GNU_TIMEOUT, ...args ]);
		let valid_status = type(wrc) == 'int' && wrc >= 0 && wrc <= 255;
		res.wrapper_failed = !valid_status;
		if (valid_status)
			res.code = wrc;
		if (timeout != '-')
			res.supervisor_code = wrc;
		for (let field, file in { stdout: 'stdout', stderr: 'stderr',
			supervisor_stderr: 'supervisor', wrapper_stderr: 'wrapper' }) {
			let text = fs.readfile(`${dir}/${file}`);
			if (text == null) {
				res.wrapper_failed = true;
				res[field] = `cannot read ${dir}/${file}: ${fs_err()}`;
			}
			else
				res[field] = text;
		}

		let evidence = timeout != '-' && (res.supervisor_stderr == TIMEOUT_TERM ||
			res.supervisor_stderr == TIMEOUT_TERM + TIMEOUT_KILL);
		if (res.wrapper_stderr != '' || (res.supervisor_stderr != '' && !evidence) ||
		    (evidence && wrc != 124 && wrc != 137))
			res.wrapper_failed = true;
		if (evidence && !res.wrapper_failed) {
			res.code = 124;
			res.timed_out = true;
		}

		let cleanup_errors = cleanup_run_dir(dir);
		if (length(cleanup_errors)) {
			res.wrapper_failed = true;
			res.wrapper_stderr += `\n${join('; ', cleanup_errors)}`;
		}
	}
	if (res.wrapper_failed)
		res.code = 125;

	let ended = monotonic_ms();
	// TODO(design): no clock-failure policy is specified; keep command semantics and
	// report zero rather than fall back to wall time (which can jump backwards).
	let ms = started == null || ended == null ? 0 : max(0, ended - started);
	let cmd = join(' ', map(args, redact_urls));
	log.event('debug', 'CMD_RUN', { cmd, rc: res.code, ms });

	if (res.code != 0 && !opts.quiet) {
		let args = {
			cmd,
			rc: res.code,
			stderr: first_line(redact_urls(res.stderr), 200)
		};
		if (res.supervisor_code != null)
			args.supervisor_code = res.supervisor_code;
		if (res.supervisor_stderr != '')
			args.supervisor_stderr = first_line(redact_urls(res.supervisor_stderr), 200);
		if (res.wrapper_stderr != '')
			args.wrapper_stderr = first_line(redact_urls(res.wrapper_stderr), 200);
		if (res.wrapper_failed) {
			args.wrapper_failed = true;
			args.failure_kind = 'wrapper';
			args.not_started = res.not_started;
		}
		if (res.timed_out)
			args.timed_out = true;

		log.event('error', 'CMD_FAILED', args);
	}

	return res;
}

// Writes to a temp file next to the target and renames over it, so readers never see
// a partial file. Returns true, or null on failure (reason in error()).
// TODO(design): 09 has no event code for filesystem errors, so this does not log;
// callers must record the failure with a code that fits their context.
function write_atomic(path, content, metadata) {
	let pid = fs.readlink('/proc/self');
	let tmp = `${path}.tmp.${pid ?? 'x'}`;
	// Exclusive creation never follows a residue symlink left by a killed writer.
	let fp = fs.open(tmp, 'wxe', 0600);

	if (!fp) {
		last_error = `open ${tmp}: ${fs_err()}`;
		return null;
	}

	let ok = fp.write(content);
	let werr = fs.error();

	// close() flushes; a failure here (e.g. ENOSPC) must also abort the rename.
	let cok = fp.close();

	if (ok != length(content) || !cok) {
		last_error = `write ${tmp}: ${werr ?? fs_err()}`;
		if (!fs.unlink(tmp))
			last_error += `; unlink ${tmp}: ${fs_err()}`;
		return null;
	}

	// Apply ownership before permissions (chown may clear set-id bits), before publication.
	if (metadata != null) {
		let st = fs.stat(tmp);
		let owner_ok = st != null;
		if (owner_ok && (st.uid != metadata.uid || st.gid != metadata.gid))
			owner_ok = fs.chown(tmp, metadata.uid, metadata.gid);
		if (!owner_ok || !fs.chmod(tmp, metadata.mode)) {
			last_error = `metadata ${tmp}: ${fs_err()}`;
			if (!fs.unlink(tmp))
				last_error += `; unlink ${tmp}: ${fs_err()}`;
			return null;
		}
	}

	if (!fs.rename(tmp, path)) {
		last_error = `rename ${tmp} -> ${path}: ${fs_err()}`;
		if (!fs.unlink(tmp))
			last_error += `; unlink ${tmp}: ${fs_err()}`;
		return null;
	}

	last_error = null;
	return true;
}

// mkdir -p. Returns true, or null on failure (reason in error()).
function mkdir_p(path) {
	let cur = substr(path, 0, 1) == '/' ? '' : '.';

	for (let part in split(path, '/')) {
		if (part == '')
			continue;

		cur += '/' + part;

		let st = fs.stat(cur);

		if (st != null) {
			if (st.type == 'directory')
				continue;

			last_error = `${cur} exists and is not a directory`;
			return null;
		}

		if (!fs.mkdir(cur)) {
			let detail = fs_err();
			let existing = fs.stat(cur);
			if (existing != null && existing.type == 'directory')
				continue;
			last_error = `mkdir ${cur}: ${detail}`;
			return null;
		}
	}

	last_error = null;
	return true;
}

// Opens and holds a non-blocking exclusive flock. Closing the returned handle releases it.
function lock(path) {
	last_lock_retryable = false;
	let parent = substr(path, 0, rindex(path, '/'));
	if (parent != '' && !mkdir_p(parent))
		return null;

	// 'e' = O_CLOEXEC: children spawned while the lock is held (chinadns-ng during startup)
	// must not inherit it, or an orphan keeps the lock after a SIGKILLed daemon.
	let fp = fs.open(path, 'ae');
	if (fp == null) {
		last_error = `open lock ${path}: ${fs_err()}`;
		return null;
	}

	if (!fp.lock('xn')) {
		let detail = fs_err();
		// Retry policy follows the failure stage, not errno or diagnostic text.
		// A valid handle's flock failure gets a bounded retry budget, even if
		// the underlying cause is permanent. This does not establish contention.
		last_lock_retryable = true;
		last_error = `lock ${path}: ${detail}`;
		fp.close();
		return null;
	}

	last_error = null;
	return fp;
}

// Only call for application-owned scratch directories, under config lock.
function clean_tmp_files(dir, recursive, pattern) {
	let directory = fs.stat(dir);
	if (directory == null) {
		let detail = fs_err();
		if (detail == 'No such file or directory')
			return true;
		last_error = `stat ${dir}: ${detail}`;
		return null;
	}
	let paths = fs.glob(dir + '/' + (pattern ?? '*'));
	if (paths == null) {
		last_error = `list ${dir}: ${fs_err()}`;
		return null;
	}
	for (let path in paths) {
		let st = fs.lstat(path);
		if (st?.type == 'directory' && recursive) {
			if (!clean_tmp_files(path, true))
				return null;
		}
		else if (match(path, /\.tmp\.[^/]+$/) && !fs.unlink(path)) {
			last_error = `unlink ${path}: ${fs_err()}`;
			return null;
		}
	}
	return true;
}

function error() {
	return last_error;
}

// Read immediately after a failed lock(); later lock calls reset this flag.
// True means the failure stage permits bounded retries, not proven contention.
function lock_retryable() {
	return last_lock_retryable;
}

// Prefix fixture roots exactly as callers historically did: remove one trailing slash.
function system_path(root, path) {
	return root == '' ? path : replace(root, /\/$/, '') + path;
}

export { run, write_atomic, mkdir_p, lock, lock_retryable, clean_tmp_files, error, fs_err, system_path };
