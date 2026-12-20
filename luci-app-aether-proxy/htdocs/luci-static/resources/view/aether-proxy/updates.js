'use strict';
'require view';
'require form';
'require aether-proxy.form-defaults as form_defaults';
'require ui';
'require aether-proxy.common as ap';
'require aether-proxy.model.updates as model';
'require aether-proxy.changelog as changelog';

const TASK_KEY = 'aether-proxy.updates.task';
function task_storage(value) {
	try {
		if (value === undefined) return window.sessionStorage?.getItem(TASK_KEY);
		if (value === null) window.sessionStorage?.removeItem(TASK_KEY);
		else window.sessionStorage?.setItem(TASK_KEY, JSON.stringify(value));
	} catch (_) { /* Storage may be disabled; in-page tracking still works. */ }
}

// The two LuCI widgets remain the sole source of form values and validation.
function timePicker(hourRow, minuteRow, periodRow) {
	const inputs = [hourRow, minuteRow].map(row => row.querySelector('input'));
	const field = hourRow.querySelector('.cbi-value-field');
	const pad = n => String(n).padStart(2, '0');
	const value = input => Number(input.value || input.placeholder);
	const trigger = E('button', { type: 'button', id: 'ap-update-time', class: 'cbi-input-select',
		'aria-expanded': 'false', 'aria-controls': 'ap-time-panel',
		style: 'width:100%;max-width:100%;box-sizing:border-box;text-align:start;cursor:pointer;font-variant-numeric:tabular-nums' });
	const syncStyle = () => {
		const select = periodRow?.querySelector('select');
		if (!select?.getBoundingClientRect().height) return;
		const style = window.getComputedStyle(select);
		for (const key of ['height', 'border', 'borderRadius', 'padding', 'background', 'color', 'boxShadow', 'font'])
			trigger.style[key] = style[key];
		trigger.classList.toggle('ap-clock-arrow', style.backgroundImage === 'none');
		// Translucent form fields need a solid surface behind the wheel.
		let background = style.backgroundColor;
		for (let el = select.parentElement; el && background.startsWith('rgba('); el = el.parentElement)
			background = window.getComputedStyle(el).backgroundColor;
		panel.style.background = background.startsWith('rgba(') ? 'Canvas' : background;
		panel.style.borderRadius = style.borderRadius;
		panel.style.color = style.color;
		panel.style.border = style.border;
	};
	trigger.disabled = inputs.some(input => input.disabled || input.readOnly);
	hourRow.querySelector('label').htmlFor = trigger.id;
	const refresh = () => {
		const time = inputs.map(input => pad(value(input))).join(':');
		trigger.textContent = time;
		trigger.setAttribute('aria-label', _('Update time', 'aether-proxy') + ' ' + time);
	};
	refresh();
	const panel = E('div', { id: 'ap-time-panel',
		style: 'display:none;position:absolute;z-index:1000;left:0;width:100%;max-width:100%;box-sizing:border-box;'
			+ 'padding:.4rem;border-radius:inherit;box-shadow:0 3px 18px #0004;background:Canvas;'
			+ 'color:CanvasText;font-variant-numeric:tabular-nums' });
	const box = E('div', { class: 'aether-update-clock', style: 'position:relative;min-width:0' }, [trigger, panel]);
	const labels = [_('Update hour', 'aether-proxy'), _('Update minute', 'aether-proxy')];
	const columns = inputs.map((input, index) => {
		const max = index ? 59 : 23;
		const column = E('div', { role: 'spinbutton', tabindex: '0', 'aria-label': labels[index],
			'aria-valuemin': '0', 'aria-valuemax': String(max),
			style: 'flex:1;min-width:0;height:12.5rem;box-sizing:border-box;margin:0;border:0;padding:5rem 0;overflow-y:auto;'
				+ 'overscroll-behavior:contain;scroll-snap-type:y mandatory;text-align:center;cursor:pointer;touch-action:pan-y' });
		const step = () => column.firstElementChild.getBoundingClientRect().height;
		let current;
		function select(n, align) {
			if (!Number.isFinite(n)) return;
			n = Math.min(max, Math.max(0, Math.round(n)));
			if (align) column.scrollTop = n * step();
			if (current === n) return;
			if (current != null) {
				column.children[current].style.background = '';
				column.children[current].style.color = '';
			}
			current = n;
			column.setAttribute('aria-valuenow', String(n));
			column.children[n].style.background = 'Highlight';
			column.children[n].style.color = 'HighlightText';
			if (value(input) !== n) {
				input.value = String(n);
				input.dispatchEvent(new Event('input', { bubbles: true }));
				input.dispatchEvent(new Event('change', { bubbles: true }));
				refresh();
			}
		}
		for (let n = 0; n <= max; n++)
			column.appendChild(E('div', { 'aria-hidden': 'true', click: () => select(n, true),
				style: 'display:block;box-sizing:border-box;height:2.5rem;min-height:2.5rem;line-height:2.5rem;'
					+ 'margin:0;padding:0;border:0;scroll-margin:0;scroll-snap-align:center' }, pad(n)));
		column.addEventListener('scroll', () => {
			const height = step();
			if (height) select(column.scrollTop / height, false);
		});
		column.addEventListener('keydown', ev => {
			const n = value(input);
			const next = { ArrowUp: n - 1, ArrowDown: n + 1, Home: 0, End: max }[ev.key];
			if (next != null) { ev.preventDefault(); select(next, true); }
		});
		panel.appendChild(column);
		return () => {
			const n = value(input);
			if (Number.isInteger(n) && n >= 0 && n <= max) select(n, true);
		};
	});
	function toggle(open) {
		trigger.setAttribute('aria-expanded', String(open));
		panel.style.display = open ? 'flex' : 'none';
		if (open) {
			syncStyle();
			const rect = trigger.getBoundingClientRect();
			const above = rect.bottom + panel.offsetHeight > window.innerHeight && rect.top > panel.offsetHeight;
			panel.style.top = above ? 'auto' : '100%';
			panel.style.bottom = above ? '100%' : 'auto';
			columns.forEach(align => align());
		}
	}
	trigger.addEventListener('click', () => {
		trigger.focus();
		toggle(panel.style.display === 'none');
	});
	box.addEventListener('focusout', ev => { if (!box.contains(ev.relatedTarget)) toggle(false); });
	box.addEventListener('keydown', ev => {
		if (ev.key === 'Escape' || (ev.key === 'Enter' && ev.target !== trigger)) {
			ev.preventDefault(); toggle(false); trigger.focus();
		}
	});
	for (const child of field.children) child.style.display = 'none';
	field.appendChild(box);
	return syncStyle;
}

