'use strict';

// Real Chromium + SDK/theme assets, simulated RPC only. Same required environment
// as t16.122-input-actions-gate.js; repeat for Proton2025 and Argon-plus.
// node --test tests/luci/t16.127-mask-eye-gate.js
const test = require('node:test');
const assert = require('node:assert/strict');
const { matrix, sha256 } = require('./t16.122-input-actions-gate');

async function exercise(h, frame, record) {
	const input = frame.locator('input').first();
	const eye = frame.locator('button[data-ap-action="eye"]');
	const clear = frame.locator('button[data-ap-action="clear"]');
	assert.equal(await eye.count(), 1, 'one shared eye, no SDK duplicate');
	const writes = h.writes();
	const initial = await input.inputValue();
	const snapshot = async (state, visible) => {
		const result = await eye.evaluate(button => {
			const style = getComputedStyle(button);
			const rect = button.getBoundingClientRect();
			const hit = rect.width && rect.height
				? document.elementFromPoint(rect.x + rect.width / 2, rect.y + rect.height / 2) : null;
			return {
				display: style.display, rect: rect.toJSON(), rects: button.getClientRects().length,
				hit: !!hit && (hit === button || button.contains(hit)),
				tab: button.tabIndex, disabled: button.disabled
			};
		});
		(record.eyeStates ||= []).push({ field: await frame.getAttribute('data-name'), state, ...result });
		assert.equal(await eye.isVisible(), visible, state);
		assert.equal(result.disabled, !visible, state);
		assert.equal(result.tab, visible ? 0 : -1, state);
		if (!visible) {
			assert.equal(result.display, 'none', state);
			assert.equal(result.rects, 0, state);
			assert.equal(result.hit, false, state);
		}
	};
	await input.scrollIntoViewIfNeeded();
	await snapshot('initial nonempty', true);
	await h.page.locator('#outside').focus();
	await snapshot('nonempty without focus', true);
	assert.equal(await clear.isVisible(), false, 'clear retains focus rule');
	for (const attribute of ['readonly', 'disabled']) {
		await input.focus();
		await input.evaluate((el, name) => el.setAttribute(name, ''), attribute);
		await snapshot(`${attribute} nonempty`, true);
		assert.equal(await clear.isVisible(), false, `${attribute} cannot clear`);
		await eye.click();
		assert.equal(await input.getAttribute('type'), 'text', `${attribute} value can be viewed`);
		assert.equal(await input.inputValue(), initial);
		await eye.click();
		assert.equal(await input.getAttribute('type'), 'password', `${attribute} value can be remasked`);
		await input.evaluate((el, name) => el.removeAttribute(name), attribute);
	}
	await input.fill('');
	await input.evaluate(el => { el.placeholder = 'fictional hint, not a value'; });
	await snapshot('empty placeholder focused', false);
	for (let i = 0; i < 3; i++) {
		await h.page.keyboard.press('Tab');
		assert.equal(await eye.evaluate(el => el === document.activeElement), false, 'hidden eye skipped by Tab');
	}
	await input.fill('fictional-mask-draft');
	await snapshot('typed value', true);
	await input.focus();
	await h.page.keyboard.press('Tab');
	assert.equal(await eye.evaluate(el => el === document.activeElement), true, 'Tab reaches visible eye');
	await h.page.keyboard.press('Enter');
	assert.equal(await input.getAttribute('type'), 'text', 'keyboard reveals');
	assert.equal(await input.inputValue(), 'fictional-mask-draft');
	await h.page.keyboard.press('Space');
	assert.equal(await input.getAttribute('type'), 'password', 'keyboard remasks');
	await input.focus();
	const a = await clear.boundingBox(), b = await eye.boundingBox();
	assert(a && b, 'both hit boxes present');
	const overlap = Math.max(0, Math.min(a.x + a.width, b.x + b.width) - Math.max(a.x, b.x))
		* Math.max(0, Math.min(a.y + a.height, b.y + b.height) - Math.max(a.y, b.y));
	(record.boxes ||= []).push({ clear: a, eye: b, overlap });
	assert.equal(overlap, 0, 'clear and eye targets do not overlap');
	await h.page.mouse.click(b.x + b.width / 2, b.y + b.height / 2);
	assert.equal(await input.getAttribute('type'), 'text', 'pointer reveals');
	await input.focus();
	await h.page.keyboard.press('End');
	for (let i = 0; i < 'fictional-mask-draft'.length; i++)
		await h.page.keyboard.press('Backspace');
	assert.equal(await input.inputValue(), '');
	await snapshot('revealed draft deleted to zero', false);
	assert.equal(await input.getAttribute('type'), 'password');
	await h.page.keyboard.type('fictional-next');
	assert.equal(await input.getAttribute('type'), 'password', 'next input stays masked');
	await snapshot('next input', true);
	// Native copy/paste of fictional text, distinct from the autofill simulation below.
	await eye.click();
	assert.equal(await input.getAttribute('type'), 'text');
	await input.selectText();
	await h.page.keyboard.press('Control+c');
	await input.fill('');
	await h.page.keyboard.press('Control+v');
	assert.equal(await input.inputValue(), 'fictional-next', 'native paste inserts value');
	await snapshot('native paste', true);
	await eye.click();
	assert.equal(await input.getAttribute('type'), 'text');
	await clear.click();
	await snapshot('revealed value cleared with x', false);
	assert.equal(await input.getAttribute('type'), 'password');
	assert.equal(await input.evaluate(el => el === document.activeElement), true, 'clear returns focus');
	await input.evaluate(el => {
		el.value = 'fictional-autofill-simulation';
		el.dispatchEvent(new Event('input', { bubbles: true }));
		el.dispatchEvent(new Event('change', { bubbles: true }));
	});
	await h.page.locator('#outside').focus();
	await snapshot('simulated autofill without focus', true);
	record.autofill = 'DOM value + input/change simulation only; no password manager exercised';
	assert.equal(await input.getAttribute('type'), 'password');
	await input.fill(initial);
	assert.equal(h.writes(), writes, 'eye/clear never save');
}

