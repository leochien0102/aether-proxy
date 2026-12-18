'use strict';
'require view';
'require form';
'require aether-proxy.form-defaults as form_defaults';
'require uci';
'require ui';
'require aether-proxy.common as ap';
'require aether-proxy.model.rules as model';

/* Rules/DNS form and independent custom-file editors (docs/10 "规则与 DNS 页").
 * Lists deliberately bypass UCI: each save is validated by the CLI independently.
 * Per docs/10 "名单改为标签页", group only the editors in standard LuCI tabs.
 * Per docs/10 "先出页面", defer RPC until the form and disabled editors are rendered.
 * Job progress and unconditional recovery follow docs/10 "UI 规则".
 * Composite trust rows and deferred WAN hints follow docs/10 "DNS 常用地址与协议".
 * Optional direct DNS and its independent test follow docs/10 "r13：直连境外 DNS 的开关与检测".
 */
const LISTS = [
	[ 'direct_domain', _('Direct domains', 'aether-proxy') ], [ 'proxy_domain', _('Proxy domains', 'aether-proxy') ],
	[ 'direct_ip', _('Direct IPv4 addresses', 'aether-proxy') ], [ 'proxy_ip', _('Proxy IPv4 addresses', 'aether-proxy') ]
];
/* One form option owns both rows and the UCI list: independent options could
 * overwrite each other or leave temporary UI-only keys in the configuration. */
function trust_option(section) {
	const option = section.option(form.Value, 'trust_dns', _('Trust DNS', 'aether-proxy'));
	option.rmempty = false;
	option.default = [ '8.8.8.8', '1.1.1.1' ];
	option.description = _('UDP is for DNS servers without TCP query support and requires UDP forwarding '
		+ 'on the node; the two entries can use different protocols as backups.', 'aether-proxy');
	option.widgets = {};
	option.renderWidget = function(section_id, option_index, cfgvalue) {
		const labels = [ _('Trust DNS 1', 'aether-proxy'), _('Trust DNS 2 (optional)', 'aether-proxy') ];
		const choices = Object.fromEntries(model.presets('trust_dns'));
		this.widgets[section_id] = model.trust_rows(cfgvalue ?? this.default).map((row, i) => {
			const id = this.cbid(section_id) + '.' + i;
			const address = new ui.Combobox(row.address, choices, {
				id: id + '.address', sort: Object.keys(choices),
				validate: value => model.trust_input(value, i == 1),
				disabled: (this.readonly ?? this.map.readonly) || null
			});
			const protocol = new ui.Select(row.protocol, {
				tcp: _('TCP (default)', 'aether-proxy'), udp: _('UDP', 'aether-proxy')
			}, { id: id + '.protocol', disabled: (this.readonly ?? this.map.readonly) || null });
			const select = protocol.render();
			select.querySelector('select').style.width = 'auto';
			return { address, protocol, node: E('div', { class: 'aether-trust-row' }, [
				E('label', { for: 'widget.' + id + '.address' }, labels[i]),
				E('div', { class: 'aether-trust-address' }, [address.render()]),
				E('div', { class: 'aether-trust-protocol' }, [select])
			]) };
		});
		return E('div', { id: this.cbid(section_id), class: 'aether-trust-dns' }, [
			E('style', {}, `
.aether-trust-dns { display:flow-root }
@media (max-width: 48rem) { .aether-trust-dns { clear:both } }
.aether-trust-dns .aether-trust-row { display:flex;align-items:center;gap:.5em;flex-wrap:wrap;margin:.5em 0 }
.aether-trust-dns .aether-trust-row > label { flex:0 0 10em;max-width:100%;margin:0;text-align:start;float:none;box-sizing:border-box }
.aether-trust-dns .aether-trust-address { flex:0 1 14em;min-width:0;max-width:100% }
.aether-trust-dns .aether-trust-protocol { flex:0 1 auto;min-width:0;max-width:100% }
.aether-trust-dns input, .aether-trust-dns select { min-width:0!important;max-width:100%!important;box-sizing:border-box }
.aether-trust-dns .aether-trust-address .cbi-dropdown { width:100%!important;min-width:0!important;max-width:100%!important;box-sizing:border-box }
.aether-trust-dns .aether-trust-address input { width:100%!important }
`), ...this.widgets[section_id].map(row => row.node)
		]);
	};
	option.formvalue = function(section_id) {
		return model.trust_values(this.widgets[section_id].map(row => ({
			address: row.address.getValue() ?? '', protocol: row.protocol.getValue()
		})));
	};
	option.write = function(section_id, value) {
		return this.map.data.set(this.map.config, section_id, 'trust_dns', value);
	};
	option.validate = function(section_id, value) { return model.validate('trust_dns', value); };
	option.getValidationError = function(section_id) {
		const rows = this.widgets[section_id];
		for (const [i, row] of rows.entries()) {
			const result = model.trust_input(row.address.getValue() ?? '', i == 1);
			if (result !== true)
				return result;
		}
		const result = this.validate(section_id, this.formvalue(section_id));
		return result === true ? '' : result;
	};
	/* Combobox is always optional in LuCI. Aggregate validation must still
	 * reject an empty first address when AbstractValue.parse() saves the map. */
	option.isValid = function(section_id) { return this.getValidationError(section_id) == ''; };
	/* Map.checkDepends calls triggerValidation on every option. The stock one
	 * asks getUIElement(), which finds this option's own frame here and would
	 * recurse forever; validate the two rows instead. */
	option.triggerValidation = function(section_id) {
		for (const row of this.widgets[section_id] ?? [])
			row.address.triggerValidation?.();
		return this.isValid(section_id);
	};
	return option;
}
/* Testing uses applied configuration through the job API, not unsaved form
 * values. Keep the editor and test available even when direct DNS is disabled. */
