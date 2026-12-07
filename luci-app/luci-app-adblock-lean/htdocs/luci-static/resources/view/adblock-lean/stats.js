'use strict';
// SPDX-License-Identifier: GPL-2.0-only
// adblock-lean-plus: statistics and query log (optional, off by default; kept in RAM only).
'require view';
'require rpc';
'require ui';
'require poll';
'require dom';
'require view.adblock-lean.liststatus as liststatus';

var callGetStats = rpc.declare({ object: 'luci.adblock-lean', method: 'get_stats', filter: function(r) { liststatus.setTz(r && r.tz_offset, r && r.tz_name); return r; }, expect: { '': {} } });
var callSetStats = rpc.declare({ object: 'luci.adblock-lean', method: 'set_stats', params: [ 'mode' ], expect: { '': {} } });
var callQuerylog = rpc.declare({ object: 'luci.adblock-lean', method: 'get_querylog', params: [ 'filter', 'page', 'search', 'window' ], expect: { '': {} } });

var callGetLocal = rpc.declare({ object: 'luci.adblock-lean', method: 'get_local', params: [ 'kind' ], expect: { '': {} } });
var callSetLocal = rpc.declare({ object: 'luci.adblock-lean', method: 'set_local', params: [ 'kind', 'text' ], expect: { '': {} } });

var C_ALLOWED = '#5b8def', C_BLOCKED = '#e5534b', C_TIME = '#8a8f98', C_CACHE = '#3a9a5b';
var C_UP = [ '#2b7de9', '#d98e04', '#8e6bd1', '#1f9d8f' ]; // one colour per upstream server
var RESULT = {
	// allowed queries are answered from the cache or asked of an upstream DNS server (the router's DoH proxies or any other)
	b: [ C_BLOCKED, _('Blocked') ], c: [ C_CACHE, _('Allowed · cache') ], f: [ C_ALLOWED, _('Allowed') ],
	l: [ C_TIME, _('Local') ], o: [ C_TIME, _('Other') ]
};

// anything that came from a DNS query or the router is set as text, never as HTML (E() with one string sets HTML)
function T(v) { return document.createTextNode(v == null ? '' : String(v)); }
function fmtInt(n) { return (+n || 0).toLocaleString(); }
function pct(a, b) { return b ? (100 * a / b).toFixed(1) + ' %' : '-'; }
// times in the router's zone, 24 hours (liststatus.fmtTime)
function hhmm(ts) { return liststatus.fmtTime(ts, 'hm'); }
// the data covers less than 24 hours after a start (they are kept in RAM only)
function sinceNote(st) {
	var s = +st.since || 0;
	return s && st.now - s < 86400 ? E('p', { 'style': 'font-size:90%;opacity:.8' }, [ T(_('Data since %s (the statistics start again after a reboot or a restart of the filter).').format(when(s, st.now))) ]) : '';
}
// today: the time only; else the date too
function when(ts, now) {
	return liststatus.fmtTime(ts, 'date') === liststatus.fmtTime(now, 'date') ? liststatus.fmtTime(ts, 'time') : liststatus.fmtTime(ts);
}

// big number first (the share), the count small under it; rgb: the colour of the query log rows of the same kind
function tile(label, value, sub, rgb) {
	var bg = rgb ? 'background:rgba(' + rgb + ',.10);box-shadow:inset 3px 0 0 rgb(' + rgb + ');' : '';
	return E('div', { 'style': bg + 'padding:.5em .7em;border:1px solid rgba(128,128,128,.25);border-radius:6px' }, [
		E('div', { 'style': 'font-size:85%;opacity:.75' }, [ T(label) ]),
		E('div', { 'style': 'font-size:150%;font-weight:bold;line-height:1.2' }, [ T(value) ]),
		sub ? E('div', { 'style': 'font-size:85%;opacity:.75' }, [ T(sub) ]) : ''
	]);
}

var NS = 'http://www.w3.org/2000/svg';
function svg(name, attrs, kids) {
	var e = document.createElementNS(NS, name);
	Object.keys(attrs || {}).forEach(function(k) { e.setAttribute(k, attrs[k]); });
	(kids || []).forEach(function(c) { e.appendChild(c); });
	return e;
}
function svgText(x, y, txt, attrs) {
	var e = svg('text', Object.assign({ x: x, y: y, 'font-size': 11, fill: 'currentColor', 'fill-opacity': .7 }, attrs || {}));
	e.appendChild(document.createTextNode(txt));
	return e;
}
// a round top for the axis: 1, 2, 5 times a power of ten
function niceMax(v) {
	if (v <= 1) return 2;
	var p = Math.pow(10, Math.floor(Math.log(v) / Math.LN10)), f = v / p;
	// steps that keep the half-way label a whole number: 1 2 4 6 8 10 (x power of ten)
	return (f <= 1 ? 1 : f <= 2 ? 2 : f <= 4 ? 4 : f <= 6 ? 6 : f <= 8 ? 8 : 10) * p;
}

