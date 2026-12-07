'use strict';
// SPDX-License-Identifier: GPL-2.0-only
// Added in adblock-lean-plus (2026-11): how the result of a list's last download is shown, shared by the
// Overview and Subscriptions pages.
'require baseclass';

// colour and sign of each state
var LOOK = {
	ok: [ '#2e7d32', '✓' ],
	fail: [ '#c62828', '!' ],
	warn: [ '#e65100', '!' ],
	stale: [ '#9a7b00', '◔' ],
	off: [ '#8a8a8a', '–' ],
	unknown: [ '#8a8a8a', '?' ]
};

// a list address as a key: short ids are case-insensitive
function key(source) {
	return /^https?:/i.test(source) ? source : String(source).toLowerCase();
}

// the router's reason code in words
function reason(code) {
	var http = /^http_([0-9]+)$/.exec(code);
	if (http)
		return _('HTTP error %d').format(+http[1]);
	switch (code) {
		case 'net': return _('server not reachable');
		case 'content': return _('not a block list');
		case 'few': return _('too few usable entries');
		case 'size': return _('larger than the size limit');
		case 'timeout': return _('timed out');
	}
	return _('processing failed');
}

// Times as LuCI shows them (Status → Overview, System log): 24 hours, the date as YYYY-MM-DD, in the router's time zone.
// tz: the router's offset from UTC in seconds, from the backend (tz_offset); until it is known, the browser's own zone.
var tz = null, tzFmt = null, tzName = null;
// sec: the router's offset now; name: its zone (Europe/Kyiv), which also knows the summer time of older times
function setTz(sec, name) {
	if (sec !== undefined && sec !== null && sec !== '' && isFinite(+sec))
		tz = +sec;
	// no name (an older backend, or a zone it does not pass on): the offset alone from now on
	if (name === undefined)
		name = '';
	// LuCI writes zone names with spaces (America/New York); the browser knows them with '_'
	name = name ? String(name).replace(/ /g, '_') : '';
	if (name === tzName)
		return;
	tzName = name;
	tzFmt = null;
	// a name the browser does not know (or none): the offset alone
	if (name && typeof Intl === 'object') {
		try {
			tzFmt = new Intl.DateTimeFormat('en-US', { timeZone: name, hourCycle: 'h23', year: 'numeric', month: 'numeric', day: 'numeric',
				hour: 'numeric', minute: 'numeric', second: 'numeric' });
		} catch (e) {}
	}
}
// the offset of the router's zone at that moment (seconds): from the zone's name when the browser knows it, else the offset now
function offsetAt(ts) {
	if (tzFmt) {
		var p = {};
		tzFmt.formatToParts(new Date(ts * 1000)).forEach(function(x) { p[x.type] = +x.value; });
		if (isFinite(p.year))
			return (Date.UTC(p.year, p.month - 1, p.day, p.hour % 24, p.minute, p.second) / 1000) - Math.floor(ts);
	}
	return tz;
}
function two(n) { return (n < 10 ? '0' : '') + n; }
// what: 'datetime' (2026-12-06 13:05:09), 'minute' (2026-12-06 13:05), 'time' (13:05:09), 'hm' (13:05), 'date' (2026-12-06), 'hour' (13, a number)
function fmtTime(ts, what) {
	var off = offsetAt(+ts), d = new Date((+ts + (off === null ? 0 : off)) * 1000), u = off !== null;
	var Y = u ? d.getUTCFullYear() : d.getFullYear(), M = (u ? d.getUTCMonth() : d.getMonth()) + 1, D = u ? d.getUTCDate() : d.getDate();
	var h = u ? d.getUTCHours() : d.getHours(), m = u ? d.getUTCMinutes() : d.getMinutes(), s = u ? d.getUTCSeconds() : d.getSeconds();
	var date = Y + '-' + two(M) + '-' + two(D);
	switch (what) {
		case 'hour': return h;
		case 'hm': return two(h) + ':' + two(m);
		case 'time': return two(h) + ':' + two(m) + ':' + two(s);
		case 'date': return date;
		case 'minute': return date + ' ' + two(h) + ':' + two(m);
	}
	return date + ' ' + two(h) + ':' + two(m) + ':' + two(s);
}

