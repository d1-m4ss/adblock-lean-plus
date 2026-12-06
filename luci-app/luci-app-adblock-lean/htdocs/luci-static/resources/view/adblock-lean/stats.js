'use strict';
// SPDX-License-Identifier: GPL-2.0-only
// adblock-lean-plus: statistics and query log (optional, off by default; kept in RAM only).
'require view';
'require rpc';
'require ui';
'require poll';
'require dom';

var callGetStats = rpc.declare({ object: 'luci.adblock-lean', method: 'get_stats', expect: { '': {} } });
var callSetStats = rpc.declare({ object: 'luci.adblock-lean', method: 'set_stats', params: [ 'mode' ], expect: { '': {} } });
var callQuerylog = rpc.declare({ object: 'luci.adblock-lean', method: 'get_querylog', params: [ 'filter', 'page', 'search' ], expect: { '': {} } });

var callGetLocal = rpc.declare({ object: 'luci.adblock-lean', method: 'get_local', params: [ 'kind' ], expect: { '': {} } });
var callSetLocal = rpc.declare({ object: 'luci.adblock-lean', method: 'set_local', params: [ 'kind', 'text' ], expect: { '': {} } });

var C_ALLOWED = '#5b8def', C_BLOCKED = '#e5534b', C_TIME = '#8a8f98';
var RESULT = {
	b: [ C_BLOCKED, _('Blocked') ], c: [ '#3a9a5b', _('Cache') ], f: [ C_ALLOWED, _('Forwarded') ],
	l: [ C_TIME, _('Local') ], o: [ C_TIME, _('Other') ]
};

// anything that came from a DNS query or the router is set as text, never as HTML (E() with one string sets HTML)
function T(v) { return document.createTextNode(v == null ? '' : String(v)); }
function fmtInt(n) { return (+n || 0).toLocaleString(); }
function pct(a, b) { return b ? (100 * a / b).toFixed(1) + ' %' : '-'; }
function hhmm(ts) { var d = new Date(ts * 1000); return ('0' + d.getHours()).slice(-2) + ':' + ('0' + d.getMinutes()).slice(-2); }
// the data covers less than 24 hours after a start (they are kept in RAM only)
function sinceNote(st) {
	var s = +st.since || 0;
	return s && st.now - s < 86000 ? E('p', { 'style': 'font-size:90%;opacity:.8' }, [ T(_('Data since %s (the statistics start again after a reboot or a restart of the filter).').format(when(s, st.now))) ]) : '';
}
function when(ts, now) {
	var d = new Date(ts * 1000), t = d.toLocaleTimeString();
	return now - ts < 86400 && new Date(now * 1000).getDate() === d.getDate() ? t : d.toLocaleDateString() + ' ' + t;
}

function tile(label, value, sub) {
	return E('div', { 'style': 'flex:1;min-width:9em;padding:.6em .8em;border:1px solid rgba(128,128,128,.25);border-radius:6px' }, [
		E('div', { 'style': 'font-size:85%;opacity:.75' }, [ T(label) ]),
		E('div', { 'style': 'font-size:150%;font-weight:bold' }, [ T(value) ]),
		sub ? E('div', { 'style': 'font-size:85%;opacity:.75' }, [ T(sub) ]) : ''
	]);
}

// 24 columns, one per hour, oldest left; parts: [[value, colour], ...] stacked from the bottom
function bars(slots, height, title) {
	var max = 1;
	slots.forEach(function(s) { var t = 0; s.parts.forEach(function(p) { t += p[0]; }); max = Math.max(max, t); });
	return E('div', {}, [
		E('div', { 'style': 'display:flex;align-items:flex-end;gap:2px;height:' + height + 'px;border-bottom:1px solid rgba(128,128,128,.4)' },
			slots.map(function(s) {
				return E('div', { 'title': s.title, 'style': 'flex:1;display:flex;flex-direction:column-reverse;height:100%' },
					s.parts.map(function(p) {
						return E('div', { 'style': 'height:' + (100 * p[0] / max) + '%;background:' + p[1] + ';min-height:' + (p[0] ? 1 : 0) + 'px' });
					}));
			})),
		E('div', { 'style': 'display:flex;justify-content:space-between;font-size:80%;opacity:.7' }, [
			E('span', {}, [ T(slots.length ? hhmm(slots[0].ts) : '') ]), E('span', {}, [ T(title) ]), E('span', {}, [ T(_('now')) ])
		])
	]);
}