// 24 hourly slots, oldest left, the current (not yet complete) hour at the right. Every slot: { ts, title, parts: [[value, colour]],
// value (line only) }. kind 'bars': parts stacked; kind 'line': value in ms, null for an hour without data.
// The axes carry the time (a label every 3 hours) and the values, the title of a slot says what it is.
// kind 'bars': slot.parts = [[value, colour]...] stacked; 'line': slot.value; 'lines': slot.values[k] drawn in cols[k] (null: no data)
// the drawing is as wide as its box (720 at least, a narrower box scales it down): text and height stay the same
function chart(slots, kind, unit, cols) {
	var box = E('div'), width = 0;
	var fit = function() {
		var w = Math.max(720, box.clientWidth);
		// a removed or hidden box (width 0) is not drawn again
		if (w !== width && (box.clientWidth || !width)) dom.content(box, drawChart(width = w, slots, kind, unit, cols));
	};
	fit();
	// a narrowed box gets taller when redrawn: do that outside the observer ("ResizeObserver loop" error)
	if (window.ResizeObserver) new ResizeObserver(function() {
		if (box.clientWidth < width) window.requestAnimationFrame(fit); else fit();
	}).observe(box);
	return box;
}
function drawChart(W, slots, kind, unit, cols) {
	var H = kind === 'bars' ? 190 : 150, L = 44, R = 10, Tp = 8, B = 22, pw = W - L - R, ph = H - Tp - B;
	var max = 0;
	slots.forEach(function(s) {
		var t = kind === 'bars' ? s.parts.reduce(function(a, p) { return a + p[0]; }, 0) : kind === 'lines' ? Math.max.apply(null, [ 0 ].concat(s.values.map(function(v) { return v || 0; }))) : (s.value || 0);
		max = Math.max(max, t);
	});
	var top = niceMax(max), n = slots.length, sw = pw / n, kids = [];
	var y = function(v) { return Tp + ph - ph * v / top; };
	[ 0, .5, 1 ].forEach(function(f) {
		var v = top * f, yy = y(v);
		kids.push(svg('line', { x1: L, x2: W - R, y1: yy, y2: yy, stroke: 'currentColor', 'stroke-opacity': f === 0 ? .5 : .15 }));
		kids.push(svgText(L - 5, yy + 4, fmtInt(Math.round(v)), { 'text-anchor': 'end' }));
	});
	slots.forEach(function(s, i) {
		var x = L + i * sw, hour = liststatus.fmtTime(s.ts, 'hour');
		if (hour % 3 === 0 && i < n - 1) {
			kids.push(svg('line', { x1: x + sw / 2, x2: x + sw / 2, y1: Tp + ph, y2: Tp + ph + 4, stroke: 'currentColor', 'stroke-opacity': .5 }));
			kids.push(svgText(x + sw / 2, H - 6, hhmm(s.ts), { 'text-anchor': 'middle' }));
		}
	});
	kids.push(svgText(W - R, H - 6, _('now'), { 'text-anchor': 'end', 'font-weight': 'bold' }));
	var prev = null, prevs = [];
	slots.forEach(function(s, i) {
		var x = L + i * sw, t = svg('title'); t.appendChild(document.createTextNode(s.title));
		if (kind === 'bars') {
			var yy = Tp + ph, g = svg('g', {}, [ t ]);
			s.parts.forEach(function(p) {
				var h = ph * p[0] / top;
				if (p[0] > 0) { yy -= h; g.appendChild(svg('rect', { x: x + 1.5, y: yy, width: Math.max(1, sw - 3), height: Math.max(1, h), fill: p[1] })); }
			});
			// a wide invisible target keeps the tooltip reachable for a tiny bar
			g.appendChild(svg('rect', { x: x, y: Tp, width: sw, height: ph, fill: 'transparent' }));
			kids.push(g);
		} else if (kind === 'lines') {
			var cxs = x + sw / 2, gs = svg('g', {}, [ t ]);
			s.values.forEach(function(v, k) {
				if (v == null) { prevs[k] = null; return; }
				var cys = y(v);
				if (prevs[k]) kids.push(svg('line', { x1: prevs[k][0], y1: prevs[k][1], x2: cxs, y2: cys, stroke: cols[k], 'stroke-width': 2 }));
				gs.appendChild(svg('circle', { cx: cxs, cy: cys, r: 3.5, fill: cols[k] }));
				prevs[k] = [ cxs, cys ];
			});
			// a wide invisible target keeps the tooltip reachable
			gs.appendChild(svg('rect', { x: x, y: Tp, width: sw, height: ph, fill: 'transparent' }));
			kids.push(gs);
		} else if (s.value != null) {
			var cx = x + sw / 2, cy = y(s.value);
			if (prev) kids.push(svg('line', { x1: prev[0], y1: prev[1], x2: cx, y2: cy, stroke: C_TIME, 'stroke-width': 2 }));
			kids.push(svg('g', {}, [ t, svg('circle', { cx: cx, cy: cy, r: 4, fill: C_TIME }) ]));
			prev = [ cx, cy ];
		} else prev = null;
	});
	// max-height: a wider box does not stretch the first drawing, so redrawing it does not change the box's height
	return svg('svg', { viewBox: '0 0 ' + W + ' ' + H, width: '100%', style: 'display:block;max-height:' + H + 'px' }, kids);
}
function legend(items) {
	return E('div', { 'style': 'font-size:85%;margin:.2em 0 .3em 0' }, items.map(function(i) {
		return E('span', { 'style': 'margin-right:1em' }, [ E('span', { 'style': 'color:' + i[0] }, '■ '), T(i[1]) ]);
	}));
}

