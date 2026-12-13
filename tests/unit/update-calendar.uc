'use strict';

import * as schedule from 'aetherproxy.schedule';
import { normalize } from 'aetherproxy.config';
import * as fs from 'fs';

function epoch(year, month0, mday, hour, min) {
	// Test dates use zero-based months; ucode calendar months are 1..12.
	return timelocal({ year, mon: month0 + 1, mday, hour: hour ?? 12, min: min ?? 0, sec: 0, isdst: -1 });
}

export const cases = [
	{ name: 'ucode Sunday is ISO seven (UCI zero)', date: [2025, 9, 19], weekday: 7, expect: true },
	{ name: 'ucode Wednesday is three', date: [2025, 9, 22], weekday: 3, expect: true },
	{ name: 'weekly Sunday selected', date: [2025, 9, 19], cfg: { data_period: 'weekly', data_weekday: ['0', '3'] }, expect: true },
	{ name: 'weekly second selection', date: [2025, 9, 22], cfg: { data_period: 'weekly', data_weekday: ['0', '3'] }, expect: true },
	{ name: 'weekly no catchup Monday', date: [2025, 9, 20], cfg: { data_period: 'weekly', data_weekday: ['0', '3'] }, expect: false },
	{ name: 'selected day before time no catchup', date: [2025, 9, 19, 3], cfg: { data_period: 'weekly', data_weekday: ['0'] }, expect: false },
	{ name: 'selected day exact time', date: [2025, 9, 19, 4, 30], cfg: { data_period: 'weekly', data_weekday: ['0'] }, expect: true },
	{ name: 'year boundary selected', date: [2026, 0, 1], cfg: { data_period: 'monthly', data_monthday: ['1', '31'] }, expect: true },
	{ name: 'year boundary no December catchup', date: [2026, 0, 1], cfg: { data_period: 'monthly', data_monthday: ['31'] }, expect: false },
	{ name: 'April skips 31', date: [2025, 3, 30], cfg: { data_period: 'monthly', data_monthday: ['31'] }, expect: false },
	{ name: 'May does not catch up April 31', date: [2025, 4, 1], cfg: { data_period: 'monthly', data_monthday: ['31'] }, expect: false },
	{ name: 'May 31 exists', date: [2025, 4, 31], cfg: { data_period: 'monthly', data_monthday: ['31'] }, expect: true },
	{ name: 'April last', date: [2025, 3, 30], cfg: { data_period: 'monthly', data_monthday: ['last'] }, expect: true },
	{ name: 'nonleap February last', date: [2025, 1, 28], cfg: { data_period: 'monthly', data_monthday: ['last'] }, expect: true },
	{ name: 'nonleap February skips 29', date: [2025, 1, 28], cfg: { data_period: 'monthly', data_monthday: ['29'] }, expect: false },
	{ name: 'leap February not last on 28', date: [2024, 1, 28], cfg: { data_period: 'monthly', data_monthday: ['last'] }, expect: false },
	{ name: 'leap February last overlaps once', date: [2024, 1, 29], cfg: { data_period: 'monthly', data_monthday: ['29', 'last', '29'] }, expect: true },
	{ name: 'weekly empty fails closed', date: [2025, 9, 19], cfg: { data_period: 'weekly', data_weekday: [] }, expect: false },
	{ name: 'monthly malformed list fails closed', date: [2025, 9, 19], cfg: { data_period: 'monthly', data_monthday: '19' }, expect: false },
	{ name: 'unknown period fails closed', date: [2025, 9, 19], cfg: { data_period: 'yearly' }, expect: false },
	{ name: 'legacy config daily catchup before time', date: [2025, 9, 20, 3], cfg: {}, expect: true },
	{ name: 'old config keeps time', raw: { data_hour: '7', data_minute: '18' }, values: true, expect: [null, null, null, 7, 18] },
	{ name: 'inactive selections preserved', raw: { data_period: 'daily', data_weekday: ['0', '3'], data_monthday: ['31', 'last'] }, values: true, expect: ['daily', ['0', '3'], ['31', 'last'], 4, null] },
	{ name: 'valid weekly', raw: { data_period: 'weekly', data_weekday: ['0', '6'] }, expect: [] },
	{ name: 'valid monthly', raw: { data_period: 'monthly', data_monthday: ['1', '31', 'last'] }, expect: [] },
	{ name: 'weekly missing required', raw: { data_period: 'weekly' }, expect: ['update.data_weekday:required'] },
	{ name: 'monthly empty required', raw: { data_period: 'monthly', data_monthday: [] }, expect: ['update.data_monthday:required'] },
	{ name: 'disabled allows empty', raw: { data_auto: '0', data_period: 'monthly' }, expect: [] },
	{ name: 'bad period rejected', raw: { data_period: 'yearly' }, expect: ['update.data_period:invalid_enum'] },
	{ name: 'weekday bounds rejected even inactive', raw: { data_weekday: ['7', '-1'] }, expect: ['update.data_weekday:invalid_value', 'update.data_weekday:invalid_value'] },
	{ name: 'monthday canonical strings only', raw: { data_monthday: ['0', '32', '01', 'Last', 1] }, expect: ['update.data_monthday:invalid_value', 'update.data_monthday:invalid_value', 'update.data_monthday:invalid_value', 'update.data_monthday:invalid_value', 'update.data_monthday:invalid_value'] },
	{ name: 'factory config weekly Sunday and random minute left unset', factory: true, expect: true }
];

export function run(c) {
	if (c.factory) {
		let text = fs.readfile(sourcepath(0, true) + '/../../aether-proxy/files/aether-proxy.config');
		return index(text, "option data_period 'weekly'") >= 0 && index(text, "list data_weekday '0'") >= 0 && index(text, 'option data_minute') < 0;
	}
	if (c.raw != null) {
		let result = normalize({ update: c.raw });
		if (c.values) {
			let u = result.snapshot?.update;
			return [u?.data_period, u?.data_weekday, u?.data_monthday, u?.data_hour, u?.data_minute];
		}
		return map(result.errors ?? [], e => e.field + ':' + e.code);
	}
	let now = epoch(...c.date), tm = localtime(now);
	if (c.weekday != null)
		return tm.wday == c.weekday;
	let cfg = c.cfg;
	let slot = schedule.data_slot(cfg, now, tm);
	let daily = schedule.last_slot(now, 4, 30, tm);
	let record = { data: { last_attempt: 0 }, check: { last_attempt: now } };
	let due = schedule.update_due(cfg, record, daily, now, now);
	if ((slot != null) != (due == 'data')) return 'slot/due disagree';
	if (slot != null) {
		// Equality deduplicates, including duplicate selections and last/numeric overlap.
		if (schedule.update_due(cfg, { data: { last_attempt: slot }, check: { last_attempt: now } }, daily, 0, now) != null) return 'duplicate';
		if (schedule.update_due(cfg, {}, daily, now, now) != null) return 'startup replay';
	}
	if (schedule.update_due({ ...cfg, data_auto: false }, { check: { last_attempt: 0 } }, daily, now, now) != 'check') return 'disabled/check regression';
	if (schedule.update_due(cfg, { data: { last_attempt: now }, check: { last_attempt: 0 } }, daily, now, now) != 'check') return 'check not daily';
	return slot != null;
};
