'use strict';

import * as schedule from 'aetherproxy.schedule';

function epoch(mon, mday, hour) {
	return timelocal({ year: 2025, mon, mday, hour, min: 30, sec: 0, isdst: -1 });
}

// run.sh supplies a deterministic DST zone, independently of the host timezone.
let cases = [
	{ mon: 3, mday: 9, hours: 23 },
	{ mon: 11, mday: 2, hours: 25 }
];
for (let c in cases) {
	let now = epoch(c.mon, c.mday, 3);
	let previous = epoch(c.mon, c.mday - 1, 4);
	let today = epoch(c.mon, c.mday, 4);
	if (today - previous != c.hours * 3600)
		die(`DST fixture not active: ${getenv('TZ')}\n`);
	if (schedule.last_slot(now, 4, 30, localtime(now)) != previous)
		die('daily previous slot must follow the local calendar across DST\n');
	let cfg = { data_period: 'weekly', data_weekday: ['0', '1'], data_hour: 4, data_minute: 30 };
	if (schedule.data_slot(cfg, now, localtime(now)) != null)
		die('weekly must not catch up a past date before today slot\n');
	if (schedule.data_slot(cfg, today, localtime(today)) != today)
		die('weekly local slot must be exact across DST\n');
}
print('PASS local calendar across 23-hour and 25-hour days\n');