// a faint tint and a stripe on the left tell blocked (red) from allowed (blue) rows at a glance; rgba works on light and dark themes
function tint(code) {
	var c = code === 'b' ? [ '229,83,75', .13 ] : (code === 'f' || code === 'c') ? [ '91,141,239', .07 ] : null;
	return c ? 'background:rgba(' + c[0] + ',' + c[1] + ');box-shadow:inset 3px 0 0 rgb(' + c[0] + ')' : '';
}
function table(head, rows, empty, tints) {
	return E('table', { 'class': 'table' }, [
		E('tr', { 'class': 'tr table-titles' }, head.map(function(h) { return E('th', { 'class': 'th' }, [ T(h) ]); }))
	].concat(rows.length ? rows.map(function(r, i) {
		return E('tr', { 'class': 'tr', 'style': tints && tints[i] || null }, r.map(function(c) { return E('td', { 'class': 'td', 'style': 'overflow-wrap:anywhere' }, [ typeof c === 'object' ? c : T(c) ]); }));
	}) : [ E('tr', { 'class': 'tr placeholder' }, [ E('td', { 'class': 'td', 'colspan': head.length }, [ E('em', {}, [ T(empty) ]) ]) ]) ]));
}

// the top lists: a plain table, not LuCI's `.table` (themes such as footstrap turn a `.table` narrower than ~570 px into one
// card per row); name on the left, the count on the right
function mini(head, rows, empty, rowStyle) {
	var line = 'padding:.3em .5em;border-bottom:1px solid rgba(128,128,128,';
	var cell = function(c, i, th) {
		var last = i === head.length - 1;
		return E(th ? 'th' : 'td', { 'style': line + (th ? '.4)' : '.15)') + ';text-align:' + (last ? 'end' : 'start') +
			(th ? ';font-weight:600;opacity:.75' : '') + (last ? ';white-space:nowrap;font-variant-numeric:tabular-nums' : ';overflow-wrap:anywhere') },
			[ typeof c === 'object' ? c : T(c) ]);
	};
	// display:table: some themes make every table a block (to scroll it sideways), then the rows do not fill the column
	// in a box that scrolls sideways: footstrap does not turn a table inside one into cards
	return E('div', { 'style': 'overflow-x:auto' }, [ E('table', { 'style': 'display:table;width:100%;border-collapse:collapse;table-layout:auto' }, [
		E('tr', {}, head.map(function(h, i) { return cell(h, i, true); }))
	].concat(rows.length ? rows.map(function(r) { return E('tr', { 'style': rowStyle || null }, r.map(function(c, i) { return cell(c, i, false); })); })
		: [ E('tr', {}, [ E('td', { 'colspan': head.length, 'style': line + '.15)' }, [ E('em', {}, [ T(empty) ]) ]) ]) ])) ]);
}

