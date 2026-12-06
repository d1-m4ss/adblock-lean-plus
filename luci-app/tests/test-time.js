// Times on the LuCI pages: 24 hours, YYYY-MM-DD, in the router's time zone (liststatus.fmtTime).
// usage: node luci-app/tests/test-time.js   (no dependencies; ci.sh runs it when node is there)
'use strict';
process.env.TZ = 'UTC'; // the browser's zone in the first check
const fs = require('fs'), path = require('path');
const src = fs.readFileSync(path.join(__dirname, '../luci-app-adblock-lean/htdocs/luci-static/resources/view/adblock-lean/liststatus.js'), 'utf8');
global._ = s => s;
String.prototype.format = function(...a) { let i = 0; return this.replace(/%[sd]/g, () => a[i++]); };
// E() keeps its children, so the text of a badge can be read back
global.E = (tag, attrs, kids) => ({ kids: [].concat(kids === undefined && (typeof attrs !== 'object' || Array.isArray(attrs)) ? attrs : kids || []) });
const text = n => n == null ? '' : typeof n !== 'object' ? String(n) : (n.kids || []).map(text).join(' ');
const mod = new Function('baseclass', src.replace(/^'require .*$/mg, ''))({ extend: o => o });
let n = 0, fails = 0;
function check(what, got, want) {
	n++;
	if (got !== want) { fails++; console.log('FAIL ' + what + '\n  expected: ' + want + '\n  got:      ' + got); }
}
const ts = 1796515200; // 2026-12-06 00:00:00 UTC
// before the router's offset is known: the browser's zone (TZ=UTC, set above)
check('no offset yet: browser zone, 24 h', mod.fmtTime(ts + 13 * 3600 + 5 * 60 + 9), '2026-12-06 13:05:09');
mod.setTz(7200);
check('east: datetime', mod.fmtTime(ts + 13 * 3600 + 5 * 60 + 9), '2026-12-06 15:05:09');
check('east: time is 24 h, no AM/PM', mod.fmtTime(ts + 13 * 3600 + 20 * 60 + 34, 'time'), '15:20:34');
check('east: hm', mod.fmtTime(ts, 'hm'), '02:00');
check('east: hour (a number)', mod.fmtTime(ts + 22 * 3600, 'hour'), 0);
check('east: the date moves past midnight', mod.fmtTime(ts + 22 * 3600, 'date'), '2026-12-07');
check('east: minute', mod.fmtTime(ts, 'minute'), '2026-12-06 02:00');
mod.setTz(-12600);
check('west, half hour', mod.fmtTime(ts, 'datetime'), '2026-12-05 20:30:00');
mod.setTz(undefined); mod.setTz(''); mod.setTz('x');
check('a missing or bad offset keeps the last one', mod.fmtTime(ts, 'hm'), '20:30');
mod.setTz('0');
check('UTC as a string', mod.fmtTime(ts, 'time'), '00:00:00');
// the Lists page: the status cell of a list (liststatus.cell) uses the same format
mod.setTz(7200);
check('lists page: updated at, router zone, 24 h', /Updated 2026-12-06 15:05\b/.test(text(mod.cell(true, { ok: true, at: ts + 13 * 3600 + 5 * 60 }))), true);
// with the zone's name, a time before the change to winter time keeps its summer offset (Europe/Kyiv: +3 until 2026-10-25 01:00 UTC)
mod.setTz(7200, 'Europe/Kyiv');
check('zone name: winter time now', mod.fmtTime(ts, 'datetime'), '2026-12-06 02:00:00');
check('zone name: summer time in October', mod.fmtTime(Date.UTC(2026, 9, 20, 12, 0, 0) / 1000, 'datetime'), '2026-10-20 15:00:00');
check('zone name: the hour after the change', mod.fmtTime(Date.UTC(2026, 9, 25, 1, 30, 0) / 1000, 'time'), '03:30:00');
mod.setTz(7200, 'No/Such_Zone');
check('an unknown zone name: the offset alone', mod.fmtTime(Date.UTC(2026, 9, 20, 12, 0, 0) / 1000, 'hm'), '14:00');
// LuCI's own zone names have spaces where the browser's have '_'
mod.setTz(-18000, 'America/New York');
check('zone with a space: summer time in July', mod.fmtTime(Date.UTC(2026, 6, 1, 12, 0, 0) / 1000, 'hm'), '08:00');
check('zone with a space: winter time in December', mod.fmtTime(ts, 'hm'), '19:00');
mod.setTz(7200, '');
check('no zone name: the offset alone', mod.fmtTime(Date.UTC(2026, 6, 1, 12, 0, 0) / 1000, 'hm'), '14:00');
console.log((fails ? 'FAIL ' + fails : 'PASS ' + (n - fails)) + '/' + n);
process.exit(fails ? 1 : 0);
