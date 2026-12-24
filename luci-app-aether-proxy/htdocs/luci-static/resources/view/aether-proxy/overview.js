'use strict';
'require view';
'require uci';
'require ui';
'require dom';
'require aether-proxy.common as ap';
'require aether-proxy.model.overview as model';
'require aether-proxy.product-name as product';
/* Start transitive requests now; LuCI reuses the in-flight module promises. */
'require aether-proxy.model.latency as preload_latency';
'require aether-proxy.model.logs as preload_logs';
'require aether-proxy.model.conflicts as preload_conflicts';

/*
 * Overview view (docs/10 「概览页」「Dashboard：概览页升级」「其余页面先出页面」).
 * Dashboard controls keep DOM state across refreshes; the model calculates
 * rates and result messages, while this view owns requests and timers.
 * T10.24 follows docs/10 「概览页第七轮修正」: restart-aware inventory,
 * manual health display, remembered/retryable sites and pending-switch guards.
 * T10.38 follows docs/10 「概览页：默认模式下拉」 for one-shot node/mode apply.
 * T10.48 synchronizes UCI on refresh, preserves unapplied selections and
 * distinguishes restart's stopping phase from the new process's startup.
 * T10.52 shares one event read between pending switches and startup failures.
 * T10.55 maps docs/10 r16's busy grade to blue and dims only stopped status.
 * T10.62 follows docs/10 r18: sites first, one timeout retry per inventory generation.
 * T10.65 follows docs/10 r19: gap-only runtime rows and a labeled empty latency.
 * T10.43 follows docs/10 「r13 修正：概览页启动反馈与节点下拉」: a bounded,
 * independent startup watcher, armed for Enable only after LuCI confirms apply.
 * T16.6 follows docs/design/b25-quota-heatmap-20261116 §4–6: a 5×18
 * quota heatmap inside the traffic section, persistent quota controls and
 * in-place value/cell updates. Disabled means original layout and zero RPC.
 *
 * The view only fetches data through ap, hands it to the pure model and renders
 * the view model the model returns: state wording, notice texts, button
 * availability and the stop confirmation are all decided there. status is
 * refreshed at the selected interval via ap.poll. Only UCI is read at load;
 * status, stats, version and installed components fill their own regions after
 * rendering, without delaying the first screen (docs/10 T10.17).
 * Before disabling, warn about other staged session changes (docs/10 T10.22).
 * Failed inventory calls can be explicitly retried without reloading the page (T10.13).
 * Error summaries stay brief; raw diagnostics use tooltips or collapsed details (docs/10 T10.20).
 *
 * The 「启用」 switch never calls the `service` rpcd method: the init script
 * registers a reload trigger for the aetherproxy config, so saving the UCI
 * change starts the service when the switch is turned on and stops it when the
 * switch is turned off (docs/04 「重载」).
 */

/* Replace placeholders in the template only; labels can themselves contain %s. */
function switchFormat(text, ...args) {
	return text.replace(/%s/g, () => String(args.shift()));
}

/* B25 quota heatmap, docs/design/b25-quota-heatmap-20261116 §4–6.
   Inline CSS follows the view's LuCI cache version. Persistent controls must
   survive every refresh; only cell classes/titles and value text are patched. */
const QUOTA_PRESETS = [ 50, 100, 200, 500, 1000 ];
const HEATMAP_CSS = [
	'.ap-traffic-columns { display:flex; gap:1.5em; align-items:flex-start; flex-wrap:wrap }',
	'.ap-heat-wrap { flex:0 0 auto; width:616px; max-width:100%; min-width:0; overflow-x:auto; '
		+ '--ap-heat-void:color-mix(in srgb, currentColor 4%, transparent); '
		+ '--ap-heat-0:color-mix(in srgb, currentColor 10%, transparent); --ap-heat-1:#d0d2e3; '
		+ '--ap-heat-2:#b0b5cf; --ap-heat-3:#9099b9; --ap-heat-4:#717da0; --ap-heat-5:#545f83 }',
	'.ap-heat-seafoam { --ap-heat-1:#c3d6df; '
		+ '--ap-heat-2:#99bcc9; --ap-heat-3:#70a0ac; --ap-heat-4:#47818a; --ap-heat-5:#285f66 }',
	'.ap-traffic-live { flex:1 1 auto; min-width:0 }',
	'@media (prefers-color-scheme: dark) { .ap-heat-wrap { '
		+ '--ap-heat-1:#414961; --ap-heat-2:#555e82; '
		+ '--ap-heat-3:#7079a1; --ap-heat-4:#9197bd; --ap-heat-5:#bab7d6 } '
		+ '.ap-heat-seafoam { --ap-heat-1:#354e60; '
		+ '--ap-heat-2:#43697a; --ap-heat-3:#538797; --ap-heat-4:#71a8ac; --ap-heat-5:#9ecbc0 } }',
	'.ap-heat-caption { position:sticky; left:0; display:flex; align-items:center; gap:0.5em; '
		+ 'width:616px; box-sizing:border-box; max-width:100%; margin-bottom:0.5em; font-size:0.9em }',
	'.ap-heat-monthly { display:flex; align-items:center; gap:0.25em; white-space:nowrap; font-size:0.9em }',
	'.ap-heat-monthly small { color:var(--text-color-secondary, inherit); font-size:inherit; opacity:0.75 }',
	'.ap-port-scope-info, .ap-monthly-info { position:relative; display:inline-block; flex:0 0 28px; width:28px; height:28px; '
		+ 'vertical-align:middle; cursor:help; font-size:0; line-height:normal }',
	'.ap-port-scope-info::before, .ap-monthly-info::before { content:"i"; position:absolute; left:8px; top:8px; '
		+ 'display:flex; align-items:center; justify-content:center; box-sizing:border-box; '
		+ 'width:12px; height:12px; border:1px solid currentColor; border-radius:50%; '
		+ 'font: bold 9px/1 sans-serif }',
	'.ap-monthly-popup { position:fixed; inset:auto; margin:0; box-sizing:border-box; '
		+ 'width:300px; max-width:calc(100vw - 16px); padding:12px; white-space:normal; '
		+ 'background:var(--background-color, Canvas); color:var(--text-color, CanvasText); '
		+ 'border:1px solid currentColor; border-radius:6px; font:normal 0.9rem/1.5 sans-serif; text-align:start; '
		+ 'overflow:auto; overscroll-behavior:contain }',
	'.ap-monthly-popup dl { display:grid; grid-template-columns:auto minmax(0, 1fr); gap:6px 12px; margin:10px 0 }',
	'.ap-monthly-popup dt, .ap-monthly-popup dd { margin:0; overflow-wrap:anywhere }',
	'.ap-monthly-popup dd { text-align:end }',
	'.ap-monthly-popup p { margin:0; padding-top:8px; border-top:1px solid; overflow-wrap:anywhere }',
	'.ap-heat-quota, .ap-heat-quota label { display:flex; align-items:center; gap:0.25em; min-width:0 }',
	'.ap-heat-palette { width:auto; margin:0 0 0 auto; flex-shrink:0 }',
	'.ap-quota-control { display:inline-flex; position:relative; align-items:center; min-width:0; max-width:100% }',
	'.ap-quota-control select { width:8em; min-width:0; max-width:100% }',
	'.ap-quota-control > span { position:absolute; inset:0 1.5em 0 0; display:inline-flex; '
		+ 'align-items:center; background:Field; color:FieldText }',
	'.ap-quota-control input { width:100%; min-width:0; box-sizing:border-box }',
	'.ap-quota-control [hidden] { display:none }',
	'.ap-heat-grid { display:grid; grid-template-columns:repeat(27, 18px); grid-template-rows:repeat(7, 18px); gap:5px; width:616px }',
	'.ap-heat-cell { width:18px; height:18px; border-radius:3px }',
	'.ap-heat-status:not(.ap-heat-error) { position:absolute; width:1px; height:1px; padding:0; '
		+ 'margin:-1px; overflow:hidden; clip-path:inset(50%); white-space:nowrap }',
	'.ap-heat-error { color:var(--error-color, #b33) }',
	// currentColor follows the active LuCI theme, rather than forcing a dark card.
	'.ap-heat-mono { --ap-heat-1:color-mix(in srgb, currentColor 22%, transparent); '
		+ '--ap-heat-2:color-mix(in srgb, currentColor 38%, transparent); '
		+ '--ap-heat-3:color-mix(in srgb, currentColor 54%, transparent); '
		+ '--ap-heat-4:color-mix(in srgb, currentColor 72%, transparent); '
		+ '--ap-heat-5:currentColor }',
	'.ap-heat-void { background:var(--ap-heat-void) }',
	...[0, 1, 2, 3, 4, 5].map((n) => '.ap-heat-l' + n + ' { background:var(--ap-heat-' + n + ') }'),
	'@media (max-width:719px) { .ap-traffic-columns { flex-direction:column; align-items:stretch } '
		+ '.ap-heat-wrap, .ap-traffic-live { flex-basis:auto; max-width:100% } '
		+ '.ap-heat-caption { flex-wrap:wrap } '
		+ '.ap-heat-monthly { order:3; flex-basis:100%; white-space:normal; flex-wrap:wrap } }'
].join('\n');