return view.extend({
	filter: 'all', page: 0, search: '', period: 0,

	load: function() {
		return Promise.all([ callGetStats(), callQuerylog('all', 0, '') ]);
	},

	renderSettings: function(st) {
		var self = this, mode = st.mode || 'off', on = mode !== 'off', busy = !!st.running;
		// a change of the mode takes effect at once (the router restarts the filter): no Apply button
		var apply = function(m) {
			return callSetStats(m).then(function(r) {
				if (!r || !r.ok) throw new Error((r && r.error) || _('failed'));
				// draw the settings again in any case (a quick switch may never be seen as running)
				self.shape = null;
				return self.refresh();
			}).catch(function(e) {
				ui.addNotification(null, E('p', {}, [ T(e.message) ]), 'error');
				// nothing changed on the router: draw the settings again (the switch and the boxes as they really are)
				self.shape = null;
				return self.refresh();
			});
		};
		// the main switch: off removes the collected data, so it asks first
		var sw = liststatus.switchBox({ 'id': 'abl-stats-on', 'aria-label': _('Statistics'), 'checked': on ? '' : null, 'disabled': busy ? '' : null, 'change': function(ev) {
			if (on && !confirm(_('Turn the statistics off? The data collected so far is deleted.'))) {
				ev.target.checked = true;
				return;
			}
			ev.target.disabled = true;
			return apply(on ? 'off' : 'log');
		} });
		var sub = 'display:block;margin:.45em 0 0 3.4em';
		return E([], [
			E('p', {}, _('Optional. Kept in RAM only (a query log of at most 20,000 queries, about 2 MB) and started anew after a reboot or a restart of the filter. The filter counts the queries it answers; dnsmasq logs nothing.')),
			st.stopped ? E('div', { 'class': 'alert-message warning' }, [ T(_('Stopped for safety: %s. Switch it off and on again to restart.').format(st.stopped)) ]) : '',
			E('div', { 'style': 'display:flex;gap:.7em;align-items:center' }, [
				sw,
				E('label', { 'for': 'abl-stats-on', 'style': 'font-weight:bold;cursor:pointer' }, _('Statistics')),
				busy ? E('span', { 'class': 'spinning' }, _('Applying: the filter restarts…'))
					: E('span', { 'style': 'opacity:.75' }, on ? _('on') : _('off'))
			]),
			// only while it is on: what it keeps and what this page shows
			on ? E('label', { 'style': sub }, [
				E('input', { 'type': 'checkbox', 'id': 'abl-stats-log', 'checked': mode === 'log' ? '' : null, 'disabled': busy ? '' : null,
					'change': function(ev) { ev.target.disabled = true; return apply(ev.target.checked ? 'log' : 'counts'); } }),
				' ', _('Keep the query log'),
				E('div', { 'style': 'font-size:90%;opacity:.75;margin-left:1.5em' }, _('It shows which device asked for which name: tell the people using this network. Off: counters and top lists only.'))
			]) : '',
			on ? E('label', { 'style': sub }, [
				E('input', { 'type': 'checkbox', 'checked': self.upstreamShown() ? '' : null, 'change': function(ev) {
					try { window.localStorage.setItem('abl-stats-upstream', ev.target.checked ? 'on' : 'off'); } catch (e) {}
					var d = document.getElementById('abl-stats-day');
					if (d && self.dayStats) dom.content(d, self.renderDay(self.dayStats));
				} }),
				' ', _('Show the answer times of the upstream DNS servers'),
				E('div', { 'style': 'font-size:90%;opacity:.75;margin-left:1.5em' }, _('A setting of this browser; the router measures them anyway.'))
			]) : '',
			st.switch_log && !busy && /ERROR|WARNING/.test(st.switch_log) ? E('pre', { 'style': 'white-space:pre-wrap' }, [ T(st.switch_log) ]) : ''
		]);
	},

	// the answer times of the upstream servers are optional: kept in this browser (localStorage), shown by default
	upstreamShown: function() {
		try { return window.localStorage.getItem('abl-stats-upstream') !== 'off'; } catch (e) { return true; }
	},

	renderDay: function(st) {
		this.dayStats = st;
		var now = st.now, h0 = Math.floor(now / 3600) * 3600, by = {}, lat = {}, tot = 0, blk = 0, cac = 0;
		(st.hours || []).forEach(function(h) { by[h[0]] = h; tot += h[1]; blk += h[2]; cac += h[3]; });
		(st.upstream_hours || []).forEach(function(u) { lat[u[0]] = u[1]; });
		var slots = [], lslots = [], peak = null;
		for (var t = h0 - 23 * 3600; t <= h0; t += 3600) {
			var h = by[t] || [ t, 0, 0, 0, 0 ];
			if (h[1] > 0 && (!peak || h[1] > peak.total)) peak = { ts: t, total: h[1] };
			slots.push({ ts: t, parts: [ [ h[2], C_BLOCKED ], [ h[3], C_CACHE ], [ Math.max(0, h[1] - h[2] - h[3]), C_ALLOWED ] ],
				title: '%s–%s: %s %s — %s %s (%s), %s %s, %s %s'.format(hhmm(t), hhmm(t + 3600), fmtInt(h[1]), _('queries'),
					fmtInt(h[2]), _('blocked'), pct(h[2], h[1]), fmtInt(h[3]), _('allowed from the cache'), fmtInt(Math.max(0, h[1] - h[2] - h[3])), _('allowed, asked upstream')) });
			lslots.push({ ts: t, value: lat[t] != null ? lat[t] : null, title: '%s–%s: %s'.format(hhmm(t), hhmm(t + 3600), lat[t] != null ? lat[t] + ' ms' : _('no data')) });
		}
		// one line per upstream server when the filter keeps them (hourly mean of each), else the single mean line
		var names = [], ser = {};
		(st.upstream_series || []).forEach(function(r) { if (names.indexOf(r[0]) < 0) names.push(r[0]); (ser[r[0]] = ser[r[0]] || {})[r[1]] = r[2] > 0 || r[3] > 0 ? [ r[2], r[3] || 0 ] : null; });
		var label = {}, lastms = {}, order = [];
		(st.upstream || []).forEach(function(u) { label[u[0]] = u[4] || u[0]; lastms[u[0]] = u[1]; order.push(u[0]); });
		names.forEach(function(n) { if (order.indexOf(n) < 0) order.push(n); });
		var colour = function(n) { return C_UP[order.indexOf(n) % C_UP.length]; };
		var hid = this.hidden = this.hidden || {}, shown = names.filter(function(n) { return !hid[n]; });
		var mslots = [];
		if (names.length) for (var t2 = h0 - 23 * 3600; t2 <= h0; t2 += 3600) {
			mslots.push({ ts: t2, values: shown.map(function(n) { return ser[n][t2] && ser[n][t2][0] > 0 ? ser[n][t2][0] : null; }),
				title: hhmm(t2) + '–' + hhmm(t2 + 3600) + ': ' + (shown.length ? shown.map(function(n) { var v = ser[n][t2]; return '%s %s%s'.format(label[n] || n, v && v[0] > 0 ? v[0] + ' ms' : '–', v && v[1] ? ' (' + v[1] + ' ' + _('failed') + ')' : ''); }).join(', ') : _('no data')) });
		}
		var self = this, upLegend = names.length ? E('div', { 'style': 'font-size:85%;margin:.2em 0 .3em 0' }, names.map(function(n, k) {
			return E('a', { 'href': '#', 'title': _('Click to show or hide this server'), 'style': 'margin-right:1em;text-decoration:none;color:inherit;white-space:nowrap;opacity:' + (hid[n] ? .4 : 1),
				'click': function(ev) { ev.preventDefault(); hid[n] = !hid[n]; dom.content(document.getElementById('abl-stats-day'), self.renderDay(st)); } },
				[ E('span', { 'style': 'color:' + colour(n) }, '■ '), T('%s: %s'.format(label[n] || n, lastms[n] != null ? lastms[n] + ' ms' : '–')) ]);
		})) : '';
		var up = st.upstream || [], used = up.filter(function(u) { return u[2] > 0; });
		var avg = used.length ? Math.round(used.reduce(function(a, u) { return a + u[1]; }, 0) / used.length) : null;
		// optional (a setting of this browser), and only when there is something to show
		var showUp = this.upstreamShown() && (names.length > 0 || up.length > 0 || Object.keys(lat).length > 0);
		return E([], [
			E('div', { 'style': 'display:grid;grid-template-columns:repeat(auto-fit,minmax(8em,1fr));gap:.6em;margin-bottom:1em' }, [
				tile(_('Queries'), fmtInt(tot), _('last 24 hours')),
				tile(_('Blocked'), pct(blk, tot), _('%s queries').format(fmtInt(blk)), '229,83,75'),
				// the cache is a part of the allowed queries (a blocked name is answered by the filter, never from the cache)
				tile(_('Allowed'), pct(tot - blk, tot), _('%s queries, %s of them from the cache').format(fmtInt(tot - blk), pct(cac, tot - blk)), '91,141,239'),
				st.local_us != null ? tile(_('Local answer'), st.local_us < 1000 ? st.local_us + ' µs' : (st.local_us / 1000).toFixed(1) + ' ms', _('filter\'s own time')) : '',
				showUp ? tile(_('Upstream answer'), avg != null ? avg + ' ms' : '-', _('mean of the upstream servers')) : ''
			]),
			E('h4', {}, _('Queries per hour')),
			E('p', { 'style': 'font-size:90%;margin:.2em 0' }, [ T(peak ? _('One bar is one hour; the last bar is the current hour so far. Busiest hour: %s queries at %s.').format(fmtInt(peak.total), hhmm(peak.ts)) : _('One bar is one hour; the last bar is the current hour so far.')) ]),
			legend([ [ C_ALLOWED, _('allowed, asked upstream') ], [ C_CACHE, _('allowed from the cache') ], [ C_BLOCKED, _('blocked') ] ]),
			chart(slots, 'bars', _('queries')),
			showUp ? E('h4', { 'style': 'margin-top:1.2em' }, _('Upstream answer time, ms')) : '',
			showUp ? E('p', { 'style': 'font-size:90%;margin:.2em 0' }, [ T(_('How long the DNS servers behind the router take to answer: one point is the mean of one hour, in milliseconds. A gap means no measurement in that hour.')) ]) : '',
			showUp && names.length ? upLegend : '',
			!showUp ? '' : names.length ? chart(mslots, 'lines', 'ms', shown.map(colour)) : chart(lslots, 'line', 'ms'),
			!showUp || names.length ? '' : used.length ? E('p', { 'style': 'font-size:90%;opacity:.8;margin:.6em 0' }, [ T(up.map(function(u) {
				return '%s%s: %s ms'.format(u[4] || u[0], u[4] ? ' (' + u[0] + ')' : '', u[1]);
			}).join(' · ') + (st.upstream_age != null ? ' — ' + _('%d min ago').format(Math.floor(st.upstream_age / 60)) : '')) ]) :
				E('p', { 'style': 'font-size:90%;opacity:.8;margin:.6em 0' }, E('em', {}, _('No answer times yet.')))
		]);
	},

	// a click on a name or device in the top lists sets the query log filter (only while the log is kept)
	pick: function(st, text, search, filter) {
		var self = this;
		if (st.mode !== 'log') return T(text);
		return E('a', { 'href': '#', 'title': _('Show in the query log'), 'click': function(ev) {
			ev.preventDefault();
			clearTimeout(self.timer);
			self.search = search; self.filter = filter || 'all'; self.page = 0;
			var i = document.getElementById('abl-qsearch'), f = document.getElementById('abl-qfilter');
			if (i) i.value = search;
			if (f) f.value = self.filter;
			var l = document.getElementById('abl-qlog');
			if (l && l.scrollIntoView) l.scrollIntoView({ behavior: 'smooth', block: 'start' });
			return self.loadLog();
		} }, [ T(text) ]);
	},

	renderTops: function(st) {
		var self = this;
		// equal columns side by side, one under the other on a narrow screen
		return E('div', { 'style': 'display:grid;grid-template-columns:repeat(auto-fit,minmax(15em,1fr));gap:1em 2em;align-items:start' }, [
			E('div', {}, [
				E('h4', {}, _('Most blocked names')),
				mini([ _('Name'), _('Count') ], (st.top_blocked || []).map(function(t) { return [ self.pick(st, t[0], t[0], 'blocked'), fmtInt(t[1]) ]; }), _('None yet'), tint('b'))
			]),
			E('div', {}, [
				E('h4', {}, _('Most requested names (allowed)')),
				mini([ _('Name'), _('Count') ], (st.top_allowed || []).map(function(t) { return [ self.pick(st, t[0], t[0], 'allowed'), fmtInt(t[1]) ]; }), _('None yet'), tint('f'))
			]),
			E('div', {}, [
				E('h4', {}, _('Busiest devices')),
				mini([ _('Device'), _('Queries') ], (st.top_clients || []).map(function(t) {
					// by name, so that the log shows every address of the device (a search takes no other characters)
					var find = /^[A-Za-z0-9._:-]+$/.test(t[1] || '') ? 'device:' + t[1] : t[0];
					return [ t[1] ? E('span', { 'title': t[0] }, [ self.pick(st, t[1], find) ]) : self.pick(st, t[0], t[0]), fmtInt(t[2]) ];
				}), _('None yet'))
			])
		]);
	},

	// a name from the log into the local allowlist (it was blocked) or blocklist (it was not); the lists are read at the next update.
	// It reads the list, adds the name and writes the whole list back: two clicks at once would each write their own copy and one
	// name would be lost, so the clicks wait for each other (`queue`) and the button is disabled with a spinner until it is saved.
	// Resolves to true when the name is in the list afterwards.
	addLocal: function(kind, name) {
		var msg = kind === 'allow' ? _('Add %s to the local allowlist? It (and its subdomains) will not be blocked after the next list update.')
			: _('Add %s to the local blocklist? It will be blocked after the next list update.');
		if (!confirm(msg.format(name))) return Promise.resolve(false);
		var run = function() {
			return callGetLocal(kind).then(function(r) {
				if (r.error) throw new Error(r.error);
				var lines = (r.text || '').split('\n').map(function(l) { return l.replace(/#.*/, '').trim(); });
				if (lines.indexOf(name) >= 0) { ui.addNotification(null, E('p', {}, [ T(_('%s is in the list already.').format(name)) ]), 'info'); return true; }
				var text = (r.text || '').replace(/\s+$/, '') + (r.text ? '\n' : '') + name + '\n';
				return callSetLocal(kind, text).then(function(w) {
					if (w.ok === false || w.error) throw new Error(w.error || _('could not save'));
					ui.addNotification(null, E('p', {}, [ T(_('%s added; run an update (Overview) to apply it.').format(name)) ]), 'info');
					return true;
				});
			}).catch(function(e) { ui.addNotification(null, E('p', {}, [ T(e.message) ]), 'error'); return false; });
		};
		var p = (this.queue || Promise.resolve()).then(run);
		this.queue = p;
		return p;
	},

	// the Allow / Block button of a log row: disabled with a spinner while it is saved; then "Added" on every button of that name
	localButton: function(kind, name) {
		var self = this, label = kind === 'allow' ? _('Allow') : _('Block'), key = kind + ' ' + name;
		self.added = self.added || {};
		// added earlier on this page: stays "Added" when the log is loaded again
		if (self.added[key])
			return E('button', { 'class': 'cbi-button', 'style': 'padding:0 .5em', 'disabled': '', 'title': _('In the local list; applied at the next list update') }, _('Added'));
		return E('button', { 'class': 'cbi-button', 'style': 'padding:0 .5em', 'data-local': key, 'click': function(ev) {
			var b = ev.currentTarget;
			if (b.disabled) return;
			b.disabled = true;
			b.classList.add('spinning');
			return self.addLocal(kind, name).then(function(ok) {
				b.classList.remove('spinning');
				if (!ok) { b.disabled = false; return; }
				self.added[key] = true;
				document.querySelectorAll('button[data-local]').forEach(function(x) {
					if (x.getAttribute('data-local') !== key) return;
					x.disabled = true;
					x.textContent = _('Added');
					x.title = _('In the local list; applied at the next list update');
				});
			});
		} }, label);
	},

	renderLog: function(q, now) {
		var self = this;
		var rows = (q.rows || []).map(function(r) {
			var res = RESULT[r[4]] || RESULT.o;
			return [ when(r[0], now), r[2] ? E('span', { 'title': r[1] }, [ T(r[2]) ]) : r[1],
				// the list that blocked the name (when the filter knows it) in small type under it
				r[6] ? E('span', {}, [ T(r[5]), E('br'), E('small', { 'style': 'opacity:.7', 'title': _('The list that blocked this name') }, [ T(r[6]) ]) ]) : r[5], r[3],
				E('span', { 'style': 'color:' + res[0] + ';font-weight:' + (r[4] === 'b' ? 'bold' : 'normal') }, [ T(res[1]) ]),
				(r[4] === 'b' || r[4] === 'f' || r[4] === 'c') ? self.localButton(r[4] === 'b' ? 'allow' : 'block', r[5]) : '' ];
		});
		var go = function(p) { self.page = Math.max(0, p); return self.loadLog(); };
		return E([], [
			q.ok === false ? E('div', { 'class': 'alert-message warning' }, [ T(q.error) ]) : '',
			// what time the whole log covers (it keeps the latest queries; older ones are dropped)
			q.log_count ? E('p', { 'style': 'font-size:90%;opacity:.8;margin:.2em 0 .5em 0' }, [ T(_('The log holds %s queries, from %s to now.')
				.format(fmtInt(q.log_count), when(q.log_from, now))) ]) : '',
			table([ _('Time'), _('Device'), _('Name'), _('Type'), _('Result'), '' ], rows,
				this.search || this.filter !== 'all' || this.period ? _('Nothing matches') : _('No queries yet'),
				(q.rows || []).map(function(r) { return tint(r[4]); })),
			E('div', { 'style': 'display:flex;gap:.5em;align-items:center;margin-top:.5em' }, [
				E('button', { 'class': 'cbi-button', 'disabled': this.page > 0 ? null : '', 'click': function() { return go(self.page - 1); } }, '← ' + _('Newer')),
				E('span', {}, _('page %d').format(this.page + 1)),
				E('button', { 'class': 'cbi-button', 'disabled': q.more ? null : '', 'click': function() { return go(self.page + 1); } }, _('Older') + ' →')
			])
		]);
	},

	loadLog: function() {
		var self = this;
		var id = this.seq = (this.seq || 0) + 1; // only the newest request may draw: a slow older answer must not overwrite it
		return callQuerylog(this.filter, this.page, this.search, this.period).then(function(q) {
			if (id !== self.seq) return;
			dom.content(document.getElementById('abl-qlog'), self.renderLog(q, q.now || Math.floor(Date.now() / 1000)));
		});
	},

	renderBody: function(st, q) {
		var self = this;
		if (st.available === false)
			return E('p', {}, _('The statistics are not installed: update adblock-lean-plus.'));
		var on = st.mode === 'counts' || st.mode === 'log';
		var timer = null;
		var run = function(v) { self.search = v.trim(); self.page = 0; return self.loadLog(); };
		var search = E('input', { 'type': 'text', 'class': 'cbi-input-text', 'id': 'abl-qsearch', 'placeholder': _('name, device or address'), 'value': this.search,
			'input': function(ev) { var v = ev.target.value; clearTimeout(timer); timer = self.timer = setTimeout(function() { run(v); }, 300); },
			'keydown': function(ev) { if (ev.key === 'Enter') { clearTimeout(timer); return run(ev.target.value); } } });
		// the time window: the log keeps only the latest queries (a few hours), so a choice of the last minutes or hours
		var period = E('select', { 'class': 'cbi-input-select', 'id': 'abl-qwindow', 'title': _('Time'), 'change': function(ev) { self.period = +ev.target.value; self.page = 0; return self.loadLog(); } },
			[ [ 0, _('All kept') ], [ 900, _('Last 15 minutes') ], [ 3600, _('Last hour') ], [ 14400, _('Last 4 hours') ] ].map(function(o) {
				return E('option', { 'value': o[0], 'selected': self.period === o[0] ? '' : null }, o[1]);
			}));
		var filter = E('select', { 'class': 'cbi-input-select', 'id': 'abl-qfilter', 'change': function(ev) { self.filter = ev.target.value; self.page = 0; return self.loadLog(); } },
			[ [ 'all', _('All') ], [ 'blocked', _('Blocked') ], [ 'allowed', _('Allowed') ] ].map(function(o) {
				return E('option', { 'value': o[0], 'selected': self.filter === o[0] ? '' : null }, o[1]);
			}));
		return E([], [
			E('div', { 'class': 'cbi-section' }, [ E('h3', {}, _('Settings')), E('div', { 'id': 'abl-stats-settings' }, this.renderSettings(st)) ]),
			on ? E('div', { 'class': 'cbi-section' }, [ E('h3', {}, _('Last 24 hours')), sinceNote(st), E('div', { 'id': 'abl-stats-day', 'style': 'padding-inline:var(--aC,0px)' }, this.renderDay(st)) ]) : '',
			on ? E('div', { 'class': 'cbi-section' }, [ E('h3', {}, _('Top lists (24 hours, approximate)')), E('div', { 'id': 'abl-stats-tops', 'style': 'padding-inline:var(--aC,0px)' }, this.renderTops(st)) ]) : '',
			st.mode === 'log' ? E('div', { 'class': 'cbi-section' }, [
				E('h3', {}, _('Query log')),
				E('div', { 'style': 'display:flex;gap:.5em;flex-wrap:wrap;margin-bottom:.5em;padding-inline:var(--aC,0px)' }, [
					period, filter, search,
					E('button', { 'class': 'cbi-button', 'title': _('Clear the search'), 'click': function() { search.value = ''; clearTimeout(timer); return run(''); } }, '×'),
					E('button', { 'class': 'cbi-button', 'click': function() { return self.loadLog(); } }, _('Refresh'))
				]),
				E('div', { 'id': 'abl-qlog', 'style': 'padding-inline:var(--aC,0px)' }, this.renderLog(q, st.now))
			]) : ''
		]);
	},

	refresh: function() {
		var self = this;
		return callGetStats().then(function(st) {
			var shape = (st.mode || '') + (st.running ? 1 : 0) + (st.stopped || '');
			if (shape !== self.shape) {
				// the setting changed: everything below it changes too
				self.shape = shape;
				return callQuerylog(self.filter, self.page, self.search, self.period).then(function(q) {
					dom.content(document.getElementById('abl-stats-body'), self.renderBody(st, q));
				});
			}
			if (document.getElementById('abl-stats-day')) dom.content(document.getElementById('abl-stats-day'), self.renderDay(st));
			if (document.getElementById('abl-stats-tops')) dom.content(document.getElementById('abl-stats-tops'), self.renderTops(st));
			// the newest page of all queries follows new queries every 30 s; a filter, an older page or a search stays
			// as it is (Refresh): a rare filter match would make the router read the whole log each time
			self.polls = (self.polls || 0) + 1;
			if (st.mode === 'log' && self.page === 0 && !self.search && self.filter === 'all' && self.polls % 3 === 0 &&
			    document.getElementById('abl-qlog')) return self.loadLog();
		});
	},

	render: function(data) {
		var st = data[0], q = data[1];
		this.shape = (st.mode || '') + (st.running ? 1 : 0) + (st.stopped || '');
		poll.add(L.bind(this.refresh, this), 10);
		return E([], [
			E('h2', {}, _('Adblock-lean-plus: statistics')),
			E('div', { 'id': 'abl-stats-body' }, this.renderBody(st, q))
		]);
	},

	handleSaveApply: null,
	handleSave: null,
	handleReset: null
});
