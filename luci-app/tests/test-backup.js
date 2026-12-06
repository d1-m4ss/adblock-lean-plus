// The backup file of the Overview page: parseBackup accepts old backups (no switches) and checks the new fields.
// usage: node luci-app/tests/test-backup.js
'use strict';
const fs = require('fs'), path = require('path');
const src = fs.readFileSync(path.join(__dirname, '../luci-app-adblock-lean/htdocs/luci-static/resources/view/adblock-lean/overview.js'), 'utf8');
global._ = s => s;
// the constants and the function, taken from the page as they are
const grab = re => { const m = src.match(re); if (!m) throw new Error('not found: ' + re); return m[0]; };
const code = [ /^var BACKUP_FORMAT = .*$/m, /^var SOURCE = .*$/m, /^var NAME = .*$/m, /^function parseBackup\(text\) \{[\s\S]*?\n\}\n/m ].map(grab).join('\n');
const parseBackup = new Function(code + '\nreturn parseBackup;')();
let n = 0, fails = 0;
function check(what, got, want) {
	n++;
	if (got !== want) { fails++; console.log('FAIL ' + what + '\n  expected: ' + want + '\n  got:      ' + got); }
}
const base = { format: 'adblock-lean-plus-backup', version: 1, subscriptions: [ { enabled: true, format: 'dnsmasq', source: 'hagezi:pro' } ],
	update_schedule: 'disable', start_at_boot: true, allowlist: '', blocklist: '' };
const p = o => parseBackup(JSON.stringify(Object.assign({}, base, o)));
check('an old backup without the switches is accepted', p({}).error, undefined);
check('an old backup has no doh_block', p({}).doh_block, undefined);
check('new fields accepted', p({ doh_block: true, statistics: 'log' }).statistics, 'log');
check('statistics off accepted', p({ statistics: 'off' }).error, undefined);
check('a bad statistics value is refused', typeof p({ statistics: 'all' }).error, 'string');
check('a bad doh_block is refused', typeof p({ doh_block: 'yes' }).error, 'string');
check('not JSON', typeof parseBackup('x').error, 'string');
console.log((fails ? 'FAIL ' + fails : 'PASS ' + (n - fails)) + '/' + n);
process.exit(fails ? 1 : 0);