return view.extend({
	isActive: function(lifetime = this.lifetime) {
		return lifetime === this.lifetime && (!lifetime || lifetime.active());
	},

	delayRefresh: function(fn, ms) {
		return this.lifetime ? this.lifetime.delay(fn, ms) : window.setTimeout(fn, ms);
	},

	load: function(lifetime) {
		/* LuCI's cold-start promise passes the luci-loaded Event to load(). */
		if (lifetime?.type === 'luci-loaded' && lifetime instanceof window.Event)
			lifetime = undefined;
		return ap.load_config(lifetime).then(function() {
			const labels = {};
			uci.sections('aetherproxy', 'node', function(s) {
				labels[s['.name']] = s.label || s['.name'];
			});
			/* An unset enabled option means 0, the schema default. The B25
			   heatmap switch lives in its own `stats` section; a missing
			   section means off (model.heatmap_enabled, docs/05). */
			return {
				labels: labels,
				node: uci.get('aetherproxy', 'main', 'node'),
				mode: uci.get('aetherproxy', 'main', 'mode') || 'bypass_cn',
				port_scope: uci.get('aetherproxy', 'main', 'port_scope') || 'all',
				enabled: uci.get('aetherproxy', 'main', 'enabled') === '1',
				heatmap: uci.get('aetherproxy', 'stats', 'heatmap_enabled')
			};
		});
	},

	/* Startup retries are warn events, while switch diagnostics need only errors.
	   One cumulative warn request serves both when needed (docs/10 T10.52). */
	diagnosticEvents: function(status, configured_node, configured_mode) {
		if (!this.isActive())
			return Promise.resolve(null);
		const startup = model.startup_events_needed(status);
		if (!startup && !model.switch_pending(status, configured_node, configured_mode))
			return Promise.resolve(null);
		return ap.call('events', {
			since: Math.floor(Date.now() / 1000) - 600,
			level: startup ? 'warn' : 'error'
		}, this.lifetime);
	},

	/* Toggle handler for the enable switch: stage the UCI value and go through
	   LuCI's standard save & apply with rollback confirmation. No `service` call is made:
	   the reload trigger starts or stops the service. */
	handleEnable: async function(checked) {
		if (this.switching || (checked && !this.currentNode))
			return;
		this.enabling = true;
		try {
			/* Finish an already-issued cache read before staging a local write. */
			if (this.configRequest)
				await this.configRequest;
			await this.saveEnable(checked);
		}
		finally {
			this.enabling = false;
		}
	},

	saveEnable: async function(checked) {
		const lifetime = this.lifetime;
		if (this.switching || (checked && !this.currentNode))
			return;
		/* Disabling is persistent and immediately stops traffic interception;
		   cancelling must leave both the local setting and UCI untouched. */
		if (this.enabled && !checked) {
			/* A failed changes read must never apply an unread session; say so
			   instead of failing silently (design lead, T10.22 TODO, 2026-10-21). */
			let changes;
			try {
				changes = await uci.changes();
			}
			catch (e) {
				ui.addNotification(null, E('p', {},
					[ _('Reading unapplied changes failed, so Enable was not turned off: %s', 'aether-proxy')
						.replace('%s', e?.message ?? String(e)) ]), 'error');
				return;
			}
			const staged = model.staged_confirmation(changes);
			if (staged && !await ap.confirm(staged))
				return;
			if (!await ap.confirm({
				title: _('Turn off Enable', 'aether-proxy'),
				text: this.vm.disable_confirmation,
				ok: _('Disable', 'aether-proxy'),
				destructive: true
			}))
				return;
		}

		this.enabled = (checked === true);

		uci.set('aetherproxy', 'main', 'enabled', this.enabled ? '1' : '0');

		this.clearEnableApply?.();
		await uci.save();
		/* apply() returns undefined, not a completion promise (LuCI ui.js).
		   Only uci-applied means the checked apply actually succeeded. */
		if (this.enabled && this.isActive(lifetime))
			this.watchEnableApply();
		try {
			ui.changes.apply(true);
		}
		catch (e) {
			this.clearEnableApply?.();
			throw e;
		}
	},

	enableSwitch: function(note) {
		const self = this;

		this.enableInput = E('input', {
			'type': 'checkbox',
			'id': 'aetherproxy-enabled',
			'title': note,
			'checked': this.enabled ? 'checked' : null,
			'change': ui.createHandlerFn(this, async function(ev) {
				try {
					await self.handleEnable(ev.target.checked);
				}
				finally {
					/* Restore after cancellation or a failed staged-changes read. */
					ev.target.checked = self.enabled;
				}
			})
		});
		/* The explanation is a tooltip now, not a visible line (docs/10 T10.9). */
		return ap.switch_hitbox(E('label', { 'title': note, 'style': 'display:flex; align-items:center; gap:0.5em' }, [
			_('Enable', 'aether-proxy'), this.enableInput
		]));
	},

	watchEnableApply: function() {
		if (!this.isActive())
			return;
		const clear = this.clearEnableApply = () => {
			document.removeEventListener('uci-applied', applied);
			document.removeEventListener('uci-reverted', clear);
			window.removeEventListener('pagehide', clear);
			this.clearEnableApply = null;
		};
		const applied = () => {
			clear();
			this.beginStartup(true);
		};
		/* LuCI emits no apply-cancelled/apply-failed event: the intent stays
		   dormant until a successful apply, a new toggle, revert or page exit
		   (docs/10「r13 修正：概览页启动反馈与节点下拉」复审结论). */
		document.addEventListener('uci-applied', applied);
		document.addEventListener('uci-reverted', clear);
		window.addEventListener('pagehide', clear);
	},

	endStartup: function(phase) {
		if (this.startup) {
			this.startup.poller.stop();
			window.clearTimeout(this.startup.deadline);
			window.removeEventListener('pagehide', this.startup.cleanup);
		}
		this.startup = null;
		this.startupPhase = phase;
	},

	beginStartup: function(ready, action = 'start') {
		if (!this.isActive())
			return;
		this.endStartup(action === 'restart' ? 'stopping' : 'waiting');
		const session = { ready, action, baseline: this.status?.since, reading: false };
		this.startup = session;
		session.cleanup = () => this.endStartup(null);
		window.addEventListener('pagehide', session.cleanup);
		/* This cadence ignores the user's automatic-refresh preference. The hard
		   deadline also releases controls when status itself is slow or fails. */
		session.poller = ap.poll(() => this.fetchStartup(session), 2000, this.lifetime);
		session.deadline = this.delayRefresh(() => {
			if (this.startup !== session)
				return;
			this.endStartup('timeout');
			this.refresh(this.status, undefined, this.latestEvents);
		}, 60000);
		this.refresh(this.status, undefined, this.latestEvents);
		return session;
	},

	fetchStartup: async function(session) {
		if (!this.isActive() || this.startup !== session || session.reading)
			return;
		session.reading = true;
		/* Poll immediately at the requested cadence, but a read issued before
		   service acknowledges restart may still describe the old process. */
		const ready = session.ready;
		const read = this.nextStatusRead();
		try {
			const reply = await ap.call('status', undefined, this.lifetime);
			if (!this.isActive() || this.startup !== session || read < (this.acceptedRead ?? 0))
				return;
			this.advanceStartup(reply, ready);
			this.acceptStatus(reply, read);
		}
		finally {
			session.reading = false;
		}
	},

	advanceStartup: function(reply, ready) {
		if (!this.startup)
			return;
		const phase = model.startup_phase(reply, this.startup, ready);
		if (phase === null)
			this.endStartup(null);
		else {
			this.startup.phase = phase;
			this.startupPhase = phase;
		}
	},

	handleService: async function(action) {
		const lifetime = this.lifetime;
		if (this.switching)
			return;
		if (action !== 'stop' && this.startup)
			return;

		/* The wording comes from the model so it stays in one place (docs/10
		   「启用开关」). */
		if (action == 'stop' && !await ap.confirm({
			title: _('Stop service', 'aether-proxy'),
			text: this.vm.stop_confirmation,
			ok: _('Stop', 'aether-proxy'),
			destructive: true
		}))
			return;

		this.clearEnableApply?.();
		const session = action === 'stop' ? null : this.beginStartup(false, action);
		if (action === 'stop' && this.startupPhase) {
			this.endStartup(null);
			this.refresh(this.status, undefined, this.latestEvents);
		}
		const res = await ap.call('service', { action: action });
		if (res && res.ok === false) {
			if (this.startup === session) {
				this.endStartup(null);
				this.refresh(this.status, undefined, this.latestEvents);
			}
			ui.addNotification(null,
				E('p', {}, [ _('The service action failed: %s (%s).', 'aether-proxy')
					.replace('%s', res.code).replace('%s', res.detail ?? '') ]), 'error');
		}
		else if (this.startup === session && session)
			session.ready = true;
		/* Stop keeps the old one-shot refresh; start/restart have their own
		   status-only watcher and must not wait for stats or diagnostic events. */
		if (action === 'stop' && this.isActive(lifetime))
			this.delayRefresh(() => this.fetchRefresh(), 1500);
	},

	buttonBar: function(buttons) {
		const self = this;

		const btn = (label, cls, enabled, fn) => {
			const attrs = { 'class': 'cbi-button ' + cls };

			/* The startup model owns disabled state; createHandlerFn would
			   unconditionally re-enable a completed action's button. */
			if (enabled)
				attrs.click = fn;
			else
				attrs.disabled = 'disabled';

			return E('button', attrs, [ label ]);
		};

		return E('div', { 'style': 'display:flex; align-items:center; gap:0.5em; flex-wrap:wrap' }, [
			btn(_('Start', 'aether-proxy'), 'cbi-button-apply', buttons.start, () => self.handleService('start')),
			btn(_('Restart', 'aether-proxy'), 'cbi-button-apply', buttons.restart, () => self.handleService('restart')),
			btn(_('Stop', 'aether-proxy'), 'cbi-button-negative', buttons.stop, () => self.handleService('stop'))
		]);
	},

	nextStatusRead: function() {
		this.statusRead = (this.statusRead ?? 0) + 1;
		return this.statusRead;
	},

	/* A pre-action automatic read must not overwrite a newer startup result. */
	acceptStatus: function(reply, read) {
		if (!this.isActive() || read < (this.acceptedRead ?? 0))
			return false;
		this.acceptedRead = read;
		this.status = reply ?? null;
		const markers = model.status_markers(this.status);
		if (markers) {
			/* since has second precision. Activation can share the stopped stamp;
			   the inactive-to-active edge must also replace pre-start inventory. */
			const activated = this.lastMarkers && !this.lastActive && model.startup_complete(this.status);
			if (this.lastMarkers && (markers.since !== this.lastMarkers.since || activated)) {
				this.loadVersion(true);
				this.loadComponents(true);
			}
			this.lastMarkers = markers;
			this.lastActive = model.startup_complete(this.status);
		}
		if (this.startupPhase === 'timeout' && model.startup_complete(this.status))
			this.startupPhase = null;
		this.refresh(this.status, undefined, this.latestEvents);
		if (this.initialReading) {
			this.initialReading = false;
			this.startPolling(this.interval);
		}
		return true;
	},

	refreshConfig: function(read, was_switching, force = true) {
		const lifetime = this.lifetime;
		if (this.configRequest)
			return this.configRequest;
		const now = Date.now();
		if (!force && this.configReadAt != null && now >= this.configReadAt && now - this.configReadAt < 60000)
			return Promise.resolve();
		/* A newly mismatched status can be an external change, not our pending
		   switch. Only an already-known, still-pending switch blocks the read. */
		if (!this.isActive() || this.enabling || this.switching || (was_switching && this.vm?.switch_busy))
			return Promise.resolve();
		/* Advance the existing 60s grid, not completion time: RPC latency must
		   not push the next 60s poll just short of its configuration deadline. */
		const elapsed = now - this.configReadAt;
		const syncedAt = !force && this.configReadAt != null && elapsed >= 60000
			? this.configReadAt + Math.floor(elapsed / 60000) * 60000 : now;
		/* unload is synchronous, and load alone would return the SDK's cache. */
		const request = Promise.resolve().then(() => {
			if (!this.isActive(lifetime))
				return;
			uci.unload('aetherproxy');
			return this.load(lifetime);
		}).then((data) => {
			if (!this.isActive(lifetime) || read !== this.acceptedRead || this.enabling || this.switching)
				return;
			this.configReadAt = syncedAt;
			const unchanged = this.currentNode === data.node && this.currentMode === data.mode
				&& (this.currentPortScope || 'all') === (data.port_scope || 'all')
				&& this.enabled === data.enabled && this.heatmapCfg === data.heatmap
				&& JSON.stringify(this.labels) === JSON.stringify(data.labels);
			if (unchanged)
				return;
			this.labels = data.labels;
			this.currentNode = data.node;
			this.currentMode = data.mode;
			this.currentPortScope = data.port_scope || 'all';
			this.enabled = data.enabled;
			const heatmapWas = this.heatmapCfg;
			this.heatmapCfg = data.heatmap;
			/* A changed heatmap switch re-evaluates the card immediately: off
			   clears it, on forces a fresh read. */
			if (this.heatmapCfg !== heatmapWas) {
				this.heatmapReply = null;
				this.heatmapReadAt = null;
				this.heatmapFailed = false;
				this.heatmapError = null;
				this.heatmapOff = false;
				this.heatmapGood = null;
				this.loadHeatmap();
			}
			this.refresh(this.status, undefined, this.latestEvents);
		}).catch((e) => {
			/* A failed UCI read keeps the last complete snapshot and retries on
			   the next refresh (docs/10 r14 概览页复审结论). */
			console.warn('aether-proxy: reading overview configuration failed:', e);
		}).finally(() => {
			if (this.configRequest === request)
				this.configRequest = null;
		});
		this.configRequest = request;
		return request;
	},

	/* Manual refresh, service actions and replacement pollers share the same
	   promise: ap.poll alone cannot serialize these independent entry points. */
	fetchRefresh: function(forceConfig = true) {
		if (!this.isActive())
			return Promise.resolve();
		if (this.refreshing) {
			this.forceConfig ||= forceConfig && !this.configRequest;
			return this.refreshing;
		}
		this.forceConfig = forceConfig;
		const lifetime = this.lifetime;
		const read = this.nextStatusRead();
		this.refreshing = ap.call('status', undefined, lifetime).then((reply) => {
			if (!this.isActive(lifetime))
				return;
			const was_switching = this.vm?.switch_busy;
			/* Status controls update before the slower stats/events reads. */
			if (!this.acceptStatus(reply, read))
				return;
			const syncConfig = this.forceConfig;
			this.forceConfig = false;
			return Promise.all([
				this.refreshConfig(read, was_switching, syncConfig),
				ap.call('stats', undefined, lifetime)
			]).then((results) => {
				const stats = results[1];
				if (!this.isActive(lifetime))
					return;
				this.updateTraffic(stats);
				return this.diagnosticEvents(reply, this.currentNode, this.currentMode).then((events) => {
					if (!this.isActive(lifetime) || read !== this.acceptedRead)
						return;
					const startup = model.startup_events_needed(reply);
					/* A switch floor excludes an earlier target's failure. Startup attempts
					   have their own START_RETRY boundaries and must keep same-second events. */
					if (!startup)
						events = model.newer_events(events, this.reasonFloor);
					this.latestEvents = events;
					/* Startup details live in the runtime block; switch diagnostics change only
					   the banner and guards so edited controls stay mounted. */
					if (startup) {
						this.refresh(reply, undefined, events);
						return;
					}
					const next = model.build(reply, this.version, this.labels,
						Math.floor(Date.now() / 1000), this.enabled, this.currentNode, this.components,
						events, this.manualProbe, this.currentMode);
					for (const key of ['switch_notice', 'switch_busy', 'switch_title'])
						this.vm[key] = next[key];
					this.updateNodeButton?.();
					this.updateNotices();
				});
			});
		}).then(() => {
			if (this.isActive(lifetime))
				return this.loadHeatmap();
		}).then(() => {
			/* A manual refresh joining a stats/history read still requests config sync. */
			if (this.isActive(lifetime) && this.forceConfig) {
				this.forceConfig = false;
				return this.refreshConfig(this.acceptedRead, this.vm?.switch_busy, true);
			}
		}).finally(() => {
			if (lifetime === this.lifetime)
				this.refreshing = null;
		});
		return this.refreshing;
	},

	/* T16.8, design §2.1: reuse the existing refresh path with a 60s TTL.
	   A local date change bypasses the TTL; never add a separate history poller. */
	loadHeatmap: function() {
		if (!this.isActive())
			return;
		if (!model.heatmap_enabled(this.heatmapCfg) || this.heatmapOff) {
			this.updateHeatmap();
			return;
		}
		if (this.heatmapRequest)
			return this.heatmapRequest;
		const now = Date.now(), today = model.heatmap_today(now);
		if (this.heatmapReadAt != null && now >= this.heatmapReadAt &&
			now - this.heatmapReadAt < 60000 && today === this.heatmapReadDay)
			return;
		// Throttle failed reads too, without discarding the last good grid.
		this.heatmapReadAt = now;
		this.heatmapReadDay = today;
		// A quota save invalidates older in-flight reads, not newer history.
		const revision = this.quotaRevision ?? 0;
		const lifetime = this.lifetime;
		const request = ap.call('stats_history', undefined, lifetime).then((reply) => {
			if (!this.isActive(lifetime) || !model.heatmap_enabled(this.heatmapCfg))
				return;
			if (revision !== (this.quotaRevision ?? 0) && this.heatmapReply)
				reply = { ...reply, quota: this.heatmapReply.quota };
			const day = model.heatmap_today(Date.now());
			const vm = model.heatmap_view(reply, day);
			if (vm.state === 'error') {
				if (!this.heatmapFailed)
					console.warn('aether-proxy: reading the usage history failed:', reply?.code ?? 'RPC_FAILED');
				this.heatmapFailed = true;
				this.heatmapError = vm.text;
			}
			else {
				this.heatmapFailed = false;
				this.heatmapError = null;
				this.heatmapOff = vm.state === 'off';
				this.heatmapReply = reply;
				this.heatmapGood = vm.state === 'off' ? null : vm;
				this.heatmapGoodDay = day;
			}
			this.updateHeatmap();
		}).finally(() => {
			if (this.heatmapRequest === request)
				this.heatmapRequest = null;
		});
		this.heatmapRequest = request;
		return request;
	},

	/* Local top-layer popover: no shared hint or ancestor overflow changes. */
	createMonthlyInfo: function() {
		this.closeMonthlyInfo?.();
		this.monthlyDetails = E('dl');
		this.monthlyPopup = E('div', { popover: 'manual', 'class': 'ap-monthly-popup',
			role: 'region', 'aria-label': _('Monthly traffic statistics', 'aether-proxy') }, [
			E('strong', {}, [_('Monthly traffic statistics', 'aether-proxy')]), this.monthlyDetails,
			E('p', {}, [_('Only recorded proxy traffic on this device is counted; it may differ from your provider’s billing data.', 'aether-proxy')])
		]);
		let open = false, pointerOpen = null;
		const position = () => this.positionMonthlyInfo();
		const outside = event => {
			if (!this.monthlyInfo.contains(event.target)) show(false);
		};
		const show = visible => {
			if (visible === open) return;
			open = visible;
			this.monthlyInfo.setAttribute('aria-expanded', String(open));
			if (open) {
				this.monthlyPopup.showPopover();
				position();
			}
			else this.monthlyPopup.hidePopover();
			for (const [type, handler] of [['resize', position], ['scroll', position], ['pointerdown', outside]])
				window[open ? 'addEventListener' : 'removeEventListener'](type, handler, true);
			for (const type of ['resize', 'scroll'])
				window.visualViewport?.[open ? 'addEventListener' : 'removeEventListener'](type, position);
		};
		this.closeMonthlyInfo = () => show(false);
		this.monthlyInfo = E('span', { role: 'button', tabindex: '0',
			'aria-label': _('Monthly traffic statistics', 'aether-proxy'), 'aria-expanded': 'false',
			'class': 'ap-monthly-info',
			pointerdown: () => { pointerOpen = open; },
			pointercancel: () => { pointerOpen = null; },
			focus: () => show(true),
			blur: () => { pointerOpen = null; show(false); },
			click: event => {
				event.preventDefault(); event.stopPropagation();
				show(!(pointerOpen ?? open)); pointerOpen = null;
			},
			keydown: event => {
				if (!['Escape', 'Enter', ' '].includes(event.key)) return;
				event.preventDefault(); event.stopPropagation(); pointerOpen = null;
				if (!event.repeat) show(event.key !== 'Escape' && !open);
			}
		}, ['i', this.monthlyPopup]);
	},

	positionMonthlyInfo: function() {
		const popup = this.monthlyPopup;
		const viewport = window.visualViewport;
		const left = (viewport?.offsetLeft ?? 0) + 8, top = (viewport?.offsetTop ?? 0) + 8;
		const right = left + (viewport?.width ?? window.innerWidth) - 16;
		const bottom = top + (viewport?.height ?? window.innerHeight) - 16;
		const anchor = this.monthlyInfo.getBoundingClientRect();
		popup.style.maxWidth = Math.max(0, right - left) + 'px';
		popup.style.maxHeight = Math.max(0, bottom - top) + 'px';
		const { width, height } = popup.getBoundingClientRect();
		popup.style.left = Math.max(left, Math.min(anchor.right - width, right - width)) + 'px';
		const below = anchor.bottom + 6;
		popup.style.top = Math.max(top, Math.min(below + height <= bottom ? below : anchor.top - 6 - height,
			bottom - height)) + 'px';
	},

	quotaSelection: function(bytes) {
		this.quotaSelect.value = bytes == null ? 'none'
			: QUOTA_PRESETS.includes(bytes / 1e9) ? String(bytes / 1e9) : 'custom';
		this.quotaInput.value = bytes == null ? '' : String(bytes / 1e9);
		this.quotaEditing = this.quotaSelect.value === 'custom';
		this.quotaSelect.hidden = false;
		this.quotaCustom.hidden = !this.quotaEditing;
	},

	quotaError: function(code) {
		this.quotaErrorNode.textContent = _('Saving quota failed (%s)', 'aether-proxy').replace('%s', code);
		this.quotaErrorNode.hidden = false;
	},

	cancelQuota: function(code) {
		this.quotaSelection(this.quotaCommitted ?? null);
		this.quotaError(code);
	},

	commitQuotaInput: function() {
		if (!this.quotaEditing || this.quotaSaving)
			return;
		const text = this.quotaInput.value.trim();
		const gb = Number(text);
		if (!/^\d+$/.test(text) || !Number.isInteger(gb) || gb < 1 || gb > 100000) {
			this.cancelQuota('USAGE');
			return;
		}
		// Enter can trigger blur as the input is disabled; never submit twice.
		if (gb * 1e9 === this.quotaCommitted)
			return;
		return this.saveQuota(gb * 1e9);
	},

	readHeatmapOptions: function() {
		try {
			return model.heatmap_options(JSON.parse(window.localStorage.getItem('aether-proxy.heatmap')));
		}
		catch (e) {
			console.warn('Unable to read heatmap preference:', e);
			return model.heatmap_options(null);
		}
	},

	saveHeatmapOptions: function() {
		const options = model.heatmap_options({ palette: this.heatmapPalette.value });
		try {
			window.localStorage.setItem('aether-proxy.heatmap', JSON.stringify(options));
		}
		catch (e) {
			this.heatmapSettingsStatus.className = 'ap-heat-status ap-heat-error';
			this.heatmapSettingsStatus.textContent = _('Saving display settings failed.', 'aether-proxy');
			this.heatmapPalette.value = this.heatmapOptions.palette;
			return;
		}
		this.heatmapOptions = options;
		this.heatmapPalette.value = options.palette;
		this.heatmapContainer.className = 'ap-heat-wrap ap-heat-' + options.palette;
		this.heatmapSettingsStatus.className = 'ap-heat-status';
		this.heatmapSettingsStatus.textContent = _('Saved in this browser.', 'aether-proxy');
	},

	createHeatmap: function() {
		this.quotaSelect = E('select', { change: () => {
			// Even the first slow history reply must not overwrite user edits.
			this.quotaSynced = true;
			this.quotaEditing = this.quotaSelect.value === 'custom';
			this.quotaCustom.hidden = !this.quotaEditing;
			this.quotaSelect.hidden = false;
			if (!this.quotaEditing)
				return this.saveQuota(this.quotaSelect.value === 'none' ? null : +this.quotaSelect.value * 1e9);
			this.quotaInput.focus?.();
		} }, [
			E('option', { value: 'none' }, [ _('Unlimited', 'aether-proxy') ]),
			...QUOTA_PRESETS.map((gb) => E('option', { value: String(gb) },
				[ gb === 1000 ? '1 TB' : gb + ' ' + _('GB', 'aether-proxy') ])),
			E('option', { value: 'custom' }, [ _('Custom…', 'aether-proxy') ])
		]);
		this.quotaInput = E('input', { type: 'text', inputmode: 'numeric',
			'aria-label': _('Monthly quota', 'aether-proxy'),
			keydown: (ev) => {
				if (ev.key === 'Enter') {
					ev.preventDefault();
					return this.commitQuotaInput();
				}
				if (ev.key === 'Escape') {
					ev.preventDefault();
					this.cancelQuota('CANCELLED');
				}
			} });
		// Overlay only the select's text area: the native arrow stays usable in custom mode.
		const quotaCell = E('span', { style: 'width:calc(100% - 2em); min-width:0' }, [this.quotaInput]);
		ap.clear_input(this.quotaInput);
		this.quotaCustom = E('span', {
			hidden: true,
			// Tab onto the clear action is still inside this editor. Commit only on leaving.
			focusout: event => {
				if (!this.quotaCustom.contains(event.relatedTarget))
					this.commitQuotaInput();
			}
		}, [ quotaCell, ' ', _('GB', 'aether-proxy') ]);
		this.quotaControl = E('span', { 'class': 'ap-quota-control' }, [ this.quotaSelect, this.quotaCustom ]);
		this.quotaErrorNode = E('p', { hidden: true, style: this.colorStyle('warn') });
		this.heatmapCells = Array.from({ length: model.heatmap_days }, (_, i) => {
			const position = model.heatmap_position(i);
			return E('div', { 'class': 'ap-heat-cell ap-heat-void',
				style: 'grid-row:' + position.row + '; grid-column:' + position.column });
		});
		this.heatmapGridNode = E('div', { 'class': 'ap-heat-grid' }, this.heatmapCells);
		this.heatmapPalette = E('select', { 'class': 'ap-heat-palette',
			'aria-label': _('Colour scale', 'aether-proxy'), change: () => this.saveHeatmapOptions()
		}, [ E('option', { value: 'mono' }, [_('Monochrome', 'aether-proxy')]),
			E('option', { value: 'dusk' }, [_('Dusk blue-purple', 'aether-proxy')]),
			E('option', { value: 'seafoam' }, [_('Sea-mist teal', 'aether-proxy')]) ]);
		this.heatmapPalette.value = this.heatmapOptions.palette;
		this.heatmapSettingsStatus = E('small', { 'class': 'ap-heat-status', role: 'status', 'aria-live': 'polite' });
		this.monthlyUsage = E('strong', {}, ['—']);
		this.monthlyShare = E('span');
		this.createMonthlyInfo();
		this.monthlyNode = E('span', { 'class': 'ap-heat-monthly' }, [
			E('small', {}, [_('Used this month', 'aether-proxy')]), this.monthlyUsage,
			this.monthlyShare, this.monthlyInfo
		]);
		this.historyErrorNode = E('p', { hidden: true, style: this.colorStyle('warn') });
		dom.content(this.heatmapContainer, [
			E('div', { 'class': 'ap-heat-caption' }, [
				E('span', { 'class': 'ap-heat-quota' }, [
					E('label', {}, [ _('Monthly quota', 'aether-proxy'), ' ', this.quotaControl ])
				]), this.monthlyNode, this.heatmapPalette
			]), this.quotaErrorNode, this.heatmapGridNode, this.historyErrorNode, this.heatmapSettingsStatus
		]);
		this.heatmapContainer.className = 'ap-heat-wrap ap-heat-' + this.heatmapOptions.palette;
		this.quotaSynced = false;
		this.quotaCommitted = null;
	},

	saveQuota: function(bytes) {
		if (this.quotaSaving || this.switching)
			return;
		const error = (code) => this.quotaError(code);
		if (bytes !== null && (!Number.isSafeInteger(bytes) || bytes < 1e9 || bytes > 1e14)) {
			error('USAGE');
			return;
		}
		this.quotaSaving = true;
		this.quotaSelect.disabled = this.quotaInput.disabled = true;
		return ap.call('stats_quota', bytes == null ? { action: 'clear' } : { action: 'set', bytes })
			.then((reply) => {
				if (reply.ok !== true) {
					error(reply.code ?? 'RPC_FAILED');
					return;
				}
				this.quotaRevision = (this.quotaRevision ?? 0) + 1;
				this.heatmapReply = {
					...(this.heatmapReply ?? { ok: true, enabled: true, days: [] }), quota: reply.quota
				};
				this.heatmapGoodDay = model.heatmap_today(Date.now());
				this.heatmapGood = model.heatmap_view(this.heatmapReply, this.heatmapGoodDay);
				this.quotaCommitted = reply.quota.bytes;
				this.quotaSelection(reply.quota.bytes);
				this.quotaErrorNode.hidden = true;
				this.updateHeatmap();
			}).catch((err) => {
				error(err?.message ?? 'RPC_FAILED');
			}).finally(() => {
				this.quotaSaving = false;
				this.quotaSelect.disabled = this.quotaInput.disabled = false;
			});
	},

	updateHeatmap: function() {
		if (!this.heatmapContainer)
			return;
		const enabled = model.heatmap_enabled(this.heatmapCfg) && !this.heatmapOff;
		if (enabled && !this.heatmapContainer.children.length)
			this.createHeatmap();
		if (!enabled && this.heatmapContainer.children.length) {
			this.closeMonthlyInfo?.();
			dom.content(this.heatmapContainer, []);
			this.heatmapCells = null;
		}
		this.mountTraffic();
		if (!enabled)
			return;
		// Re-anchor cached history on local month rollover, even if the fresh read failed.
		const today = model.heatmap_today(Date.now());
		if (!this.heatmapGood || this.heatmapGoodDay !== today) {
			this.heatmapGood = model.heatmap_view(this.heatmapReply ?? { ok: true, enabled: true, days: [] }, today);
			this.heatmapGoodDay = today;
		}
		const vm = this.heatmapGood;
		if (vm?.state === 'ok') {
			this.monthlyUsage.textContent = vm.monthly.usage;
			this.monthlyShare.textContent = vm.monthly.share;
			this.monthlyShare.setAttribute('style', this.colorStyle(vm.monthly.level));
			dom.content(this.monthlyDetails, vm.monthly.rows.flatMap(([label, value], index) => [
				E('dt', index === 1 ? { title: _('Only proxy traffic in existing statistics records on this device is summed. Uncollected periods are excluded; a recorded day does not imply complete all-day collection.', 'aether-proxy') } : {}, [label]), E('dd', {}, [value])
			]));
			if (this.monthlyInfo.getAttribute('aria-expanded') === 'true')
				this.positionMonthlyInfo();
			if (!this.quotaSynced && this.heatmapReply) {
				this.quotaCommitted = vm.quota;
				this.quotaSelection(vm.quota);
				this.quotaSynced = true;
			}
			vm.cells.forEach((cell, i) => {
				const node = this.heatmapCells[i];
				node.className = 'ap-heat-cell ' + (cell ? 'ap-heat-l' + cell.level : 'ap-heat-void');
				if (cell)
					node.setAttribute('title', cell.tip);
				else
					node.removeAttribute('title');
			});
		}
		this.historyErrorNode.textContent = this.heatmapError ?? '';
		this.historyErrorNode.hidden = !this.heatmapError;
	},

	/* Move the existing live column only on switch changes, never on a poll. */
	mountTraffic: function() {
		if (!this.trafficBody)
			return;
		const enabled = model.heatmap_enabled(this.heatmapCfg) && !this.heatmapOff;
		if (this.trafficSplit === enabled)
			return;
		this.trafficSplit = enabled;
		this.trafficLive.className = enabled ? 'ap-traffic-live' : '';
		if (enabled)
			dom.content(this.trafficLive, [ this.trafficTable, this.connectionLine ]);
		dom.content(this.trafficBody, [ this.trafficHeading, ...(enabled
			? [ E('div', { 'class': 'ap-traffic-columns' }, [ this.heatmapContainer, this.trafficLive ]) ]
			: [ this.trafficTable, this.connectionLine ]) ]);
	},

	readInterval: function() {
		try {
			return model.refresh_interval(window.localStorage.getItem('aether-proxy.refresh'));
		}
		catch (e) {
			console.warn('Unable to read Dashboard refresh preference:', e);
			return model.refresh_interval(null);
		}
	},

	setInterval: function(value) {
		if (this.switching)
			return;
		try {
			window.localStorage.setItem('aether-proxy.refresh', value);
		}
		catch (e) {
			console.warn('Unable to save Dashboard refresh preference:', e);
		}
		this.startPolling(model.refresh_interval(value));
	},

	startPolling: function(interval) {
		if (this.poller)
			this.poller.stop();
		this.interval = interval;
		this.poller = this.isActive() && !this.initialReading && interval
			? ap.poll(() => this.fetchRefresh(false), interval, this.lifetime) : null;
	},

	handleNode: async function(node, mode, port_scope) {
		if (this.switching || this.enabling || this.startup || this.localSwitchBusy())
			return;
		const current_scope = this.currentPortScope || 'all';
		const target_scope = port_scope ?? current_scope;
		const request = model.switch_request(node, mode, this.vm?.current_node, this.vm?.current_mode,
			port_scope, current_scope);
		if (!request)
			return;
		const target_node = request.kind === 'scope' ? (this.currentNode || node) : node;
		const target_mode = request.kind === 'scope' ? (this.currentMode || mode) : (mode || this.currentMode);
		const session = this.beginSwitch(target_node, target_mode, request.kind, target_scope);
		this.nodeEdited = this.modeEdited = this.portScopeEdited = false;
		try {
			if (this.configRequest)
				await this.configRequest;
			if (!this.switchActive(session))
				return;
			const reply = await ap.call(request.method, request.params);
			if (!this.switchActive(session))
				return;
			session.reply = reply;
			if (reply?.committed === false) {
				this.switchPhase(session, 'preflight-failed', model.node_use_message(reply, this.status, request.kind));
				return;
			}
			/* Missing/null committed is indeterminate, never permission to overwrite UCI. */
			if (reply?.committed !== true) {
				this.switchPhase(session, 'timeout', _('The switch result is uncertain. Check the overview or logs.',
					'aether-proxy'));
				return;
			}
			await this.readSwitchConfig(session);
			if (!this.switchActive(session))
				return;
			if (!reply.ok)
				await this.rollbackSwitch(session);
			else if (reply.reload === false)
				await this.finishSwitch(session, 'success');
			else
				await this.pollSwitch(session);
		}
		catch (e) {
			if (this.switchActive(session))
				this.switchPhase(session, 'timeout', String(e?.message ?? e));
		}
	},

	localSwitchBusy: function() {
		const released = this.releasedSwitch;
		return !!this.vm?.switch_busy && !(released && released.node === this.currentNode
			&& released.mode === this.currentMode);
	},

	/* T10.71 / handoff §2.2: only Apply creates a session. External changes keep
	   the ordinary banner. Session identity fences every late RPC and timer. */
	beginSwitch: function(node, mode, kind, port_scope) {
		const current_scope = this.currentPortScope || 'all';
		const target_scope = port_scope ?? current_scope;
		const session = { node, mode, port_scope: target_scope, kind, phase: 'switching', started: Date.now() / 1000,
			from: this.switchLabels(this.vm?.current_node, this.vm?.current_mode, current_scope),
			to: this.switchLabels(node, mode, target_scope),
			baseline: JSON.stringify(this.status?.last_reload) };
		this.switchSession = session;
		this.switching = true;
		this.switchBanner = null;
		this.releasedSwitch = null;
		this.reasonFloor = model.switch_floor(this.latestEvents, this.reasonFloor);
		this.latestEvents = null;
		if (this.actionFields)
			this.actionFields.disabled = true;
		session.cleanup = () => this.closeSwitch(true);
		window.addEventListener('pagehide', session.cleanup);
		session.deadline = this.delayRefresh(() => {
			const failed = ['timeout', 'rollback-failed', 'preflight-failed'].includes(session.phase);
			if (this.switchSession === session && !failed)
				this.switchPhase(session, 'timeout');
		}, 60000);
		this.drawSwitch();
		this.updateNotices?.();
		this.updateNodeButton?.();
		return session;
	},

	switchActive: function(session) {
		return this.isActive() && this.switchSession === session && ['switching', 'rolling-back'].includes(session.phase);
	},

	switchPhase: function(session, phase, detail) {
		if (this.switchSession !== session)
			return;
		session.phase = phase;
		session.detail = detail;
		if (!this.switchActive(session)) {
			session.poller?.stop();
			if (!['success', 'rolled-back'].includes(phase))
				window.clearTimeout(session.deadline);
		}
		if (['rollback-failed', 'timeout'].includes(phase))
			this.switchBanner = this.switchMessage(session).text;
		this.drawSwitch();
		this.updateNotices?.();
	},

	/* T10.74: capture labels before refreshes can replace the node/name table. */
	switchLabels: function(node, mode, port_scope) {
		return {
			node: this.labels?.[node] || node || _('Not selected', 'aether-proxy'),
			mode: model.mode_text(mode),
			port_scope: model.port_scope_text(port_scope)
		};
	},

	switchTarget: function(labels, kind) {
		if (kind === 'mode')
			return switchFormat(_('mode “%s”', 'aether-proxy'), labels.mode);
		if (kind === 'both')
			return switchFormat(_('node “%s” (mode “%s”)', 'aether-proxy'), labels.node, labels.mode);
		if (kind === 'scope')
			return switchFormat(_('port scope “%s”', 'aether-proxy'), labels.port_scope);
		if (kind === 'node_scope')
			return switchFormat(_('node “%s” (port scope “%s”)', 'aether-proxy'), labels.node, labels.port_scope);
		if (kind === 'mode_scope')
			return switchFormat(_('mode “%s” (port scope “%s”)', 'aether-proxy'), labels.mode, labels.port_scope);
		if (kind === 'all')
			return switchFormat(_('node “%s” (mode “%s”, port scope “%s”)', 'aether-proxy'),
				labels.node, labels.mode, labels.port_scope);
		return switchFormat(_('“%s”', 'aether-proxy'), labels.node);
	},

	/* Both overlay and persistent banner use this title + detail, never competing summaries. */
	switchMessage: function(session) {
		const from = this.switchTarget(session.from, session.kind);
		const to = this.switchTarget(session.to, session.kind);
		const titles = {
			'switching': switchFormat(_('Switching from %s to %s…', 'aether-proxy'), from, to),
			'success': switchFormat(_('Switched to %s', 'aether-proxy'), to),
			'preflight-failed': switchFormat(_('Switch not committed; still using %s', 'aether-proxy'), from),
			'rolling-back': switchFormat(_('Switch failed; restoring %s…', 'aether-proxy'), to),
			'rolled-back': switchFormat(_('Restored to %s', 'aether-proxy'), to),
			'rollback-failed': switchFormat(_('Switch failed; could not restore %s', 'aether-proxy'), to),
			'timeout': switchFormat(_('Not finished; target is %s', 'aether-proxy'), to)
		};
		const title = titles[session.phase];
		const detail = session.detail;
		return { title, detail, text: [title, detail].filter(Boolean).join(' ') };
	},

	drawSwitch: function() {
		const session = this.switchSession;
		if (!this.switchOverlay || !session)
			return;
		const message = this.switchMessage(session);
		const closable = ['preflight-failed', 'rollback-failed', 'timeout'].includes(session.phase);
		dom.content(this.switchOverlay, E('div', {
			role: 'dialog', 'aria-modal': 'true', 'aria-live': 'polite',
			style: 'position:fixed; inset:0; z-index:10000; background:rgba(0,0,0,.65); '
				+ 'display:flex; align-items:center; justify-content:center'
		}, [E('div', { 'class': 'cbi-section', style: 'max-width:36em; padding:2em' }, [
			E('h3', {}, [message.title]),
			...(message.detail ? [E('p', {}, [message.detail])] : []),
			...(closable ? [E('button', { 'class': 'cbi-button', click: () => this.closeSwitch() },
				[_('Close', 'aether-proxy')])] : [])
		])]));
	},

	closeSwitch: function(force) {
		const session = this.switchSession;
		if (!session || (!force && this.switchActive(session)))
			return;
		session.poller?.stop();
		window.clearTimeout(session.deadline);
		window.clearTimeout(session.closeTimer);
		window.removeEventListener('pagehide', session.cleanup);
		if (['timeout', 'rollback-failed'].includes(session.phase))
			this.releasedSwitch = { node: this.currentNode, mode: this.currentMode };
		this.switchSession = null;
		this.switching = false;
		if (this.actionFields)
			this.actionFields.disabled = false;
		if (this.switchOverlay)
			dom.content(this.switchOverlay, []);
		this.updateNodeButton?.();
	},

	readSwitchConfig: async function(session) {
		if (!this.isActive() || (session && this.switchSession !== session))
			return;
		uci.unload('aetherproxy');
		const lifetime = this.lifetime;
		const data = await this.load(lifetime);
		if (!this.isActive(lifetime) || (session && this.switchSession !== session))
			return;
		this.currentNode = data.node;
		this.currentMode = data.mode;
		this.currentPortScope = data.port_scope || 'all';
		this.labels = data.labels;
		this.enabled = data.enabled;
		this.heatmapCfg = data.heatmap;
	},

	pollSwitch: async function(session) {
		if (!this.switchActive(session) || session.reading)
			return;
		session.poller ??= ap.poll(() => this.pollSwitch(session), 2000, this.lifetime);
		session.reading = true;
		try {
			const read = this.nextStatusRead();
			const status = await ap.call('status', undefined, this.lifetime);
			if (!this.switchActive(session))
				return;
			this.acceptStatus(status, read);
			const result = model.reload_result(status, session);
			if (result?.ok === true)
				await this.finishSwitch(session, session.phase === 'rolling-back' ? 'rolled-back' : 'success');
			else if (result?.ok === false) {
				if (session.phase === 'rolling-back')
					this.switchPhase(session, 'rollback-failed', result.error);
				else
					await this.rollbackSwitch(session);
			}
		}
		catch (e) {
			/* A failed read proves nothing; keep the independent deadline, never guess a rollback. */
			console.warn('aether-proxy: switch status read failed:', e);
		}
		finally {
			session.reading = false;
		}
	},

	rollbackSwitch: async function(session) {
		if (!this.switchActive(session) || session.phase === 'rolling-back')
			return;
		/* The rollback target comes from the committed reply, not a possibly stale runtime.
		   Keep session.node/mode/port_scope unchanged until the existing UCI ownership check passes. */
		session.to = this.switchLabels(session.reply?.previous, session.reply?.previous_mode,
			session.reply?.previous_port_scope ?? session.port_scope);
		this.switchPhase(session, 'rolling-back');
		try {
			await this.readSwitchConfig(session);
			if (!this.switchActive(session))
				return;
			if (this.currentNode !== session.node || this.currentMode !== session.mode
				|| (this.currentPortScope || 'all') !== session.port_scope) {
				this.switchPhase(session, 'rollback-failed',
					_('Settings changed in another page; they were not overwritten.', 'aether-proxy'));
				return;
			}
			const reply = session.reply;
			/* TODO(design): node_use cannot restore an unset node/mode. Do not invent
			   an old value or issue a partial restore when the API cannot express it. */
			const restore_scope = ['scope', 'node_scope', 'mode_scope', 'all'].includes(session.kind);
			const scope_only = session.kind === 'scope';
			const uses_mode = scope_only || session.kind === 'mode' || session.kind === 'mode_scope';
			const needs_mode = !['scope', 'node_scope'].includes(session.kind);
			if ((needs_mode && !reply.previous_mode) || (!uses_mode && !reply.previous)
				|| (restore_scope && !reply.previous_port_scope)) {
				this.switchPhase(session, 'rollback-failed',
					_('Previous settings cannot be restored automatically. Check the overview or logs.',
						'aether-proxy'));
				return;
			}
			const method = uses_mode ? 'mode_use' : 'node_use';
			const params = scope_only
				? { port_scope: reply.previous_port_scope }
				: (method === 'mode_use'
					? { mode: reply.previous_mode }
					: (needs_mode ? { id: reply.previous, mode: reply.previous_mode } : { id: reply.previous }));
			if (restore_scope)
				params.port_scope = reply.previous_port_scope;
			session.node = uses_mode ? session.node : reply.previous;
			if (needs_mode)
				session.mode = reply.previous_mode;
			if (restore_scope)
				session.port_scope = reply.previous_port_scope;
			session.started = Date.now() / 1000;
			session.baseline = JSON.stringify(this.status?.last_reload);
			const restored = await ap.call(method, params);
			if (!this.switchActive(session))
				return;
			if (restored?.ok !== true || restored.committed !== true) {
				this.switchPhase(session, 'rollback-failed', restored?.detail || restored?.code);
				return;
			}
			await this.readSwitchConfig(session);
			if (restored.reload === false)
				await this.finishSwitch(session, 'rolled-back');
			else if (this.switchActive(session))
				session.poller ??= ap.poll(() => this.pollSwitch(session), 2000, this.lifetime);
		}
		catch (e) {
			if (this.switchActive(session))
				this.switchPhase(session, 'rollback-failed', String(e?.message ?? e));
		}
	},

	finishSwitch: async function(session, phase) {
		if (!this.switchActive(session))
			return;
		await this.readSwitchConfig(session);
		if (!this.switchActive(session))
			return;
		this.reasonFloor = model.switch_floor(this.latestEvents, this.reasonFloor);
		this.latestEvents = null;
		this.refresh(this.status, undefined, null);
		this.switchPhase(session, phase);
		session.closeTimer = this.delayRefresh(async () => {
			if (this.switchSession !== session)
				return;
			try {
				await this.readSwitchConfig(session);
				if (!this.isActive() || this.switchSession !== session)
					return;
				const read = this.nextStatusRead();
				const status = await ap.call('status', undefined, this.lifetime);
				if (this.switchSession !== session)
					return;
				if (session.phase !== phase)
					return;
				this.acceptStatus(status, read);
				this.closeSwitch();
			}
			catch (e) {
				this.switchPhase(session, 'timeout', String(e?.message ?? e));
			}
		}, 2000);
	},

	handleProbe: function() {
		if (this.switching || this.probing || this.probeButton.disabled)
			return;
		const site = this.probeSites.value;
		const label = this.siteOptions.find(option => option.value === site).text;
		this.probing = true;
		this.updateProbeButton();
		dom.content(this.probeButton, _('Measuring latency…', 'aether-proxy'));
		/* Display only: this one-shot result never writes monitor health or polls. */
		return ap.call('probe_url', { site: site }).then((reply) => {
			const result = model.manual_probe(reply, label, this.status, Math.floor(Date.now() / 1000));
			if (result) {
				this.manualProbe = result;
				this.refresh(this.status, undefined, this.latestEvents);
			}
			else
				ui.addNotification(null, E('p', {}, [ model.probe_error(reply) ]), 'error');
		}).finally(() => {
			this.probing = false;
			dom.content(this.probeButton, _('Test real latency', 'aether-proxy'));
			this.updateProbeButton();
		});
	},

	updateProbeButton: function() {
		this.probeButton.disabled = !this.siteOptions?.length || this.vm?.probe_disabled !== false || !!this.probing;
	},

	probeSitePlaceholder: function(text) {
		dom.content(this.probeSites, [ E('option', { disabled: true, selected: true }, [ text ]) ]);
		this.probeSites.disabled = true;
	},

	readProbeSite: function() {
		try {
			return window.localStorage.getItem('aether-proxy.probe-site');
		}
		catch (e) {
			console.warn('Unable to read probe site preference:', e);
			return null;
		}
	},

	saveProbeSite: function(value) {
		try {
			window.localStorage.setItem('aether-proxy.probe-site', value);
		}
		catch (e) {
			console.warn('Unable to save probe site preference:', e);
		}
	},

	loadProbeSites: function() {
		if (!this.isActive())
			return;
		if (this.siteRequest)
			return this.siteRequest;
		this.siteOptions = [];
		this.probeSitePlaceholder(_('Reading…', 'aether-proxy'));
		dom.content(this.probeMessage, '');
		this.updateProbeButton();
		const lifetime = this.lifetime;
		const request = Promise.resolve().then(() => this.isActive(lifetime) ? ap.call('probe_sites', undefined, lifetime) : undefined).then((reply) => {
			if (!this.isActive(lifetime))
				return;
			const sites = model.probe_sites(reply);
			this.siteOptions = sites.options;
			if (sites.error) {
				this.probeSitePlaceholder(_('Reading failed', 'aether-proxy'));
				dom.content(this.probeMessage, [ E('span', {}, [ sites.error ]), E('button', {
					'class': 'cbi-button cbi-button-action', click: () => this.loadProbeSites()
				}, _('Retry', 'aether-proxy')) ]);
			}
			else {
				const saved = this.readProbeSite();
				const selected = sites.options.find(option => option.value === saved) ?? sites.options[0];
				dom.content(this.probeSites, sites.options.map((option) => E('option', {
					value: option.value, selected: option === selected ? 'selected' : null
				}, [ option.text ])));
				this.probeSites.value = selected.value;
				this.probeSites.disabled = false;
			}
			this.updateProbeButton();
		}).finally(() => {
			if (this.siteRequest === request)
				this.siteRequest = null;
		});
		this.siteRequest = request;
		return request;
	},

	button: function(text, fn) {
		return E('button', {
			'class': 'cbi-button cbi-button-apply',
			click: ui.createHandlerFn(this, (...args) => this.switching ? undefined : fn.apply(this, args))
		}, text);
	},

	titleLine: function(interval) {
		const select = E('select', { change: (ev) => this.setInterval(ev.target.value) },
			model.refresh_options(interval).map((option) => E('option', {
				value: option.value, selected: Number(option.value) * 1000 === interval ? 'selected' : null
			}, [ option.text ])));
		return E('div', {
			style: 'display:flex; align-items:center; justify-content:space-between; gap:1em; '
				+ 'flex-wrap:wrap; margin-bottom:1em'
		}, [
			E('div', { style: 'display:flex; align-items:center; gap:1em; flex-wrap:wrap' }, [
				E('h2', {}, [product.name()]), this.enableControl
			]),
			E('div', { 'style': 'display:flex; align-items:center; gap:0.5em; flex-wrap:wrap' }, [
				E('label', { style: 'display:flex; align-items:center; gap:0.5em' }, [
					E('span', { style: 'white-space: nowrap' }, _('Automatic refresh', 'aether-proxy')), select
				]),
				this.button(_('Refresh', 'aether-proxy'), () => this.fetchRefresh())
			])
		]);
	},

	probeControls: function() {
		this.probeSites = E('select', { disabled: true, style: 'width:auto',
			'aria-label': _('Probe site', 'aether-proxy'),
			change: (ev) => this.saveProbeSite(ev.target.value) });
		this.probeSitePlaceholder(_('Reading…', 'aether-proxy'));
		/* Own the disabled state: createHandlerFn unconditionally enables on completion. */
		this.probeButton = E('button', {
			'class': 'cbi-button cbi-button-apply', click: () => this.handleProbe()
		}, _('Test real latency', 'aether-proxy'));
		this.probeButton.disabled = true;
		this.probeMessage = E('span', { 'aria-live': 'polite' });
		return E('div', { 'style': 'display:flex; align-items:center; gap:0.5em; flex-wrap:wrap' }, [
			this.probeSites, this.probeButton, this.probeMessage
		]);
	},

	portScopeControls: function(selected_scope) {
		const current = selected_scope ?? this.currentPortScope ?? (uci.get('aetherproxy', 'main', 'port_scope') || 'all');
		const select = E('select', { style: 'width:auto; min-width:0', 'aria-label': _('Port scope', 'aether-proxy') }, [
			E('option', { value: 'all' }, _('All ports', 'aether-proxy')),
			E('option', { value: 'common' }, _('Common ports', 'aether-proxy')),
			E('option', { value: 'common_extra' }, _('Common and extra ports', 'aether-proxy'))
		]);
		select.value = current;
		this.portScopeSelect = select;
		select.addEventListener('change', () => {
			this.portScopeEdited = select.value !== this.controlPortScope;
			this.updateNodeButton?.();
		});
		const info = ap.hint_icon({
			text: _('Only affects TCP; UDP keeps its existing proxy policy.', 'aether-proxy'),
			label: _('Port scope information', 'aether-proxy'),
			icon: ''
		});
		info.className = 'ap-port-scope-info';
		return E('label', { style: 'display:flex; align-items:center; gap:0.5em; min-width:0' }, [
			E('span', { style: 'flex-shrink:0' }, [
				_('Port scope', 'aether-proxy'), info
			]), select
		]);
	},

	nodeControls: function(vm, selected = {}) {
		const current = vm.current_node;
		/* Themes size select at 100% (proton2025). Keep the 16em minimum for long
		   labels, but clamp it to the row on screens narrower than 16em; CSS min
		   width otherwise wins over max-width and causes horizontal overflow. */
		const nodes = E('select', {
			style: 'width:auto; min-width:min(16em, 100%); max-width:24em'
		}, vm.node_options.map((option) => E('option', {
			value: option.value, selected: option.value === current ? 'selected' : null
		}, [ option.text ])));
		const modes = E('select', { style: 'width:auto; min-width:0' },
			model.mode_options().map((option) => E('option', {
				value: option.value, selected: option.value === vm.current_mode ? 'selected' : null
			}, [ option.text ])));
		/* Do not let the browser silently select its first mode when runtime mode is unknown. */
		nodes.value = current ?? '';
		modes.value = selected.mode ?? vm.current_mode ?? '';
		if (selected.node && vm.node_options.some(option => option.value === selected.node))
			nodes.value = selected.node;
		this.nodeSelect = nodes;
		this.modeSelect = modes;
		const scope = this.portScopeControls(selected.port_scope);
		const button = E('button', {
			'class': 'cbi-button cbi-button-apply', click: async () => {
				if (button.disabled)
					return;
				await this.handleNode(nodes.value, modes.value, this.portScopeSelect.value);
			}
		}, _('Apply', 'aether-proxy'));
		const update = this.updateNodeButton = () => {
			const busy = !!this.switching || !!this.enabling || !!this.startup || this.localSwitchBusy();
			nodes.disabled = busy;
			modes.disabled = busy || !vm.current_mode;
			if (this.portScopeSelect) {
				this.portScopeSelect.disabled = busy;
			}
			this.enableInput.disabled = !!this.switching || (!this.enabled && !this.currentNode);
			this.enableControl.title = !this.currentNode && this.vm.disabled_notice
				? this.vm.disabled_notice.text : this.vm.enabled_note;
			const current_scope = this.currentPortScope || (uci.get('aetherproxy', 'main', 'port_scope') || 'all');
			button.disabled = busy || !model.switch_request(nodes.value, modes.value, current, vm.current_mode,
				this.portScopeSelect.value, current_scope);
			nodes.title = this.vm.switch_title ?? this.labels[nodes.value] ?? nodes.value;
			for (const control of [modes, button])
				control.title = this.vm.switch_title ?? '';
		};
		const changed = () => {
			/* Only a user's change event marks an edit. A temporarily absent node
			   option may make the browser choose its first entry during refresh. */
			this.nodeEdited = nodes.value !== this.controlNode;
			this.modeEdited = modes.value !== this.controlMode;
			update();
		};
		nodes.addEventListener('change', changed);
		modes.addEventListener('change', changed);
		update();
		return E('div', {
			style: 'display:flex; align-items:center; gap:0.5em; flex-wrap:wrap; min-width:0; max-width:100%'
		}, [
			E('div', { style: 'display:flex; align-items:center; min-width:0; max-width:100%' }, [nodes]),
			E('div', { style: 'display:flex; align-items:center; gap:0.5em; flex-wrap:nowrap; '
				+ 'white-space:nowrap; min-width:0; max-width:100%' }, [
				E('label', { style: 'display:flex; align-items:center; gap:0.5em; min-width:0' }, [
					_('Default mode', 'aether-proxy'), modes
				]), scope, button
			])
		]);
	},

	colorStyle: function(level) {
		const colors = {
			ok: 'var(--success-color-high, #2f855a)',
			busy: 'var(--primary-color-high, #2b6cb0)',
			warn: 'var(--warning-color, #b7791f)',
			error: 'var(--error-color-high, #c53030)'
		};
		return colors[level] ? 'color:' + colors[level] : '';
	},

	section: function(title, children) {
		return E('div', { 'class': 'cbi-section' },
			[ E('h3', {}, title), ...children ]);
	},

	trafficSection: function(traffic, note) {
		this.trafficValues = {};
		this.trafficNote = E('small');
		this.trafficTotal = E('td');
		const rows = [ E('tr', {}, [ E('th'), E('th', {}, _('Upload', 'aether-proxy')),
			E('th', {}, _('Download', 'aether-proxy')) ]) ];
		for (const [key, title] of [ [ 'proxy', _('Proxy', 'aether-proxy') ],
			[ 'direct', _('Direct', 'aether-proxy') ], [ 'total', '' ] ]) {
			this.trafficValues[key] = { tx: E('td'), rx: E('td') };
			rows.push(E('tr', {}, [ key === 'total' ? this.trafficTotal : E('td', {}, [ title ]),
				this.trafficValues[key].tx, this.trafficValues[key].rx ]));
		}
		this.connectionProxy = E('span');
		this.connectionTotal = E('span', {
			title: _('Total connections in the system connection tracking table (conntrack).', 'aether-proxy')
		});
		this.trafficTable = E('table', { 'class': 'table' }, rows);
		this.trafficError = E('small', { role: 'status', style: this.colorStyle('warn') });
		this.connectionLine = E('div', { style: 'display:flex; align-items:center; gap:1em; flex-wrap:wrap' }, [
				this.connectionProxy, this.connectionTotal, this.trafficError
			]);
		this.trafficLive = E('div');
		this.trafficBody = this.section(_('Traffic and connections', 'aether-proxy'), []);
		this.trafficHeading = this.trafficBody.children[0];
		this.mountTraffic();
		return this.trafficBody;
	},

	paintTraffic: function() {
		if (!this.trafficBody)
			dom.content(this.trafficContainer, this.trafficSection(this.traffic, this.vm.traffic_note));
		for (const key of [ 'proxy', 'direct', 'total' ])
			for (const direction of [ 'tx', 'rx' ])
				this.trafficValues[key][direction].textContent = this.traffic[key][direction];
		this.trafficError.textContent = this.traffic.error ?? '';
		this.trafficError.hidden = !this.traffic.error;
		this.trafficTotal.setAttribute('title', this.traffic.total_title ?? '');
		this.trafficNote.textContent = this.vm.traffic_note ?? '';
		const note = this.vm.traffic_note ?? '';
		if (this.trafficLastNote !== note || this.trafficLastLabel !== this.traffic.total_label) {
			dom.content(this.trafficTotal, [ this.traffic.total_label,
				...(note ? [ E('br'), this.trafficNote ] : []) ]);
			this.trafficLastNote = note;
			this.trafficLastLabel = this.traffic.total_label;
		}
		this.connectionProxy.textContent = _('Proxy connections', 'aether-proxy')
			+ ' ' + this.traffic.connections.proxy;
		this.connectionTotal.textContent = _('Total connections', 'aether-proxy')
			+ ' ' + this.traffic.connections.total;
	},

	componentTable: function(components) {
		const rows = [
			E('tr', {}, [
				E('th', {}, _('Component', 'aether-proxy')),
				E('th', {}, _('Version', 'aether-proxy')),
				E('th', {}, _('Path', 'aether-proxy'))
			])
		];

		for (const c of components)
			rows.push(E('tr', {}, [
				E('td', {}, [ c.name ]),
				E('td', {}, [ c.version ?? '–',
					c.mismatch ? E('span', {
						style: 'color:var(--error-color); margin-left:0.5em',
						title: _('The binary reports a different version than the installed package.', 'aether-proxy')
					}, '⚠') : '' ]),
				E('td', {}, [ c.path ?? '–' ])
			]));

		return E('table', { 'class': 'table', 'style': 'font-size: 0.9em' }, rows);
	},

	updateComponents: function() {
		this.vm.components = model.component_rows(this.version, this.components);
		const children = [ this.componentTable(this.vm.components) ];
		const error = model.component_error(this.components);
		if (error)
			children.push(E('div', {
				title: error.detail,
				style: 'display:flex; justify-content:flex-end; align-items:center; gap:0.5em; '
					+ 'flex-wrap:wrap; margin:0.5em 0 1em'
			}, [
				E('span', {}, [ error.text ]),
				E('button', {
					'class': 'cbi-button cbi-button-action',
					click: ui.createHandlerFn(this, this.loadComponents)
				}, _('Retry', 'aether-proxy'))
			]));
		dom.content(this.componentContent, children);
	},

	/* A restart invalidates even an in-flight pre-restart reply. Ordinary polls
	   share requests; generation identity prevents stale versions winning a race. */
	loadVersion: function(restarted) {
		if (!this.isActive())
			return;
		if (this.versionRequest && !restarted)
			return this.versionRequest;
		this.version = undefined;
		this.updateComponents();
		const lifetime = this.lifetime;
		const request = Promise.resolve().then(() => this.isActive(lifetime) ? ap.call('version', undefined, lifetime) : undefined).then((reply) => {
			if (this.isActive(lifetime) && this.versionRequest === request) {
				this.version = reply ?? null;
				this.updateComponents();
			}
		}).finally(() => {
			if (this.versionRequest === request)
				this.versionRequest = null;
		});
		this.versionRequest = request;
		return request;
	},

	loadComponents: function(restarted) {
		if (!this.isActive())
			return;
		/* createHandlerFn passes a click event; only a literal true forces a new generation. */
		if (this.componentRequest && restarted !== true)
			return this.componentRequest;
		this.components = undefined;
		this.updateComponents();
		const lifetime = this.lifetime;
		const request = Promise.resolve().then(() => this.isActive(lifetime) ? ap.call('components', undefined, lifetime) : undefined).then(async (reply) => {
			if (!this.isActive(lifetime) || this.componentRequest !== request)
				return;
			/* Keep the loading cells during the single retry. The generation guard
			   applies both before sending it and after its reply (docs/10 r18). */
			if (model.component_retryable(reply))
				reply = await ap.call('components', undefined, lifetime);
			if (this.isActive(lifetime) && this.componentRequest === request) {
				this.components = reply ?? null;
				this.updateComponents();
			}
		}).finally(() => {
			if (this.componentRequest === request)
				this.componentRequest = null;
		});
		this.componentRequest = request;
		return request;
	},

	render: function(data) {
		this.lifetime?.stop();
		this.lifetime = null;
		this.labels = data.labels;
		this.currentNode = data.node;
		this.currentMode = data.mode;
		this.currentPortScope = data.port_scope || 'all';
		this.enabled = data.enabled;
		this.initialReading = true;
		this.configReadAt = Date.now();

		/* The raw UCI switch gates both the split layout and history reads.
		   Controls and a neutral grid are mounted before asynchronous history. */
		this.heatmapCfg = data.heatmap;
		this.heatmapOptions = this.readHeatmapOptions();
		this.heatmapGood = null;
		this.heatmapError = null;
		this.heatmapOff = false;
		this.heatmapFailed = false;
		this.heatmapRequest = null;
		this.heatmapReply = null;
		this.quotaRevision = 0;
		this.trafficBody = null;
		this.trafficLastNote = this.trafficLastLabel = undefined;
		this.trafficSplit = undefined;
		this.heatmapContainer = E('div', { 'class': 'ap-heat-wrap' });
		this.heatmapStyle = E('style', {}, [ HEATMAP_CSS ]);
		this.updateHeatmap();

		this.content = E('div', {});

		this.refresh(undefined);
		const interval = this.readInterval();

		/* Native fieldset disabling also covers late-created retry buttons and selects.
		   The overlay is a sibling so its Close button remains usable on failure. */
		this.actionFields = E('fieldset', { style: 'border:0; padding:0; margin:0; min-width:0' }, [
			this.titleLine(interval), this.content
		]);
		this.switchOverlay = E('div', {});
		/* The style element trails the interactive structure; tests and themes
		   address the fieldset and overlay by position (as before T12.6). */
		const root = E('div', { 'class': 'cbi-map' },
			[this.actionFields, this.switchOverlay, this.heatmapStyle]);

		this.lifetime = ap.view_lifetime(root, () => {
			this.closeMonthlyInfo?.();
			this.poller?.stop();
			this.poller = null;
			this.initialReading = false;
			this.clearEnableApply?.();
			this.endStartup(null);
			this.closeSwitch(true);
			this.initialRequest = this.sitesRequest = this.siteRequest = null;
			this.versionRequest = this.componentRequest = this.configRequest = this.refreshing = this.heatmapRequest = null;
		});
		this.interval = interval;
		/* Microtasks run after render returns its complete, UCI-backed skeleton.
		   Sites go first so slow inventory cannot block the small dropdown read;
		   common.js still owns the shared concurrency limit (docs/10 r18). */
		this.sitesRequest = this.loadProbeSites();
		const lifetime = this.lifetime;
		this.initialRequest = Promise.resolve().then(() => {
			if (this.isActive(lifetime))
				return this.fetchRefresh(false);
		});
		this.loadVersion();
		this.loadComponents();

		return root;
	},

	refresh: function(status, stats, events) {
		if (!this.isActive())
			return;
		this.status = status;
		const markers = model.status_markers(status);
		if (markers && this.manualProbe && markers.probe_at !== this.manualProbe.monitor_at)
			this.manualProbe = null;
		const normal = model.build(status, this.version, this.labels, Math.floor(Date.now() / 1000),
			this.enabled, this.currentNode, this.components, events, this.manualProbe, this.currentMode);
		const vm = model.startup_view(normal, this.startupPhase);

		/* Keep confirmations from the latest model output for both controls. */
		this.vm = vm;

		this.probeControl ??= this.probeControls();
		this.updateProbeButton();
		/* Reuse controls when moving them into fresh sections: polling must not
		   reset an edited selection, the enable switch or an in-flight probe. */
		this.enableControl ??= this.enableSwitch(vm.enabled_note);
		this.enableInput.checked = this.enabled;
		this.enableInput.disabled = !!this.switching || (!this.enabled && !this.currentNode);
		this.enableControl.title = !this.currentNode && vm.disabled_notice
			? vm.disabled_notice.text : vm.enabled_note;
		/* Rebase current labels and guards, but keep each independently edited
		   dropdown even when an external change moves the effective settings. */
		const labels = JSON.stringify(vm.node_options);
		const current_scope = this.currentPortScope || 'all';
		const changed = this.controlNode !== vm.current_node || this.controlMode !== vm.current_mode
			|| this.controlPortScope !== current_scope;
		if (!this.nodeControl || changed || this.controlLabels !== labels) {
			const selected = {};
			if (!this.switching) {
				if (this.nodeEdited && this.nodeSelect)
					selected.node = this.nodeSelect.value;
				if (this.modeEdited && this.modeSelect)
					selected.mode = this.modeSelect.value;
				if (this.portScopeEdited && this.portScopeSelect)
					selected.port_scope = this.portScopeSelect.value;
			}
			this.nodeControl = vm.node_options.length ? this.nodeControls(vm, selected) : null;
			this.controlNode = vm.current_node;
			this.controlMode = vm.current_mode;
			this.controlPortScope = current_scope;
			this.controlLabels = labels;
		}
		this.updateNodeButton?.();
		this.componentContent ??= E('div', {}, [ this.componentTable(vm.components) ]);
		this.componentSection ??= this.section(_('Component versions', 'aether-proxy'), [ this.componentContent ]);
		if (!this.noticeContent) {
			this.noticeContent = E('div', {});
			this.runtimeContent = E('div', {});
			this.trafficContainer = E('div', {});
			/* The heatmap is nested in traffic; other page regions keep their order. */
			dom.content(this.content, [
				this.noticeContent, this.runtimeContent,
				this.trafficContainer, this.componentSection
			]);
		}

		const stateRows = [ E('div', {
			style: 'display:flex; align-items:center; justify-content:space-between; gap:1em; flex-wrap:wrap'
		}, [
			E('div', {}, [
				E('strong', {
					style: 'font-size: 1.6em;' + this.colorStyle(vm.state_level)
						+ (vm.state_dimmed ? ';opacity:0.7' : '')
				}, [ vm.state_text ?? '–' ]),
				' ', E('span', {}, [ vm.state_duration_text ?? '' ]), ' ',
				...(vm.dns_failsafe ? [ E('span', { style: this.colorStyle('warn') },
					_('DNS has fallen back to the original upstream configuration.', 'aether-proxy')) ] : []),
				...(vm.degradation_notice ? [ ' ', E('span', { style: this.colorStyle('warn') },
					[ vm.degradation_notice ]) ] : [])
			]),
			this.buttonBar(vm.buttons)
		]) ];
		const details = [];
		/* Label and value go through one msgid: concatenating ': ' here gave the
		   Chinese page a half-width colon (and a stray space after 「：」). */
		if (vm.error_text != null)
			details.push(E('div', { style: this.colorStyle('error') },
				[ _('Reason: %s', 'aether-proxy').replace('%s', vm.error_text) ]));
		if (vm.dns_text != null)
			details.push(E('div', {},
				[ _('Overseas domain resolution: %s', 'aether-proxy').replace('%s', vm.dns_text) ]));
		if (details.length)
			stateRows.push(E('div', {}, details));

		stateRows.push(E('div', {
			style: 'display:flex; align-items:center; justify-content:space-between; flex-wrap:wrap; gap:0.5em 1em'
		}, [
			this.nodeControl ?? E('p', { style: 'margin:0' }, [ vm.node_text ]),
			E('div', { style: 'display:flex; align-items:center; gap:0.5em; flex-wrap:wrap' }, [
				...(vm.node_address_text ? [ E('span', {}, [ vm.node_address_text ]) ] : []),
				E('span', { style: this.colorStyle(vm.probe_level) },
					[ vm.probe_text ?? _('Latency: –', 'aether-proxy') ]),
				E('small', {}, [ vm.probe_since_text ?? '' ]), this.probeControl
			])
		]));
		/* Only present rows take a gap; div details avoid theme-specific paragraph margins. */
		dom.content(this.runtimeContent, this.section(_('Runtime status', 'aether-proxy'), [ E('div', {
			style: 'display:flex; flex-direction:column; align-items:stretch; gap:0.75em'
		}, stateRows) ]));
		/* Status may change the WAN explanation, but it must not consume a
			second counter sample or replace the independent component table. */
		if (stats !== undefined || !this.traffic)
			this.updateTraffic(stats);
		else
			this.paintTraffic();
		this.updateNotices();

		return vm;
	},

	updateTraffic: function(stats) {
		this.traffic = model.traffic(this.previousStats, stats);
		if (stats && stats.ok !== false)
			this.previousStats = stats;
		this.paintTraffic();
	},

	/* Each late reply writes only its own region; diagnostics cannot recreate
	   runtime controls or move an edited selection out of the live document. */
	updateNotices: function() {
		const vm = this.vm;
		const parts = [];
		if (vm.error)
			parts.push(E('div', { 'class': 'alert-message error' }, [
				vm.error,
				...(vm.error_detail ? [ E('details', {}, [
					E('summary', {}, _('Details', 'aether-proxy')),
					/* Backend diagnostics may quote configuration text or Xray output. */
					E('pre', {}, [ vm.error_detail ])
				]) ] : [])
			]));
		const notice = vm.disabled_notice;
		if (notice) {
			const children = [ E('span', {}, [ notice.text ]) ];
			if (notice.action)
				children.push(E('a', { 'href': notice.action.href, 'class': 'cbi-button cbi-button-link' },
					[ notice.action.label ]));
			parts.push(E('div', {
				'class': 'alert-message warning',
				'style': 'display:flex; align-items:center; gap:0.5em; flex-wrap:wrap'
			}, children));
		}
		/* DNSMASQ_EXTRA_SERVERS and the other notices carry local dnsmasq lines. */
		if (vm.notices.length)
			parts.push(E('ul', {}, vm.notices.map((text) =>
				E('li', { 'class': 'alert-message warning' }, [ text ]))));
		if (this.switchBanner)
			parts.push(E('div', { 'class': 'alert-message warning' }, [this.switchBanner]));
		if (vm.switch_notice && !this.switchSession && !this.switchBanner)
			parts.push(E('div', { 'class': 'alert-message warning' }, [ vm.switch_notice ]));
		dom.content(this.noticeContent, parts);
	},

	handleSave: null,
	handleSaveApply: null,
	handleReset: null
});