function table(head, rows, empty) {
	return E('table', { 'class': 'table' }, [
		E('tr', { 'class': 'tr table-titles' }, head.map(function(h) { return E('th', { 'class': 'th' }, [ T(h) ]); }))
	].concat(rows.length ? rows.map(function(r) {
		return E('tr', { 'class': 'tr' }, r.map(function(c) { return E('td', { 'class': 'td' }, [ typeof c === 'object' ? c : T(c) ]); }));
	}) : [ E('tr', { 'class': 'tr placeholder' }, [ E('td', { 'class': 'td', 'colspan': head.length }, [ E('em', {}, [ T(empty) ]) ]) ]) ]));
}

return view.extend({
	filter: 'all', page: 0, search: '',

	load: function() {
		return Promise.all([ callGetStats(), callQuerylog('all', 0, '') ]);
	},

	renderSettings: function(st) {
		var self = this, mode = st.mode || 'off';
		var sel = E('select', { 'class': 'cbi-input-select', 'id': 'abl-stats-mode', 'disabled': st.running ? '' : null }, [
			E('option', { 'value': 'off', 'selected': mode === 'off' ? '' : null }, _('Off')),
			E('option', { 'value': 'counts', 'selected': mode === 'counts' ? '' : null }, _('Counters and top lists')),
			E('option', { 'value': 'log', 'selected': mode === 'log' ? '' : null }, _('Counters, top lists and query log'))
		]);
		var mb = (+st.segs || 4) / 2;
		return E([], [
			E('p', {}, _('Optional. Kept in RAM only (at most about %d MB of query log) and started anew after a reboot. To collect it, dnsmasq logs every query; this costs well under 1 ms per answer.').format(mb)),
			E('p', {}, E('em', {}, _('The query log shows which device asked for which name. Tell the people using this network, or keep it to counters.'))),
			st.stopped ? E('div', { 'class': 'alert-message warning' }, [ T(_('Stopped for safety: %s. Choose a setting again to restart.').format(st.stopped)) ]) : '',
			E('div', { 'style': 'display:flex;gap:.5em;align-items:center;flex-wrap:wrap' }, [
				sel,
				E('button', { 'class': 'cbi-button cbi-button-apply', 'disabled': st.running ? '' : null, 'click': function() {
					var m = document.getElementById('abl-stats-mode').value;
					return callSetStats(m).then(function(r) {
						if (!r || !r.ok) throw new Error((r && r.error) || _('failed'));
						return self.refresh();
					}).catch(function(e) { ui.addNotification(null, E('p', {}, [ T(e.message) ]), 'error'); });
				} }, _('Apply')),
				st.running ? E('span', { 'class': 'spinning' }, _('Applying: dnsmasq restarts…')) : ''
			]),
			st.switch_log && !st.running && /ERROR|WARNING/.test(st.switch_log) ? E('pre', { 'style': 'white-space:pre-wrap' }, [ T(st.switch_log) ]) : ''
		]);
	},

	renderDay: function(st) {
		var now = st.now, h0 = Math.floor(now / 3600) * 3600, by = {}, lat = {}, tot = 0, blk = 0, cac = 0;
		(st.hours || []).forEach(function(h) { by[h[0]] = h; tot += h[1]; blk += h[2]; cac += h[3]; });
		(st.upstream_hours || []).forEach(function(u) { lat[u[0]] = u[1]; });
		var slots = [], lslots = [];
		for (var t = h0 - 23 * 3600; t <= h0; t += 3600) {
			var h = by[t] || [ t, 0, 0, 0, 0 ];
			slots.push({ ts: t, parts: [ [ h[2], C_BLOCKED ], [ h[1] - h[2], C_ALLOWED ] ],
				title: '%s: %s, %s %s'.format(hhmm(t), fmtInt(h[1]), _('blocked'), fmtInt(h[2])) });
			lslots.push({ ts: t, parts: [ [ lat[t] || 0, C_TIME ] ], title: '%s: %s'.format(hhmm(t), lat[t] != null ? lat[t] + ' ms' : '-') });
		}
		var up = st.upstream || [], used = up.filter(function(u) { return u[2] > 0; });
		var avg = used.length ? Math.round(used.reduce(function(a, u) { return a + u[1]; }, 0) / used.length) : null;
		return E([], [
			E('div', { 'style': 'display:flex;gap:.6em;flex-wrap:wrap;margin-bottom:1em' }, [
				tile(_('Queries'), fmtInt(tot)),
				tile(_('Blocked'), fmtInt(blk), pct(blk, tot)),
				tile(_('From cache'), fmtInt(cac), pct(cac, tot)),
				tile(_('Upstream answer'), avg != null ? avg + ' ms' : '-', _('mean of the DoH/DNS servers'))
			]),
			E('div', { 'style': 'font-size:85%;margin-bottom:.3em' }, [
				E('span', { 'style': 'color:' + C_ALLOWED }, '■ '), _('allowed'), '   ',
				E('span', { 'style': 'color:' + C_BLOCKED }, '■ '), _('blocked')
			]),
			bars(slots, 110, _('queries per hour')),
			E('h4', { 'style': 'margin-top:1.2em' }, _('Upstream answer time')),
			bars(lslots, 50, _('ms, hourly mean')),
			used.length ? E('p', { 'style': 'font-size:90%' }, [ T(up.map(function(u) {
				return '%s%s: %s ms'.format(u[4] || u[0], u[4] ? ' (' + u[0] + ')' : '', u[1]);
			}).join(' · ') + (st.upstream_age != null ? ' — ' + _('%d min ago').format(Math.floor(st.upstream_age / 60)) : '')) ]) :
				E('p', { 'style': 'font-size:90%' }, E('em', {}, _('No answer times yet: dnsmasq reports them every few minutes while this page is open.')))
		]);
	},

	renderTops: function(st) {
		return E('div', { 'style': 'display:flex;gap:1.5em;flex-wrap:wrap' }, [
			E('div', { 'style': 'flex:2;min-width:18em' }, [
				E('h4', {}, _('Most blocked names')),
				table([ _('Name'), _('Count') ], (st.top_blocked || []).map(function(t) { return [ t[0], fmtInt(t[1]) ]; }), _('None yet'))
			]),
			E('div', { 'style': 'flex:1;min-width:14em' }, [
				E('h4', {}, _('Busiest devices')),
				table([ _('Device'), _('Queries') ], (st.top_clients || []).map(function(t) {
					return [ t[1] ? E('span', { 'title': t[0] }, [ T(t[1]) ]) : t[0], fmtInt(t[2]) ];
				}), _('None yet'))
			])
		]);
	},

	// a name from the log into the local allowlist (it was blocked) or blocklist (it was not); the lists are read at the next update
	addLocal: function(kind, name) {
		var self = this;
		var msg = kind === 'allow' ? _('Add %s to the local allowlist? It (and its subdomains) will not be blocked after the next list update.')
			: _('Add %s to the local blocklist? It will be blocked after the next list update.');
		if (!confirm(msg.format(name))) return;
		return callGetLocal(kind).then(function(r) {
			if (r.error) throw new Error(r.error);
			var lines = (r.text || '').split('\n').map(function(l) { return l.replace(/#.*/, '').trim(); });
			if (lines.indexOf(name) >= 0) { ui.addNotification(null, E('p', {}, [ T(_('%s is in the list already.').format(name)) ]), 'info'); return; }
			var text = (r.text || '').replace(/\s+$/, '') + (r.text ? '\n' : '') + name + '\n';
			return callSetLocal(kind, text).then(function(w) {
				if (w.ok === false || w.error) throw new Error(w.error || _('could not save'));
				ui.addNotification(null, E('p', {}, [ T(_('%s added; run an update (Overview) to apply it.').format(name)) ]), 'info');
			});
		}).catch(function(e) { ui.addNotification(null, E('p', {}, [ T(e.message) ]), 'error'); });
	},

	renderLog: function(q, now) {
		var self = this;
		var rows = (q.rows || []).map(function(r) {
			var res = RESULT[r[4]] || RESULT.o;
			return [ when(r[0], now), r[2] ? E('span', { 'title': r[1] }, [ T(r[2]) ]) : r[1], r[5], r[3],
				E('span', { 'style': 'color:' + res[0] + ';font-weight:' + (r[4] === 'b' ? 'bold' : 'normal') }, [ T(res[1]) ]),
				(r[4] === 'b' || r[4] === 'f' || r[4] === 'c') ? E('button', { 'class': 'cbi-button', 'style': 'padding:0 .5em',
					'click': function() { return self.addLocal(r[4] === 'b' ? 'allow' : 'block', r[5]); } }, r[4] === 'b' ? _('Allow') : _('Block')) : '' ];
		});
		var go = function(p) { self.page = Math.max(0, p); return self.loadLog(); };
		return E([], [
			q.ok === false ? E('div', { 'class': 'alert-message warning' }, [ T(q.error) ]) : '',
			table([ _('Time'), _('Device'), _('Name'), _('Type'), _('Result'), '' ], rows,
				this.search || this.filter !== 'all' ? _('Nothing matches') : _('No queries yet')),
			E('div', { 'style': 'display:flex;gap:.5em;align-items:center;margin-top:.5em' }, [
				E('button', { 'class': 'cbi-button', 'disabled': this.page > 0 ? null : '', 'click': function() { return go(self.page - 1); } }, '← ' + _('Newer')),
				E('span', {}, _('page %d').format(this.page + 1)),
				E('button', { 'class': 'cbi-button', 'disabled': q.more ? null : '', 'click': function() { return go(self.page + 1); } }, _('Older') + ' →')
			])
		]);
	},

	loadLog: function() {
		var self = this;
		return callQuerylog(this.filter, this.page, this.search).then(function(q) {
			dom.content(document.getElementById('abl-qlog'), self.renderLog(q, Math.floor(Date.now() / 1000)));
		});
	},

	renderBody: function(st, q) {
		var self = this;
		if (st.available === false)
			return E('p', {}, _('The statistics are not installed: update adblock-lean-plus.'));
		var on = st.mode === 'counts' || st.mode === 'log';
		var search = E('input', { 'type': 'text', 'class': 'cbi-input-text', 'placeholder': _('name, device or address'), 'value': this.search,
			'keydown': function(ev) { if (ev.key === 'Enter') { self.search = ev.target.value.trim(); self.page = 0; return self.loadLog(); } } });
		var filter = E('select', { 'class': 'cbi-input-select', 'change': function(ev) { self.filter = ev.target.value; self.page = 0; return self.loadLog(); } },
			[ [ 'all', _('All') ], [ 'blocked', _('Blocked') ], [ 'allowed', _('Allowed') ] ].map(function(o) {
				return E('option', { 'value': o[0], 'selected': self.filter === o[0] ? '' : null }, o[1]);
			}));
		return E([], [
			E('div', { 'class': 'cbi-section' }, [ E('h3', {}, _('Settings')), E('div', { 'id': 'abl-stats-settings' }, this.renderSettings(st)) ]),
			on ? E('div', { 'class': 'cbi-section' }, [ E('h3', {}, _('Last 24 hours')), sinceNote(st), E('div', { 'id': 'abl-stats-day' }, this.renderDay(st)) ]) : '',
			on ? E('div', { 'class': 'cbi-section' }, [ E('h3', {}, _('Top lists (24 hours, approximate)')), E('div', { 'id': 'abl-stats-tops' }, this.renderTops(st)) ]) : '',
			st.mode === 'log' ? E('div', { 'class': 'cbi-section' }, [
				E('h3', {}, _('Query log')),
				E('div', { 'style': 'display:flex;gap:.5em;flex-wrap:wrap;margin-bottom:.5em' }, [
					filter, search,
					E('button', { 'class': 'cbi-button', 'click': function() { self.search = search.value.trim(); self.page = 0; return self.loadLog(); } }, _('Search')),
					E('button', { 'class': 'cbi-button', 'click': function() { return self.loadLog(); } }, _('Refresh'))
				]),
				E('div', { 'id': 'abl-qlog' }, this.renderLog(q, st.now))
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
				return callQuerylog(self.filter, self.page, self.search).then(function(q) {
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
