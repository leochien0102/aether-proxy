'use strict';
import * as C from 'aetherproxy.const';
import * as log from 'aetherproxy.log';
import * as policy from 'aetherproxy.tcp_policy';
import { readfile } from 'fs';

// Backend injection is for local call tests only; production uses a fixed path.
export function create(backend, report, read_arp) {
	read_arp ??= () => readfile('/proc/net/arp');
	let api = backend, owner = null, enabled = false, stop_done = false;
	function native() {
		if (api == null) {
			let path = C.RPCD_GUARD_SEARCH_PATH;
			let search = REQUIRE_SEARCH_PATH ?? [];
			if (index(search, path) < 0)
				REQUIRE_SEARCH_PATH = [ ...search, path ];
			api = require('aetherproxy_guard');
		}
		return api;
	};
	function emit(phase, result) {
		if (report != null) report(phase, result);
		else log.event(result.ok ? 'notice' : 'warn', 'TCP_REVOKE', {
			phase, state: result.state ?? 'failed', error: result.error ?? null,
			detail: result.detail ?? null, destroyed: result.destroyed ?? 0,
			gone: result.gone ?? 0, uncertain: result.uncertain ?? 0
		});
	};
	function exception(e) {
		return { ok: false, state: 'failed', detail: e.message ?? `${e}` };
	};
	function release(ticket) {
		if (ticket == null) return;
		try { native().tcp_release(ticket.token); }
		catch (e) { emit('release', exception(e)); }
	};
	function set_enabled(value) { enabled = value === true; };
	function forget(expected) {
		if (expected != null && expected != owner) return;
		if (owner != null) {
			try { native().tcp_forget(owner); }
			catch (e) { if (enabled) emit('forget', exception(e)); }
		}
		owner = null;
	};
	function track(pid, binary) {
		forget();
		stop_done = false;
		// Identity pin only, including while off: no fd enumeration/netlink.
		// Later off -> on must never reconstruct a generation from a pid file.
		try {
			let result = native().tcp_track(pid, binary);
			if (result.ok) owner = result.token;
			else if (enabled) emit('track', result);
		}
		catch (e) { if (enabled) emit('track', exception(e)); }
		return owner;
	};
	function capture(phase) {
		if (owner == null) {
			emit(phase, { ok: false, state: 'identity_mismatch', detail: 'no launch-time Xray identity' });
			return null;
		}
		try {
			let captured = native().tcp_capture(owner);
			if (!captured.ok) { emit(phase, captured); return null; }
			emit(phase, { ok: true, state: 'complete', detail: captured.detail });
			return { token: captured.token, owner, rows: captured.rows };
		}
		catch (e) { emit(phase, exception(e)); return null; }
	};
	function prepare(old, fresh, actions) {
		if (fresh?.snapshot?.main?.tcp_revoke !== true ||
		    index(actions ?? [], 'nft_replace') < 0 || index(actions ?? [], 'restart_xray') >= 0) return null;
		if (!policy.eligible(old, fresh)) {
			emit('select', { ok: false, state: 'skipped', detail: 'interface/advanced policy proof unavailable' });
			return null;
		}
		// No enumeration until the whole policy transaction succeeds. Stock's
		// transparent fast path retains old flows; the new direct source cannot
		// create a new transparent inbound, so post-commit selection is safe.
		return { owner, old, fresh };
	};
	function finish(ticket, applied, new_enabled, stopping) {
		if (applied) set_enabled(new_enabled);
		if (ticket == null || !applied || !enabled || stopping) return;
		if (owner != ticket.owner) {
			emit('commit', { ok: false, state: 'identity_mismatch', detail: 'Xray generation changed' });
			return;
		}
		let captured = capture('capture');
		if (captured == null) return;
		try {
			let indices = [], arp = policy.neighbors(read_arp());
			for (let row in captured.rows)
				if (policy.lost(ticket.old, ticket.fresh, row, arp)) push(indices, row.index);
			if (length(indices)) emit('commit', native().tcp_commit(captured.token, indices));
		}
		catch (e) { emit('commit', exception(e)); }
		release(captured);
	};
	function stop(rules_removed) {
		if (!enabled || stop_done) return;
		stop_done = true;
		if (!rules_removed) {
			emit('stop', { ok: false, state: 'skipped', detail: 'rule removal unconfirmed' });
			return;
		}
		let ticket = capture('stop_capture');
		if (ticket == null) return;
		try {
			let indices = map(ticket.rows, row => row.index);
			emit('stop', native().tcp_commit(ticket.token, indices));
		}
		catch (e) { emit('stop', exception(e)); }
		release(ticket);
	};
	return { set_enabled, track, forget, prepare, finish, stop };
};