const nodes = [
	{ '.name': 'vl', protocol: 'vless', label: 'fictional-node', address: '192.0.2.9', port: '443',
		uuid: '11111111-1111-4111-8111-111111111111', security: 'reality', reality_pbk: 'A'.repeat(43), source: 'manual' },
	{ '.name': 's1', '.type': 'subscription', name: 'fictional-subscription', url: 'https://example.invalid/sub' }
];

test('T16.127 SDK: initially empty password and reset have no painted or tabbable eye', async () => {
	await matrix('mask-eye-empty', {}, async (h, record) => {
		record.maskGateSHA256 = sha256(__filename);
		const input = h.input('proxy_password');
		const eye = h.row('proxy_password').locator('[data-ap-action="eye"]');
		for (const state of ['initial', 'focused placeholder', 'reset']) {
			if (state === 'focused placeholder') {
				await input.evaluate(el => { el.placeholder = 'fictional stored hint'; });
				await input.focus();
			}
			if (state === 'reset') {
				await input.fill('fictional-draft');
				await h.reset();
			}
			assert.equal(await input.inputValue(), '');
			const result = await eye.evaluate(el => ({
				display: getComputedStyle(el).display, rects: el.getClientRects().length,
				tab: el.tabIndex, disabled: el.disabled
			}));
			(record.emptyStates ||= []).push({ state, ...result });
			assert.deepEqual(result, { display: 'none', rects: 0, tab: -1, disabled: true });
			await input.focus();
			for (let i = 0; i < 3; i++) {
				await h.page.keyboard.press('Tab');
				assert.equal(await eye.evaluate(el => el === document.activeElement), false);
			}
		}
	});
});

test('T16.127 SDK: shared password eye value lifecycle and ordinary field contrast', async () => {
	await matrix('mask-eye-password', { proxy_username: 'fictional-user', proxy_password: 'fictional-secret' },
		async (h, record) => {
			record.maskGateSHA256 = sha256(__filename);
			await exercise(h, h.row('proxy_password'), record);
			assert.equal(await h.row('proxy_username').locator('[data-ap-action="eye"]').count(), 0);
			assert.equal(await h.input('proxy_username').inputValue(), 'fictional-user');
			await h.reset();
			assert.equal(await h.input('proxy_password').getAttribute('type'), 'password');
			assert.equal(await h.input('proxy_password').inputValue(), 'fictional-secret');
		});
});

test('T16.127 SDK: subscription URL, UUID and REALITY eye value lifecycle', async () => {
	await matrix('mask-eye-modal', {}, async (h, record) => {
		record.maskGateSHA256 = sha256(__filename);
		for (const [id, fields] of [['vl', ['uuid', 'reality_pbk']], ['s1', ['url']]]) {
			await h.page.locator(`tr[data-sid="${id}"] .cbi-button-edit`).click();
			const modal = h.page.locator('#modal_overlay .modal.cbi-modal');
			for (const field of fields) {
				const frame = modal.locator(`[data-name="${field}"]`);
				await frame.locator('input').first().waitFor({ state: 'visible' });
				await exercise(h, frame, record);
			}
			await modal.locator('.button-row > button').first().click();
			await h.page.waitForFunction(() => !document.body.classList.contains('modal-overlay-active'));
		}
	}, 'nodes', nodes);
});
