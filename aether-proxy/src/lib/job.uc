'use strict';

// Long-running commands are detached as job workers; all job-file I/O lives here.
// Worker results and failure events follow docs/10 "Jobs" and docs/09 CMD_FAILED.

import * as fs from 'fs';
import * as C from 'aetherproxy.const';
import * as log from 'aetherproxy.log';
import * as sys from 'aetherproxy.sys';
import { fs_err as fs_error, system_path } from 'aetherproxy.sys';

const ENV_RUN_DIR = 'AETHER_PROXY_JOB_RUN_DIR';
const ENV_SYS_ROOT = 'AETHER_PROXY_JOB_SYS_ROOT';
const ENV_BIN_DIR = 'AETHER_PROXY_JOB_BIN_DIR';
// Allow the detached worker to publish its PID, but do not retain abandoned launches forever.
const STARTUP_GRACE_SECS = 10;

function context(opts) {
	opts ??= {};
	let root = opts.sys_root ?? '';
	let bin_dir = opts.bin_dir ?? null;
	if (bin_dir == '')
		bin_dir = null;
	return {
		root,
		run_dir: opts.run_dir ?? system_path(root, C.RUN_DIR),
		bin_dir
	};
}

function jobs_dir(ctx) {
	return `${ctx.run_dir}/${C.JOBS_SUBDIR}`;
}

function job_path(ctx, id) {
	return `${jobs_dir(ctx)}/${id}${C.JOB_FILE_SUFFIX}`;
}

function report_fs(op, path, detail) {
	log.event('error', 'FS_FAILED', { op, path, detail });
}

function write_job(ctx, job) {
	let path = job_path(ctx, job.id);
	if (!sys.write_atomic(path, sprintf('%.J', job) + '\n')) {
		let detail = sys.error() ?? 'unknown error';
		report_fs('write', path, detail);
		return { ok: false, detail: `write ${path}: ${detail}` };
	}
	return { ok: true };
}

function read_job_file(path) {
	let text = fs.readfile(path);
	if (text == null) {
		let detail = fs_error();
		return { ok: false, missing: detail == 'No such file or directory', detail: `read ${path}: ${detail}` };
	}
	let job = null;
	try {
		job = json(text);
	}
	catch (e) {
		job = null;	// json() throws on bad input
	}
	if (type(job) != 'object')
		return { ok: false, corrupt: true, detail: `parse ${path}: expected a JSON object` };
	return { ok: true, job };
}

function valid_job_id(id) {
	return type(id) == 'string' && match(id, C.JOB_ID_RE) != null;
}

function current_pid() {
	let value = fs.readlink(`${C.PROC_DIR}/self`);
	return match(value ?? '', /^[0-9]+$/) == null ? null : +value;
}

// Process liveness uses the host procfs, not --sys-root's fixture tree.
function worker_alive(job) {
	let pid = job.pid;
	if (type(pid) == 'string' && match(pid, /^[0-9]+$/) != null)
		pid = +pid;
	if (type(pid) != 'int' || pid <= 0)
		return false;

	let cmdline_path = `${C.PROC_DIR}/${pid}/cmdline`;
	if (fs.stat(cmdline_path) == null) {
		let detail = fs_error();
		if (detail != 'No such file or directory')
			log.event('error', 'FS_FAILED', { op: 'stat', path: cmdline_path, detail });
		return false;
	}
	let fp = fs.open(cmdline_path, 'r');
	if (fp == null) {
		let detail = fs_error();
		if (detail != 'No such file or directory')
			log.event('error', 'FS_FAILED', { op: 'open', path: cmdline_path, detail });
		return false;
	}
	let cmdline = fp.read('all');
	let read_error = fs.error();
	let closed = fp.close();
	if (cmdline == null || !closed) {
		let detail = read_error ?? fs_error();
		log.event('error', 'FS_FAILED', { op: 'read', path: cmdline_path, detail });
		return false;
	}
	let argv = split(cmdline, '\x00');
	for (let i = 0; i + 1 < length(argv); i++)
		if (argv[i] == 'job' && argv[i + 1] == 'run')
			return true;
	return false;
};

function fail(code, detail, exit, extra) {
	return { ok: false, code, detail, exit, ...(extra ?? {}) };
}