/* Update inventory, job controls and policy form (docs/10 "更新页").
 * Defer the initial status read until render returns (docs/10 "其余页面先出页面").
 * Refresh only the inventory, leaving unsaved policy edits intact.
 * Job progress and unconditional recovery follow docs/10 "UI 规则".
 * Group update progress comes from the model (docs/10 "B17").
 * Xray-only rollback and manual installation guidance follow docs/10 "r13：取消三包手动回滚".
 * Component update layout follows docs/10 "更新页".
 */
return view.extend({
	load: function() {
		return ap.load_config();
	},
	run: async function(kind, name, previous, saved, activationArgs) {
		if (this.busy || (this.restoring && !saved)) return;
		const operation = this.operation = {};
		const lifetime = this.lifetime;
		const active = () => this.operation === operation && (!lifetime || lifetime.active());
		const bridge = kind == 'update_package' && !previous &&
			this.status?.updates_available?.packages?.[name]?.bridge_required === true;
		// Cached previous is a wording hint only; command arguments still come from the caller.
		let task = saved ?? { kind, name, previous: previous === true,
			started: Date.now(), versions: model.version_summary(this.status) };
		this.busy = true;
		let timer, refreshDiagnostic = false;
		const progress = () => {
			timer?.stop();
			timer = ap.job_progress(this.progress, model.job_progress(task.kind, task.name, task.previous, this.status), task.started);
		};
		const persist = () => {
			const current = model.saved_task(task_storage());
			if ((!current && this.operation === operation) || current?.id === task.id)
				task_storage(task);
		};
		const track = (resume) => ap.run_job(task.kind, task.kind == 'update_activate' ? (activationArgs ?? []) : task.kind == 'update_check' ? [] :
			(previous ? [task.name, '--previous'] : [task.name]), job => {
			if (!active()) return;
			// BUSY can attach a check to an installation (or a rule-data update).
			if (['update_check', 'update_package', 'update_data', 'update_activate'].includes(job.kind)) {
				task.kind = job.kind;
				task.name = job.kind == 'update_package' ? job.argv?.[2] : undefined;
				previous = job.argv?.includes('--previous') === true;
				task.previous = previous;
				if (Number.isFinite(job.started) && job.started > 0 && job.started * 1000 <= Date.now())
					task.started = job.started * 1000;
				persist();
				progress();
			}
		}, { id: resume ? task.id : undefined, started: task.started, lifetime,
			on_start: (id, attached) => {
				task.id = id;
				if (attached) { task.kind = 'update_unknown'; task.name = undefined; task.previous = false; }
				persist();
			} });
		const release = lifetime?.add(() => timer?.stop());
		try {
			this.summary.textContent = '';
			this.show_inventory();
			progress();
			const job = await track(!!saved);
			if (!active() || job.cancelled) return;
			refreshDiagnostic = task.kind == 'update_activate' ||
				task.kind == 'update_package' && task.name == 'aether-proxy';
			if (refreshDiagnostic) this.diagnostic = undefined;
			timer.stop();
			this.stale = true;
			this.summary.textContent = model.job_result(task.kind, task.name, job);
			if ((bridge || job.result?.code == 'BRIDGE_INSTALLED') && task.kind == 'update_package' &&
				job.state == 'ok' && job.result?.ok !== false) {
				this.summary.textContent += ' ' + _('Please refresh the page before continuing to the next update step.', 'aether-proxy');
				if (!saved) {
					// Preserve the existing bridge recheck, but never replay it on recovery.
					if (model.saved_task(task_storage())?.id === task.id) task_storage(null);
					task = { kind: 'update_check', started: Date.now(), versions: model.version_summary(this.status) };
					progress();
					const check = await track(false);
					if (!active() || check.cancelled) return;
					this.summary.textContent += ' ' + model.job_result(task.kind, task.name, check);
					if (check.state == 'failed' || check.result?.ok === false) return;
				}
			}
			const status = await ap.call('status');
			if (!active()) return;
			if (status?.ok !== false) { this.status = status; this.stale = false; }
			else this.summary.textContent += ' ' + model.job_result('update_check', null, status);
		}
		catch (e) {
			if (active()) {
				this.stale = true;
				this.summary.textContent = _('Operation failed: %s', 'aether-proxy').format(e?.message ?? String(e));
			}
		}
		finally {
			release?.();
			timer?.stop();
			if (active()) {
				if (model.saved_task(task_storage())?.id === task.id) task_storage(null);
				this.busy = false;
				for (const button of this.jobButtons ?? []) button.disabled = false;
				try { this.show_inventory(); }
				catch (e) { this.summary.textContent = _('Operation failed: %s', 'aether-proxy').format(e?.message ?? String(e)); }
				if (refreshDiagnostic) this.refresh_diagnostic(operation);
			}
		}
	},
	refresh_diagnostic: async function(operation) {
		let diagnostic;
		try { diagnostic = await ap.call('update_diagnostic'); }
		catch (_) { diagnostic = undefined; }
		if (this.operation !== operation || this.lifetime && !this.lifetime.active()) return;
		this.diagnostic = diagnostic;
		this.show_inventory();
	},
	package_button: function(row, label, previous) {
		return E('button', { type: 'button', disabled: row.disabled || null,
			class: 'cbi-button ' + (previous ? 'cbi-button-remove' : 'cbi-button-action'),
			click: ui.createHandlerFn(this, async function() {
				if (previous && !await ap.confirm({
					title: row.confirmation_title ?? _('Roll back %s', 'aether-proxy').replace('%s', row.name),
					text: row.confirmation,
					ok: _('Roll back', 'aether-proxy'),
					destructive: true
				}))
					return;
				if (row.disabled || this.busy || this.stale)
					return;
				// Companion rows must not install the target's page/translation independently.
				return this.run('update_package', row.bridge_required && !previous ? 'aether-proxy' : row.name, previous);
			}) }, [ label ]);
	},
	activate_backend: async function() {
		if (this.busy || this.stale || this.restoring || this.confirming) return;
		const diagnostic = this.diagnostic;
		if (diagnostic?.can_activate !== true) return;
		this.confirming = true;
		try {
			if (!await ap.confirm({ title: _('Activate installed backend', 'aether-proxy'),
				text: _('Restart the healthy service once to activate the installed backend? Connections may be briefly interrupted. No packages will be installed.', 'aether-proxy'),
				ok: _('Activate installed backend', 'aether-proxy'), destructive: true })) return;
			if (this.diagnostic !== diagnostic || this.busy || this.stale || this.restoring || this.lifetime && !this.lifetime.active()) return;
			return this.run('update_activate', undefined, false, undefined,
				[diagnostic.installed, String(diagnostic.pid), diagnostic.start]);
		} finally { this.confirming = false; }
	},
	show_inventory: function() {
		const vm = model.table(this.status, this.busy, Date.now() / 1000);
		if (this.stale) vm.rows.forEach(row => {
			row.disabled = true;
			row.install = row.update = row.rollback = row.blocked = false;
		});
		if (this.restoring) vm.can_check = false;
		const check = E('button', {
			type: 'button', class: 'cbi-button cbi-button-action', disabled: !vm.can_check || null,
			click: ui.createHandlerFn(this, function() { return this.run('update_check'); })
		}, _('Check for updates', 'aether-proxy'));
		const jobButtons = [check];
		const backend = model.backend_diagnostic(this.diagnostic);
		const activation = E('button', { type: 'button', class: 'cbi-button cbi-button-action',
			disabled: this.busy || this.stale || this.restoring || !backend.can_activate || null,
			click: ui.createHandlerFn(this, function() { return this.activate_backend(); }) }, _('Activate installed backend', 'aether-proxy'));
		jobButtons.push(activation);
		const table = E('table', { class: 'table' }, [
			E('tr', { class: 'tr table-titles' },
				[ _('Name', 'aether-proxy'), _('Installed', 'aether-proxy'), _('Version', 'aether-proxy'),
					_('Previous', 'aether-proxy'), _('Status', 'aether-proxy'), _('Actions', 'aether-proxy') ]
					.map(text => E('th', { class: 'th' }, text))),
			...vm.rows.map(row => {
				const actions = [];
				if (row.install)
					actions.push(this.package_button(row, row.bridge_required ? row.update_label : _('Install', 'aether-proxy'), false));
				if (row.update || row.blocked)
					actions.push(this.package_button(row, row.update_label, false));
				if (row.rollback)
					actions.push(this.package_button(row, row.rollback_label, true));
				jobButtons.push(...actions);
				const target = this.status?.updates_available?.packages?.['aether-proxy'];
				const releaseUrl = row.name == 'aether-proxy' && target?.newer === true &&
					target.installed != null && target.installed !== row.available ?
					changelog.url(row.available) : null;
				if (releaseUrl)
					actions.push(E('a', { href: releaseUrl, target: '_blank', rel: 'noopener noreferrer',
						style: 'display:block; margin-top:0.5em; white-space:normal; overflow-wrap:anywhere' },
						_('Target release notes (online)', 'aether-proxy')));
				return E('tr', { class: 'tr' }, [
					/* Version strings come from the signed manifest, not from this page. */
					...[ row.name, row.installed, row.available, row.previous, row.status ]
						.map(text => E('td', { class: 'td' }, [ text ])),
					E('td', { class: 'td' }, actions)
				]);
			})
		]);
		this.summary.hidden = !this.summary.textContent;
		this.progress.hidden = !this.busy && !this.restoring;
		const statusRow = E('div', { class: 'aether-update-status',
			style: 'display:flex; flex-wrap:wrap; align-items:center; justify-content:space-between; gap:0.5em 1em; min-width:0; margin:0 0 0.75em' }, [
			E('span', { style: 'min-width:0' }, [
				_('Last checked', 'aether-proxy'), ': ',
				this.status === undefined ? _('Not checked yet', 'aether-proxy') : vm.checked,
			]),
			this.summary,
			this.progress,
			...(this.stale ? [E('span', {}, _('Previous version snapshot; actions require a fresh status read.', 'aether-proxy'))] : []),
			...(vm.error ? [ E('span', { style: 'min-width:0; overflow-wrap:anywhere' }, [ vm.error ]) ] : []),
			E('div', { style: 'display:flex; flex-wrap:wrap; align-items:center; min-width:0; gap:0.5em 1em; margin-inline-start:auto' },
				[ check ])
		]);
		const heading = E('h3', { class: 'aether-update-heading',
			style: 'display:flex; flex-wrap:wrap; align-items:baseline; gap:0.25em 1em' }, [
			E('span', {}, _('Component updates', 'aether-proxy')),
			E('span', { class: 'aether-update-manual-note',
				style: 'flex:1 1 28em; min-width:0; font-size:0.75em; font-weight:400; line-height:1.45; '
					+ 'white-space:normal; overflow-wrap:anywhere' }, model.manual_install_note())
		]);
		this.inventory.replaceChildren(ap.section({
			body: [ heading, statusRow, table,
				E('p', {}, [backend.text]), ...(backend.can_activate ? [activation] : []) ]
		}), ap.section({
			title: _('Running components', 'aether-proxy'),
			description: E('span', { title: model.migration_note() },
				_('This application updates only aether-xray.', 'aether-proxy')),
			body: model.components(this.status).map(row => E('p', {},
				[ row.name, ': ', row.version, ' — ', row.path, ' ', row.note ])),
			stacked: true
		}));
		const installed = this.status?.updates_available?.packages?.['aether-proxy']?.installed;
		this.changelogBody?.replaceChildren(changelog.render(installed));
		this.jobButtons = jobButtons;
	},
	render: function() {
		this.lifetime?.stop();
		this.operation = {};
		const saved = model.saved_task(task_storage());
		if (!saved) task_storage(null);
		this.status = saved?.versions;
		this.diagnostic = undefined;
		this.confirming = false;
		this.stale = !!saved;
		this.restoring = !!saved;
		this.busy = false;
		this.inventory = E('div');
		this.changelogBody = E('div');
		const history = E('details', { class: 'cbi-section' }, [
			E('summary', {}, _('Version changes', 'aether-proxy')), this.changelogBody
		]);
		this.summary = E('span', { role: 'status', style: 'min-width:0; overflow-wrap:anywhere' });
		this.progress = E('span');
		if (saved)
			this.progress.textContent = model.job_progress(saved.kind, saved.name, saved.previous, this.status);
		this.show_inventory();
		const map = new form.Map('aetherproxy', _('Updates', 'aether-proxy'));
		const section = map.section(form.NamedSection, 'update', 'update', _('Update policy', 'aether-proxy'));
		ap.form_section(section);
		let option = section.option(form.ListValue, 'xray_auto', _('Xray update policy', 'aether-proxy'));
		option.value('off', _('Off — do not notify', 'aether-proxy'));
		option.value('notify', _('Notify — do not install automatically', 'aether-proxy'));
		option.value('auto',
			_('Auto — install only while healthy; try each version once; roll back on check failure', 'aether-proxy'));
		option.default = 'notify';
		option = section.option(form.Flag, 'data_auto', _('Automatically update rule data', 'aether-proxy'));
		option.default = '1';
		const period = section.option(form.ListValue, 'data_period', _('Update frequency', 'aether-proxy'));
		period.value('daily', _('Daily', 'aether-proxy'));
		period.value('weekly', _('Weekly', 'aether-proxy'));
		period.value('monthly', _('Monthly', 'aether-proxy'));
		period.default = 'daily';
		period.depends('data_auto', '1');
		period.retain = true;
		const weekdays = [
			_('Sunday', 'aether-proxy'), _('Monday', 'aether-proxy'), _('Tuesday', 'aether-proxy'),
			_('Wednesday', 'aether-proxy'), _('Thursday', 'aether-proxy'), _('Friday', 'aether-proxy'),
			_('Saturday', 'aether-proxy')
		];
		const week = section.option(form.MultiValue, 'data_weekday', _('Update days', 'aether-proxy'));
		week.display_size = 3;
		week.dropdown_size = 5;
		week.depends({ data_auto: '1', data_period: 'weekly' });
		week.retain = true;
		week.rmempty = false;
		week.validate = function(section_id, value) {
			return value?.length > 0 || _('Select at least one update day.', 'aether-proxy');
		};
		weekdays.forEach((label, day) => week.value(String(day), label));
		const month = section.option(form.MultiValue, 'data_monthday', _('Update days', 'aether-proxy'));
		month.display_size = 3;
		month.dropdown_size = 5;
		month.depends({ data_auto: '1', data_period: 'monthly' });
		month.retain = true;
		month.rmempty = false;
		month.validate = week.validate;
		for (let day = 1; day <= 31; day++)
			month.value(String(day), _('Day %s', 'aether-proxy').format(day));
		month.value('last', _('Last day of month', 'aether-proxy'));
		option = section.option(form.Value, 'data_hour', _('Update time', 'aether-proxy'));
		option.validate = form_defaults.integer(0, 23);
		option.placeholder = '4';
		option.depends('data_auto', '1');
		option.retain = true;
		const hour = option;
		option = section.option(form.Value, 'data_minute', _('Update minute', 'aether-proxy'));
		option.validate = form_defaults.integer(0, 59);
		option.placeholder = '30';
		option.depends('data_auto', '1');
		option.retain = true;
		const minute = option;
		const channelDefault = 'https://github.com/leochien0102/aether-proxy-channel/releases/download/channel-stable/';
		option = section.option(form.DynamicList, 'channel_urls', _('Channel URLs', 'aether-proxy'),
			E('span', {}, [
				_('Leave empty to use the default release channel.', 'aether-proxy'), ' ',
				E('code', { style: '-webkit-user-select:text; user-select:text; overflow-wrap:anywhere' }, [ channelDefault ])
			]));
		// Empty means the built-in channel; a default would pin today's URL on Save.
		option.placeholder = channelDefault;
		const renderList = option.renderWidget;
		option.renderWidget = function() {
			const node = renderList.apply(this, arguments);
			const input = node.querySelector('.add-item > input');
			// SDK + reads previousElementSibling; leave both native children in place.
			Object.assign(input.nextElementSibling.style, { gridArea:'1 / 2', marginInlineStart:'0' });
			const label = _('Copy channel URL', 'aether-proxy');
			let timer;
			const button = ap.input_action(input, 'copy', label, async () => {
				const text = input.value || input.placeholder;
				clearTimeout(timer); button.setIcon('copy', label);
				try { await navigator.clipboard.writeText(text); }
				catch (_) {
					const field = E('textarea', { style:'position:fixed;opacity:0', readonly:true });
					field.value = text; document.body.append(field); field.select();
					try { if (!document.execCommand('copy')) return; }
					catch (_) { return; }
					finally { field.remove(); button.focus(); }
				}
				button.setIcon('check', _('Copied', 'aether-proxy'));
				timer = setTimeout(() => button.setIcon('copy', label), 1200);
			});
			// Copy stays at the right; clear has its own slot to the left.
			ap.clear_input(input, null, () => this.triggerValidation(arguments[0]), 1.75);
			return node;
		};
		// The optional add box is validated even while empty (docs/10 r14); it is not a URL item.
		option.validate = function(section_id, value) { return value === '' ? true : model.validate_url(value); };
		ap.text_actions(section, form);
		form_defaults.section(section, {
			data_hour: '4', data_minute: '30', channel_urls: [option.placeholder]
		});
		// Retain also covers edits made before switching away, not only saved UCI.
		for (const field of [period, week, month, hour, minute]) {
			const parse = field.parse;
			field.parse = function(section_id) {
				const value = this.formvalue(section_id);
				if (!this.isActive(section_id) && value != null &&
					!form_defaults.equal(value, this.cfgvalue(section_id) ?? [])) {
					if (value.length && !this.isValid(section_id))
						return Promise.reject(new TypeError(this.getValidationError(section_id)));
					return Promise.resolve(value.length ? this.write(section_id, value) : this.remove(section_id));
				}
				return parse.call(this, section_id);
			};
		}
		// Save and Reset rebuild the contents without calling view.render().
		const renderContents = map.renderContents;
		map.renderContents = function() {
			return Promise.resolve(renderContents.apply(this, arguments)).then(node => {
				const rows = [week, month, hour, minute].map(field =>
					node.querySelector('#cbi-aetherproxy-update-' + field.option));
				if (rows.some(row => !row)) return node;
				const periodRow = node.querySelector('#cbi-aetherproxy-update-data_period');
				for (const row of [periodRow, ...rows].filter(Boolean))
					row.classList.add('aether-update-schedule');
				rows[3].classList.add('aether-update-minute');
				const syncStyle = timePicker(rows[2], rows[3], periodRow);
				// LuCI renders detached; measure the native select after mounting or enabling.
				const syncAfterRender = () => window.requestAnimationFrame?.(syncStyle);
				syncAfterRender();
				node.querySelector('#cbi-aetherproxy-update-data_auto')?.addEventListener('widget-change', syncAfterRender);
				for (const row of rows.slice(0, 2)) {
					const dropdown = row.querySelector('.cbi-dropdown');
					// Keep Save validation, but do not cover the choices with its hover tooltip.
					const dismiss = () => dropdown.removeAttribute('data-tooltip');
					dropdown?.addEventListener('pointerenter', dismiss);
					dropdown?.addEventListener('focus', dismiss, true);
					dropdown?.addEventListener('cbi-dropdown-open', dismiss);
				}
				return node;
			});
		};
		return ap.render_form(map).then(node => {
			const root = E('div', { class: 'aether-updates' }, [ node, this.inventory, history, E('style', {}, `
.aether-updates .aether-update-schedule select,
.aether-updates .aether-update-schedule .cbi-dropdown,
.aether-updates #ap-update-time,
.aether-updates .aether-update-clock { width:15rem!important;min-width:0!important;max-width:100%!important;box-sizing:border-box }
.aether-updates #ap-update-time { display:block!important;text-align:start!important }
.aether-updates #ap-update-time.ap-clock-arrow::after { content:'▾';float:right }
.aether-updates .aether-update-minute { display:none!important }
.aether-updates .aether-update-schedule .cbi-dropdown > ul.dropdown { max-height:calc(13.75rem + 2px)!important;padding-block:0!important;overflow-y:auto!important;overscroll-behavior:contain;touch-action:pan-y;left:0!important;right:auto!important;width:100%;box-sizing:border-box }
.aether-updates .aether-update-schedule .cbi-dropdown > ul.dropdown > li { height:2.75rem;min-height:2.75rem;padding-block:.5rem!important;box-sizing:border-box }
.aether-updates .aether-update-schedule .cbi-dropdown:not([open]) > ul { white-space:normal;max-height:none;max-width:calc(100% - 2rem) }
.aether-updates .aether-update-schedule .cbi-dropdown:not([open]) > ul > li[display] { white-space:normal;max-width:100%;height:auto }
.aether-updates .aether-update-schedule .cbi-dropdown:not([open]) > ul > li[display] > label { white-space:normal;overflow-wrap:anywhere }
.aether-updates .aether-update-schedule .cbi-dropdown > ul.dropdown > li[selected] { background:Highlight;color:HighlightText }
`) ]);
			const lifetime = this.lifetime = ap.view_lifetime?.(root);
			const operation = this.operation;
			// A new turn lets LuCI display the complete page before starting RPC.
			window.setTimeout(() => {
				if ((lifetime && !lifetime.active()) || this.operation !== operation) return;
				if (saved) {
					this.restoring = false;
					this.run(saved.kind, saved.name, false, saved);
					return;
				}
				ap.call('status').then(status => {
					if ((lifetime && !lifetime.active()) || this.operation !== operation) return;
					this.status = status;
					this.show_inventory();
				});
				this.refresh_diagnostic(operation);
			}, 0);
			return root;
		});
	}
});