function direct_test_controls() {
	const summary = E('div'), progress = E('div');
	const button = E('button', { type: 'button', class: 'cbi-button cbi-button-action',
		title: _('If the router’s own traffic goes through another proxy plugin (for example, ssr-plus is enabled), '
			+ 'the results reflect that path.', 'aether-proxy'),
		click: async function() {
			button.disabled = true;
			let timer;
			try {
				summary.replaceChildren();
				timer = ap.job_progress(progress, _('Testing direct DNS…', 'aether-proxy'));
				const job = await ap.run_job('dns_test', []);
				timer.stop();
				/* Results quote the tested addresses and the backend detail text. */
				summary.replaceChildren(...model.dns_test_result(job).map(line => E('div', {}, [ line ])));
			}
			catch (e) {
				summary.textContent = _('Operation failed: %s', 'aether-proxy').format(e?.message ?? String(e));
			}
			finally {
				if (timer)
					timer.stop();
				button.disabled = false;
			}
		} }, _('Test', 'aether-proxy'));
	return [ summary, progress, button ];
}
return view.extend({
	load: function() {
		return ap.load_config();
	},
	list_editor: function(item) {
		const pending = model.list_state();
		const input = E('textarea', { rows: 8, style: 'width:100%',
			disabled: pending.disabled || null, placeholder: pending.placeholder });
		const message = E('div');
		const button = E('button', { class: 'cbi-button cbi-button-save', type: 'button',
			disabled: pending.disabled || null,
			click: ui.createHandlerFn(this, function() {
				button.disabled = true;
				return ap.call('save_file', { name: item[0], content: input.value }).then(r => {
					this.show_save(message, r);
					button.disabled = false;
				});
			}) }, _('Save list', 'aether-proxy'));
		const node = ap.section({ title: item[1], actions: [message, button], body: input, stacked: true });
		node.setAttribute('data-tab', item[0]);
		node.setAttribute('data-tab-title', item[1]);
		return {
			node,
			load: () => ap.call('list_file', { name: item[0] }).then(result => {
				const vm = model.list_state(result);
				input.value = vm.content;
				input.placeholder = vm.placeholder;
				input.disabled = button.disabled = vm.disabled;
				if (vm.error)
					this.show_message(message, vm.error);
			})
		};
	},
	show_message: function(target, vm) {
		// Only internal paragraph gaps belong in the button-adjacent feedback block.
		target.replaceChildren(...[vm.text, ...vm.errors].map((text, i) =>
			E('p', { style: 'margin:' + (i ? '1rem 0 0' : '0') }, [ text ])));
	},
	show_save: function(target, result) {
		this.show_message(target, model.save_result(result));
	},
	show_data: function(target, result) {
		const vm = model.table(result, Date.now() / 1000);
		target.replaceChildren(E('p', {}, [ _('Last checked', 'aether-proxy'), ': ', vm.checked ]),
			E('table', { class: 'table' }, [
				E('tr', { class: 'tr table-titles' },
					[ _('Name', 'aether-proxy'), _('Source', 'aether-proxy'), _('Version', 'aether-proxy'), _('Lines', 'aether-proxy'), _('Updated', 'aether-proxy'), _('Status', 'aether-proxy') ]
						.map(text => E('th', { class: 'th' }, text))),
				...vm.rows.map(row => E('tr', { class: 'tr' }, row.map(text => E('td', { class: 'td' }, [ text ]))))
			]), E('p', {}, [ vm.error ?? '' ]));
	},
	render: function() {
		const map = new form.Map('aetherproxy', _('Rules and DNS', 'aether-proxy'));
		let section = map.section(form.NamedSection, 'main', 'global');
		ap.form_section(section, { title: _('Mode', 'aether-proxy') });
		let option = section.option(form.ListValue, 'mode', _('Mode', 'aether-proxy'));
		option.default = 'bypass_cn';
		model.modes().forEach(item => option.value(item[0], item[1]));
		form_defaults.section(section);
		section = map.section(form.NamedSection, 'dns', 'dns', _('DNS settings', 'aether-proxy'));
		ap.form_section(section, { actions: direct_test_controls });
		const wan_hint = E('div');
		const china = section.option(form.DynamicList, 'china_dns', _('China DNS', 'aether-proxy'));
		china.rmempty = false;
		china.default = [ 'wan', '114.114.114.114' ];
		model.presets('china_dns').forEach(item => china.value(item[0], item[1]));
		// DynamicList validates its unused add box too; rmempty enforces a nonempty list (docs/10 r14).
		china.validate = function(section_id, value) {
			return value === '' ? true : model.validate('china_dns', value);
		};
		china.renderWidget = function(section_id, option_index, cfgvalue) {
			/* form.Value only renders string descriptions; keep the asynchronous
			 * hint in a DOM description owned by this widget instead. */
			return E('div', {}, [ form.DynamicList.prototype.renderWidget.call(this,
				section_id, option_index, cfgvalue), E('div', { class: 'cbi-value-description' }, [
					E('div', {}, _('Some ISP DNS servers resolve nonexistent domains to advertising pages; '
						+ 'use public DNS if this concerns you.', 'aether-proxy')), wan_hint
				]) ]);
		};
		trust_option(section);
		const enabled = section.option(form.Flag, 'direct_dns_enabled', _('Enable direct foreign DNS', 'aether-proxy'));
		enabled.default = '0';
		enabled.rmempty = false;
		enabled.validate = function(section_id, value) { return model.validate('direct_dns_enabled', value); };
		enabled.description = _('Direct foreign DNS queries are sent from the router to foreign DNS servers: '
			+ 'blocked domains cannot be resolved, and direct queries to common foreign DNS servers are reset '
			+ 'on most networks in China. Enable this only if the node domain is poisoned, or if you need to '
			+ 'resolve unblocked foreign domains when the proxy is unavailable. Use “Test” before enabling it.',
			'aether-proxy');
		const direct = section.option(form.DynamicList, 'direct_dns', _('Direct DNS', 'aether-proxy'));
		direct.rmempty = false;
		direct.default = [ 'tcp://9.9.9.9' ];
		model.presets('direct_dns').forEach(item => direct.value(item[0], item[1]));
		direct.validate = function(section_id, value) {
			return value === '' ? true : model.validate('direct_dns', value);
		};
		direct.description = _('TCP queries to 8.8.8.8 and 1.1.1.1 may be reset on some networks; '
			+ 'try tcp://9.9.9.9 first.', 'aether-proxy');
		const fields = [
			[ 'allow_china_fallback', _('Allow China fallback', 'aether-proxy'), form.Flag ],
			[ 'dns_probe_domain', _('DNS probe domain', 'aether-proxy'), form.Value ] ];
		fields.forEach(field => {
			const o = section.option(field[2], field[0], field[1]);
			/* A Value default would become input and be written on Save. Keep the
			 * domain optional with a display-only hint, matching backend fallback. */
			o.rmempty = field[0] == 'dns_probe_domain';
			if (field[0] == 'allow_china_fallback')
				o.default = '1';
			else
				o.placeholder = 'www.google.com';
			o.validate = function(section_id, value) {
				return field[0] == 'dns_probe_domain' && value === '' ? true : model.validate(field[0], value);
			};
		});
		ap.text_actions(section, form);
		form_defaults.section(section, { dns_probe_domain: 'www.google.com' }, {
			// The composite widget displays tcp://IP and bare IP identically.
			trust_dns: { normalize: value => model.trust_values(model.trust_rows(value)) }
		});
		const inventory = E('div', {}, model.loading_text), summary = E('div'), progress = E('div');
		const update = E('button', { type: 'button', class: 'cbi-button cbi-button-action',
			click: ui.createHandlerFn(this, async function() {
				update.disabled = true;
				let timer;
				try {
					summary.replaceChildren();
					timer = ap.job_progress(progress, _('Updating rule data…', 'aether-proxy'));
					const job = await ap.run_job('update_data', []);
					timer.stop();
					// Preserve multiline spacing without shifting the block above its button.
					summary.replaceChildren(...model.job_result(job).map((text, i) =>
						E('p', { style: 'margin:' + (i ? '1rem 0 0' : '0') }, [ text ])));
					this.show_data(inventory, await ap.call('data_status'));
				}
				catch (e) {
					summary.textContent = _('Operation failed: %s', 'aether-proxy').format(e?.message ?? String(e));
				}
				finally {
					if (timer)
						timer.stop();
					update.disabled = false;
				}
			}) }, _('Update now', 'aether-proxy'));
		return ap.render_form(map).then(node => {
			const editors = LISTS.map(item => this.list_editor(item));
			const panes = editors.map(editor => editor.node);
			const root = E('div', {}, [ node, E('div', {}, panes), ap.section({
				title: _('Rule data', 'aether-proxy'), actions: [summary, progress, update],
				body: inventory, stacked: true
			}) ]);
			/* A new turn lets LuCI attach the panes before tab initialization and
			 * display the page before RPC starts. Enqueue in page order; ap.call
			 * owns the shared two-request concurrency limit. */
			window.setTimeout(() => {
				ui.tabs.initTabGroup(panes);
				editors.forEach(editor => editor.load());
				ap.call('data_status').then(r => this.show_data(inventory, r));
				/* Optional runtime context never blocks the form or changes UCI. A
				 * failed read intentionally leaves this hint absent (docs/10). */
				ap.call('status').then(r => {
					const message = model.wan_dns_text(r);
					/* Local dnsmasq server lines are diagnostics, not markup (D-疑问4). */
					wan_hint.replaceChildren(...(message == null ? [] : [ E('div', {}, [ message ]) ]));
				}, () => wan_hint.replaceChildren());
			}, 0);
			return root;
		});
	}
});
