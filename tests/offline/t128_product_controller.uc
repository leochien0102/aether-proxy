'use strict';
// INTERNAL isolated-lab worker. The Python launcher stages import paths only;
// tcp_revoke/tcp_policy and the native backend are real, not mocks. No public
// PID, host, tuple or policy-index CLI. Identity/config arrive on a private FIFO.
import * as fs from 'fs';
import * as uloop from 'uloop';
import * as revoke from 'aetherproxy.tcp_revoke';
import * as native from '@T128_GUARD@';

function check(ok, message) { if (!ok) die(message); };
function fields(pid) {
	let text = fs.readfile(`/proc/${pid}/stat`);
	check(text != null, 'missing process identity');
	return split(trim(replace(text, /^.*\) /, '')), ' ');
};
check(length(ARGV) == 1 && match(ARGV[0], /^[0-9]+$/) != null && +ARGV[0] > 2,
      'private proof FIFO required');
let path = `/proc/self/fd/${ARGV[0]}`;
check(fs.stat(path)?.type == 'fifo', 'proof is not a FIFO');
let proof = json(fs.readfile(path));
function guard() {
	check(fs.readlink('/proc/self/ns/net') == proof.lab_net && proof.lab_net != proof.original_net,
	      'refusing host or changed network namespace');
	check(fs.readlink('/proc/self/ns/user') == proof.lab_user && proof.lab_user != proof.original_user,
	      'refusing host or changed user namespace');
	check(+fields('self')[1] == proof.controller && fields(proof.controller)[19] == proof.controller_start,
	      'launcher parent generation changed');
	check(fs.readlink(`/proc/${proof.controller}/ns/net`) == proof.lab_net &&
	      fs.readlink(`/proc/${proof.controller}/ns/user`) == proof.lab_user &&
	      fs.readlink(`/proc/${proof.controller}/exe`) == proof.controller_exe,
	      'launcher namespace/executable changed');
	check(trim(fs.readfile('/proc/self/uid_map')) != '', 'missing user namespace map');
	let mapping = split(trim(fs.readfile('/proc/self/uid_map')), /\s+/);
	check(length(mapping) == 3 && mapping[0] == '0' && +mapping[1] == proof.uid && mapping[2] == '1',
	      'unexpected isolated user mapping');
};
function emit(event, extra) {
	print(sprintf('%J', { event, ...(extra ?? {}) }), '\n');
	fs.stdout.flush();
};
guard(); // No child, socket capture or mutable operation before isolation checks.
for (let name in [ 'tcp_track', 'tcp_forget', 'tcp_capture', 'tcp_release', 'tcp_commit' ])
	check(type(native[name]) == 'function', `missing real native export ${name}`);
check(uloop.init(), 'uloop init failed');
let reports = [], exited = false, child = null, owner = null, ticket = null;
let controller = revoke.create(native, (phase, result) => push(reports, { phase, result }));
controller.set_enabled(true);
child = uloop.process('/bin/sh', [ '-c',
	'exec "$1" run -c "$2" </dev/null >"$3" 2>&1',
	't128-product-xray', proof.xray, proof.config, proof.log
], null, code => { exited = true; uloop.end(); });
check(child != null, 'cannot start fixture Xray');
let pid = child.pid();
let child_start = fields(pid)[19];
// Private cleanup evidence if the worker fails before its startup handshake.
// This is never used to reconstruct a native owner or authorize revocation.
let record = sprintf('%J', { pid, start: child_start, parent: +fs.readlink('/proc/self'),
                            parent_start: fields('self')[19], net: proof.lab_net, user: proof.lab_user });
check(fs.writefile(proof.child_record, record) == length(record), 'cannot record fixture child identity');
// Actual direct-child launch pin, before any event/readiness wait.
owner = controller.track(pid, proof.xray);

function signal_child(signal) {
	if (exited) return;
	guard();
	check(+fields(pid)[1] == +fs.readlink('/proc/self') && fields(pid)[19] == child_start &&
	      fs.readlink(`/proc/${pid}/ns/net`) == proof.lab_net &&
	      fs.readlink(`/proc/${pid}/ns/user`) == proof.lab_user,
	      'refusing changed child generation/namespace cleanup');
	// Only the uloop child created above; numeric PID, never kill by name.
	let command = fs.popen(`kill -${signal} ${pid}`, 'r');
	if (command != null) command.close();
};
function cleanup() {
	controller.forget(owner);
	uloop.run(1);
	if (!exited) signal_child('TERM');
	for (let i = 0; !exited && i < 60; i++) uloop.run(50);
	if (!exited) signal_child('KILL');
	for (let i = 0; !exited && i < 40; i++) uloop.run(50);
	check(exited, 'fixture child exit unconfirmed');
	uloop.done();
};

if (owner == null) {
	emit('product_start_failed', { reports });
	cleanup();
	exit(1);
}
emit('product_started', { pid, start: child_start, reports, tracked: true });
let failed = false;
try {
	for (;;) {
		let line = fs.stdin.read('line');
		if (line == null || line == '') break;
		guard();
		uloop.run(1);
		let command = json(line);
		reports = [];
		if (command.op == 'quit') break;
		check(!exited, 'fixture Xray exited before an oracle check');
		if (command.op == 'prepare') {
			check(ticket == null, 'pending policy ticket');
			ticket = controller.prepare(proof.old, proof.fresh, [ 'nft_replace' ]);
			check(ticket != null, 'actual fixture policy proof was not eligible');
		}
		else if (command.op == 'failed_reload') {
			check(ticket != null, 'prepare first');
			controller.finish(ticket, false, true, false);
			ticket = null;
		}
		else if (command.op == 'successful_reload') {
			check(ticket != null, 'prepare first');
			controller.finish(ticket, true, true, false);
			ticket = null;
		}
		else if (command.op == 'normal_stop') {
			check(ticket == null && command.rules_removed === true, 'confirmed rule removal required');
			controller.stop(true);
		}
		else die('unknown internal product operation');
		emit('product_reply', { op: command.op, reports, xray_alive: !exited });
	}
}
catch (e) {
	failed = true;
	emit('product_failure', { detail: e.message ?? `${e}`, reports });
}
cleanup();
emit('product_closed', { child_exited: exited });
exit(failed ? 1 : 0);