// An on/off switch: a checkbox drawn as a sliding switch, the same on every page (statistics, the DoH switch, the lists).
// It stays a checkbox (checked, change), so forms and code that read .checked keep working. The look is a style sheet added
// once; the theme's own checkbox look is switched off for it (footstrap and others style checkboxes themselves).
function switchBox(attrs) {
	if (!document.getElementById('abl-switch-css')) {
		var css = 'input[type=checkbox].abl-switch{-webkit-appearance:none!important;appearance:none!important;position:relative!important;' +
			'flex:none;display:inline-block!important;width:2.8em!important;height:1.5em!important;min-width:0!important;margin:0!important;padding:0!important;' +
			'border:0!important;border-radius:.75em!important;background:rgba(128,128,128,.45)!important;box-shadow:none!important;' +
			'cursor:pointer;vertical-align:middle;transition:background .15s;' +
			// themes that hide or move plain checkboxes
			'opacity:1!important;visibility:visible!important;top:auto!important;left:auto!important;transform:none!important;font-size:inherit!important}' +
			'input[type=checkbox].abl-switch::before{display:none!important;content:none!important}' +
			'input[type=checkbox].abl-switch::after{content:""!important;display:block!important;position:absolute!important;top:.2em!important;' +
			'left:.2em!important;width:1.1em!important;height:1.1em!important;border-radius:50%!important;background:#fff!important;' +
			'box-shadow:0 1px 2px rgba(0,0,0,.3)!important;transition:left .15s;border:0!important;transform:none!important;' +
			// footstrap draws its check mark as a mask on ::after
			'-webkit-mask:none!important;mask:none!important;background-image:none!important;opacity:1!important}' +
			'input[type=checkbox].abl-switch:checked{background:#3a9a5b!important}' +
			'input[type=checkbox].abl-switch:checked::after{left:1.5em!important}' +
			'input[type=checkbox].abl-switch:disabled{opacity:.55!important;cursor:default}' +
			'input[type=checkbox].abl-switch:focus-visible{outline:2px solid #5b8def;outline-offset:2px}';
		document.head.appendChild(E('style', { 'id': 'abl-switch-css' }, css));
	}
	var a = Object.assign({ 'type': 'checkbox', 'role': 'switch' }, attrs || {});
	a['class'] = 'abl-switch' + (a['class'] ? ' ' + a['class'] : '');
	return E('input', a);
}

// a downloaded list whose content has not changed for this long may no longer be maintained
var STALE_DAYS = 90;

function stale(entry) {
	return !!(entry && entry.ok && entry.changed && entry.at - entry.changed > STALE_DAYS * 86400);
}

function when(ts) {
	return fmtTime(ts, 'minute');
}

// a round sign, a text and optional further lines (a text or an array of texts); the texts become text nodes. oneLine keeps a short text
// (a figure) next to its sign, longer texts may wrap on narrow screens.
function badge(kind, text, detail, oneLine) {
	var look = LOOK[kind];
	return E('div', {}, [
		E('div', { 'style': oneLine ? 'white-space:nowrap' : null }, [
			E('span', { 'aria-hidden': 'true', 'style': 'display:inline-block;width:1.35em;height:1.35em;line-height:1.35em;' +
				'border-radius:50%;margin-right:.45em;text-align:center;font-size:85%;font-weight:bold;color:#fff;background:' + look[0] }, look[1]),
			E('span', {}, [ text ])
		]),
		E('div', { 'style': 'font-size:90%;opacity:.75' }, [].concat(detail || []).map(function(line) {
			return E('div', {}, [ line ]);
		}))
	]);
}

return baseclass.extend({
	key: key,
	reason: reason,
	badge: badge,
	setTz: setTz,
	switchBox: switchBox,
	fmtTime: fmtTime,
	stale: stale,

	// the router's list_status array as a map by list address
	map: function(list) {
		var map = Object.create(null);
		(list || []).forEach(function(s) { map[key(s.name)] = s; });
		return map;
	},

	// the status of one subscription: entry is its record in the map, if any
	cell: function(enabled, entry) {
		if (!enabled)
			return badge('off', _('Switched off'));
		if (!entry)
			return badge('unknown', _('Not updated yet'));
		if (stale(entry))
			return badge('stale', _('Updated, but unchanged'), [
				when(entry.at),
				_('same content since %s: may be abandoned').format(fmtTime(entry.changed, 'date'))
			]);
		if (entry.ok)
			return badge('ok', _('Updated'), when(entry.at));
		return badge('fail', _('Failed: %s').format(reason(entry.reason)), [
			_('tried: %s').format(when(entry.at)),
			entry.ok_at ? _('last good: %s').format(when(entry.ok_at)) : _('never loaded')
		]);
	}
});