function clean_old_jobs(ctx) {
	let dir = jobs_dir(ctx);
	if (!sys.mkdir_p(dir)) {
		let detail = sys.error() ?? 'unknown error';
		report_fs('mkdir', dir, detail);
		return { ok: false, detail: `cannot create ${dir}: ${detail}` };
	}
	let names = fs.lsdir(dir);
	if (names == null) {
		let detail = fs_error();
		report_fs('list', dir, detail);
		return { ok: false, detail: `cannot list ${dir}: ${detail}` };
	}
	let cutoff = time() - C.JOB_RETENTION_SECS;
	let retained = [];
	for (let name in sort(names)) {
		if (match(name, /\.json$/) == null)
			continue;
		let path = `${dir}/${name}`;
		let loaded = read_job_file(path);
		if (!loaded.ok && loaded.missing)
			continue;	// removed between lsdir and read (another start's cleanup)
		if (!loaded.ok && loaded.corrupt) {
			// Job files are written atomically, so a corrupt one is damage from outside and
			// carries no usable state: log and remove it instead of blocking every new job.
			report_fs('parse', path, loaded.detail);
			if (!fs.unlink(path))
				report_fs('unlink', path, fs_error());
			continue;
		}
		if (!loaded.ok) {
			report_fs('read', path, loaded.detail);
			return { ok: false, detail: loaded.detail };
		}
		if (type(loaded.job.finished) == 'int' && loaded.job.finished < cutoff && !fs.unlink(path)) {
			let detail = fs_error();
			report_fs('unlink', path, detail);
			return { ok: false, detail: `unlink ${path}: ${detail}` };
		}
		if (type(loaded.job.finished) != 'int' || loaded.job.finished >= cutoff)
			push(retained, name);
	}
	return { ok: true, names: retained };
}

function lock_kind(kind) {
	return substr(kind, 0, 7) == 'update_' ? 'update' : kind;
}

function find_busy(ctx, names, kind) {
	for (let name in names) {
		if (match(name, /\.json$/) == null)
			continue;
		let path = `${jobs_dir(ctx)}/${name}`;
		let loaded = read_job_file(path);
		if (!loaded.ok && (loaded.missing || loaded.corrupt))
			continue;	// gone, or already reported and removed by the cleanup scan
		if (!loaded.ok)
			return { error: loaded.detail, path };
		let job = loaded.job;
		if (lock_kind(job.kind) == kind && job.state == 'running' && worker_alive(job))
			return { job: job.id };
	}
	return null;
}

function kind_for(argv) {
	if (length(argv) >= 2 && argv[0] == 'probe' && argv[1] == 'nodes')
		return 'probe_nodes';
	if (length(argv) >= 2 && argv[0] == 'sub' && argv[1] == 'update')
		return 'sub_update';
	// Unlike the update family, DNS tests keep their own kind lock (docs/10).
	if (length(argv) >= 2 && argv[0] == 'dns' && argv[1] == 'test-direct')
		return 'dns_test';
	if (length(argv) >= 2 && argv[0] == 'update' && argv[1] == 'check')
		return 'update_check';
	if (length(argv) >= 2 && argv[0] == 'update' && argv[1] == 'data')
		return 'update_data';
	if (length(argv) >= 5 && argv[0] == 'update' && argv[1] == 'activate')
		return 'update_activate';
	if (length(argv) >= 3 && argv[0] == 'update' && argv[1] == 'package')
		return 'update_package';
	return null;
}

function process_self(ctx) {
	return ctx.bin_dir == null ? C.PROG_EXEC : `${ctx.bin_dir}/${C.PROG}`;
}

// One persistent inode serializes short state transactions; never hold it across launch/run.
function with_state(ctx, action) {
	let lock = null;
	for (let attempt = 0; attempt < 101; attempt++) {
		lock = sys.lock(`${jobs_dir(ctx)}/state.lock`);
		if (lock != null)
			break;
		if (!sys.lock_retryable() || attempt == 100)
			return fail('FS_FAILED', sys.error() ?? 'cannot acquire state lock', 1);
		sleep(10);
	}
	let result;
	try {
		result = action();
	}
	catch (e) {
		lock.close();
		die(e);
	}
	lock.close();
	return result;
}

function update_job(ctx, id, change) {
	return with_state(ctx, () => {
		let path = job_path(ctx, id);
		let loaded = read_job_file(path);
		if (!loaded.ok) {
			report_fs('read', path, loaded.detail);
			return fail('FS_FAILED', loaded.detail, 1);
		}
		// Terminal state and its contents are immutable, including a late worker result.
		if (loaded.job.state != 'running')
			return { ok: true, updated: false };
		if (change(loaded.job) == false)
			return { ok: true, updated: false };
		let saved = write_job(ctx, loaded.job);
		return { ...saved, updated: saved.ok, job: loaded.job };
	});
}

function set_terminal(ctx, job, state, exit, error, result, detail) {
	return update_job(ctx, job.id, latest => {
		latest.state = state;
		latest.finished = time();
		latest.exit = exit;
		latest.error = error;
		latest.result = result;
		latest.detail = detail;
	});
}

