// The sign for a list whose content has not changed for 90 days (liststatus.cell, liststatus.stale).
// usage: node luci-app/tests/test-stale.js   (no dependencies; ci.sh runs it when node is there)
'use strict';
process.env.TZ = 'UTC';
const fs = require('fs'), path = require('path');
const src = fs.readFileSync(path.join(__dirname, '../luci-app-adblock-lean/htdocs/luci-static/resources/view/adblock-lean/liststatus.js'), 'utf8');
global._ = s => s;
String.prototype.format = function(...a) { let i = 0; return this.replace(/%[sd]/g, () => a[i++]); };
global.E = (tag, attrs, kids) => ({ kids: [].concat(kids === undefined && (typeof attrs !== 'object' || Array.isArray(attrs)) ? attrs : kids || []) });
const text = n => n == null ? '' : typeof n !== 'object' ? String(n) : (n.kids || []).map(text).join(' ');
const mod = new Function('baseclass', src.replace(/^'require .*$/mg, ''))({ extend: o => o });
mod.setTz(7200);
let n = 0, fails = 0;
function check(what, got, want) { n++; if (got !== want) { fails++; console.log('FAIL ' + what + '\n  expected: ' + want + '\n  got:      ' + got); } }
const at = 1796613915, day = 86400;
check('fresh list: not stale', mod.stale({ ok: true, at: at, changed: at - 5 * day }), false);
check('89 days: not stale', mod.stale({ ok: true, at: at, changed: at - 89 * day }), false);
check('91 days: stale', mod.stale({ ok: true, at: at, changed: at - 91 * day }), true);
check('failed list: not stale (the fail sign wins)', mod.stale({ ok: false, at: at, changed: at - 200 * day }), false);
check('no date yet: not stale', mod.stale({ ok: true, at: at }), false);
check('nothing: not stale', mod.stale(undefined), false);
const cell = text(mod.cell(true, { ok: true, at: at, changed: at - 120 * day }));
check('stale cell: text', /Updated, but unchanged/.test(cell), true);
check('stale cell: since when, router date', /same content since 2026-08-09/.test(cell), true);
check('fresh cell: plain Updated', text(mod.cell(true, { ok: true, at: at, changed: at })).trim().startsWith('✓ Updated'), true);
check('switched off wins', /Switched off/.test(text(mod.cell(false, { ok: true, at: at, changed: at - 120 * day }))), true);
console.log(fails ? 'FAIL ' + fails + '/' + n : 'PASS ' + n + '/' + n);
process.exit(fails ? 1 : 0);