function launch_job(ctx, job) {
	let self = process_self(ctx);
	if (!fs.access(self, 'x')) {
		let detail = `${self} is not executable`;
		let saved = set_terminal(ctx, job, 'failed', 127, 'CMD_FAILED', null, detail);
		return saved.ok ? fail('CMD_FAILED', detail, 1) : fail('FS_FAILED', saved.detail, 1);
	}
	let script = join(' ', [
		`${ENV_RUN_DIR}="$1";`,
		`${ENV_SYS_ROOT}="$2";`,
		`${ENV_BIN_DIR}="$3";`,
		`export ${ENV_RUN_DIR} ${ENV_SYS_ROOT} ${ENV_BIN_DIR};`,
		'shift 3;',
		'"$@" </dev/null >/dev/null 2>&1 &',
		'printf "%s\\n" "$!"'
	]);
	let launched = sys.run([
		'sh', '-c', script, 'sh', ctx.run_dir, ctx.root, ctx.bin_dir ?? '',
		self, 'job', 'run', job.id
	], { timeout: 5 });
	if (launched.code != 0) {
		let detail = `sh background launch exited ${launched.code}: ${trim(launched.stderr)}`;
		let saved = set_terminal(ctx, job, 'failed', launched.code, 'CMD_FAILED', null, detail);
		return saved.ok ? fail('CMD_FAILED', detail, 1) : fail('FS_FAILED', saved.detail, 1);
	}
	let pid_text = trim(launched.stdout);
	if (match(pid_text, /^[0-9]+$/) == null) {
		let detail = `sh background launch returned invalid pid '${pid_text}'`;
		let saved = set_terminal(ctx, job, 'failed', launched.code, 'CMD_FAILED', null, detail);
		return saved.ok ? fail('CMD_FAILED', detail, 1) : fail('FS_FAILED', saved.detail, 1);
	}

	let saved = update_job(ctx, job.id, latest => {
		if (latest.pid != null)
			return false;
		latest.pid = +pid_text;
	});
	if (!saved.ok)
		return fail('FS_FAILED', saved.detail, 1);
	return { ok: true, job: job.id, exit: 0 };
}

// start(argv, opts) accepts only the long-running commands documented in docs/10.
export function start(argv, opts) {
	let kind = kind_for(argv);
	if (kind == null)
		return fail('USAGE', 'unsupported job command', 2);
	let ctx = context(opts);
	log.set_run_dir(ctx.run_dir);
	let listed = clean_old_jobs(ctx);
	if (!listed.ok)
		return fail('FS_FAILED', listed.detail, 1);
	let busy = find_busy(ctx, listed.names, lock_kind(kind));
	if (busy?.error != null) {
		report_fs('read', busy.path, busy.error);
		return fail('FS_FAILED', busy.error, 1);
	}
	if (busy?.job != null) {
		log.event('warn', 'BUSY', { holder: `job_${kind}` });
		return fail('BUSY', `job kind ${kind} is already running`, 3, { job: busy.job });
	}

	let pid = current_pid();
	if (pid == null)
		return fail('FS_FAILED', `cannot read numeric pid from ${C.PROC_DIR}/self`, 1);
	let started = time();
	let id = `j_${started}_${pid}`;
	let path = job_path(ctx, id);
	if (fs.stat(path) != null) {
		// One start per process, so seconds+pid cannot repeat in practice; never overwrite.
		return fail('FS_FAILED', `job ID collision at ${path}`, 1);
	}
	let stat_error = fs_error();
	if (stat_error != 'No such file or directory') {
		report_fs('stat', path, stat_error);
		return fail('FS_FAILED', `stat ${path}: ${stat_error}`, 1);
	}
	let job = {
		id,
		kind,
		cmd: join(' ', slice(argv, 0, 2)),
		argv: [ ...argv ],
		state: 'running',
		pid: null,
		started,
		finished: null,
		exit: null,
		result: null,
		error: null,
		detail: null
	};
	let saved = write_job(ctx, job);
	if (!saved.ok)
		return fail('FS_FAILED', saved.detail, 1);
	return launch_job(ctx, job);
};

function status_locked(id, opts) {
	let ctx = context(opts);
	log.set_run_dir(ctx.run_dir);
	let path = job_path(ctx, id);
	let loaded = read_job_file(path);
	if (!loaded.ok) {
		if (loaded.missing)
			return fail('JOB_NOT_FOUND', `job '${id}' does not exist`, 2);
		report_fs('read', path, loaded.detail);
		return fail('FS_FAILED', loaded.detail, 1);
	}
	let job = loaded.job;
	let now = time();
	let starting = job.pid == null && type(job.started) == 'int' &&
		job.started <= now && now - job.started < STARTUP_GRACE_SECS;
	if (job.state == 'running' && !starting && !worker_alive(job)) {
		job.state = 'failed';
		job.finished = time();
		job.exit = null;
		job.error = 'JOB_LOST';
		job.result = null;
		job.detail = null;
		log.event('warn', 'JOB_LOST', { job: id, kind: job.kind ?? '-' });
		let saved = write_job(ctx, job);
		if (!saved.ok)
			return fail('FS_FAILED', saved.detail, 1);
	}
	return { ok: true, job, exit: 0 };
};

export function status(id, opts) {
	if (!valid_job_id(id))
		return fail('USAGE', 'job ID must match j_<seconds>_<pid>', 2);
	return with_state(context(opts), () => status_locked(id, opts));
};

function worker_context() {
	return context({
		run_dir: getenv(ENV_RUN_DIR),
		sys_root: getenv(ENV_SYS_ROOT),
		bin_dir: getenv(ENV_BIN_DIR)
	});
};

// Match sys.run's stderr summary without truncating the stored child result.
function first_line(text) {
	return substr(split(trim(text ?? ''), '\n')[0], 0, 200);
}

function report_child_failure(argv, ran, parsed, parse_error) {
	let valid_result = type(parsed) == 'object';
	if (ran.code == 0 && valid_result)
		return;

	let args = {
		cmd: join(' ', argv), rc: ran.code,
		stderr: first_line(ran.stderr)
	};
	// Invalid JSON on exit 0 is still a failed job; preserve its diagnostic event.
	if (ran.code == 0)
		args.stderr = first_line(parse_error ?? 'child stdout is not a JSON object');
	if (ran.timed_out)
		args.timed_out = true;
	// Non-string error fields are omitted, never stringified (docs/09 CMD_FAILED).
	if (valid_result && type(parsed.code) == 'string') {
		args.code = first_line(parsed.code);
		if (type(parsed.detail) == 'string')
			args.detail = first_line(parsed.detail);
	}
	log.event('error', 'CMD_FAILED', args);
}

export function run_worker(id) {
	let ctx = worker_context();
	log.set_run_dir(ctx.run_dir);
	if (!valid_job_id(id))
		return 2;
	let path = job_path(ctx, id);
	let loaded = read_job_file(path);
	if (!loaded.ok) {
		report_fs('read', path, loaded.detail);
		return 1;
	}
	let job = loaded.job;
	if (job.state != 'running' || kind_for(job.argv ?? []) == null || kind_for(job.argv) != job.kind)
		return 1;
	let pid = current_pid();
	if (pid == null)
		return 1;
	let saved = update_job(ctx, id, latest => {
		if (kind_for(latest.argv ?? []) == null || kind_for(latest.argv) != latest.kind)
			return false;
		latest.pid = pid;
	});
	if (!saved.ok || !saved.updated)
		return 1;
	job = saved.job;

	let lock_path = system_path(ctx.root, `${C.JOB_LOCK_PREFIX}${lock_kind(job.kind)}${C.JOB_LOCK_SUFFIX}`);
	let lock = sys.lock(lock_path);
	if (lock == null) {
		let detail = sys.error() ?? 'cannot acquire kind lock';
		log.event('warn', 'BUSY', { holder: `job_${job.kind}` });
		let saved = set_terminal(ctx, job, 'failed', 3, 'BUSY', null, detail);
		if (!saved.ok)
			return 1;
		return 0;
	}

	let executable = process_self(ctx);
	let argv = [ executable, ...job.argv ];
	if (index(job.argv, '--json') < 0)
		push(argv, '--json');
	// The worker owns CMD_FAILED so parsed JSON can enrich the same event, not a second one.
	let ran = sys.run(argv, { timeout: C.JOB_TIMEOUT_SECS, quiet: true });
	let parsed = null, parse_error = null;
	try {
		parsed = json(ran.stdout);
	}
	catch (e) {
		parse_error = e.message ?? `${e}`;
	}
	report_child_failure(argv, ran, parsed, parse_error);
	let valid_result = type(parsed) == 'object';
	let state = ran.code == 0 && valid_result ? 'ok' : 'failed';
	let error = null, result = valid_result ? parsed : null, detail = null;
	if (!valid_result) {
		error = 'CMD_FAILED';
		detail = length(ran.stdout) ? substr(ran.stdout, 0, 200) : `child produced no JSON (exit ${ran.code})`;
	}
	else if (ran.code != 0) {
		error = type(parsed.code) == 'string' ? parsed.code : null;
		// sub update reports per subscription; surface the first failing code (by name).
		if (error == null && type(parsed.subs) == 'object')
			for (let name in sort(keys(parsed.subs)))
				if (type(parsed.subs[name]) == 'object' && parsed.subs[name].ok == false && type(parsed.subs[name].code) == 'string') {
					error = parsed.subs[name].code;
					break;
				}
		error ??= 'CMD_FAILED';
	}
	let outcome = set_terminal(ctx, job, state, ran.code, error, result, detail);
	lock.close();
	return outcome.ok ? 0 : 1;
};
